// 清理 MacPulse 自己的存储：确认、执行与善后。
// 由旧外壳 app/main.swift 的 requestStorageCleanup / executeCli / completeStorageCli 移植，流程与顺序保持一致：
//   检查 → 标记维护中 → 确认框（默认按钮是“取消”）→ 执行 → 解除维护标记并回报 → 成功后让界面数据失效。
// 与旧版的差别：性能历史现在由常驻的原生内核写入（PerfStore）。后端只能删数据库里的行，
// 清不到内核内存里尚未落盘的时间桶和应用编号缓存；所以清除所有历史数据时，后端清完之后还要由这里
// 调用内核的 clear，否则旧的时间桶会在下一次落盘时写回去。
//
// 整个过程不依赖发起它的分栏：窗口在清理途中关闭，维护标记照样解除，性能历史照样清除。

import AppKit

enum SettingsStorageCleanup {
    typealias Reply = [String: Any]

    private static func failure(_ message: String) -> Reply { ["ok": false, "error": message] }

    /// 请求清理一个分类。确认框附在 `window` 上；`completion` 在主线程收到回复（形式见 SettingsStorageRules.feedback）。
    static func request(category: String, keepDays: Double? = nil, window: NSWindow?, delegate: AppDelegate?, report: ReportStore?,
                        completion: @escaping (Reply) -> Void) {
        // 没有窗口就无法确认：不执行任何清理
        guard let delegate = delegate, let window = window else {
            completion(failure(SettingsStorageRules.Message.noWindow))
            return
        }
        let advisor = AIAdvisor.shared
        let state = SettingsStorageRules.State(analyzing: advisor.batch != nil || advisor.activeRequests > 0, maintenance: delegate.maintenanceBusy,
                                               scanning: delegate.scanProcess != nil,
                                               loadingReport: report?.loading == true || report?.generating == true)
        let request: SettingsStorageRules.Request
        switch SettingsStorageRules.prepare(category: category, keepDays: keepDays, state: state) {
        case .success(let value): request = value
        case .failure(let refusal):
            completion(failure(refusal.message))
            return
        }
        guard let confirmation = SettingsStorageRules.confirmation(for: request) else {
            completion(failure(SettingsStorageRules.Message.unsupported))
            return
        }
        // 从确认框出现到清理结束都算维护中：期间不能开始扫描，也不能再发起别的清理
        delegate.maintenanceBusy = true
        let finish: (Reply) -> Void = { reply in
            delegate.maintenanceBusy = false
            completion(reply)
        }
        let alert = NSAlert()
        alert.messageText = confirmation.title
        alert.informativeText = confirmation.message
        alert.alertStyle = confirmation.irreversible ? .warning : .informational
        alert.addButton(withTitle: SettingsStorageRules.Message.cancel)
        let confirm = alert.addButton(withTitle: confirmation.button)
        confirm.hasDestructiveAction = confirmation.irreversible
        confirm.keyEquivalent = ""          // 回车保持默认的“取消”
        alert.beginSheetModal(for: window) { [weak window, weak report] response in
            guard response == .alertSecondButtonReturn else {
                finish(["ok": false, "cancelled": true])
                return
            }
            execute(request, window: window, report: report, finish: finish)
        }
    }

    private static func execute(_ request: SettingsStorageRules.Request, window: NSWindow?, report: ReportStore?,
                                finish: @escaping (Reply) -> Void) {
        if request.category == SettingsStorageRules.preferences {
            if let domain = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: domain) }
            // 当前窗口不再把位置写回偏好，否则刚清掉的布局马上又被存回去
            window?.setFrameAutosaveName("")
            window?.toolbar?.autosavesConfiguration = false
            finish(["ok": true, "id": request.category, "message": SettingsStorageRules.Message.preferencesReset])
            return
        }
        let run = { [weak report] in
            let payload: [String: Any] = ["id": request.category, "confirmed": true, "keep_days": request.keepDays]
            Backend.shared.run(["app", "storage-clear"], input: try? JSONSerialization.data(withJSONObject: payload)) { [weak report] result in
                complete(request, result, report: report, finish: finish)
            }
        }
        if request.category == SettingsStorageRules.allHistory, let store = AppCore.shared.store {
            // 相当于旧版的“暂停记录进程”：先让内核把内存里的历史落盘，之后的一分钟内它不会再写库，
            // 后端可以不受干扰地清理和压缩数据库
            DispatchQueue.global(qos: .userInitiated).async {
                store.flush()
                DispatchQueue.main.async(execute: run)
            }
        } else {
            run()
        }
    }

    private static func complete(_ request: SettingsStorageRules.Request, _ result: BackendResult, report: ReportStore?,
                                 finish: @escaping (Reply) -> Void) {
        var reply = result.json
        guard result.status == 0, reply["ok"] as? Bool == true else {
            reply["ok"] = false
            finish(reply)
            return
        }
        // 后端的清理已经生效：无论下面原生部分成败，界面里的数据都要失效
        let done: (Reply) -> Void = { [weak report] final in
            finish(final)
            invalidate(after: request.category, report: report)
        }
        switch request.category {
        case SettingsStorageRules.allHistory:
            // 内核清掉内存里尚未落盘的部分、应用编号缓存、告警状态和实时小图的近期样本（在后台执行）
            AppCore.shared.clearPerformanceHistory(keepingDays: request.keepDays) { problem in
                done(problem.map { failure(SettingsStorageRules.Message.performanceFailed($0)) } ?? reply)
            }
        case SettingsStorageRules.allCaches:
            // 旧版在这里还会清除 WebKit 的网页数据；原生界面没有网页数据，只剩系统的网络缓存
            URLCache.shared.removeAllCachedResponses()
            done(reply)
        default:
            done(reply)
        }
    }

    /// 清理成功后让界面里的数据失效（旧界面的 mpStorageCleaned 与旧外壳的 rebuildReportIfNeeded）。
    private static func invalidate(after category: String, report: ReportStore?) {
        if SettingsStorageRules.clearsAnalysis(category) { AIAdvisor.shared.reset() }
        // 性能监控页的历史在页面重新显示时会重新读取，这里不需要处理。
        // 扫描历史变了：后端已经删掉界面数据文件，窗口里载入的还是清理前的内容，按新的历史重新生成。
        // 其余清理不改变历史，已载入的数据仍然有效；数据文件若被清掉，下次打开窗口或刷新时重建。
        // 主窗口已经关闭时什么都不用做：下次打开时数据文件不在，自然会重建。
        guard SettingsStorageRules.changesScanData(category), let report = report else { return }
        // 没有历史数据库时不为此新建一个
        guard FileManager.default.fileExists(atPath: dataDir.appendingPathComponent("history.db").path) else { return }
        report.load(force: true)
    }
}
