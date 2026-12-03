import AppKit

enum AppGrowthLayoutRegressionTests {
    static func run() {
        _ = NSApplication.shared
        let configured = AIAdvisor.shared.configured
        let request = GrowthAISummaryView.request
        defer {
            AIAdvisor.shared.setConfigured(configured)
            GrowthAISummaryView.request = request
        }
        AIAdvisor.shared.setConfigured(true)
        GrowthAISummaryView.request = { _, _, _, completion in
            completion(["ok": true, "result": [
                "summary": "所选时段主要由示例应用的下载内容和缓存增长。请在应用内核对下载记录，并清理已确认不再使用的离线内容。",
                "leaders": (1...4).map { ["id": $0, "summary": "新增约 20 MB 缓存，可先检查应用内的存储管理页面。"] },
            ]])
        }
        for (name, size) in [("standard", NSSize(width: 1040, height: 760)),
                             ("narrow", NSSize(width: 620, height: 620))] {
            for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                checkLayout(size: size, appearance: appearance, screenshot: "app-growth-\(name)-\(theme)")
            }
        }
        print("Application growth layout regression checks passed.")
    }

    private static func checkLayout(size: NSSize, appearance: NSAppearance.Name, screenshot: String) {
        let page = AppGrowthPage()
        var itemCount = 3
        page.query = { _, completion in
            let parts: [[String: Any]] = (1...3).map { index in
                ["path": "/fixture/cache/\(index)", "kind": "缓存", "bytes": 20e6, "delta": 2e6, "partial": false]
            }
            let applications: [[String: Any]] = (1...itemCount).map { index in
                ["path": "/Applications/Example\(index).app", "name": "示例应用 \(index)",
                 "bundle_id": "com.example.fixture\(index)", "bytes": 200e6, "delta": 20e6,
                 "rate": 0.1, "partial": false, "parts": parts]
            }
            completion(["ok": true, "latest_ts": 10000, "base_ts": 2800, "span": 7200, "apps": applications])
            return nil
        }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        let root = BoxView(fill: Theme.page)
        root.frame = NSRect(origin: .zero, size: size)
        window.contentView = root
        root.addSubview(page.view)
        page.view.pin(to: root)
        page.pageDidShow()
        layout(page.view)
        let host = descendants(page.view).compactMap { $0 as? SpaceTableHost }.first!
        let scroll = descendants(page.view).compactMap { $0 as? PageScrollView }.first!
        let shortHeight = host.table!.bounds.height
        precondition(abs(shortHeight - (24 + FileTableView.rowHeight * 3 + 2)) < 1,
                     "Application lists shorter than ten rows must fit their content")

        itemCount = 12
        descendants(page.view).compactMap { $0 as? ActionButton }.first { $0.title == "刷新" }!.performClick(nil)
        layout(page.view)
        let table = host.table!
        let tenRowHeight = 24 + FileTableView.rowHeight * 10 + 2
        precondition(abs(table.bounds.height - tenRowHeight) < 1 && table.count == 12,
                     "Application growth must retain a complete ten-row table viewport")
        let tableScroll = descendants(table).compactMap { $0 as? NSScrollView }.first!
        precondition(tableScroll.hasVerticalScroller,
                     "Applications beyond the first ten must remain available by scrolling the list")

        descendants(page.view).compactMap { $0 as? ActionButton }.first { $0.title == "AI 分析建议" }!.performClick(nil)
        layout(page.view)
        let summary = descendants(page.view).compactMap { $0 as? GrowthAISummaryView }.first!
        precondition(summary.completed, "The overall summary must finish through the normal analysis button")
        saveScreenshot(root, name: screenshot + "-summary")
        descendants(table).compactMap { $0 as? AppGrowthAIButton }.first!.onOpen?()
        layout(page.view)
        let detailTable = descendants(page.view).compactMap { $0 as? FileTableView }.first { $0 !== table }!
        let detailCard = descendants(page.view).compactMap { $0 as? CardView }.first {
            descendants($0).contains { $0 === detailTable }
        }!
        precondition(!detailCard.isHidden && detailTable.count == 3,
                     "Per-application analysis must open the real associated-directory section")
        let analyses = descendants(page.view).compactMap { $0 as? GrowthAISummaryView }
        precondition(analyses.count == 2 && analyses.allSatisfy(\.completed),
                     "Overall and individual summaries must both finish before checking their layout")
        let individual = analyses.first { $0 !== summary }!
        checkVisibleHeading(individual, on: page.view, in: scroll)
        precondition(abs(table.bounds.height - tenRowHeight) < 1,
                     "Overall and individual AI summaries must not compress the application list")
        precondition(scroll.documentView!.bounds.height > scroll.contentView.bounds.height,
                     "Expanded application growth content must scroll as a whole page")
        precondition(summary.isDescendant(of: scroll.documentView!) && detailCard.isDescendant(of: scroll.documentView!),
                     "AI summaries and application details must share the page's scrolling document")
        saveScreenshot(root, name: screenshot + "-analysis")
        table.onOpen?(table.currentRows[0])
        layout(page.view)
        checkVisibleHeading(detailCard, on: page.view, in: scroll)
        summary.onOpen?(table.currentRows[0].path)
        layout(page.view)
        checkVisibleHeading(detailCard, on: page.view, in: scroll)
        saveScreenshot(root, name: screenshot + "-detail")
        page.pageDidHide()
        window.close()
    }

    private static func layout(_ view: NSView) {
        for _ in 0..<4 {
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
    }

    private static func checkVisibleHeading(_ target: NSView, on page: NSView, in scroll: PageScrollView) {
        let sticky = descendants(page).compactMap { $0 as? SpaceStickyHeader }.first!
        let frame = scroll.documentView!.convert(target.bounds, from: target)
        let visible = scroll.contentView.bounds
        precondition(frame.minY >= visible.minY + sticky.bounds.height - 1 && frame.minY < visible.maxY - 30,
                     "Opening application details must reveal the requested heading below the fixed controls")
    }

    private static func saveScreenshot(_ view: NSView, name: String) {
        guard let directory = ProcessInfo.processInfo.environment["MACPULSE_LAYOUT_SCREENSHOT_DIR"],
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return }
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try! data.write(to: folder.appendingPathComponent(name + ".png"))
    }

    private static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
}
