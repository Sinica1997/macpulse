// 主窗口的数据与公共逻辑：扫描数据的层级、对比时段、删除保护规则、AI 批量分析、概览的计算。
// 这些都是不创建窗口也能运行的纯逻辑。

import AppKit

private func samplePayload() -> [String: Any] {
    let null = NSNull()
    return [
        "generated": 1000, "home": "/Users/u", "roots": ["/Users", "/Applications"],
        "latest": ["ts": 900, "total": 500e9, "free": 300e9, "seconds": 5.4, "full_ts": 900, "denied": ["/Users/u/Library/Mail"],
                   "volumes": ["Data": 190e9, "System": 10e9, "VM": 2e9, "Preboot": 5e7]],
        "scan_count": 3, "first_ts": 100, "period_keys": ["1d", "7d"],
        "periods": ["1d": ["label": "24h", "base_ts": 800, "span": 100], "7d": null],
        "culprits": ["1d": [["/Users/u/Library/Caches", 3_000_000, 1_000_000]]],
        // [路径, KB, 是否文件, 各时段的变化…]
        "nodes": [
            ["/Users", 50_000_000, 0, 1_500_000, null],
            ["/Users/u", 40_000_000, 0, 1_500_000, null],
            ["/Users/u/Library", 20_000_000, 0, 1_000_000, null],
            ["/Users/u/Library/Caches", 3_000_000, 0, 1_000_000, null],
            // 中间两级目录没有达到记录阈值：父节点是最近的已记录上级
            ["/Users/u/Library/Caches/vendor/deep/models", 2_000_000, 0, null, null],
            ["/Users/u/big.iso", 2_000_000, 1, 500_000, null],
            ["/Applications", 20_000_000, 0, null, null],
            ["/Applications/Editor.app", 900_000, 0, null, null],
        ],
        "modified": ["/Users/u/big.iso": 850],
        "home_folders": ["/Users/u/Library"],
        "snap_ts": [700, 800, 900],
        "history": ["/Users": [40_000_000, null, 50_000_000], "/Users/u/Library/Caches": [2_000_000, 2_000_000, 3_000_000]],
        "disk": [[700, 500e9, 310e9], [800, 500e9, 305e9], [900, 500e9, 300e9]],
        "hints": [
            ["/Users/u/Library/Caches", 3_000_000, "应用缓存", "应用会自动重建", "系统与个人"],
            ["/Users/u/Library/Caches/vendor/deep/models", 2_000_000, "模型缓存", "可重新下载", "开发工具"],
            ["/Users/u/.npm", 100_000, "npm 缓存", "npm cache clean", "包管理器"],
        ],
        "config": ["min_growth_mb": 50], "protected_own": ["/Users/u/Library/Application Support/MacPulse"],
        "installed": true, "ai": ["configured": true, "cache": [:]], "hint_rules": 32, "volume_name": "Macintosh HD", "limited": true,
    ]
}

