// 设置「清理规则」「AI 模型」两个分栏的测试：
//   · 纯逻辑——规则的通配符匹配与命中预览（与 Python 端 fnmatch / match_hints 的结果逐项对照过）、
//     规则表单（分组、搜索、保存前的检查）、AI 接口设置（草稿、摘要、HTTP 提醒）、提示词与调用记录的整理；
//   · 界面逻辑——用假后端驱动真实的控件：规则的增删改与存储、接口编辑对话框（草稿与已保存设置互不影响、
//     留空的 Key 保留已有凭据、存储失败保留草稿）、同一时间只存储一次、提示词与调用记录。不弹出窗口，不启动后端。
//
// 用法：放到 tests/native/ 下，并在 Registry.swift 的 runAllNativeTests() 里加一行 runSettingsAITests()。

import AppKit

/// 可以控制回复内容与时机的假后端；回复默认同步送达（不需要运行消息循环）。
private final class SettingsAIFakeBackend {
    var calls: [(arguments: [String], payload: [String: Any]?)] = []
    var handler: (_ arguments: [String], _ payload: [String: Any]?) -> [String: Any] = { _, _ in ["ok": false, "error": "unexpected request"] }
    /// 为 true 时回复先扣住，调用 `release()` 才送达（模拟还在路上的请求）。
    var hold = false
    private var held: [() -> Void] = []

    lazy var call: SettingsBackendCall = { [unowned self] arguments, payload, completion in
        self.calls.append((arguments, payload))
        let result = self.handler(arguments, payload)
        if self.hold { self.held.append { completion(result) } } else { completion(result) }
    }

    func release() {
        let waiting = held
        held = []
        waiting.forEach { $0() }
    }

    func count(_ action: String) -> Int { calls.filter { $0.arguments.count > 1 && $0.arguments[1] == action }.count }
    func last(_ action: String) -> [String: Any]? { calls.last { $0.arguments.count > 1 && $0.arguments[1] == action }?.payload }
}

private func typeText(_ field: FormField, _ text: String) {
    field.field.stringValue = text
    field.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field.field))
}

private func typeText(_ view: FormTextView, _ text: String) {
    view.textView.string = text
    view.textDidChange(Notification(name: NSText.didChangeNotification, object: view.textView))
}

private func click(_ button: NSButton) {
    guard button.isEnabled else { return }
    _ = button.sendAction(button.action, to: button.target)
}

private func flip(_ toggle: NSSwitch) {
    guard toggle.isEnabled else { return }
    toggle.state = toggle.state == .on ? .off : .on
    _ = toggle.sendAction(toggle.action, to: toggle.target)
}

private func choose(_ popup: NSPopUpButton, title: String) {
    popup.selectItem(withTitle: title)
    _ = popup.sendAction(popup.action, to: popup.target)
}

private func visibleTexts(in view: NSView) -> [String] {
    var out: [String] = []
    func visit(_ current: NSView) {
        if current.isHidden { return }
        if let field = current as? NSTextField, !field.stringValue.isEmpty { out.append(field.stringValue) }
        if let button = current as? NSButton, !button.title.isEmpty { out.append(button.title) }
        current.subviews.forEach(visit)
    }
    visit(view)
    return out
}

private func rule(_ name: String, _ path: String, _ category: String = "其他", enabled: Bool = true, source: String = "") -> CleanupRule {
    var rule = CleanupRule()
    rule.name = name
    rule.path = path
    rule.category = category
    rule.enabled = enabled
    rule.source = source
    return rule
}

