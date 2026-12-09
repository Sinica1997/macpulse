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
                "summary": String(repeating: "最近新增的空间主要来自应用下载内容和临时文件，目前记录到的增长约为 2 GB。", count: 3),
                "recommendation": "先在应用里检查已经不用的下载内容，再清理临时文件。清理后，部分内容可能需要重新下载。",
                "leaders": (1...4).map { ["id": $0, "title": "示例应用 \($0)",
                    "summary": String(repeating: "这是软件临时保存的文件，最近增加了约 20 MB。", count: 3),
                    "recommendation": "先退出应用，再通过应用里的存储管理清理。首次打开时可能需要重新下载。"] },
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
        checkSummaryFits(summary)
        let summaryHeight = summary.bounds.height
        let conclusions = descendants(summary).compactMap { $0 as? AIConclusionView }
        precondition(conclusions.count == 5, "Overall and individual changes must use separate overview and advice sections")
        let labels = descendants(summary).compactMap { $0 as? Label }.map(\.stringValue)
        precondition(labels.filter { $0 == "概括" }.count == 5 && labels.filter { $0 == "建议" }.count == 5,
                     "Every new-format conclusion must display both overview and advice labels")
        let paragraphs = descendants(conclusions[0]).compactMap { $0 as? WrappingText }
        let sizes = paragraphs.compactMap { $0.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont }.map(\.pointSize)
        precondition(sizes.allSatisfy { $0 == 13 }, "Summary text must use the standard macOS body size")
        precondition(summary.bounds.height < 420, "Completed summaries must leave room for the application list")
        let disclosures = descendants(summary).compactMap { $0 as? AIResultDisclosure }
        precondition(disclosures.count == 4, "Each main change must have its own native disclosure row")
        let summaryScroll = descendants(summary).compactMap { $0 as? NSScrollView }.first!
        let documentHeight = summaryScroll.documentView!.bounds.height
        precondition(documentHeight > summaryScroll.contentView.bounds.height,
                     "Long AI advice must overflow into a scrollable document")
        let disclosure = descendants(disclosures[0]).compactMap { $0 as? NSButton }.first { $0.bezelStyle == .disclosure }!
        disclosure.performClick(nil)
        layout(page.view)
        precondition(summaryScroll.documentView!.bounds.height > documentHeight,
                     "Expanding a change must make its full analysis available in the scrolling document")
        disclosure.performClick(nil)
        layout(page.view)
        precondition(abs(summary.bounds.height - summaryHeight) < 1, "Collapsing details must restore the compact summary height")
        saveScreenshot(root, name: screenshot + "-summary")
        let collapse = descendants(summary).compactMap { $0 as? AICollapseButton }.first!
        collapse.performClick(nil)
        layout(page.view)
        precondition(summary.bounds.height < summaryHeight && summaryScroll.isHiddenOrHasHiddenAncestor && summary.completed,
                     "Collapsing advice must hide its body while retaining the completed result")
        collapse.performClick(nil)
        layout(page.view)
        precondition(!summaryScroll.isHiddenOrHasHiddenAncestor && abs(summary.bounds.height - summaryHeight) < 1,
                     "Expanding advice must restore its existing result without reanalysis")
        let request = GrowthAISummaryView.request
        var finish: (() -> Void)?
        GrowthAISummaryView.request = { action, payload, cancellation, completion in
            finish = { request(action, payload, cancellation, completion) }
        }
        descendants(table).compactMap { $0 as? AppGrowthAIButton }.first!.onOpen?()
        layout(page.view)
        precondition(descendants(page.view).compactMap { $0 as? GrowthAISummaryView }.contains { $0.running },
                     "The inline card must support an asynchronous analysis in progress")
        finish?()
        GrowthAISummaryView.request = request
        layout(page.view)
        let detailTable = descendants(page.view).compactMap { $0 as? FileTableView }.first { $0 !== table }!
        let detailCard = descendants(table).compactMap { $0 as? CardView }.first {
            descendants($0).contains { $0 === detailTable }
        }!
        precondition(!detailCard.isHidden && detailTable.count == 3,
                     "Per-application analysis must open the real associated-directory section")
        let analyses = descendants(page.view).compactMap { $0 as? GrowthAISummaryView }
        precondition(analyses.count == 2 && analyses.allSatisfy(\.completed),
                     "Overall and individual summaries must both finish before checking their layout")
        let individual = analyses.first { $0 !== summary }!
        checkSummaryFits(individual)
        precondition(abs(summary.bounds.height - summaryHeight) < 1,
                     "Completing an individual analysis must preserve the overall summary layout")
        checkInlineDetail(detailCard, in: table, after: 0)
        checkVisibleHeading(detailCard, on: page.view, in: scroll)
        precondition(table.bounds.height > tenRowHeight + detailCard.bounds.height,
                     "Inline details must expand the viewport while retaining ten application rows")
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
        table.onOpen?(table.currentRows[1])
        layout(page.view)
        checkInlineDetail(detailCard, in: table, after: 1)
        let native = descendants(table).compactMap { $0 as? NSTableView }.first!
        var opened: String?
        let onOpen = table.onOpen
        table.onOpen = { opened = $0.path }
        _ = table.tableView(native, shouldSelectRow: 3)
        precondition(opened == table.currentRows[2].path,
                     "Rows below expanded content must still open the correct application")
        table.onOpen = onOpen
        descendants(detailCard).compactMap { $0 as? ActionButton }.first { $0.toolTip == "收起关联目录" }!.performClick(nil)
        layout(page.view)
        precondition(abs(table.bounds.height - tenRowHeight) < 1 && table.numberOfRows(in: native) == 12,
                     "Collapsing details must restore the application list without extra rows")
        let lastPath = table.currentRows.last!.path
        table.onOpen?(table.currentRows.last!)
        layout(page.view)
        checkInlineDetail(detailCard, in: table, after: table.count - 1)
        window.setContentSize(NSSize(width: 620, height: 620))
        layout(page.view)
        let resizedTable = host.table!
        let selectedIndex = resizedTable.currentRows.firstIndex { $0.path == lastPath }!
        checkInlineDetail(detailCard, in: resizedTable, after: selectedIndex)
        checkSummaryFits(summary)
        let filter = descendants(page.view).compactMap { $0 as? SegmentedTabs }.first!
        filter.selectedKey = "shared"
        filter.sendAction(filter.action, to: filter.target)
        layout(page.view)
        let filteredTable = host.table!
        precondition(filteredTable.count == 0 && detailCard.isHidden && !detailCard.isDescendant(of: filteredTable),
                     "Filtering out an expanded application must remove its associated files")
        page.pageDidHide()
        window.close()
    }

    private static func checkSummaryFits(_ summary: GrowthAISummaryView) {
        let scroll = descendants(summary).compactMap { $0 as? NSScrollView }.first!
        precondition(scroll.hasVerticalScroller && scroll.contentView.bounds.height <= 240,
                     "Application AI summaries must use the same capped scrolling area as growth rankings")
        let document = scroll.documentView!
        for text in descendants(summary).compactMap({ $0 as? WrappingText }) {
            if text.isHiddenOrHasHiddenAncestor { continue }
            let frame = document.convert(text.bounds, from: text)
            precondition(document.bounds.contains(frame), "Every AI paragraph must fit inside the scrolling document")
        }
        if document.bounds.height > scroll.contentView.bounds.height {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: document.bounds.height - scroll.contentView.bounds.height))
            scroll.reflectScrolledClipView(scroll.contentView)
            precondition(scroll.contentView.bounds.minY > 0, "Users must be able to scroll to the remaining advice")
            scroll.contentView.scroll(to: .zero)
        }
    }

    private static func checkInlineDetail(_ detail: NSView, in table: FileTableView, after index: Int) {
        let native = descendants(table).compactMap { $0 as? NSTableView }.first!
        precondition(table.numberOfRows(in: native) == table.count + 1,
                     "Expanded content must occupy one row directly after its application")
        let frame = native.convert(detail.bounds, from: detail)
        let header = native.headerView!
        let appFrame = native.rect(ofRow: index)
        let headerFrame = native.convert(header.bounds, from: header)
        precondition(appFrame.minY >= headerFrame.maxY - 1,
                     "The expanded application's row must remain below the table header (app \(appFrame), header \(headerFrame))")
        let row = native.rowView(atRow: index + 1, makeIfNecessary: true)!
        precondition(row.bounds.height >= detail.bounds.height,
                     "The rendered expanded row must contain the complete detail card (row \(row.bounds), detail \(detail.bounds), rect \(native.rect(ofRow: index + 1)))")
        let bottom = index + 2 < native.numberOfRows ? native.rect(ofRow: index + 2).minY : native.bounds.maxY
        precondition(frame.minY >= native.rect(ofRow: index).maxY && frame.maxY <= bottom + 1,
                     "Associated files must fit between the selected application and the following application")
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
