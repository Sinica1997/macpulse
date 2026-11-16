// 设置各分栏的纯逻辑：数字取值规则与下拉选项、界面文字的拼接、保存的排队，
// 以及「存储与缓存」的清单整理和清理规则（哪些分类能清、确认框写什么、结果怎么说明）。
//
// 用法：放到 tests/native/ 下，并在 Registry.swift 的 runAllNativeTests() 里加一行 runSettingsTests()。

import Foundation

func runSettingsTests() {
    // MARK: 取值规则

    test("设置：数字的写法——整数不带小数点，小数用最短写法") {
        expectEqual(formatSettingNumber(80), "80")
        expectEqual(formatSettingNumber(2.0), "2")
        expectEqual(formatSettingNumber(0.5), "0.5")
        expectEqual(formatSettingNumber(0.01), "0.01")
        expectEqual(formatSettingNumber(100000), "100000")
    }

    test("设置：数字输入框的校验与旧界面的 min / max / step 一致") {
        let percent = SettingNumberRule(0, 100, integer: true)
        expectEqual(percent.parse("90"), 90)
        expectEqual(percent.parse(" 12 "), 12, "首尾空白忽略")
        expectEqual(percent.parse("1e1"), 10)
        expectEqual(percent.parse("0"), 0, "下限本身可以保存（表示关闭）")
        expectEqual(percent.parse("100"), 100)
        expectEqual(percent.parse("90.5"), nil, "step 为 1 的输入框不接受小数")
        expectEqual(percent.parse("101"), nil)
        expectEqual(percent.parse("-1"), nil)
        expectEqual(percent.parse("abc"), nil)
        expectEqual(percent.parse("inf"), nil)
        expectEqual(percent.parse("nan"), nil)
        // 旧界面把空白当作 0 保存，等于悄悄关掉一条规则；这里视为不合法
        expectEqual(percent.parse(""), nil)
        expectEqual(percent.parse("   "), nil)
        expectEqual(percent.message, "取值范围为 0–100")

        let limit = SettingNumberRule(0.01, 100)
        expectEqual(limit.parse("0.25"), 0.25)
        expectEqual(limit.parse("0"), nil)
        expectEqual(limit.parse("100.5"), nil)
        expectEqual(limit.message, "取值范围为 0.01–100")
        expectEqual(SettingNumberRule(1, 100000).message, "取值范围为 1–100000")
    }

    test("设置：下拉选项里没有当前取值时补在末尾") {
        let refresh = SettingChoices(presets: SystemSettingsText.refreshPresets.map { (value: $0, title: SystemSettingsText.refreshOption($0)) },
                                     custom: SystemSettingsText.refreshCustomOption)
        expectEqual(refresh.items(current: 2).map(\.value), ["1", "2", "3", "5", "10"])
        expectEqual(refresh.items(current: 2).map(\.title), ["1 秒", "2 秒", "3 秒", "5 秒", "10 秒"])
        let custom = refresh.items(current: 4)
        expectEqual(custom.count, 6)
        expectEqual(custom.last?.value, "4")
        expectEqual(custom.last?.title, "4 秒（当前）")

        let interval = SettingChoices(presets: ScanSettingsText.incrementalIntervalOptions, custom: ScanSettingsText.incrementalIntervalCustomOption)
        expectEqual(interval.items(current: 3600).map(\.value),
                    ["3600", "10800", "21600", "43200", "86400", "172800", "259200", "604800", "2592000"])
        expectEqual(interval.items(current: 5400).last?.title, "1.5 小时（当前）")

        let full = SettingChoices(presets: ScanSettingsText.fullScanOptions, custom: ScanSettingsText.fullScanCustomOption)
        expectEqual(full.items(current: 0).count, 7, "0（关闭定期完整扫描）是预设之一")
        expectEqual(full.items(current: 48).last?.title, "每 48 小时")
    }

    test("设置：保存排队执行，前一项结束后才开始下一项") {
        let queue = SerialJobQueue()
        var log: [String] = []
        var release: [() -> Void] = []
        for name in ["a", "b", "c"] {
            queue.enqueue { done in
                log.append("开始 " + name)
                release.append { log.append("结束 " + name); done() }
            }
        }
        expectEqual(log, ["开始 a"], "后两项在等待")
        release.removeFirst()()
        expectEqual(log, ["开始 a", "结束 a", "开始 b"])
        release.removeFirst()()
        release.removeFirst()()
        expectEqual(log, ["开始 a", "结束 a", "开始 b", "结束 b", "开始 c", "结束 c"])
        queue.enqueue { done in log.append("开始 d"); done() }
        expectEqual(log.last, "开始 d", "空闲后提交的立即执行")
    }

    // MARK: 界面文字

    test("设置：扫描分栏的脚注——上次与预计下次完整扫描") {
        expectEqual(ScanSettingsText.nextScan(scanCount: nil, fullTs: 0, latestTs: 0, hours: 6), ScanSettingsText.scanDataLoading)
        expectEqual(ScanSettingsText.nextScan(scanCount: 0, fullTs: 0, latestTs: 0, hours: 6), ScanSettingsText.noScanYet)
        expectEqual(ScanSettingsText.nextScan(scanCount: 3, fullTs: 1000, latestTs: 2000, hours: 0), ScanSettingsText.fullScanOff)
        expectEqual(ScanSettingsText.nextScan(scanCount: 3, fullTs: 1_700_000_000, latestTs: 1_700_050_000, hours: 12),
                    "上次完整扫描 \(ScanSettingsText.time(1_700_000_000)) · 预计下次 \(ScanSettingsText.time(1_700_043_200)) 之后")
        // 旧数据没有记录完整扫描的时间：用最近一次扫描
        let fallback = ScanSettingsText.nextScan(scanCount: 3, fullTs: 0, latestTs: 1_700_050_000, hours: 1)
        expect(fallback.contains(ScanSettingsText.time(1_700_050_000)) && fallback.contains(ScanSettingsText.time(1_700_053_600)))
        expect(ScanSettingsText.time(1_700_000_000).range(of: #"^\d{1,2}月\d{1,2}日 \d{2}:\d{2}$"#, options: .regularExpression) != nil,
               "时间始终带日期")
    }

    test("设置：登录启动与通知权限的说明") {
        expectEqual(SystemSettingsText.loginDescription(error: "无法修改登录启动：x", requiresApproval: true), "无法修改登录启动：x", "出错时显示原因")
        expectEqual(SystemSettingsText.loginDescription(error: nil, requiresApproval: true), SystemSettingsText.loginNeedsApproval)
        expectEqual(SystemSettingsText.loginDescription(error: "", requiresApproval: false), SystemSettingsText.loginNormal)
        expectEqual(SystemSettingsText.loginDescription(error: nil, requiresApproval: false, loading: true), SystemSettingsText.loginLoading)
        expectEqual(NotificationSettingsText.permissionDescription(granted: true, error: nil), "已允许系统通知")
        expectEqual(NotificationSettingsText.permissionDescription(granted: false, error: nil), "系统通知未获允许，请在 macOS 系统设置中开启")
        expectEqual(NotificationSettingsText.permissionDescription(granted: false, error: "boom"), "boom", "系统报错时显示错误")
    }

    // MARK: 存储与缓存：清单

    test("存储与缓存：清单按三个分组合计，旧版遗留与未知分组的条目不计入也不显示") {
        // 与 tests/test_storage_ui.js 相同的样例
        let fixture: [String: Any] = ["ok": true, "bytes": 8192, "items": [
            ["id": "report", "group": "cache", "label": "报告缓存", "detail": "可以重新生成", "action": "清理", "can_clear": true, "bytes": 4096,
             "existing_paths": ["/fixture/report.html"]],
            ["id": "database", "group": "data", "label": "扫描历史数据库", "detail": "保留最新扫描", "action": "清除较早历史", "can_clear": false,
             "records": 1, "bytes": 4096, "existing_paths": ["/fixture/history.db"]],
            ["id": "keychain", "group": "system", "label": "AI API Key", "detail": "系统管理", "tab": "ai"],
            ["id": "source", "group": "program", "label": "项目源码与资源", "detail": "运行所需"],
            ["id": "temporary", "group": "cache", "label": "临时文件", "bytes": 0, "present": false],
            ["id": "legacy", "group": "data", "label": "旧版软件记录", "bytes": 65536, "present": true],
            ["id": "legacy-program", "group": "program", "label": "旧版软件程序", "bytes": 65536, "present": true],
        ] as [[String: Any]]]
        let inventory = SettingsStorageInventory(result: fixture)
        expectEqual(inventory.groups.map(\.id), ["cache", "data", "program"])
        expectEqual(inventory.total, 8192)
        expectEqual(inventory.totalText, "8.19 KB")
        expectEqual(inventory.groups.map(\.bytes), [4096, 4096, 0])
        expectEqual(inventory.groups[0].listed.map(\.id), ["report"], "没有文件也不能清理的条目不列出")
        expectEqual(inventory.groups[1].listed.map(\.id), ["database"])
        expect(inventory.groups[2].listed.isEmpty)
        let database = try require(inventory.groups[1].items.first)
        expectEqual(database.displayLabel, "扫描历史")
        expect(!database.clearable, "只剩一次扫描时不能再清")
        expectEqual(database.notes, ["已保存 1 次扫描"])
        expectEqual(SettingsStorageInventory(result: ["partial": true, "items": [[String: Any]]()]).totalText, "至少 0 B")

        // 同一个文件被多个条目包含时只算一次（accounted_bytes）；负数按 0 计
        let accounted = SettingsStorageInventory(result: ["items": [
            ["id": "a", "group": "cache", "bytes": 500, "accounted_bytes": 100], ["id": "b", "group": "cache", "bytes": 50, "accounted_bytes": -5],
        ] as [[String: Any]]])
        expectEqual(accounted.groups[0].bytes, 100)
    }

    test("存储与缓存：条目的名称、大小与能否清理") {
        func item(_ json: [String: Any]) throws -> SettingsStorageItem { try require(SettingsStorageItem(json)) }
        expectEqual(try item(["id": "ai-cache", "group": "data", "records": 27, "bytes": 0]).sizeText, "27 条", "与扫描历史共用数据库，只显示条数")
        expectEqual(try item(["id": "build", "group": "cache", "bytes": 1_500_000, "partial": true]).sizeText, "至少 1.50 MB")
        expectEqual(try item(["id": "runtime", "group": "program", "label": "运行状态与启动配置"]).displayLabel, "运行配置")
        expectEqual(try item(["id": "logs", "group": "cache", "label": "运行日志"]).displayLabel, "运行日志")
        expect(SettingsStorageItem(["label": "没有标识"]) == nil)

        // 旧版网页界面的遗留缓存由后端直接删除：有文件时可以清理，没有时不列出
        let leftover = try item(["id": "web-data", "group": "cache", "action": "清理", "can_clear": true, "bytes": 618_496, "present": true])
        expect(leftover.listed && leftover.clearable)
        expect(leftover.notes.isEmpty)
        let absent = try item(["id": "web-data", "group": "cache", "action": "清理", "can_clear": false, "bytes": 0])
        expect(!absent.listed && !absent.clearable)
        let preferences = try item(["id": "preferences", "group": "data", "action": "重置界面偏好", "can_clear": true])
        expect(preferences.clearable && preferences.listed, "界面偏好由原生端重置")
        let broken = try item(["id": "database", "group": "data", "db_error": "unable to open database file", "records": 0])
        expect(broken.listed, "数据库读不出时仍然列出")
        expectEqual(broken.notes, ["已保存 0 次扫描", StorageSettingsText.unreadable])
    }

    test("存储与缓存：文件位置写成名称 + 上两级目录") {
        let location = SettingsStorageLocation(NSHomeDirectory() + "/Library/Application Support/MacPulse/history.db")
        expectEqual(location.name, "history.db")
        expectEqual(location.parent, "Application Support › MacPulse")
        expectEqual(location.display, "~/Library/Application Support/MacPulse/history.db")
        expectEqual(SettingsStorageLocation("/").name, "启动磁盘")
        expectEqual(SettingsStorageLocation("/").parent, "")
        expectEqual(SettingsStorageLocation("/opt/tool").parent, "opt")
    }

    test("存储与缓存：占用分布条按比例分段，很小的段保留最小宽度") {
        let layout = SettingsStorageInventory.barLayout([1000, 0.001, 0.001], width: 300)
        expectEqual(layout.count, 3)
        expectClose(layout[0].width, 292)
        expectClose(layout[1].x, 294)
        expectClose(layout[1].width, 2)
        expectClose(layout[2].x, 298)
        expectClose(layout[2].width, 2)
        let even = SettingsStorageInventory.barLayout([1, 1], width: 102)
        expectClose(even[0].width, 50)
        expectClose(even[1].x, 52)
        let single = SettingsStorageInventory.barLayout([5], width: 80)
        expectEqual(single.count, 1)
        expectClose(single.first?.width, 80)
        expect(SettingsStorageInventory.barLayout([], width: 100).isEmpty)
        expect(SettingsStorageInventory.barLayout([1], width: 0).isEmpty)
    }

    // MARK: 存储与缓存：清理规则

    test("存储清理：只接受固定分类，检查顺序与旧外壳一致") {
        typealias R = SettingsStorageRules
        func refusal(_ category: String, _ keep: Double? = nil, _ state: R.State = R.State()) -> R.Refusal? {
            if case .failure(let refusal) = R.prepare(category: category, keepDays: keep, state: state) { return refusal }
            return nil
        }
        func request(_ category: String, _ keep: Double? = nil) -> R.Request? {
            if case .success(let request) = R.prepare(category: category, keepDays: keep, state: R.State()) { return request }
            return nil
        }
        expectEqual(refusal("downloads"), .unsupported)
        expectEqual(refusal(""), .unsupported)
        expectEqual(R.Refusal.unsupported.message, "不支持清理此项目。")
        for category in ["report", "logs", "temporary", "build", "build-manifest", "app-engine", "bytecode", "crashes", "database", "ai-cache", "preferences", "all-cache"] {
            expectEqual(request(category), R.Request(category: category, keepDays: 0), category)
        }
        // 清除所有历史数据：保留天数必须明确给出，且是 0–365 的整数
        expectEqual(refusal("all-history"), .keepDays)
        expectEqual(refusal("all-history", 2.5), .keepDays)
        expectEqual(refusal("all-history", 366), .keepDays)
        expectEqual(refusal("all-history", -1), .keepDays)
        expectEqual(refusal("all-history", .nan), .keepDays)
        expectEqual(request("all-history", 0)?.keepDays, 0)
        expectEqual(request("all-history", 7)?.keepDays, 7)
        expectEqual(request("all-history", 365)?.keepDays, 365)
        expectEqual(request("logs", 30)?.keepDays, 0, "其他分类忽略保留天数")
        // 自身占用历史已并入性能历史，不再是可清理的分类；旧版网页界面的遗留缓存可以清理
        expectEqual(refusal("usage"), .unsupported)
        expectEqual(request("web-data")?.category, "web-data")
        expectEqual(R.unavailableReason(for: "preferences"), nil)
        expectEqual(R.unavailableReason(for: "all-history"), nil)

        // AI 分析进行中：不能清除分析记录，其他清理不受影响
        let analyzing = R.State(analyzing: true)
        expectEqual(refusal("ai-cache", nil, analyzing), .analyzing)
        expectEqual(refusal("all-history", 0, analyzing), .analyzing)
        expectEqual(refusal("logs", nil, analyzing), nil)
        expectEqual(refusal("database", nil, analyzing), nil)
        expectEqual(refusal("all-history", 400, analyzing), .keepDays, "先检查保留天数")
        // 正在扫描、另一项维护在进行、或扫描数据正在重新生成
        for state in [R.State(maintenance: true), R.State(scanning: true), R.State(loadingReport: true)] {
            expectEqual(refusal("report", nil, state), .busy)
            expectEqual(refusal("all-history", 0, state), .busy)
        }
        expectEqual(R.Refusal.busy.message, "正在扫描或执行维护，请稍后重试。")
        expectEqual(R.Refusal.analyzing.message, "AI 分析仍在进行，请完成后再清除记录。")
        expectEqual(R.Refusal.keepDays.message, "保留天数必须为 0 到 365 的整数。")
    }

    test("存储清理：确认框的标题、说明与是否标为无法撤销") {
        typealias R = SettingsStorageRules
        let everything = try require(R.confirmation(for: R.Request(category: "all-history", keepDays: 0)))
        expectEqual(everything.title, "清除所有历史数据？")
        expectEqual(everything.button, "清除所有历史数据")
        expect(everything.irreversible)
        expect(everything.message.hasSuffix("\n\n保留 0 天：全部历史都会删除，无法撤销。清理后从当前时间重新记录，目录占用需要重新扫描。"))
        let recent = try require(R.confirmation(for: R.Request(category: "all-history", keepDays: 7)))
        expect(recent.message.hasSuffix("\n\n保留最近 7 天的数据，永久删除更早的历史。无法撤销。"))
        expectEqual(R.confirmation(for: R.Request(category: "report", keepDays: 0))?.message,
                    "界面数据会在下次打开主窗口时从已有历史重新生成，网页报告在下次导出时重新生成。",
                    "其他分类不附加保留说明")

        expectEqual(R.descriptions.count, 14)
        let irreversible: Set<String> = ["database", "ai-cache", "preferences", "logs", "crashes", "all-history"]
        for category in R.descriptions.keys.sorted() {
            let confirmation = try require(R.confirmation(for: R.Request(category: category, keepDays: 0)))
            expectEqual(confirmation.irreversible, irreversible.contains(category), category)
            expectEqual(confirmation.title, confirmation.button + "？", category)
        }
        expect(R.confirmation(for: R.Request(category: "downloads", keepDays: 0)) == nil)
        expect(R.clearsAnalysis("ai-cache") && R.clearsAnalysis("all-history"))
        expect(!R.clearsAnalysis("database") && !R.clearsAnalysis("all-cache"))
        // 只有改变了扫描历史或 AI 分析记录的清理，才需要重新生成窗口里的扫描数据
        expectEqual(R.descriptions.keys.filter(R.changesScanData).sorted(), ["ai-cache", "all-history", "database"])
    }

    test("存储清理：结果的说明与保留天数的输入") {
        typealias R = SettingsStorageRules
        expectEqual(R.feedback(for: ["ok": false, "cancelled": true]), R.Feedback(ok: true, text: "已取消清理。"))
        expectEqual(R.feedback(for: ["ok": true, "message": "缓存已清理"]), R.Feedback(ok: true, text: "缓存已清理"))
        expectEqual(R.feedback(for: ["ok": true]), R.Feedback(ok: true, text: "已完成清理。"))
        expectEqual(R.feedback(for: ["ok": false, "error": "正在扫描"]), R.Feedback(ok: false, text: "清理未完成：正在扫描。已重新统计当前文件。"))
        expectEqual(R.feedback(for: ["ok": false, "error": "正在扫描或执行维护，请稍后重试。"]).text,
                    "清理未完成：正在扫描或执行维护，请稍后重试。已重新统计当前文件。", "原因自带句号时不重复")
        expectEqual(R.feedback(for: [:]).text, "清理未完成：请重试。已重新统计当前文件。")

        expectEqual(R.keepDays(from: "0"), 0)
        expectEqual(R.keepDays(from: " 7 "), 7)
        expectEqual(R.keepDays(from: "3.0"), 3)
        expectEqual(R.keepDays(from: "365"), 365)
        // 旧界面把空白当作 0（清除全部）；这里要求明确填写
        expectEqual(R.keepDays(from: ""), nil)
        expectEqual(R.keepDays(from: "  "), nil)
        expectEqual(R.keepDays(from: "2.5"), nil)
        expectEqual(R.keepDays(from: "366"), nil)
        expectEqual(R.keepDays(from: "-1"), nil)
        expectEqual(R.keepDays(from: "abc"), nil)
    }
}
