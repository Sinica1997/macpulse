import AppKit
import Darwin

private final class DoubleClickedTable: NSTableView {
    override var clickedRow: Int { 0 }
}

enum AIInteractionRegressionTests {
    private static func descendants<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
        root.subviews.flatMap { ($0 as? T).map { [$0] } ?? [] }
            + root.subviews.flatMap { descendants(type, in: $0) }
    }

    private static func wait(until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(30)
        while !condition() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(condition(), "The isolated asynchronous fixture did not complete")
    }

    static func run() throws {
        _ = NSApplication.shared
        signal(SIGPIPE, SIG_IGN)
        checkDoubleClick()
        checkGrowthNavigation()
        checkPerformanceCardRetention()
        try checkBoundedParallelRequests()
        print("AI navigation, double-click and bounded parallel request checks passed")
    }

    private static func checkDoubleClick() {
        let table = FileTableView(columns: [], showsAI: false, showsActions: false)
        let row = FileRow(path: "/fixture/folder", kb: 1, isFile: false)
        table.setRows([row])
        var opened: [String] = []
        table.onDoubleOpen = { opened.append($0.path) }
        let native = descendants(NSTableView.self, in: table).first!
        _ = table.tableView(native, shouldSelectRow: 0)
        precondition(opened.isEmpty, "Single clicks must not invoke the double-click folder action")
        _ = table.perform(native.doubleAction!, with: DoubleClickedTable())
        precondition(opened == [row.path], "Double clicks must open the corresponding folder")
        var navigated = false
        table.onOpen = { _ in navigated = true }
        _ = table.tableView(native, shouldSelectRow: 0)
        precondition(navigated, "Other pages must retain existing single-click navigation")
    }

    private static func checkGrowthNavigation() {
        let original = GrowthAISummaryView.request
        let configured = AIAdvisor.shared.configured
        defer {
            GrowthAISummaryView.request = original
            AIAdvisor.shared.setConfigured(configured)
        }
        AIAdvisor.shared.setConfigured(true)
        var completion: (([String: Any]) -> Void)?
        var calls = 0
        GrowthAISummaryView.request = { action, _, _, finished in
            precondition(action == "app-growth-analyze")
            calls += 1
            completion = finished
        }
        let page = AppGrowthPage()
        page.hiddenCleanupDelay = 0
        var loads = 0
        var latest: Double = 10_000
        page.query = { _, finished in
            loads += 1
            finished(["ok": true, "latest_ts": latest, "base_ts": 2800, "span": 7200, "apps": [[
                "path": "/Applications/Fixture.app", "name": "Fixture", "bytes": 20e6, "delta": 2e6,
            ]]])
            return nil
        }
        _ = page.view
        page.pageDidShow()
        let button = descendants(ActionButton.self, in: page.view).first { $0.title == "AI 分析建议" }!
        precondition(button.isEnabled)
        button.performClick(nil)
        let summary = descendants(GrowthAISummaryView.self, in: page.view).first!
        precondition(summary.running && calls == 1)
        let collapse = descendants(AICollapseButton.self, in: summary).first!
        collapse.performClick(nil)
        precondition(collapse.isCollapsed && summary.running && calls == 1,
                     "Collapsing a running analysis must keep its request active")
        page.pageDidHide()
        wait { descendants(FileTableView.self, in: page.view).allSatisfy { $0.currentRows.isEmpty } }
        page.pageDidShow()
        precondition(loads == 2 && summary.running && !summary.isHidden,
                     "Returning after snapshot eviction must retain the original analysis")
        precondition(calls == 1, "Navigation must not start duplicate analysis")
        completion?(["ok": true, "result": ["summary": "增长主要来自应用缓存。", "leaders": []]])
        precondition(summary.completed && !summary.running && collapse.isCollapsed,
                     "Background completion must preserve the user's collapsed state")
        page.pageDidHide()
        wait { descendants(FileTableView.self, in: page.view).allSatisfy { $0.currentRows.isEmpty } }
        page.pageDidShow()
        precondition(summary.completed && !summary.isHidden && calls == 1,
                     "Completed advice must survive navigation and identical snapshot reloads")
        latest = 11_000
        descendants(ActionButton.self, in: page.view).first { $0.title == "刷新" }!.performClick(nil)
        precondition(summary.completed && !summary.isHidden && calls == 1,
                     "A refreshed scan must retain the previous result until explicit reanalysis")
        summary.configure(identity: "new-period") { ["period": ["from": "new", "to": "now"], "candidates": []] }
        precondition(summary.completed && !summary.isHidden, "Changing period or filters must preserve the last conclusion")
        summary.start()
        precondition(summary.running && calls == 2 && !collapse.isCollapsed,
                     "Explicit reanalysis must expand its progress and submit the new snapshot")
        completion?(["ok": true, "result": ["summary": "重新分析后的总结。", "leaders": []]])
        precondition(summary.completed && !summary.running)
        page.pageDidHide()
    }

    private static func checkPerformanceCardRetention() {
        let page = PerformancePage()
        let context = PerformanceContext()
        context.page = page
        let monitor = PerformanceMonitorView(context)
        let replacement = PerformanceMonitorView(context)
        precondition(descendants(PerformanceAICard.self, in: replacement).first === page.resourceAnalysis)
        precondition(descendants(PerformanceAICard.self, in: monitor).isEmpty,
                     "Rebuilding charts must reattach the retained analysis card")
        let apps = PerformanceAppsView(context)
        let nextApps = PerformanceAppsView(context)
        precondition(descendants(ApplicationAICard.self, in: nextApps).first === page.applicationAnalysis)
        precondition(descendants(ApplicationAICard.self, in: apps).isEmpty,
                     "Rebuilding process tables must retain application AI state")
    }

    private static func checkBoundedParallelRequests() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("macpulse-ai-queue-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("fixture.py")
        try """
        import json, pathlib, sys, time
        root, identity = pathlib.Path(sys.argv[3]), sys.argv[4]
        (root / (identity + '.started')).write_text('started')
        deadline = time.monotonic() + 10
        while sys.argv[2] == 'explain' and not (root / (identity + '.release')).exists():
            if time.monotonic() > deadline:
                raise RuntimeError('Fixture was not released')
            time.sleep(0.01)
        print(json.dumps({'ok': True}))
        """.write(to: script, atomically: true, encoding: .utf8)
        let backend = Backend(python: "/usr/bin/python3", script: script.path)
        var finished = 0
        func started(_ id: String) -> Bool {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent(id + ".started").path)
        }
        func request(_ id: String, cancellation: BackendCancellation? = nil, action: String = "explain") {
            backend.run(["ai", action, directory.path, id], cancellation: cancellation) { _ in finished += 1 }
        }
        request("one")
        request("two")
        wait { started("one") && started("two") }
        let cancelled = BackendCancellation()
        request("cancelled", cancellation: cancelled)
        request("queued")
        cancelled.cancel()
        request("settings", action: "get-config")
        wait { finished == 1 }
        precondition(!started("queued") && !started("cancelled"),
                     "Only two AI processes may run while settings remain responsive")
        try Data().write(to: directory.appendingPathComponent("one.release"))
        wait { started("queued") }
        precondition(!started("cancelled"), "Queued cancellation must prevent process launch")
        try Data().write(to: directory.appendingPathComponent("two.release"))
        try Data().write(to: directory.appendingPathComponent("queued.release"))
        wait { finished == 5 }
        let writing = BackendCancellation()
        backend.run(["ai", "explain", directory.path, "writing"], input: Data(repeating: 1, count: 2 * 1024 * 1024),
                    cancellation: writing) { result in
            precondition(!result.ok, "Cancelling while sending evidence must return a failed request")
            finished += 1
        }
        wait { started("writing") }
        writing.cancel()
        wait { finished == 6 }
    }
}