func runWindowLogicTests() {
    // MARK: 扫描数据

    test("ReportData：层级取最近的已记录上级，扫描根目录归到顶层") {
        let data = try require(ReportData(json: samplePayload()))
        expectEqual(data.parent(of: "/Users"), ReportData.rootKey)
        expectEqual(data.parent(of: "/Applications"), ReportData.rootKey)
        expectEqual(data.parent(of: "/Users/u/Library"), "/Users/u")
        expectEqual(data.parent(of: "/Users/u/Library/Caches/vendor/deep/models"), "/Users/u/Library/Caches")
        expectEqual(data.childNodes(of: ReportData.rootKey).map(\.path), ["/Users", "/Applications"])
        expectEqual(data.childNodes(of: "/Users/u").map(\.path), ["/Users/u/Library", "/Users/u/big.iso"])
        expectEqual(data.childNodes(of: "/Users/u/Library/Caches").map(\.path), ["/Users/u/Library/Caches/vendor/deep/models"])
        expect(data.childNodes(of: "/Users/u/Library/Caches/vendor").isEmpty, "未记录的中间目录没有子项")
        expectEqual(data.node("/Users/u/big.iso")?.isFile, true)
        expectClose(data.node("/Users/u/big.iso")?.bytes, 2_000_000 * 1024)
    }

    test("ReportData：没有可比数据的时段与缺失的历史点保持为空") {
        let data = try require(ReportData(json: samplePayload()))
        let users = try require(data.node("/Users"))
        expectClose(data.delta(users, period: "1d"), 1_500_000)
        expect(data.delta(users, period: "7d") == nil)
        expect(data.delta(users, period: "30d") == nil, "不存在的时段")
        expect(data.periods["7d"] == nil)
        expectClose(data.periods["1d"]?.baseTs, 800)
        let history = data.sizeHistory("/Users")
        expectEqual(history.map(\.t), [700, 900])
        expectClose(history.last?.value, 50_000_000 * 1024)
        expectEqual(data.sizeHistory("/Users/u/Library/Caches", from: 750).count, 2)
        expect(data.sizeHistory("/nowhere").isEmpty)
        expectEqual(data.modified["/Users/u/big.iso"], 850)
        expectEqual(data.latest.denied, ["/Users/u/Library/Mail"])
        expect(data.limited && data.installed)
    }

    test("ReportData：可清理合计不重复计算嵌套的位置") {
        let data = try require(ReportData(json: samplePayload()))
        // Caches 已包含其下的模型缓存，只计外层；.npm 单独计入
        expectClose(data.hintsTotalBytes, (3_000_000 + 100_000) * 1024)
        expectClose(ReportData.totalBytes([("/a", 10), ("/a", 10), ("/a/b", 4), ("/c", 1)]), 11 * 1024)
        expectEqual(data.hints.map(\.category), ["系统与个人", "开发工具", "包管理器"])
    }

    test("ReportData：空间去向里的系统占用与未统计部分") {
        let data = try require(ReportData(json: samplePayload()))
        expectClose(data.rootsBytes, 70_000_000 * 1024)
        expectClose(data.systemBytes, 10e9 + 2e9 + 5e7)
        expectClose(data.unscannedBytes, 190e9 - 70_000_000 * 1024)
        expectEqual(data.systemDetail, "系统 10.0 GB、虚拟内存 2.00 GB")
        expectEqual(data.rootLabel("/Users"), "用户")
        expectEqual(data.rootLabel("/Users/u"), "个人文件夹 ~")
        expectEqual(data.rootLabel("/System/Volumes/Data/.Spotlight-V100"), "Spotlight 索引")
        expectEqual(data.rootLabel("/System/Volumes/Data/unknown"), "unknown")
        expect(data.rootDescription("/opt").contains("Homebrew"))
        var payload = samplePayload()
        var latest = payload["latest"] as! [String: Any]
        latest["volumes"] = NSNull()
        payload["latest"] = latest
        let plain = try require(ReportData(json: payload))
        expect(plain.systemBytes == nil, "没有卷信息时不猜测系统占用")
        expectClose(plain.unscannedBytes, 200e9 - 70_000_000 * 1024)
        expectClose(plain.diskNow.free, 300e9)
    }

    test("ReportData：缺少必需字段的数据不被接受") {
        expect(ReportData(json: ["latest": ["ts": 1]]) == nil)
        expect(ReportData(json: ["nodes": []]) == nil)
        let empty = try require(ReportData(json: ["nodes": [], "latest": ["ts": 1, "total": 10, "free": 5]]))
        expectEqual(empty.scanCount, 0)
        expect(empty.childNodes(of: ReportData.rootKey).isEmpty)
    }

    // MARK: 对比时段

    test("PeriodSelection：预设时段直接取扫描数据，选择会被记住") {
        let suite = "macpulse-test-" + UUID().uuidString
        let defaults = try require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let data = try require(ReportData(json: samplePayload()))
        let selection = PeriodSelection(defaults: defaults)
        expectEqual(selection.key, "7d")
        expectEqual(selection.label, "7 天")
        expectClose(selection.seconds, 7 * 86_400)
        expect(selection.period(in: data) == nil, "7 天没有可比的扫描")
        var changes = 0
        let subscription = selection.changed.add { changes += 1 }
        selection.select("1d")
        selection.select("1d")                                   // 重复选择不通知
        selection.select("nonsense")
        expectEqual(changes, 1)
        expectEqual(selection.label, "24h")
        expectClose(selection.period(in: data)?.span, 100)
        expectClose(selection.delta(try require(data.node("/Users/u/big.iso")), in: data), 500_000)
        expectEqual(selection.culprits(in: data)?.map(\.path), ["/Users/u/Library/Caches"])
        // 趋势图的起点不晚于对比基准那次扫描
        expectClose(selection.start(reference: 900, in: data), 900 - 86_400 - 1800)
        expectEqual(PeriodSelection(defaults: defaults).key, "1d")
        _ = subscription
    }

    test("PeriodSelection：自定义天数向后端查询一次并缓存，数据更新后重新读取") {
        let suite = "macpulse-test-" + UUID().uuidString
        let defaults = try require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let data = try require(ReportData(json: samplePayload()))
        let selection = PeriodSelection(defaults: defaults)
        var requests: [Double] = []
        var pending: [([String: Any]) -> Void] = []
        selection.fetch = { seconds, completion in requests.append(seconds); pending.append(completion) }
        selection.selectCustom(days: 5000)                       // 超出范围的天数被限制到 3650
        expectEqual(selection.customDays, 3650)
        selection.selectCustom(days: 3)
        expect(selection.isCustom && selection.customPending)
        expect(selection.period(in: data) == nil, "读取完成前没有对比数据")
        // 第一次请求（3650 天）的结果已经过时，不能覆盖
        pending[0](["ok": true, "period": ["label": "3650 天", "base_ts": 1, "span": 899], "delta": [:], "culprits": []])
        expect(selection.custom == nil)
        expectEqual(requests.last, 3 * 86_400)
        pending.last?(["ok": true, "period": ["label": "3 天", "base_ts": 700, "span": 200],
                       "delta": ["/Users": 2_000_000], "culprits": [["/Users/u", 40_000_000, 2_000_000]]])
        expect(!selection.customPending)
        expectClose(selection.period(in: data)?.span, 200)
        expectClose(selection.delta(try require(data.node("/Users")), in: data), 2_000_000)
        let applications = try require(data.node("/Applications"))
        expect(selection.delta(applications, in: data) == nil)
        expectEqual(selection.culprits(in: data)?.first?.path, "/Users/u")
        let count = requests.count
        selection.loadCustomIfNeeded()
        expectEqual(requests.count, count, "已有结果时不重复查询")
        selection.invalidate()
        expectEqual(requests.count, count + 1, "扫描数据更新后重新读取")
        pending.last?(["ok": false, "error": "时间范围应在 1 小时至 3650 天之间"])
        expectEqual(selection.customError, "时间范围应在 1 小时至 3650 天之间")
        selection.loadCustomIfNeeded()
        expectEqual(requests.count, count + 1, "出错后不自动反复重试")
        expectEqual(PeriodSelection(defaults: defaults).customDays, 3)
    }

    test("PeriodSelection：磁盘用量的对比基准取最接近时段起点的记录") {
        let suite = "macpulse-test-" + UUID().uuidString
        let defaults = try require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var payload = samplePayload()
        let day = 86_400.0
        payload["disk"] = [[1 * day, 500e9, 320e9], [5 * day, 500e9, 310e9], [7.9 * day, 500e9, 305e9], [9 * day, 500e9, 300e9]]
        let data = try require(ReportData(json: payload))
        let selection = PeriodSelection(defaults: defaults)
        selection.select("1d")
        expectClose(selection.diskBaseline(in: data)?.ts, 7.9 * day)
        selection.select("7d")
        expectClose(selection.diskBaseline(in: data)?.ts, 1 * day)        // 目标是第 2 天，最近的是第 1 天
        payload["disk"] = [[9 * day, 500e9, 300e9]]
        let single = try require(ReportData(json: payload))
        expect(selection.diskBaseline(in: single) == nil, "只有一条记录时无法比较")
    }

    // MARK: 删除保护

    test("FileActions：基础目录、系统目录、应用内部与自身文件不可删除") {
        let home = "/Users/u"
        func reason(_ path: String, roots: [String] = ["/Users", "/Applications"]) -> String? {
            FileActions.protectedReason(path, home: home, roots: roots, extraProtected: ["/Users/u/Library/Application Support/MacPulse"],
                                        own: ["/Users/u/project/macpulse"])
        }
        for path in ["/", home, "/Users", "/Applications", "/Library", "/usr/local", "/opt/homebrew", home + "/Library",
                     home + "/Library/Caches", home + "/Documents", home + "/Desktop", home + "/Downloads", home + "/.Trash"] {
            expect(reason(path)?.contains("基础目录") == true, path)
        }
        expect(reason("/custom/root", roots: ["/custom/root"])?.contains("基础目录") == true, "扫描根目录")
        expect(reason("/System/Library/Fonts")?.contains("macOS 管理") == true)
        expect(reason("/private/var/vm/swapfile0")?.contains("macOS 管理") == true)
        // /var、/tmp、/etc 是指向 /private 下的符号链接：路径规范化会去掉 /private 前缀，保护不能因此失效
        for path in ["/private/var/folders", "/private/var/vm", "/private/tmp/x", "/var/db/x", "/tmp/x", "/etc/hosts", "/private/etc/hosts"] {
            expect(reason(path)?.contains("macOS 管理") == true, path)
        }
        expect(reason("/private/var")?.contains("macOS 管理") == true)
        expect(reason("/var") != nil && reason("/private") != nil)
        expect(reason("/usr/bin/python3")?.contains("macOS 管理") == true)
        expect(reason("/usr/local/bin/tool") == nil, "/usr/local 下的内容由用户安装")
        expect(reason("/opt/homebrew/Cellar/x")?.contains("Homebrew") == true)
        expect(reason("/Applications/Editor.app/Contents/Resources/x")?.contains("应用内部") == true)
        expect(reason("/Applications/Editor.app") == nil, "整个应用可以删除")
        expect(reason(home + "/.Trash/old.zip")?.contains("废纸篓") == true)
        expect(reason("/Users/u/Library/Application Support/MacPulse/history.db")?.contains("MacPulse") == true)
        expect(reason("/Users/u/project/macpulse") != nil && reason("/Users/u/project/macpulse/app/x.swift") != nil)
        expect(reason("/Users/u/project/macpulse-other/file") == nil, "只是路径前缀相似")
        expect(reason(home + "/Library/Caches/com.example") == nil)
        expect(reason(home + "/Downloads/big.iso") == nil)
        expect(reason(home + "/Documents/../Documents") != nil, "路径先规范化再判断")
    }

    test("DeletedRegistry：删除记录按扫描时间过期，子项随上级显示为已删除") {
        let registry = DeletedRegistry()
        var notified: [String] = []
        let subscription = registry.changed.add { notified.append($0.path + ":" + $0.mode) }
        registry.mark("/Users/u/Downloads/old", mode: "trash")
        registry.mark("/Users/u/tmp.bin", mode: "deleted")
        expectEqual(notified, ["/Users/u/Downloads/old:trash", "/Users/u/tmp.bin:deleted"])
        expectEqual(registry.info("/Users/u/Downloads/old/inner/file")?.label, "已移到废纸篓")
        expectEqual(registry.info("/Users/u/tmp.bin")?.label, "已永久删除")
        expect(registry.info("/Users/u/Downloads") == nil, "上级目录不受影响")
        expect(registry.info("/Users/u/Downloads/older") == nil, "名称前缀相似的邻居不受影响")
        let future = Date().timeIntervalSince1970 + 60
        expect(registry.info("/Users/u/tmp.bin", since: future) == nil, "此后的扫描已经反映了删除")
        registry.prune(before: future)
        expect(registry.info("/Users/u/tmp.bin") == nil)
        _ = subscription
    }

    test("formatDelta：不足 1 MB 的变化视为没有变化") {
        expectEqual(formatDelta(bytes: nil).text, "—")
        expectEqual(formatDelta(bytes: 999_999).text, "—")
        expectEqual(formatDelta(bytes: 2.5e9).text, "▲ +2.50 GB")
        expectEqual(formatDelta(bytes: -3e6).text, "▼ −3.00 MB")
    }

    // MARK: AI 建议

    test("AIAdvice：未知的结论按“谨慎”处理，摘要按固定顺序拼接") {
        let advice = AIAdvice(["verdict": "weird", "what": " 缓存 ", "owner": "示例应用", "how": "brew cleanup", "ts": 12])
        expectEqual(advice.verdict, "caution")
        expectEqual(advice.label, "谨慎删除")
        expectEqual(advice.storageLabel, "部分清理")
        expectEqual(advice.summary, "缓存\n\n所属应用：示例应用\n\n建议：brew cleanup")
        expectEqual(advice.ts, 12)
        expectEqual(AIAdvice(["verdict": "safe"]).label, "可以删除")
        expectEqual(AIAdvice(["verdict": "keep"]).label, "不建议删除")
        expect(AIAdviceSheet.looksLikeCommand("运行 brew cleanup --prune=all"))
        expect(AIAdviceSheet.looksLikeCommand("rm -rf ~/Library/Caches/x"))
        expect(!AIAdviceSheet.looksLikeCommand("在应用的设置里清除缓存"))
    }

    test("AIAdvisor：单项分析的结果进入缓存，失败不覆盖已有结论") {
        let advisor = AIAdvisor()
        var replies: [String: [String: Any]] = ["/a": ["ok": true, "ts": 5, "result": ["verdict": "safe", "what": "缓存"]]]
        var calls: [(String, Bool)] = []
        advisor.explainCall = { path, refresh, completion in
            calls.append((path, refresh))
            completion(replies[path] ?? ["ok": false, "error": "接口超时"])
        }
        var notifications = 0
        let subscription = advisor.changed.add { notifications += 1 }
        if case .none = advisor.state(of: "/a") {} else { expect(false, "初始应为未分析") }
        advisor.explain("/a")
        guard case .done(let advice) = advisor.state(of: "/a") else { return expect(false, "应已有结论") }
        expectEqual(advice.verdict, "safe")
        expectEqual(advice.ts, 5)
        advisor.explain("/b")
        guard case .failed(let reason) = advisor.state(of: "/b") else { return expect(false, "应为失败") }
        expectEqual(reason, "接口超时")
        // 重新分析失败：保留上一次的结论
        replies["/a"] = ["ok": false, "error": "密钥无效"]
        advisor.explain("/a", refresh: true)
        guard case .done = advisor.state(of: "/a") else { return expect(false, "失败不应覆盖已有结论") }
        expectEqual(calls.map(\.1), [false, false, true])
        expect(notifications >= 3)
        advisor.seed(configured: true, cache: ["/c": ["verdict": "keep", "ts": 9], "/bad": "not a dictionary"])
        expect(advisor.configured)
        expectEqual(advisor.advice(for: "/c")?.verdict, "keep")
        expect(advisor.advice(for: "/bad") == nil)
        advisor.reset()
        expect(advisor.advice(for: "/a") == nil)
        _ = subscription
    }

    test("AIAdvisor：整页分析最多两个并发、跳过已有结论、可以中途停止") {
        let advisor = AIAdvisor()
        advisor.seed(configured: true, cache: ["/done": ["verdict": "safe"]])
        var waiting: [(String, ([String: Any]) -> Void)] = []
        var started: [String] = []
        var peak = 0
        advisor.explainCall = { path, _, completion in
            started.append(path)
            waiting.append((path, completion))
            peak = max(peak, waiting.count)
        }
        func finishNext(ok: Bool = true) {
            let (path, completion) = waiting.removeFirst()
            completion(ok ? ["ok": true, "result": ["verdict": "caution"]] : ["ok": false, "error": "失败的原因\n第二行"])
            _ = path
        }
        var message = ""
        let paths = ["/done", "/1", "/2", "/3", "/4", "/5"]
        advisor.runBatch(group: "growth", paths: paths, refresh: false) { message = $0 }
        expectEqual(advisor.batch?.total, 5, "已有结论的项目不在待分析之列")
        expectEqual(started, ["/1", "/2"])
        if case .queued = advisor.state(of: "/3") {} else { expect(false, "未开始的项目应为等待中") }
        if case .running = advisor.state(of: "/1") {} else { expect(false, "已开始的项目应为分析中") }
        var other = ""
        advisor.runBatch(group: "files", paths: ["/x"], refresh: false) { other = $0 }
        expectEqual(other, "另一页正在分析，请稍候")
        finishNext()
        expectEqual(started, ["/1", "/2", "/3"])
        finishNext(ok: false)
        expectEqual(advisor.batch?.done, 2)
        advisor.stopBatch()
        finishNext()
        finishNext()
        expectEqual(peak, 2)
        expect(advisor.batch == nil)
        expectEqual(started.count, 4, "停止后不再开始新的项目")
        expectEqual(message, "已停止分析，已完成 4/5 项")
        if case .none = advisor.state(of: "/5") {} else { expect(false, "未分析的项目恢复为未分析") }
        // 全部完成且有失败时，提示里带上第一条错误的首行
        waiting.removeAll(); started.removeAll()
        advisor.runBatch(group: "growth", paths: ["/5", "/6"], refresh: false) { message = $0 }
        finishNext(ok: false)
        finishNext()
        expectEqual(message, "分析完成，1 项失败：失败的原因")
        // 重新分析：已有结论的项目也会再分析
        waiting.removeAll(); started.removeAll()
        advisor.runBatch(group: "growth", paths: ["/done", "/1"], refresh: true) { message = $0 }
        expectEqual(started, ["/done", "/1"])
        finishNext(); finishNext()
        expectEqual(message, "已完成 2 项分析")
    }

    test("AIAdvisor：单次整页分析不超过 60 项") {
        let advisor = AIAdvisor()
        advisor.seed(configured: true, cache: [:])
        var waiting: [([String: Any]) -> Void] = []
        advisor.explainCall = { _, _, completion in waiting.append(completion) }
        advisor.runBatch(group: "files", paths: (0..<200).map { "/file\($0)" }, refresh: false) { _ in }
        expectEqual(advisor.batch?.total, AIAdvisor.pageMaximum)
        while !waiting.isEmpty { waiting.removeFirst()(["ok": true, "result": ["verdict": "safe"]]) }
        expect(advisor.batch == nil)
        expect(advisor.advice(for: "/file59") != nil && advisor.advice(for: "/file60") == nil)
    }

    test("FileContext：已删除与受保护的判断取自扫描范围和扫描时间") {
        var context = FileContext()
        context.roots = ["/data/root"]
        context.protectedOwn = ["/data/own"]
        context.scanTime = Date().timeIntervalSince1970 - 100
        expect(context.blockedReason("/data/root") != nil)
        expect(context.blockedReason("/data/own/file") != nil)
        expect(context.blockedReason("/data/root/file") == nil)
        DeletedRegistry.shared.mark("/data/root/removed-for-test", mode: "trash")
        expect(context.gone("/data/root/removed-for-test/inner") != nil)
        context.scanTime = Date().timeIntervalSince1970 + 100
        expect(context.gone("/data/root/removed-for-test/inner") == nil, "之后的扫描已反映删除")
        DeletedRegistry.shared.prune(before: Date().timeIntervalSince1970 + 100)
    }

    // MARK: 概览的计算

    test("概览：用满时间按最近 14 天的趋势线性外推") {
        let day = 86_400.0
        func disk(_ points: [(Double, Double)]) -> [(ts: Double, total: Double, free: Double)] {
            points.map { (ts: $0.0 * day, total: 500e9, free: 500e9 - $0.1) }
        }
        expectEqual(OverviewPage.fullForecast([]).value, "数据积累中")
        expectEqual(OverviewPage.fullForecast(disk([(1, 100e9), (1.5, 101e9)])).value, "数据积累中")
        // 每天增加 10 GB，剩余 300 GB → 约 30 天
        let growing = OverviewPage.fullForecast(disk([(1, 170e9), (2, 180e9), (3, 190e9), (4, 200e9)]))
        expectEqual(growing.value, "约 30 天后")
        expect(growing.note.contains("+10.0 GB"), growing.note)
        expectEqual(OverviewPage.fullForecast(disk([(1, 200e9), (2, 200e9), (3, 199e9), (4, 200e9)])).value, "暂无风险")
        expectEqual(OverviewPage.fullForecast(disk([(1, 100e9), (2, 100.2e9), (3, 100.4e9)])).value, "一年以上")
        expectEqual(OverviewPage.fullForecast(disk([(1, 100e9), (2, 300e9), (3, 499.9e9)])).value, "不到 1 天")
        // 14 天以前的记录不参与估算
        let recentFlat = OverviewPage.fullForecast(disk([(1, 10e9), (2, 400e9), (30, 400e9), (31, 400e9), (32, 400e9)]))
        expectEqual(recentFlat.value, "暂无风险")
    }

    test("概览：空间变化按小时或按天分格，每格取该时段最后一次记录") {
        func disk(_ points: [(Double, Double)]) -> [(ts: Double, total: Double, free: Double)] {
            points.map { (ts: $0.0, total: 500e9, free: 500e9 - $0.1) }
        }
        expect(OverviewPage.trendBars(disk([(0, 1), (3600, 2)])) == nil, "少于 3 条记录")
        let base = 1_700_000_000.0 - 1_700_000_000.0.truncatingRemainder(dividingBy: 3600)
        let hourly = try require(OverviewPage.trendBars(disk([(base, 100e9), (base + 600, 101e9), (base + 3600, 103e9), (base + 7200, 102e9)])))
        expect(hourly.hourly)
        expectEqual(hourly.bars.map(\.value), [2e9, -1e9])          // 第一格的末值是 101 GB
        expectEqual(hourly.bars.first?.start, base + 3600)
        var points: [(Double, Double)] = []
        for index in 0..<40 { points.append((base + Double(index) * 86_400, 100e9 + Double(index) * 1e9)) }
        let daily = try require(OverviewPage.trendBars(disk(points)))
        expect(!daily.hourly)
        expectEqual(daily.bars.count, 30, "按天最多显示最近 30 天")
        expect(daily.bars.allSatisfy { abs($0.value - 1e9) < 1 })
    }

    test("概览：空间去向把小的根目录合并，系统与未统计单独列出") {
        var payload = samplePayload()
        payload["roots"] = ["/Users", "/Applications", "/opt"]
        var nodes = payload["nodes"] as! [[Any]]
        nodes.append(["/opt", 1_000, 0, NSNull(), NSNull()])        // 不足总容量的 1%
        payload["nodes"] = nodes
        let data = try require(ReportData(json: payload))
        let parts = OverviewPage.breakdown(data)
        expectEqual(parts.map(\.name), ["用户", "应用程序", "其他已统计目录", "macOS 系统与虚拟内存", "未统计", "可用"])
        expectClose(parts[2].bytes, 1_000 * 1024)
        expect(parts[2].description.contains("opt"))
        expect(parts[4].hatched && parts[4].description.contains("1 处无法读取"))
        expectClose(parts.last?.bytes, 300e9)
        expectEqual(OverviewPage.intervalText(24), "每天一次")
        expectEqual(OverviewPage.intervalText(6), "每 6 小时")
        expectEqual(OverviewPage.intervalText(0), "关闭定期完整扫描")
    }
}
