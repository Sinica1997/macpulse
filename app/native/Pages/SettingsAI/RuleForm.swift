// 清理规则的数据与编辑逻辑（不涉及界面）：规则列表、分组与搜索、保存前的检查、命中情况的文字。
// 规则由后端读写（app hints-get / hints-save / hints-reset）；这里只保存界面上尚未存储的修改。

import Foundation

struct CleanupRule: Equatable {
    var path = ""
    var name = ""
    /// 清理方式的说明；分析时也会提供给 AI 参考。
    var note = ""
    var category = "其他"
    var enabled = true
    /// "ai" 表示由 AI 生成的规则。
    var source = ""
    var appBundleID = ""
    var appName = ""

    init() {}

    init(json: [String: Any]) {
        path = json["path"] as? String ?? ""
        name = json["name"] as? String ?? ""
        note = json["note"] as? String ?? ""
        let raw = json["category"] as? String ?? ""
        category = raw.isEmpty ? "其他" : raw
        enabled = json["enabled"] as? Bool ?? true
        source = json["source"] as? String ?? ""
        appBundleID = json["app_bundle_id"] as? String ?? ""
        appName = json["app_name"] as? String ?? ""
    }

    var json: [String: Any] {
        var out: [String: Any] = ["path": path, "name": name, "note": note, "category": category, "enabled": enabled]
        if !source.isEmpty { out["source"] = source }
        if !appBundleID.isEmpty { out["app_bundle_id"] = appBundleID }
        if !appName.isEmpty { out["app_name"] = appName }
        return out
    }

    /// 整理成将要保存的写法：去掉首尾空白和路径末尾的 /，说明里的换行改成空格。
    var tidied: CleanupRule {
        var rule = self
        rule.path = RuleMatcher.normalize(path)
        rule.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        rule.note = note.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return rule
    }
}

/// 列表里的一行：分类标题，或一条规则（规则在 `RuleForm.rules` 里的序号）。
enum RuleRow: Equatable {
    case group(title: String, count: Int)
    case rule(Int)
}

/// 规则在编辑对话框里的命中预览。
enum RulePreview: Equatable {
    case needsPath
    case invalidPattern
    case disabled
    case noScan
    case none
    case hit(RuleMatcher.Hit)
}

struct RuleForm: Equatable {
    var rules: [CleanupRule] = []
    /// 已经与内置规则不同（存在 hints.json）。
    var custom = false
    /// 内置规则的条数。
    var defaults = 0
    var categories: [String] = ["其他"]
    /// 有尚未存储的修改。
    var dirty = false

    init() {}

    /// 后端的回复（hints-get、hints-save、hints-reset 的格式相同）。
    init?(response: [String: Any]) {
        guard response["ok"] as? Bool == true, let rows = response["rules"] as? [[String: Any]] else { return nil }
        rules = rows.map(CleanupRule.init(json:))
        custom = response["custom"] as? Bool ?? false
        defaults = (response["defaults"] as? NSNumber)?.intValue ?? 0
        let names = response["categories"] as? [String] ?? []
        categories = names.isEmpty ? ["其他"] : names
    }

    /// 保存时提交给后端的内容。
    var payload: [String: Any] { ["rules": rules.map(\.json)] }

    var enabledCount: Int { rules.filter(\.enabled).count }

    /// 规则显示在哪个分类下：不在分类表里的归到最后一类（“其他”）。
    func displayCategory(_ rule: CleanupRule) -> String {
        categories.contains(rule.category) ? rule.category : (categories.last ?? "其他")
    }