func runSettingsAITests() {
    // MARK: 通配符与命中预览

    test("清理规则：通配符匹配与 Python 的 fnmatch 一致") {
        // 期望值由 /usr/bin/python3 的 fnmatch.fnmatchcase 生成；nil 表示 Python 会报错（方括号范围颠倒）
        let cases: [(String, String, Bool?)] = [
            ("/Users/u/Library/Caches", "/Users/u/Library/Caches", true), ("/Users/u/Library/Caches", "/Users/u/Library/Caches/x", false),
            ("/Users/u/Library/Caches", "/users/u/library/caches", false), ("/Users/u/Library/Caches", "/Users/u/Library/Cache", false),
            ("*/node_modules", "/Users/u/p/node_modules", true), ("*/node_modules", "node_modules", false), ("*/node_modules", "/node_modules", true),
            ("*/node_modules", "/a/node_modules/b", false), ("*/node_modules", "/a/b/c/node_modules", true),
            ("*/mini*/pkgs", "/opt/miniforge3/pkgs", true), ("*/mini*/pkgs", "/opt/miniconda/pkgs", true), ("*/mini*/pkgs", "/opt/mini/x/pkgs", true),
            ("*/mini*/pkgs", "/opt/anaconda/pkgs", false),
            ("/a/*", "/a/b", true), ("/a/*", "/a/b/c/d", true), ("/a/*", "/a/", true), ("/a/*", "/a", false), ("/a/*", "/ab", false),
            ("/a/?", "/a/b", true), ("/a/?", "/a/bc", false), ("/a/?", "/a/", false), ("/a/?", "/a/中", true), ("/a/?", "/a/\n", true),
            ("a**b", "ab", true), ("a**b", "axxb", true), ("a**b", "a/b", true), ("a**b", "ba", false),
            ("*", "", true), ("*", "anything", true), ("*", "a\nb", true), ("", "", true), ("", "a", false),
            ("/a/[bc]", "/a/b", true), ("/a/[bc]", "/a/c", true), ("/a/[bc]", "/a/d", false), ("/a/[bc]", "/a/bc", false),
            ("/a/[a-c]x", "/a/ax", true), ("/a/[a-c]x", "/a/bx", true), ("/a/[a-c]x", "/a/cx", true), ("/a/[a-c]x", "/a/dx", false),
            ("/a/[a-c]x", "/a/-x", false),
            ("/a/[!a-c]", "/a/a", false), ("/a/[!a-c]", "/a/d", true), ("/a/[!a-c]", "/a/-", true), ("/a/[!a-c]", "/a/!", true),
            ("/a/[]]", "/a/]", true), ("/a/[]]", "/a/a", false), ("/a/[]]", "/a/[]", false), ("/a/[!]]", "/a/]", false), ("/a/[!]]", "/a/a", true),
            ("/a/[", "/a/[", true), ("/a/[", "/a/a", false), ("/a/[b", "/a/[b", true), ("/a/[b", "/a/b", false),
            ("/a/[!]", "/a/[!]", true), ("/a/[!]", "/a/a", false),
            ("/a/[a-]", "/a/a", true), ("/a/[a-]", "/a/-", true), ("/a/[a-]", "/a/b", false),
            ("/a/[-a]", "/a/a", true), ("/a/[-a]", "/a/-", true), ("/a/[-a]", "/a/b", false),
            ("/a/[a-c-e]", "/a/a", true), ("/a/[a-c-e]", "/a/b", true), ("/a/[a-c-e]", "/a/c", true), ("/a/[a-c-e]", "/a/-", true),
            ("/a/[a-c-e]", "/a/e", true), ("/a/[a-c-e]", "/a/d", false),
            ("/a/[^a]", "/a/^", true), ("/a/[^a]", "/a/a", true), ("/a/[^a]", "/a/b", false),
            ("/a/[!^a]", "/a/^", false), ("/a/[!^a]", "/a/a", false), ("/a/[!^a]", "/a/b", true),
            ("/a/[[]", "/a/[", true), ("/a/[[]", "/a/a", false), ("/a/[\\]", "/a/\\", true), ("/a/[\\]", "/a/a", false),
            ("/a/[a&&b]", "/a/a", true), ("/a/[a&&b]", "/a/&", true), ("/a/[a&&b]", "/a/b", true), ("/a/[a&&b]", "/a/c", false),
            ("/a/[*?]", "/a/*", true), ("/a/[*?]", "/a/?", true), ("/a/[*?]", "/a/a", false),
            ("/a/[.-/]", "/a/.", true), ("/a/[.-/]", "/a//", true), ("/a/[.-/]", "/a/-", false), ("/a/[.-/]", "/a/0", false),
            ("/a/[--a]", "/a/-", true), ("/a/[--a]", "/a/0", true), ("/a/[--a]", "/a/a", true), ("/a/[--a]", "/a/b", false),
            ("/a/[a-b--]", "/a/a", true), ("/a/[a-b--]", "/a/b", true), ("/a/[a-b--]", "/a/-", true), ("/a/[a-b--]", "/a/c", false),
            ("/a/[z-a]", "/a/a", nil), ("/a/[a--b]", "/a/a", nil), ("/a/[c-a]x", "/a/bx", nil),
            ("/Applications/*.app", "/Applications/Xcode.app", true), ("/Applications/*.app", "/Applications/Utilities/Terminal.app", true),
            ("/Applications/*.app", "/Applications/Xcode.app/Contents", false),
            ("~/Library/*", "~/Library/Caches", true), ("~/Library/*", "/Users/u/Library/Caches", false),
            // 按码位逐个比较，不做规范化：é 的合成写法与分解写法（e + 组合重音）视为不同
            ("/a/\u{E9}*", "/a/\u{E9}clair", true), ("/a/\u{E9}*", "/a/e\u{301}clair", false), ("/a/\u{E9}*", "/a/eclair", false),
        ]
        for (pattern, text, expected) in cases {
            let got = GlobPattern(pattern).map { $0.matches(text) }
            expectEqual(got, expected, "模式 \(pattern.debugDescription) 对 \(text.debugDescription)")
        }
        expect(GlobPattern("/a/b")?.literal != nil, "不含通配符的模式可以直接比较")
        expect(GlobPattern("/a/*")?.literal == nil, "含通配符的模式逐字符匹配")
    }

    test("清理规则：路径的规范写法、~ 的展开、node_modules 的判断与 Python 端一致") {
        expectEqual(RuleMatcher.normalize("~/Library/Caches/"), "~/Library/Caches")
        expectEqual(RuleMatcher.normalize("  ~/x//  "), "~/x")
        expectEqual(RuleMatcher.normalize("///"), "/", "只有斜杠时是根目录")
        expectEqual(RuleMatcher.normalize("   "), "", "空白路径")
        expectEqual(RuleMatcher.normalize("*/node_modules/"), "*/node_modules")
        let lookup: (String) -> String? = { $0 == "other" ? "/Users/other/" : nil }
        expectEqual(RuleMatcher.expandUser("~", home: "/Users/u", userHome: lookup), "/Users/u")
        expectEqual(RuleMatcher.expandUser("~/", home: "/Users/u", userHome: lookup), "/Users/u/")
        expectEqual(RuleMatcher.expandUser("~/Library/Caches", home: "/Users/u", userHome: lookup), "/Users/u/Library/Caches")
        expectEqual(RuleMatcher.expandUser("~//x", home: "/Users/u", userHome: lookup), "/Users/u//x")
        expectEqual(RuleMatcher.expandUser("~other/x", home: "/Users/u", userHome: lookup), "/Users/other/x", "~用户名 换成该用户的主目录")
        expectEqual(RuleMatcher.expandUser("~nosuchuser/x", home: "/Users/u", userHome: lookup), "~nosuchuser/x", "用户不存在时原样返回")
        expectEqual(RuleMatcher.expandUser("/abs", home: "/Users/u", userHome: lookup), "/abs")
        expectEqual(RuleMatcher.expandUser("*/x", home: "/Users/u", userHome: lookup), "*/x")
        let cases: [(String, Bool)] = [
            ("/Users/x/proj/node_modules", true), ("/Users/x/proj/node_modules/a/node_modules", false), ("/Users/x/Library/pnpm/node_modules", false),
            ("/Users/x/.cache/tool/node_modules", false), ("/Users/x/lib/node_modules", false), ("/Users/x/My.app/Contents/node_modules", false),
            ("/opt/homebrew/lib/node_modules", false), ("/Users/x/node_modules", true), ("/Users/node_modules", true),
            ("/Users/x/proj/sub/lib/node_modules", false), ("/Users/x/proj.app/node_modules", false), ("/Users/x/a.b/node_modules", true),
            ("/Users/x/proj//node_modules", true), ("/Users/x/libs/node_modules", true),
        ]
        for (path, expected) in cases { expectEqual(RuleMatcher.isProjectNodeModules(path), expected, path) }
        expectEqual(RuleMatcher.minimumKB(megabytes: 100), 97656, "与 mb2kb 相同：向下取整")
        expectEqual(RuleMatcher.minimumKB(megabytes: 12.5), 12207)
    }

    test("清理规则：命中预览——先命中者生效、只看达到门槛的文件夹、嵌套的只计最外层") {
        let nodes: [(path: String, kb: Double, isFile: Bool)] = [
            ("/Users/u/Library/Caches", 500_000, false), ("/Users/u/Library/Caches/Homebrew", 200_000, false),
            ("/Users/u/Library/Caches/small", 97_655, false), ("/Users/u/Library/Caches/edge", 97_656, false),
            ("/Users/u/Library/Caches/big.bin", 900_000, true),
            ("/Users/u/proj/node_modules", 300_000, false), ("/Users/u/.cache/tool/node_modules", 300_000, false),
            ("/Users/u/Documents", 800_000, false),
        ]
        func hits(_ rules: [RuleMatcher.Rule], minimumMB: Double = 100) -> [RuleMatcher.Hit] {
            RuleMatcher.hits(rules: rules, nodes: nodes, home: "/Users/u", minimumKB: RuleMatcher.minimumKB(megabytes: minimumMB), userHome: { _ in nil })
        }
        // 字面路径各认各的；~ 换成扫描数据里的主目录
        var result = hits([.init(path: "~/Library/Caches"), .init(path: "~/Library/Caches/Homebrew")])
        expectEqual(result.map(\.count), [1, 1])
        expectEqual(result[0].kb, 500_000)
        // 通配符排在前面时认领全部；文件与不到门槛的不算；嵌套的只计最外层
        result = hits([.init(path: "~/Library/*"), .init(path: "~/Library/Caches/Homebrew")])
        expectEqual(result[0].count, 3, "Caches、Homebrew、edge（文件 big.bin 和不到门槛的 small 不算）")
        expectEqual(result[0].kb, 500_000, "嵌套在 Caches 里的不重复计算")
        expectEqual(result[0].top.map(\.path), ["/Users/u/Library/Caches"])
        expectEqual(result[1].count, 0, "排在后面的规则没有可认领的")
        // 顺序反过来：字面路径先认领自己的那一项
        result = hits([.init(path: "~/Library/Caches/Homebrew"), .init(path: "~/Library/*")])
        expectEqual(result.map(\.count), [1, 2])
        expectEqual(result[1].top.map(\.path), ["/Users/u/Library/Caches"], "edge 仍在 Caches 内")
        // 停用的、没填路径的、模式无效的规则不参与
        result = hits([.init(path: "~/Library/*", enabled: false), .init(path: "  "), .init(path: "~/[z-a]"), .init(path: "~/Library/Caches")])
        expectEqual(result.map(\.count), [0, 0, 0, 1])
        // node_modules 规则只认项目里的；隐藏目录里的那个既不算命中，也不交给后面的规则
        result = hits([.init(path: "*/node_modules"), .init(path: "*")])
        expectEqual(result[0].top.map(\.path), ["/Users/u/proj/node_modules"])
        expect(!result[1].top.contains { $0.path == "/Users/u/.cache/tool/node_modules" } && result[1].count == 4,
               "后面的规则认领其余 4 个文件夹，不含被 node_modules 规则挡下的那个（得到 \(result[1].count)）")
        // 门槛
        expectEqual(hits([.init(path: "~/Library/Caches/*")], minimumMB: 100)[0].count, 2, "Homebrew 与 edge（恰好等于门槛）")
        expectEqual(hits([.init(path: "~/Library/Caches/*")], minimumMB: 10)[0].count, 3, "门槛调低后 small 也算")
        expectEqual(hits([.init(path: "~/Library/Caches/*")], minimumMB: 300)[0].count, 0)
        // 从大到小
        expectEqual(hits([.init(path: "/Users/u/*")])[0].top.map(\.path).prefix(2), ["/Users/u/Documents", "/Users/u/Library/Caches"])
    }

    // MARK: 规则表单

    test("清理规则：表单——分组、搜索、保存前的检查、修改的记录") {
        var form = try require(RuleForm(response: ["ok": true, "custom": true, "defaults": 32, "categories": ["系统与个人", "开发工具", "其他"], "rules": [
            ["path": "~/Library/Caches", "name": "应用缓存", "note": "", "category": "系统与个人", "enabled": true],
            ["path": "*/node_modules", "name": "node_modules", "note": "", "category": "开发工具", "enabled": true, "source": "ai"],
            ["path": "/opt/custom", "name": "自定义", "category": "不存在的分类"],
            ["path": "~/x", "name": "停用的", "enabled": false]]]))
        expect(form.custom && !form.dirty && form.defaults == 32)
        expectEqual(form.rules[1].source, "ai")
        expectEqual(form.rules[3].category, "其他", "没有分类的规则归到“其他”")
        expect(RuleForm(response: ["ok": false, "error": "x"]) == nil, "失败的回复")
        expectEqual(form.rows(), [.group(title: "系统与个人", count: 1), .rule(0), .group(title: "开发工具", count: 1), .rule(1),
                                  .group(title: "其他", count: 2), .rule(2), .rule(3)], "未知分类归到最后一类")
        expectEqual(form.rows(matching: "  CACHES "), [.group(title: "系统与个人", count: 1), .rule(0)], "搜索不区分大小写")
        expectEqual(form.rows(matching: "开发"), [.group(title: "开发工具", count: 1), .rule(1)], "搜索也匹配分类")
        expectEqual(form.rows(matching: "zzz"), [])
        expect(form.summary.hasPrefix("4 条规则，启用 3 条。"))
        expectEqual(form.problem(with: rule("", "~/a"), at: nil), "请填写名称。")
        expectEqual(form.problem(with: rule("a", "  "), at: nil), "请填写路径。")
        expectEqual(form.problem(with: rule("a", "relative/path"), at: nil), "路径须以 /、~ 或 * 开头。")
        expectEqual(form.problem(with: rule("a", "~/x[z-a]"), at: nil), "路径里的方括号范围无效（例如 [z-a]）。")
        expect(form.problem(with: rule("a", " ~/Library/Caches/ "), at: nil)?.contains("相同的路径") == true, "忽略空白与末尾的 / 之后与已有规则相同")
        expectEqual(form.problem(with: rule("a", "~/Library/Caches/"), at: 0), nil, "编辑自己时不算重复")
        expectEqual(form.problem(with: rule("a", "*/x"), at: nil), nil)
        let payload = form.payload["rules"] as? [[String: Any]] ?? []
        expectEqual(payload.count, 4)
        expect(payload[0]["source"] == nil && payload[1]["source"] as? String == "ai", "只有 AI 生成的规则带 source")
        form.replace(at: 0, with: rule("应用缓存", "~/Library/Caches/", "系统与个人"))
        expect(!form.dirty, "只差末尾的 / 不算修改")
        form.setEnabled(true, at: 0)
        expect(!form.dirty, "开关没变不算修改")
        form.setEnabled(false, at: 0)
        expect(form.dirty)
        form.insert(rule(" 新规则 ", " ~/new/ "))
        expectEqual(form.rules.first?.name, "新规则", "新规则放在最前，去掉空白")
        expectEqual(form.rules.first?.path, "~/new")
        var noted = rule("a", "~/a")
        noted.note = "  第一行\n\n 第二行  "
        expectEqual(noted.tidied.note, "第一行 第二行", "说明里的换行改成空格")
        let bytes: (Double) -> String = { "\(Int($0 / 1024)) KB" }
        expectEqual(RuleForm.hitText(rule("a", "~/a", enabled: false), hit: RuleMatcher.Hit(count: 2, kb: 10, top: []), bytes: bytes).text, "已停用")
        expectEqual(RuleForm.hitText(rule("a", "~/a"), hit: nil, bytes: bytes).text, "—", "没有扫描数据")
        expectEqual(RuleForm.hitText(rule("a", "~/a"), hit: RuleMatcher.Hit(), bytes: bytes).text, "未命中")
        expectEqual(RuleForm.hitText(rule("a", "~/a"), hit: RuleMatcher.Hit(count: 3, kb: 2048, top: []), bytes: bytes).text, "3 项 · 2048 KB")
        // 已经存在的坏模式（旧界面或手工编辑留下的）在列表里标出来：带着它后端生成不了清理建议
        let broken = RuleForm.hitText(rule("a", "~/x[z-a]"), hit: RuleMatcher.Hit(), bytes: bytes)
        expect(broken.text == "路径无效" && broken.invalid, "方括号范围颠倒的规则标为路径无效")
        expectEqual(RuleForm.hitText(rule("a", "~/x[z-a]", enabled: false), hit: nil, bytes: bytes).text, "已停用", "停用的规则不参与匹配，不必标出")
        expect(RuleForm.patternIsUsable(rule("a", "")) && RuleForm.patternIsUsable(rule("a", "~/x[a-z]")))
        expectEqual(RuleForm.parseMinimum("9.9"), nil)
        expectEqual(RuleForm.parseMinimum("100001"), nil)
        expectEqual(RuleForm.parseMinimum("abc"), nil)
        expectEqual(RuleForm.parseMinimum(" 12.5 "), 12.5)
        expectEqual(RuleForm.megabytesText(100), "100")
        expectEqual(RuleForm.megabytesText(12.5), "12.5")
    }

    test("清理规则：编辑时的命中预览——草稿放到它将占据的位置上再匹配") {
        var form = RuleForm()
        form.categories = ["其他"]
        form.rules = [rule("应用缓存", "~/Library/Caches"), rule("node_modules", "*/node_modules")]
        let nodes: [(path: String, kb: Double, isFile: Bool)] = [
            ("/Users/u/Library/Caches", 500_000, false), ("/Users/u/Library/Caches/Homebrew", 200_000, false),
            ("/Users/u/proj/node_modules", 300_000, false), ("/Users/u/.cache/tool/node_modules", 300_000, false),
        ]
        func preview(_ draft: CleanupRule, at index: Int?) -> RulePreview {
            form.preview(of: draft, at: index, nodes: nodes, home: "/Users/u", minimumMB: 100)
        }
        expectEqual(preview(rule("x", ""), at: nil), .needsPath)
        expectEqual(preview(rule("x", "~/[b-a]"), at: nil), .invalidPattern)
        expectEqual(preview(rule("x", "~/Library/*", enabled: false), at: nil), .disabled)
        expectEqual(preview(rule("x", "~/nothing"), at: nil), RulePreview.none)
        let missing: [(path: String, kb: Double, isFile: Bool)]? = nil
        expectEqual(form.preview(of: rule("x", "~/Library/*"), at: nil, nodes: missing, home: "/Users/u", minimumMB: 100), .noScan)
        guard case .hit(let added) = preview(rule("x", "~/Library/*"), at: nil) else { return expect(false, "新规则应当命中") }
        expectEqual(added.count, 2, "新规则排在最前，先于已有规则认领")
        expectEqual(added.kb, 500_000)
        guard case .hit(let existing) = preview(form.rules[1], at: 1) else { return expect(false, "node_modules 规则应当命中") }
        expectEqual(existing.top.map(\.path), ["/Users/u/proj/node_modules"])
        // 把第二条改成通配符：第一条仍排在它前面，先认领 Caches
        guard case .hit(let edited) = preview(rule("x", "~/Library/*"), at: 1) else { return expect(false, "修改后的规则应当命中") }
        expectEqual(edited.top.map(\.path), ["/Users/u/Library/Caches/Homebrew"])
    }

    // MARK: AI 设置的数据

    test("AI 模型：接口与设置的整理") {
        var endpoint = AIEndpoint(json: ["id": "abc", "name": "我的 API", "base_url": "https://example.test:8443/v1", "model": "m1", "enabled": false,
                                         "has_key": true, "http_headers": ["x-openai-actor-authorization": "v"], "model_catalog_url": NSNull()])
        expectEqual(endpoint.wireAPI, "chat_completions", "没有协议字段时按 Chat Completions")
        expectEqual(endpoint.modelCatalogURL, "")
        expectEqual(endpoint.host, "example.test:8443")
        expectEqual(endpoint.summary, "m1 · example.test:8443")
        endpoint.baseURL = "https://example.test:443/v1"
        expectEqual(endpoint.host, "example.test", "默认端口不显示")
        endpoint.baseURL = "not a url"
        expectEqual(endpoint.host, "not a url", "无法解析时原样显示")
        expectEqual(AIEndpoint.blank.wireAPI, "responses", "新增时默认 Responses")
        expectEqual(endpoint.title(at: 2), "我的 API")
        endpoint.name = ""
        expectEqual(endpoint.title(at: 2), "API 3")
        endpoint.apiKey = "typed-key"
        expectEqual(endpoint.payload["api_key"] as? String, "typed-key", "本次输入的 Key 随草稿提交")
        expectEqual(endpoint.payload["id"] as? String, "abc", "id 原样带回（后端靠它找到钥匙串里的 Key）")
        expectEqual((endpoint.payload["http_headers"] as? [String: String])?["x-openai-actor-authorization"], "v", "额外请求头原样带回")
        expectEqual(AIEndpoint(json: endpoint.payload).apiKey, "", "从后端回复读取时不带 Key")
        expectEqual(endpoint.asDraft.apiKey, "", "以默认接口为模板时不带 Key")

        var config = try require(AIConfigForm(response: ["ok": true, "strategy": "failover", "endpoints": [
            ["id": "a", "name": "甲", "base_url": "http://a.test/v1", "model": "m", "enabled": true],
            ["id": "b", "name": "", "base_url": "HTTP://b.test/v1", "model": "m", "enabled": true],
            ["id": "c", "name": "丙", "base_url": "http://c.test/v1", "model": "m", "enabled": false],
            ["id": "d", "name": "丁", "base_url": "https://d.test/v1", "model": "m", "enabled": true]],
            "builtin": ["id": "builtin", "name": "默认 API", "base_url": "https://default.test/v1", "model": "dm", "wire_api": "responses"]]))
        expectEqual(config.plainHTTPWarning, "“甲”“HTTP://b.test/v1”使用 HTTP，数据与 API Key 将以明文传输，建议改用 HTTPS。", "只列启用的接口")
        expect(config.offersBuiltin, "默认接口尚未添加时可以一键填入")
        let builtin = try require(config.builtin)
        expect(!config.appending(builtin).offersBuiltin, "添加之后不再提供")
        expectEqual(config.moving(at: 0, by: 1).endpoints.map(\.id), ["b", "a", "c", "d"])
        expectEqual(config.moving(at: 0, by: -1).endpoints.map(\.id), ["a", "b", "c", "d"], "已在最前")
        expectEqual(config.removing(at: 1).endpoints.map(\.id), ["a", "c", "d"])
        expectEqual(config.settingEnabled(false, at: 0).endpoints[0].enabled, false)
        expectEqual(config.endpoints[0].enabled, true, "返回的是副本，原设置不变")
        expectEqual(config.settingStrategy("round_robin").strategy, "round_robin")
        expect(config.configured)
        config.endpoints = [config.endpoints[2]]
        expect(!config.configured, "只有停用的接口时视为未配置")
        expect(config.plainHTTPWarning == nil, "停用的接口不提醒")
        expect(AIConfigForm(response: ["ok": false, "error": "x"]) == nil)
        expectEqual((config.payload["endpoints"] as? [[String: Any]])?.first?["api_key"] as? String, "", "未输入 Key 时提交空字符串（保留现有的）")
    }

    test("AI 模型：提示词预览与调用记录的写法") {
        let prompt = try require(AIPromptState(response: ["ok": true, "prompt": ["system": "S", "user": "U", "custom_system": true, "custom_user": false],
                                                          "defaults": ["system": "DS", "user": "DU"], "format": "F"]))
        expect(prompt.custom && prompt.customSystem && !prompt.customUser)
        expectEqual(prompt.defaultSystem, "DS")
        expectEqual(prompt.format, "F")
        expectEqual(AIPromptState.previewText(["ok": true, "system": "S", "user": "U"]), "【系统提示词】\nS\n\n【用户提示词】\nU")
        expectEqual(AIPromptState.previewText(["ok": false, "error": "路径不存在：~/x"]), "错误：路径不存在：~/x")
        expectEqual(AIUsageReport.tokens(nil), "—")
        expectEqual(AIUsageReport.tokens(27256), "27,256")
        expectEqual(AIUsageReport.tokens(999.6), "1,000")
        let usage = try require(AIUsageReport(response: ["ok": true, "stats": [["endpoint_id": "a", "endpoint_name": "甲", "model": "m", "requests": 4,
            "successes": 3, "average_ms": 1234.6, "input_tokens": 1000, "output_tokens": NSNull(), "total_tokens": 1500, "cached_input_tokens": NSNull(),
            "metered_requests": 2], ["endpoint_name": "乙", "model": "n", "requests": 1, "successes": 1, "average_ms": 5, "input_tokens": 1, "output_tokens": 2,
            "total_tokens": 3, "cached_input_tokens": 4096, "metered_requests": 1]],
            "records": [["ts": 1_700_000_000, "endpoint_name": "甲", "model": "m", "purpose": "test", "success": 0, "latency_ms": 45, "input_tokens": NSNull(),
                         "output_tokens": NSNull(), "total_tokens": NSNull(), "cached_input_tokens": NSNull(), "error": "HTTP 401：认证失败"],
                        ["ts": 1_700_000_100, "endpoint_name": "甲", "model": "m", "purpose": "analysis", "success": 1, "latency_ms": 9, "input_tokens": 10,
                         "output_tokens": 20, "total_tokens": 30, "cached_input_tokens": 5]],
            "endpoints": [["id": "a", "name": "甲"]]]))
        expectEqual(usage.stats[0].callsText, "4")
        expectEqual(usage.stats[0].resultText, "3 / 1")
        expectEqual(usage.stats[0].latencyText, "1235 ms")
        expectEqual(usage.stats[0].throughputText, "1,000 / —")
        expectEqual(usage.stats[0].totalTip, "2 / 4 次调用返回用量", "没有缓存数据时不提")
        expectEqual(usage.stats[1].totalTip, "1 / 1 次调用返回用量，缓存输入 4,096 Token")
        expectEqual(usage.records[0].purposeText, "连接测试")
        expectEqual(usage.records[0].resultText, "失败")
        expectEqual(usage.records[0].tokenText, "—")
        expectEqual(usage.records[1].purposeText, "AI 分析")
        expectEqual(usage.records[1].tokenTip, "输入 10 · 输出 20 · 缓存输入 5")
        expectEqual(usage.endpointChoices.map(\.title), ["全部接口", "甲"])
    }

    // MARK: 界面逻辑（假后端）

    test("清理规则分栏：读取失败与重试、存储失败保留修改、存储期间不接受新的操作、恢复默认要点两次") {
        _ = NSApplication.shared
        let fake = SettingsAIFakeBackend()
        var stored: [[String: Any]] = [["path": "~/a", "name": "甲", "note": "", "category": "其他", "enabled": true],
                                       ["path": "~/b", "name": "乙", "note": "", "category": "其他", "enabled": true]]
        var failNext = true
        fake.handler = { arguments, payload in
            if failNext { return ["ok": false, "error": "fixture failure"] }
            if arguments[1] == "hints-save" { stored = payload?["rules"] as? [[String: Any]] ?? [] }
            if arguments[1] == "hints-reset" { stored = [["path": "~/default", "name": "默认", "note": "", "category": "其他", "enabled": true]] }
            return ["ok": true, "rules": stored, "custom": arguments[1] != "hints-reset", "defaults": 1, "categories": ["其他"]]
        }
        let tab = RuleSettingsTab()
        tab.backend = fake.call
        tab.buildIfNeeded()
        tab.tabDidShow()
        expect(tab.form == nil && visibleTexts(in: tab.stack).contains("fixture failure"), "读取失败时显示原因")
        expect(!tab.addButton.isEnabled && !tab.saveButton.isEnabled, "读取失败时不能添加或存储")
        failNext = false
        tab.tabDidShow()
        expectEqual(tab.form?.rules.count, 2, "再次显示时重新读取")
        expectEqual(tab.stateTag.label.stringValue, "已修改")
        expect(!tab.saveButton.isEnabled && tab.discardButton.isHidden && !tab.resetButton.isHidden, "没有修改：不能存储；已是自定义：可以恢复默认")

        // 编辑对话框：检查不通过时不改动列表
        let adder = try require(tab.makeEditor(at: nil))
        expect(adder.deleteButton == nil, "新增时没有删除按钮")
        click(adder.doneButton)
        expectEqual(adder.message.stringValue, "请填写名称。")
        typeText(adder.nameField, "新规则")
        expectEqual(adder.message.stringValue, "", "继续输入后清掉提示")
        typeText(adder.pathField, "~/a/")
        click(adder.doneButton)
        expect(adder.message.stringValue.contains("相同的路径") && !adder.shell.isClosed && tab.form?.rules.count == 2, "路径重复：留在对话框里")
        typeText(adder.pathField, "~/c/")
        typeText(adder.noteText, "第一行\n第二行")
        click(adder.doneButton)
        expect(adder.shell.isClosed, "添加后关闭")
        expectEqual(tab.form?.rules.map(\.path), ["~/c", "~/a", "~/b"], "新规则在最前，路径去掉末尾的 /")
        expectEqual(tab.form?.rules[0].note, "第一行 第二行")
        expectEqual(tab.status.label.stringValue, "有未存储的更改")
        expect(tab.saveButton.isEnabled && !tab.discardButton.isHidden)
        // 编辑与删除
        let editor = try require(tab.makeEditor(at: 1))
        expectEqual(editor.nameField.text, "甲")
        typeText(editor.nameField, "甲（改）")
        click(editor.doneButton)
        expectEqual(tab.form?.rules[1].name, "甲（改）")
        let remover = try require(tab.makeEditor(at: 2))
        click(try require(remover.deleteButton))
        expectEqual(tab.form?.rules.map(\.path), ["~/c", "~/a"])

        // 存储失败：保留修改并说明原因
        failNext = true
        click(tab.saveButton)
        expectEqual(tab.status.label.stringValue, "存储失败：fixture failure")
        expect(tab.form?.dirty == true && tab.form?.rules.count == 2 && tab.saveButton.isEnabled, "失败后保留未存储的修改，可以再试")
        failNext = false
        // 存储进行中：不接受新的修改，也不会重复提交
        fake.hold = true
        click(tab.saveButton)
        expectEqual(tab.status.label.stringValue, "正在存储…")
        let inFlight = fake.calls.count
        tab.setEnabled(false, at: 0)
        expect(tab.form?.rules[0].enabled == true, "存储进行中不接受新的修改")
        expect(tab.makeEditor(at: 0) == nil, "存储进行中不能打开编辑对话框")
        click(tab.saveButton)
        click(tab.resetButton)
        expectEqual(fake.calls.count, inFlight, "不会重复提交")
        fake.hold = false
        fake.release()
        expect(tab.form?.dirty == false && tab.status.label.stringValue.isEmpty, "存储完成")
        expectEqual((fake.last("hints-save")?["rules"] as? [[String: Any]])?.map { $0["path"] as? String ?? "" }, ["~/c", "~/a"])

        // 恢复默认：第一次点按只是确认
        let before = fake.count("hints-reset")
        click(tab.resetButton)
        expectEqual(tab.resetButton.title, "再点一次恢复默认")
        expectEqual(fake.count("hints-reset"), before)
        click(tab.resetButton)
        expectEqual(fake.count("hints-reset"), before + 1)
        expectEqual(tab.form?.rules.map(\.path), ["~/default"])
        expectEqual(tab.stateTag.label.stringValue, "内置")
        expectEqual(tab.resetButton.title, "恢复默认")

        // 搜索；隐藏期间不做任何工作
        tab.search.stringValue = "没有这样的规则"
        _ = tab.search.sendAction(tab.search.action, to: tab.search.target)
        expectEqual(tab.query, "没有这样的规则")
        tab.tabDidHide()
        let hidden = fake.calls.count
        tab.configChanged()
        tab.reportDidChange()
        expectEqual(fake.calls.count, hidden, "隐藏期间不调用后端")
    }

    test("AI 模型分栏：接口编辑——草稿与已保存的设置互不影响、留空的 Key 保留已有凭据、失败保留草稿") {
        _ = NSApplication.shared
        let wasConfigured = AIAdvisor.shared.configured
        defer { AIAdvisor.shared.setConfigured(wasConfigured) }
        AIAdvisor.shared.setConfigured(false)
        var stored: [String: Any] = ["ok": true, "strategy": "round_robin",
            "endpoints": [["id": "fixture", "name": "我的 API", "model": "custom-model", "base_url": "https://example.test/v1", "wire_api": "responses",
                           "has_key": true, "enabled": true]],
            "builtin": ["id": "macpulse-openai", "name": "默认 API", "model": "default-model", "base_url": "https://default.test/v1", "wire_api": "responses"],
            "prompt": ["system": "系统提示", "user": "用户提示 {context}", "custom_system": false, "custom_user": false],
            "defaults": ["system": "系统提示", "user": "用户提示 {context}"], "format": "格式要求"]
        var modelResult: [String: Any] = ["ok": true, "models": ["gpt-6-luna", "gpt-6.1-sol", "custom-model"]]
        var failSave = false
        let fake = SettingsAIFakeBackend()
        fake.handler = { arguments, payload in
            switch arguments[1] {
            case "get-config": return stored
            case "models": return modelResult
            case "test": return ["ok": false, "error": "HTTP 401：认证失败", "url": "https://example.test/v1/responses"]
            case "get-usage": return ["ok": true, "stats": [[String: Any]](), "records": [[String: Any]](), "endpoints": [[String: Any]]()]
            case "report-data": return ["ok": true]
            case "save-config":
                if failSave { return ["ok": false, "error": "fixture failure"] }
                stored["endpoints"] = (payload?["endpoints"] as? [[String: Any]] ?? []).enumerated().map { index, endpoint -> [String: Any] in
                    var row = endpoint
                    if (row["id"] as? String ?? "").isEmpty { row["id"] = "new-\(index)" }
                    row["has_key"] = (row["has_key"] as? Bool ?? false) || !((row["api_key"] as? String ?? "").isEmpty)
                    row["api_key"] = nil
                    return row
                }
                stored["strategy"] = payload?["strategy"] ?? "round_robin"
                return stored
            case "save-prompt":
                if failSave { return ["ok": false, "error": "fixture failure"] }
                let system = (payload?["system"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let user = (payload?["user"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                stored["prompt"] = ["system": system.isEmpty ? "系统提示" : system, "user": user.isEmpty ? "用户提示 {context}" : user,
                                    "custom_system": !system.isEmpty && system != "系统提示", "custom_user": !user.isEmpty && user != "用户提示 {context}"]
                return stored
            case "preview": return ["ok": true, "path": arguments[2], "system": payload?["system"] ?? "", "user": "U:" + arguments[2]]
            default: return ["ok": false, "error": "unexpected request " + arguments.joined(separator: " ")]
            }
        }
        func storedEndpoints() -> [[String: Any]] { stored["endpoints"] as? [[String: Any]] ?? [] }
        let tab = AISettingsTab()
        tab.backend = fake.call
        tab.buildIfNeeded()
        expect(visibleTexts(in: tab.stack).contains("正在读取 API 设置…"), "读取之前显示占位")
        tab.tabDidShow()
        expectEqual(tab.endpointRows.count, 1, "列表里一行摘要")
        expect(visibleTexts(in: tab.endpointsSection).contains("custom-model · example.test"), "摘要是 模型 · 主机")
        expect(AIAdvisor.shared.configured, "读到启用的接口后，其他页面的 AI 按钮可用")
        expect(tab.endpointRows[0].upButton == nil, "只有一个接口时不显示顺序按钮")

        // 草稿与已保存的设置互不影响；取消不保存
        let editor = try require(tab.makeEditor(at: 0))
        expect(editor.keyField.field is NSSecureTextField, "API Key 用密码框")
        expectEqual(editor.keyField.text, "", "不回显已保存的 Key")
        expectEqual(editor.keyField.field.placeholderString, "已配置，留空保持不变")
        expectEqual(editor.keyRow.descriptionLabel.stringValue, "已存于钥匙串，留空保留现有 Key。")
        expect(editor.presetButton == nil, "编辑时不提供“使用默认 API”")
        typeText(editor.nameField, "未存储的名称")
        typeText(editor.baseField, "https://another-vendor.test/v1")
        expectEqual(tab.form?.endpoints[0].name, "我的 API", "草稿不改动已保存的设置")
        click(editor.cancelButton)
        expect(editor.shell.isClosed && fake.count("save-config") == 0, "取消不保存")

        // 获取模型列表：只更新可选项，不改动模型；失败不影响手动输入
        let models = try require(tab.makeEditor(at: 0))
        expect(models.modelPopup.isHidden, "获取之前不显示模型选择")
        click(models.modelsButton)
        expect(!models.modelPopup.isHidden)
        expectEqual(models.modelPopup.numberOfItems, 4, "“选择模型（3 个）” + 3 个模型")
        expectEqual(models.draft.model, "custom-model", "获取列表不会悄悄改动模型")
        expectEqual(models.catalogStatus.stringValue, "3 个可用模型")
        expectEqual(fake.last("models")?["id"] as? String, "fixture", "带上接口 id（后端据此取钥匙串里的 Key）")
        choose(models.modelPopup, title: "gpt-6-luna")
        expectEqual(models.draft.model, "gpt-6-luna")
        expectEqual(models.modelField.text, "gpt-6-luna", "输入框同步")
        typeText(models.modelField, "manual-model")
        modelResult = ["ok": false, "error": "连接失败"]
        click(models.modelsButton)
        expectEqual(models.draft.model, "manual-model", "获取失败不影响手动输入的模型")
        expect(models.modelsButton.isEnabled, "失败后按钮恢复可用")
        expectEqual(models.catalogStatus.stringValue, "连接失败")
        click(models.testButton)
        expectEqual(models.testStatus.stringValue, "连接失败：HTTP 401：认证失败\n请求地址：https://example.test/v1/responses")
        expectEqual(fake.last("test")?["model"] as? String, "manual-model", "测试用的是草稿里的内容")
        click(models.cancelButton)

        // 存储：空白的 Key 保留已有凭据；存储期间控件不可用
        let saver = try require(tab.makeEditor(at: 0))
        typeText(saver.nameField, "其他服务")
        typeText(saver.baseField, "https://other-vendor.test/api/v1")
        fake.hold = true
        click(saver.saveButton)
        expect(!saver.saveButton.isEnabled && !saver.cancelButton.isEnabled && !saver.nameField.isEnabled, "存储期间对话框里的控件不可用")
        click(saver.cancelButton)
        expect(!saver.shell.isClosed, "存储期间不能取消")
        fake.hold = false
        fake.release()
        expect(saver.shell.isClosed, "存储成功后关闭")
        expectEqual(storedEndpoints()[0]["base_url"] as? String, "https://other-vendor.test/api/v1")
        expect(storedEndpoints()[0]["has_key"] as? Bool == true, "空白的 Key 保留已有凭据")
        let saveCall = (fake.last("save-config")?["endpoints"] as? [[String: Any]])?.first
        expectEqual(saveCall?["api_key"] as? String, "", "提交的 Key 为空")
        expectEqual(saveCall?["id"] as? String, "fixture", "提交时 id 不变")
        expectEqual(tab.form?.endpoints[0].name, "其他服务", "界面换成已保存的内容")
        expectEqual(tab.saveStatus.label.stringValue, "已存储")

        // 存储失败：对话框保留草稿，已保存的设置不变
        failSave = true
        let failed = try require(tab.makeEditor(at: 0))
        typeText(failed.nameField, "失败的修改")
        click(failed.saveButton)
        expect(!failed.shell.isClosed, "失败时对话框保持打开")
        expectEqual(failed.status.stringValue, "存储失败：fixture failure")
        expectEqual(failed.nameField.text, "失败的修改", "失败后保留草稿")
        expectEqual(failed.keyField.text, "", "失败不会带出已有的 Key")
        expect(failed.saveButton.isEnabled && failed.nameField.isEnabled, "失败后控件恢复可用")
        expectEqual(tab.form?.endpoints[0].name, "其他服务", "已保存的设置不变")
        click(failed.cancelButton)
        failSave = false

        // 新增：使用默认 API，存储之前只是草稿；只有新填写的 Key 被提交，界面不保留 Key
        let added = try require(tab.makeEditor(at: nil))
        expectEqual(added.protocolPopup.titleOfSelectedItem, "Responses", "新增时默认 Responses")
        expect(added.removeButton == nil, "新增时没有移除按钮")
        click(try require(added.presetButton))
        expectEqual(added.nameField.text, "默认 API")
        expectEqual(storedEndpoints().count, 1, "存储之前只是草稿")
        typeText(added.keyField, "typed-secret-key")
        click(added.saveButton)
        expectEqual(storedEndpoints().count, 2)
        expectEqual((fake.last("save-config")?["endpoints"] as? [[String: Any]])?.map { $0["api_key"] as? String ?? "?" }, ["", "typed-secret-key"])
        expect(tab.form?.endpoints.allSatisfy { $0.apiKey.isEmpty } == true, "存储后界面不保留 Key")
        expect(!visibleTexts(in: tab.stack).joined(separator: "\n").contains("typed-secret-key"), "界面上不出现 Key")
        expect(tab.form?.endpoints[1].hasKey == true)
        expect(tab.makeEditor(at: nil)?.presetButton == nil, "默认接口已添加后不再提供一键填入")
        expect(tab.endpointRows[0].upButton?.isEnabled == false && tab.endpointRows[0].downButton?.isEnabled == true, "第一行只能下移")

        // 启用开关：立即保存；失败时回到原状；同一时间只保存一次；“是否已配置”随之更新
        flip(tab.endpointRows[1].toggle)
        expect(storedEndpoints()[1]["enabled"] as? Bool == false && tab.endpointRows[1].toggle.state == .off, "停用已保存")
        failSave = true
        flip(tab.endpointRows[0].toggle)
        expect(tab.endpointRows[0].toggle.state == .on, "保存失败时开关回到已保存的状态")
        expectEqual(tab.saveStatus.label.stringValue, "存储失败：fixture failure")
        failSave = false
        fake.hold = true
        flip(tab.endpointRows[0].toggle)
        let inFlight = fake.count("save-config")
        flip(tab.endpointRows[1].toggle)
        expectEqual(fake.count("save-config"), inFlight, "上一次保存未完成时不再提交")
        expectEqual(tab.saveStatus.label.stringValue, "正在存储，请稍候…")
        fake.hold = false
        fake.release()
        expect(storedEndpoints()[0]["enabled"] as? Bool == false, "第一次的修改已保存")
        expect(!AIAdvisor.shared.configured, "没有启用的接口时，其他页面视为未配置")
        let regenerations = fake.count("report-data")
        expect(regenerations >= 1, "“是否已配置”变化后重新生成扫描数据")
        flip(tab.endpointRows[0].toggle)
        expect(AIAdvisor.shared.configured, "重新启用后恢复")
        expectEqual(fake.count("report-data"), regenerations + 1)

        // 顺序与调用方式
        click(try require(tab.endpointRows[0].downButton))
        expectEqual(storedEndpoints().map { $0["name"] as? String ?? "" }, ["默认 API", "其他服务"])
        choose(tab.strategyPopup, title: "顺序，优先第一个")
        expectEqual(stored["strategy"] as? String, "failover")
        failSave = true
        choose(tab.strategyPopup, title: "轮询，均衡分配")
        expectEqual(tab.strategyPopup.titleOfSelectedItem, "顺序，优先第一个", "保存失败时选择回到已保存的值")
        failSave = false

        // 移除：点两次才执行
        let remover = try require(tab.makeEditor(at: 0))
        let removeButton = try require(remover.removeButton)
        let before = fake.count("save-config")
        click(removeButton)
        expectEqual(removeButton.title, "再点一次移除")
        expectEqual(fake.count("save-config"), before, "第一次点按不提交")
        click(removeButton)
        expectEqual(storedEndpoints().map { $0["name"] as? String ?? "" }, ["其他服务"])
        expect(remover.shell.isClosed)

        // HTTP 提醒
        expect(!visibleTexts(in: tab.prompt).contains { $0.contains("使用 HTTP") })
        let plain = try require(tab.makeEditor(at: 0))
        typeText(plain.baseField, "http://plain.test/v1")
        click(plain.saveButton)
        expect(visibleTexts(in: tab.prompt).contains("“其他服务”使用 HTTP，数据与 API Key 将以明文传输，建议改用 HTTPS。"))

        // 提示词
        let prompt = try require(tab.prompt)
        expectEqual(prompt.systemText.text, "系统提示")
        expectEqual(prompt.systemTag.label.stringValue, "默认")
        expect(!prompt.saveButton.isEnabled && !prompt.resetButton.isEnabled, "没有修改、也不是自定义")
        typeText(prompt.systemText, "自定义的系统提示")
        expect(prompt.isDirty && prompt.saveButton.isEnabled && prompt.resetButton.isEnabled)
        typeText(prompt.previewPath, "~/Downloads")
        click(prompt.previewButton)
        expectEqual(prompt.previewOutput.text, "【系统提示词】\n自定义的系统提示\n\n【用户提示词】\nU:~/Downloads", "预览用的是尚未存储的提示词")
        expectEqual(fake.calls.last { $0.arguments[1] == "preview" }?.arguments ?? [], ["ai", "preview", "~/Downloads"])
        failSave = true
        click(prompt.saveButton)
        expectEqual(prompt.status.label.stringValue, "存储失败：fixture failure")
        expectEqual(prompt.systemText.text, "自定义的系统提示", "失败后保留修改")
        failSave = false
        click(prompt.saveButton)
        expectEqual(prompt.systemTag.label.stringValue, "自定义")
        expectEqual(prompt.userTag.label.stringValue, "默认")
        expect(!prompt.isDirty && !prompt.saveButton.isEnabled && prompt.resetButton.isEnabled)
        let promptSaves = fake.count("save-prompt")
        click(prompt.resetButton)
        expectEqual(prompt.resetButton.title, "再点一次恢复默认")
        expectEqual(fake.count("save-prompt"), promptSaves)
        click(prompt.resetButton)
        expectEqual(fake.last("save-prompt")?["system"] as? String, "", "恢复默认提交空白")
        expectEqual(prompt.systemText.text, "系统提示")
        expectEqual(prompt.systemTag.label.stringValue, "默认")

        // 调用记录：筛选
        let usage = try require(tab.usage)
        expect(visibleTexts(in: usage).contains("这段时间没有 API 调用记录"))
        fake.handler = { arguments, payload in
            guard arguments[1] == "get-usage" else { return ["ok": false, "error": "unexpected"] }
            return ["ok": true, "stats": [["endpoint_id": "a", "endpoint_name": "甲", "model": "m", "requests": 2, "successes": 1, "average_ms": 10,
                                            "input_tokens": 5, "output_tokens": 6, "total_tokens": 11, "cached_input_tokens": 1, "metered_requests": 2]],
                    "records": [["ts": 1_794_700_000, "endpoint_name": "甲", "model": "m", "purpose": "analysis", "success": 1, "latency_ms": 12, "total_tokens": 11],
                                ["ts": 1_794_700_100, "endpoint_name": "甲", "model": "m", "purpose": "test", "success": 0, "latency_ms": 8, "error": "HTTP 401：认证失败"]],
                    "endpoints": [["id": "a", "name": "甲"], ["id": "b", "name": "乙"]]]
        }
        click(usage.refreshButton)
        expectEqual(usage.statsTable.count, 1)
        expectEqual(usage.recordsTable.count, 2)
        expect(!usage.statsTable.isHidden && !usage.records.isHidden && usage.note.isHidden)
        expectEqual(usage.endpointPopup.itemTitles, ["全部接口", "甲", "乙"])
        choose(usage.rangePopup, title: "最近 7 天")
        expectEqual((fake.last("get-usage")?["days"] as? NSNumber)?.intValue, 7)
        choose(usage.endpointPopup, title: "乙")
        expectEqual(fake.last("get-usage")?["endpoint_id"] as? String, "b")
        expectEqual(usage.endpointPopup.titleOfSelectedItem, "乙", "保持所选接口")
    }
}
