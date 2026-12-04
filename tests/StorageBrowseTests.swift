import AppKit

@main
struct StorageBrowseTests {
    static func wait(until ready: () -> Bool) {
        let deadline = Date().addingTimeInterval(30)
        while !ready(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        precondition(ready(), "Directory callbacks must finish")
    }

    static func main() throws {
        _ = NSApplication.shared
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("macpulse-browse-" + UUID().uuidString)
        let leaf = root.appendingPathComponent("Img")
        let denied = root.appendingPathComponent("Protected")
        try manager.createDirectory(at: leaf, withIntermediateDirectories: true)
        try manager.createDirectory(at: denied, withIntermediateDirectories: true)
        defer {
            chmod(denied.path, 0o700)
            try? manager.removeItem(at: root)
        }
        let known = leaf.appendingPathComponent("recorded.dat")
        let small = leaf.appendingPathComponent("small.dat")
        try Data(repeating: 1, count: 8192).write(to: known)
        try Data(repeating: 2, count: 4096).write(to: small)
        let now = Date().timeIntervalSince1970
        let json: [String: Any] = [
            "generated": now, "home": root.path, "roots": [root.path], "scan_count": 2,
            "latest": ["ts": now, "total": 1e12, "free": 5e11],
            "nodes": [[root.path, 32, 0, 4], [leaf.path, 12, 0, 4], [known.path, 8, 1, 4]],
            "period_keys": ["7d"], "periods": ["7d": ["label": "7 天", "base_ts": now - 86400, "span": 86400]],
            "snap_ts": [now - 86400, now], "history": [leaf.path: [8, 12]],
        ]
        let data = ReportData(json: json)!
        precondition(BrowseModel.changeText(bytes: 4096, isFile: true) == "▲ +4.10 KB"
                     && BrowseModel.changeText(bytes: -4096, isFile: true) == "▼ −4.10 KB"
                     && BrowseModel.changeText(bytes: 0, isFile: true) == "0 B"
                     && BrowseModel.changeText(bytes: nil, isFile: true) == "—",
                     "Small file changes, zero and unknown must have distinct text")
        var links = Set<String>()
        let contents = try DirectoryListing.contents(of: leaf.path, countedLinks: &links)
        precondition(contents.entries.count == 2 && contents.pending.isEmpty, "A leaf folder must list individual files")
        let live = BrowseLive(entries: contents.entries, error: nil, ownBytes: contents.ownBytes)
        let state = BrowseModel.state(path: leaf.path, data: data, disk: (1e12, 5e11), live: live,
                                      sort: "delta", ascending: false) { data.delta($0, period: "7d") }
        precondition(state.items.first?.path == known.path && state.items.first?.delta == 4,
                     "Individual file growth must survive merging with live sizes")
        precondition(state.items.last?.path == small.path && state.items.last?.live == true,
                     "Files below snapshot thresholds must remain visible with unknown growth")
        precondition(BrowseModel.tiles(state, path: leaf.path, free: 0, gone: { _ in false }).contains { $0.path == small.path },
                     "The space map must include individual small files")

        let unavailable = DirectoryEntry(name: "unknown.dat", isDirectory: false, isLink: false, modified: nil,
                                         size: nil, partial: true, permissionDenied: true)
        let partial = BrowseModel.state(path: leaf.path, data: data, disk: (1e12, 5e11),
            live: BrowseLive(entries: [unavailable], error: nil, ownBytes: 0), sort: "size", ascending: false) { _ in nil }
        precondition(partial.permissionDenied && partial.partial && !partial.pending && partial.items[0].bytes == nil,
                     "Unreadable files must remain unknown and request access without appearing to calculate forever")
        let deniedError = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError, userInfo: [NSUnderlyingErrorKey: deniedError])
        precondition(DirectoryListing.Failure(wrapped).permissionDenied, "Wrapped macOS privacy errors must request access")
        precondition(!DirectoryListing.Failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))).permissionDenied,
                     "Missing folders must retain their specific error")

        let history = BrowseHistory()
        var callbacks: [([String: Any]) -> Void] = []
        history.fetch = { _, completion in callbacks.append(completion) }
        var changes = 0
        history.load([known.path], data: data) { changes += 1 }
        history.load([known.path], data: data) { changes += 1 }
        precondition(callbacks.count == 1, "Repeated renders must reuse the same history request")
        history.clear()
        history.load([small.path], data: data) { changes += 1 }
        callbacks[0](["ok": true, "snap_ts": [100, 200], "history": [known.path: [4, 8]]])
        precondition(changes == 0, "A previous folder's reply must not replace the current file histories")
        callbacks[1](["ok": true, "snap_ts": [100, 200, 300], "history": [small.path: [NSNull(), 4, 8]]])
        let points = history.series(small.path, from: 150)
        precondition(changes == 1 && points.map(\.value) == [4096, 8192], "Unknown measurements must stay out of file trends")

        for index in 0..<12 {
            try Data(repeating: 3, count: 1024).write(to: leaf.appendingPathComponent("extra-\(index).dat"))
        }
        try manager.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: json).write(to: reportDataURL)
        let controller = MainWindowController(delegate: AppDelegate())
        wait { controller.report.data != nil }
        controller.showPage("browse", route: leaf.path)
        let page = controller.currentPageController as! BrowsePage
        wait { !page.listing.isRunning && page.state.items.count == 14 }
        precondition(page.state.items.contains { $0.isFile && $0.path == known.path && $0.delta == 4 },
                     "Normal page navigation must show individual file growth")
        let fileTable = descendants(page.view).compactMap { $0 as? FileTableView }.first!
        precondition(fileTable.count == 14 && fileTable.maximumHeight == 24 + FileTableView.rowHeight * 10 + 2,
                     "Long directories must retain all entries inside a ten-row viewport")
        let listScroll = descendants(fileTable).compactMap { $0 as? NSScrollView }.first!
        precondition(listScroll.hasVerticalScroller, "Directories longer than ten rows must scroll internally")
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: denied.path)
        page.route(denied.path)
        wait { page.state.permissionDenied }
        let notice = descendants(page.view).compactMap { $0 as? BrowsePermissionNotice }.first!
        precondition(!notice.isHidden, "A denied directory must show the permission prompt")
        var opened = false, retried = false
        notice.onSettings = { opened = true }
        notice.onRetry = { retried = true }
        let buttons = descendants(notice).compactMap { $0 as? NSButton }
        buttons.first { $0.title == "打开权限设置" }!.performClick(nil)
        buttons.first { $0.title == "重新读取" }!.performClick(nil)
        precondition(opened && retried, "Both permission recovery actions must be connected")
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        wait { !page.listing.isRunning && !page.state.permissionDenied && !page.state.loading }
        precondition(notice.isHidden, "Returning after access is restored must reload the folder and dismiss the prompt")
        page.pageDidHide()
        print("Storage browser regression checks passed.")
    }

    static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
