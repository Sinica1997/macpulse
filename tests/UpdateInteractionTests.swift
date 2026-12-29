import AppKit

private final class ReleaseProtocol: URLProtocol {
    static var status = 200
    static var body = Data()
    static var requests = 0
    /// 安装包分段返回：先给一段，等测试放开后再给剩下的，这样能观察到下载进行中的状态。
    static let archiveChunk = 100_000, archiveChunks = 3
    static var archiveTotal: Int { archiveChunk * archiveChunks }
    static var gated = false, released = false, archiveStarted = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests += 1
        if Self.gated, request.url!.path.contains("/releases/download/") {
            let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Length": "\(Self.archiveTotal)"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(repeating: 0x41, count: Self.archiveChunk))
            Self.archiveStarted = true
            let deadline = Date().addingTimeInterval(30)
            while !Self.released, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            for _ in 1..<Self.archiveChunks { client?.urlProtocol(self, didLoad: Data(repeating: 0x41, count: Self.archiveChunk)) }
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
struct UpdateInteractionTests {
    static func main() throws {
        step("start")
        _ = NSApplication.shared
        step("application")
        let suite = "MacPulseUpdateTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReleaseProtocol.self]
        let updater = AppUpdater(defaults: defaults, session: URLSession(configuration: config), currentVersion: "0.1.0-beta.1", architecture: "arm64")
        defer { updater.stop() }
        step("updater created")
        precondition(updater.enabled(.automaticChecks) && updater.enabled(.prompts))
        precondition(!updater.enabled(.automaticInstall), "Automatic app restarts require opting in")
        defaults.set(true, forKey: "MacPulseUpdate.prereleases")
        ReleaseProtocol.body = try JSONSerialization.data(withJSONObject: [release("0.2.0-beta.2", beta: true), release("0.1.1")])
        var available = 0
        updater.onAvailable = { _ in available += 1 }
        updater.check()
        wait { !updater.busy }
        step("first check finished")
        precondition(updater.phase == .available && updater.release?.version == "0.1.1", "Legacy prerelease preferences must not enable beta updates")
        precondition(updater.showIndicator && available == 1 && updater.lastChecked != nil)
        try checkSettingsAndSidebar(updater)
        checkPanelShortcuts()
        step("sidebar checks finished")
        defaults.set(false, forKey: AppUpdater.Preference.automaticChecks.key)
        let restored = AppUpdater(defaults: defaults, currentVersion: "0.1.0-beta.1", architecture: "arm64")
        var restoredEvents = 0, launchReminders: [String] = []
        let restoredSubscription = restored.changed.add { restoredEvents += 1 }
        restored.onLaunchReminder = { launchReminders.append($0.version) }
        restored.start()
        step("restored updater started")
        precondition(restored.showIndicator && restored.lastChecked != nil && restoredEvents == 1,
                     "Startup must publish cached updates even when no new check is due")
        precondition(launchReminders == ["0.1.1"], "A pending update must trigger the launch banner exactly once")
        restored.stop()
        restoredSubscription.invalidate()
        defaults.set(false, forKey: AppUpdater.Preference.prompts.key)
        let quiet = AppUpdater(defaults: defaults, currentVersion: "0.1.0-beta.1", architecture: "arm64")
        var quietReminders = 0
        quiet.onLaunchReminder = { _ in quietReminders += 1 }
        quiet.start()
        step("quiet updater started")
        precondition(quietReminders == 0, "Disabled update prompts must suppress the launch banner")
        quiet.stop()
        defaults.removeObject(forKey: AppUpdater.Preference.prompts.key)
        defaults.set(true, forKey: AppUpdater.Preference.automaticChecks.key)

        updater.set(.prompts, false)
        precondition(!updater.showIndicator && !defaults.bool(forKey: AppUpdater.Preference.prompts.key))
        updater.check()
        wait { !updater.busy }
        precondition(updater.release?.version == "0.1.1" && available == 1, "Disabled prompts must apply to subsequent checks")

        step("prompt preference checked")
        ReleaseProtocol.status = 429
        updater.check()
        wait { !updater.busy }
        precondition(updater.phase == .failed && updater.message.contains("受限"), "GitHub throttling must be reported")
        precondition(updater.release?.version == "0.1.1", "A transient failure must retain the known available release")
        checkFailedUpdateItem(updater)

        ReleaseProtocol.status = 200
        ReleaseProtocol.body = Data("[]".utf8)
        updater.check()
        wait { !updater.busy }
        precondition(updater.phase == .idle && updater.release == nil && !updater.showIndicator)
        precondition(ReleaseProtocol.requests == 4, "Settings changes must not cause duplicate requests")
        updater.set(.automaticChecks, false)
        let resumed = AppUpdater(defaults: defaults, currentVersion: "0.1.0-beta.1", architecture: "arm64")
        precondition(!resumed.enabled(.prompts) && !resumed.enabled(.automaticChecks), "Preferences must survive new app instances")
        resumed.stop()
        checkDownloadProgress()
        step("done")
        print("Update checks, errors, preferences, settings layout and sidebar interaction checks passed")
    }

    private static func release(_ version: String, beta: Bool = false) -> [String: Any] {
        ["tag_name": "v" + version, "html_url": "https://github.com/Sinica1997/macpulse/releases/tag/v" + version,
         "body": "## 本版功能 / Highlights\n\n- 改进 **存储分析** 体验\n- 查看 [THIRD_PARTY_NOTICES.txt](https://example.com/licenses)", "draft": false, "prerelease": beta,
         "assets": [["name": "MacPulse-\(version)-arm64.zip", "size": 100,
                     "browser_download_url": "https://github.com/Sinica1997/macpulse/releases/download/v\(version)/MacPulse-\(version)-arm64.zip"]]]
    }

    /// Progress on stderr (unbuffered) so a hung CI run shows the last completed step.
    private static func step(_ text: String) { FileHandle.standardError.write(Data(("update-interactions: " + text + "\n").utf8)) }

    private static func wait(_ predicate: () -> Bool) {
        let deadline = Date().addingTimeInterval(30)
        while !predicate(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        precondition(predicate(), "Update fixture timed out")
    }

    private static func descendants<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
        root.subviews.flatMap { ($0 as? T).map { [$0] } ?? [] } + root.subviews.flatMap { descendants(type, in: $0) }
    }

    private static func taggedRelease(_ version: String, size: Int) -> [String: Any] {
        ["tag_name": "v" + version, "html_url": "https://github.com/Sinica1997/macpulse/releases/tag/v" + version,
         "body": "Release notes", "draft": false, "prerelease": false,
         "assets": [["name": "MacPulse-\(version)-arm64.zip", "size": size, "digest": "sha256:" + String(repeating: "a", count: 64),
                     "browser_download_url": "https://github.com/Sinica1997/macpulse/releases/download/v\(version)/MacPulse-\(version)-arm64.zip"]]]
    }

    /// 下载进度：安装包分段返回时，更新页显示进度条，「下载并更新」退为低调样式；下载结束后进度条收起、按钮恢复。
    private static func checkDownloadProgress() {
        step("download progress")
        let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"]!
        let destination = URL(fileURLWithPath: home).appendingPathComponent("Applications/MacPulse.app")
        try! FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let suite = "MacPulseUpdateProgress." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReleaseProtocol.self]
        let updater = AppUpdater(defaults: defaults, session: URLSession(configuration: config), currentVersion: "0.1.0-beta.1",
                                 architecture: "arm64", destination: destination)
        defer { updater.stop() }
        ReleaseProtocol.gated = false
        ReleaseProtocol.released = true
        defer { ReleaseProtocol.released = true; ReleaseProtocol.gated = false }
        precondition(updater.installBlockReason == nil, "A writable app folder must allow in-app updates")
        ReleaseProtocol.body = try! JSONSerialization.data(withJSONObject: [release("0.1.1")])
        updater.check()
        wait { !updater.busy }
        precondition(updater.phase == .available && updater.release?.version == "0.1.1")
        precondition(updater.downloadFraction == nil, "No progress may be shown outside a download")

        let delegate = AppDelegate(updater: updater)
        let controller = MainWindowController(delegate: delegate)
        controller.showPage("settings", route: "about")
        let root = controller.window!.contentView!
        root.layoutSubtreeIfNeeded()
        let page = controller.currentPageController as! SettingsPage
        precondition(page.current == "about")
        func meter() -> MeterView? { descendants(MeterView.self, in: page.view).first { $0.accessibilityLabel() == "下载进度" } }
        let install = descendants(ActionButton.self, in: page.view).first { $0.title == "下载并更新" }!
        precondition(install.isEnabled && !install.isMutedPrimary, "An available update must keep the primary button")
        precondition(meter() == nil, "No progress bar before a download starts")

        // 从别的页面点侧栏的更新入口并确认：进入更新页，在那里显示下载进度
        controller.showPage("overview")
        let savedPresent = UpdatePrompt.present
        defer { UpdatePrompt.present = savedPresent }
        var prompts: [String] = []
        UpdatePrompt.present = { content, _, finish in prompts.append(content.message); finish(0) }
        ReleaseProtocol.gated = true
        ReleaseProtocol.released = false
        ReleaseProtocol.archiveStarted = false
        ReleaseProtocol.body = try! JSONSerialization.data(withJSONObject: taggedRelease("0.1.1", size: ReleaseProtocol.archiveTotal))
        var fractions: [Double] = []
        let subscription = updater.changed.add { if let value = updater.downloadFraction { fractions.append(value) } }
        defer { subscription.invalidate() }
        controller.promptUpdate()
        precondition(prompts == ["现在更新 MacPulse？"], "The update entry must ask for confirmation")
        wait { ReleaseProtocol.archiveStarted }
        wait { updater.downloadFraction != nil }
        root.layoutSubtreeIfNeeded()
        precondition(controller.currentPageController === page && page.current == "about",
                     "Confirming an update must open the update page so the download progress is visible")
        let first = updater.downloadFraction!
        precondition(updater.phase == .downloading && first > 0 && first < 1, "Downloading must report partial progress")
        let bar = meter()!
        precondition(!bar.isHiddenOrHasHiddenAncestor && abs(bar.fraction - first) < 0.0001,
                     "The update page must show the download progress bar")
        precondition(install.title == "正在下载…" && !install.isEnabled && install.isMutedPrimary,
                     "The download button must not stay highlighted while downloading")
        precondition(descendants(Label.self, in: page.view).contains { $0.stringValue == "正在下载 0.1.1…" })
        let detail = descendants(Label.self, in: page.view).first { $0.stringValue.contains("% · ") }!
        precondition(detail.stringValue.hasPrefix("\(Int((first * 100).rounded()))% · "), "The progress text must match the bar")
        ReleaseProtocol.released = true
        wait { !updater.busy }
        precondition(updater.phase == .failed, "A fixture archive that fails verification must never be installed")
        root.layoutSubtreeIfNeeded()
        precondition(meter()?.isHiddenOrHasHiddenAncestor != false, "The progress bar must disappear after the download ends")
        precondition(install.title == "下载并更新" && install.isEnabled && !install.isMutedPrimary,
                     "The primary button must return after the download ends")
        precondition(fractions.count >= 2 && fractions.last == 1, "Progress must advance to completion")
        controller.close()
    }

    private static func checkFailedUpdateItem(_ updater: AppUpdater) {
        let item = SidebarUpdateItem()
        item.frame = NSRect(x: 0, y: 0, width: 200, height: 52)
        item.show(updater)
        item.layoutSubtreeIfNeeded()
        let label = descendants(Label.self, in: item).first { $0.stringValue == "更新失败，点击查看" }!
        let measured = label.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: label.bounds.width,
                                                               height: .greatestFiniteMagnitude)).height
        precondition(label.maximumNumberOfLines == 2 && measured <= label.bounds.height + 1,
                     "Failed update text must wrap completely within the sidebar item")
    }

    private static func checkSettingsAndSidebar(_ updater: AppUpdater) throws {
        let savedTab = UserDefaults.standard.object(forKey: "MacPulseSettingsTab")
        defer { UserDefaults.standard.set(savedTab, forKey: "MacPulseSettingsTab") }
        UserDefaults.standard.set("updates", forKey: "MacPulseSettingsTab")
        let delegate = AppDelegate(updater: updater)
        step("app delegate created")
        let controller = MainWindowController(delegate: delegate)
        step("main window created")
        controller.showPage("settings")
        step("update settings shown")
        let root = controller.window!.contentView!
        root.layoutSubtreeIfNeeded()
        let page = controller.currentPageController as! SettingsPage
        precondition(page.current == "about", "Saved update tabs must migrate to About")
        precondition(UserDefaults.standard.string(forKey: "MacPulseSettingsTab") == "about")
        page.select("system")
        controller.showPage("settings", route: "updates")
        precondition(page.current == "about", "Legacy update routes must reach About")
        precondition(SettingsPage.tabs.last?.key == "about" && !SettingsPage.tabs.contains { $0.key == "updates" })
        let buttons = descendants(ActionButton.self, in: page.view)
        precondition(buttons.contains { $0.title == "检查更新" })
        precondition(buttons.contains { $0.title == "项目主页" } && buttons.contains { $0.title == "更新日志" })
        precondition(descendants(NSTextField.self, in: page.view).contains { $0.stringValue == "版本 \(updater.currentVersion)" })
        precondition(!descendants(NSTextField.self, in: page.view).contains { $0.stringValue.contains("接收公测版本") },
                     "The removed prerelease preference must not appear in settings")
        precondition(buttons.contains { $0.title == "下载并更新" && !$0.isEnabled }, "Apps outside Applications must explain where to install the app before updating")
        let releaseNotes = descendants(MarkdownTextView.self, in: page.view).first { $0.stringValue.contains("Highlights") }!
        precondition(!releaseNotes.stringValue.contains("##") && !releaseNotes.stringValue.contains("**") && !releaseNotes.stringValue.contains("]("),
                     "Release notes must render Markdown instead of exposing its source markers")
        let linkRange = (releaseNotes.stringValue as NSString).range(of: "THIRD_PARTY_NOTICES.txt")
        precondition(linkRange.location != NSNotFound && releaseNotes.attributedStringValue.attribute(.link, at: linkRange.location, effectiveRange: nil) != nil,
                     "Markdown links must remain clickable")
        let item = descendants(SidebarUpdateItem.self, in: root).first!
        let indicator = item.icon
        precondition(!indicator.isHiddenOrHasHiddenAncestor && indicator.bounds.width == UpdateIndicatorButton.size)
        precondition(item.title == "更新到 0.1.1", "The sidebar download entry must name the available version")
        let settings = descendants(SidebarItem.self, in: root).first { $0.accessibilityLabel() == "设置" }!
        let itemFrame = item.convert(item.bounds, to: nil), settingsFrame = settings.convert(settings.bounds, to: nil)
        precondition(itemFrame.maxY <= settingsFrame.minY + 0.5 && abs(itemFrame.minX - settingsFrame.minX) < 0.5,
                     "The download icon must sit directly below Settings and align with it")
        controller.showPage("overview")
        var prompts: [String] = []
        UpdatePrompt.present = { content, _, finish in prompts.append(content.message); finish(1) }
        indicator.performClick(nil)
        // Fixture binaries are not in /Applications: the prompt must explain where to download instead of failing later.
        precondition(prompts == ["无法在当前位置自动更新"], "The download icon must ask for confirmation before updating")
        precondition(updater.phase == .available, "Cancelling the prompt must not start a download")
        controller.promptUpdate()
        precondition(prompts.count == 2, "The status-bar menu entry must reuse the same prompt")
        step("update prompts checked")
        controller.showPage("settings", route: "about")
        precondition(page.current == "about", "New update routes must reach About")

        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            controller.window!.appearance = NSAppearance(named: appearance)
            for width: CGFloat in [820, 1180] {
                controller.window!.setContentSize(NSSize(width: width, height: 860))
                root.layoutSubtreeIfNeeded()
                let tabs = descendants(SegmentedTabs.self, in: page.view).first!
                precondition(tabs.frame.maxX <= tabs.superview!.bounds.maxX + 1, "Settings tabs must fit at minimum window width")
                for button in buttons where !button.isHiddenOrHasHiddenAncestor {
                    let frame = button.convert(button.bounds, to: page.view)
                    precondition(frame.minX >= 0 && frame.maxX <= page.view.bounds.width + 1, "About controls must fit inside the page")
                }
                if let path = ProcessInfo.processInfo.environment["MACPULSE_UPDATE_PREVIEW"],
                   let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) {
                    root.cacheDisplay(in: root.bounds, to: bitmap)
                    let target = URL(fileURLWithPath: path).deletingPathExtension()
                    let name = "\(target.path)-\(appearance.rawValue)-\(Int(width)).png"
                    try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: name))
                }
            }
        }
        step("closing window")
        controller.close()
    }

    private static func checkPanelShortcuts() {
        let panel = PanelViewController(expanded: [])
        var opened = false
        panel.onOpenSettings = { opened = true }
        var activityMonitorOpened = false
        panel.onOpenActivityMonitor = { activityMonitorOpened = true }
        let settings = descendants(ActionButton.self, in: panel.view).first { $0.accessibilityLabel() == "打开设置" }
        precondition(settings != nil && settings?.image != nil, "The menu-bar panel must expose a settings icon")
        settings?.performClick(nil)
        precondition(opened, "The settings icon must invoke settings navigation")
        let activityMonitor = descendants(ActionButton.self, in: panel.view).first { $0.accessibilityLabel() == "打开活动监视器" }
        precondition(activityMonitor != nil && activityMonitor?.image != nil, "The menu-bar panel must expose an Activity Monitor icon")
        activityMonitor?.performClick(nil)
        precondition(activityMonitorOpened, "The Activity Monitor icon must invoke its launch action")
        panel.view.layoutSubtreeIfNeeded()
        let header = settings!.superview!
        for button in descendants(ActionButton.self, in: header) {
            precondition(button.frame.minX >= 0 && button.frame.maxX <= header.bounds.width + 1,
                         "Menu-bar shortcuts must fit inside the panel header")
        }
    }
}