    /// 搜索：名称、路径或分类里含有关键字（不区分大小写）。
    static func matches(_ rule: CleanupRule, query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return true }
        return (rule.name + " " + rule.path + " " + rule.category + " " + rule.appName).lowercased().contains(needle)
    }

    /// 按分类分组后的显示行；没有规则的分类不显示。
    func rows(matching query: String = "") -> [RuleRow] {
        var out: [RuleRow] = []
        for category in categories {
            let members = rules.indices.filter { displayCategory(rules[$0]) == category && RuleForm.matches(rules[$0], query: query) }
            guard !members.isEmpty else { continue }
            out.append(.group(title: category, count: members.count))
            out += members.map { .rule($0) }
        }
        return out
    }

    /// 底部的说明文字。
    var summary: String {
        "\(rules.count) 条规则，启用 \(enabledCount) 条。匹配最近一次扫描中的文件夹，按顺序第一条命中的规则生效；存储后存储清理随之更新。"
    }

    /// 保存前的检查（与后端 save_hint_rules 的要求一致）；`index` 是正在编辑的规则，新增时为 nil。
    /// 返回 nil 表示可以保存。
    func problem(with draft: CleanupRule, at index: Int?) -> String? {
        let rule = draft.tidied
        if rule.name.isEmpty { return "请填写名称。" }
        if rule.path.isEmpty { return "请填写路径。" }
        guard let first = rule.path.unicodeScalars.first, first == "/" || first == "~" || first == "*" else {
            return "路径须以 /、~ 或 * 开头。"
        }
        // 方括号范围颠倒的模式会让后端在匹配时出错
        if GlobPattern(rule.path) == nil { return "路径里的方括号范围无效（例如 [z-a]）。" }
        for (other, existing) in rules.enumerated() where other != index {
            if RuleMatcher.normalize(existing.path).unicodeScalars.elementsEqual(rule.path.unicodeScalars) {
                return "已有一条规则使用相同的路径：\(existing.name.isEmpty ? rule.path : existing.name)"
            }
        }
        return nil
    }

    /// 新规则放在最前面：按顺序匹配时优先于已有规则。
    mutating func insert(_ rule: CleanupRule) {
        rules.insert(rule.tidied, at: 0)
        dirty = true
    }

    mutating func replace(at index: Int, with rule: CleanupRule) {
        guard rules.indices.contains(index) else { return }
        var tidy = rule.tidied
        if tidy.path != RuleMatcher.normalize(rules[index].path) {
            tidy.appBundleID = ""
            tidy.appName = ""
        }
        guard tidy != rules[index] else { return }
        rules[index] = tidy
        dirty = true
    }

    mutating func remove(at index: Int) {
        guard rules.indices.contains(index) else { return }
        rules.remove(at: index)
        dirty = true
    }

    mutating func setEnabled(_ enabled: Bool, at index: Int) {
        guard rules.indices.contains(index), rules[index].enabled != enabled else { return }
        rules[index].enabled = enabled
        dirty = true
    }

    /// 各条规则的命中情况；`nodes` 是扫描记录（见 RuleMatcher.hits）。
    func hits<Nodes: Sequence>(nodes: Nodes, home: String, minimumMB: Double) -> [RuleMatcher.Hit]
    where Nodes.Element == (path: String, kb: Double, isFile: Bool) {
        RuleMatcher.hits(rules: rules.map { RuleMatcher.Rule(path: $0.path, enabled: $0.enabled) }, nodes: nodes, home: home,
                         minimumKB: RuleMatcher.minimumKB(megabytes: minimumMB))
    }

    /// 编辑中的规则会命中什么：把草稿放到它将要占据的位置上再匹配。`nodes` 为 nil 表示还没有扫描数据。
    func preview<Nodes: Sequence>(of draft: CleanupRule, at index: Int?, nodes: Nodes?, home: String, minimumMB: Double) -> RulePreview
    where Nodes.Element == (path: String, kb: Double, isFile: Bool) {
        let rule = draft.tidied
        if rule.path.isEmpty { return .needsPath }
        if GlobPattern(rule.path) == nil { return .invalidPattern }
        if !rule.enabled { return .disabled }
        guard let nodes = nodes else { return .noScan }
        var copy = self
        let position: Int
        if let index = index, copy.rules.indices.contains(index) {
            copy.rules[index] = rule
            position = index
        } else {
            copy.rules.insert(rule, at: 0)
            position = 0
        }
        let hit = copy.hits(nodes: nodes, home: home, minimumMB: minimumMB)[position]
        return hit.count > 0 ? .hit(hit) : .none
    }

    /// 规则的路径模式能否使用。方括号范围颠倒的模式（如 `[z-a]`）后端无法匹配，带着它连清理建议都生成不了。
    static func patternIsUsable(_ rule: CleanupRule) -> Bool {
        let path = RuleMatcher.normalize(rule.path)
        return path.isEmpty || GlobPattern(path) != nil
    }

    /// 列表里“命中”一栏的文字；`hit` 为 nil 表示还没有扫描数据。
    /// `dim` 表示用较淡的颜色显示，`invalid` 表示这条规则的路径需要修改。
    static func hitText(_ rule: CleanupRule, hit: RuleMatcher.Hit?, bytes: (Double) -> String) -> (text: String, dim: Bool, invalid: Bool) {
        if !rule.enabled { return ("已停用", true, false) }
        if !patternIsUsable(rule) { return ("路径无效", false, true) }
        guard let hit = hit else { return ("—", true, false) }
        return hit.count > 0 ? ("\(hit.count) 项 · \(bytes(hit.kb * 1024))", false, false) : ("未命中", true, false)
    }

    /// 显示门槛的写法：整数不带小数点。
    static func megabytesText(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e9 ? String(Int(value)) : String(value)
    }

    /// 检查显示门槛的输入；后端允许 10–100000。
    static func parseMinimum(_ text: String) -> Double? {
        guard let value = Double(text.trimmingCharacters(in: .whitespaces)), value >= 10, value <= 100_000 else { return nil }
        return value
    }
}
