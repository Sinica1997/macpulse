// 应用生命周期：菜单栏、面板、主窗口的创建与释放，扫描、通知与结束进程的统一入口。
//
// 常驻的只有内核（AppCore）和菜单栏项。面板和主窗口在需要时创建，关闭后立即释放；
// 轻量模式下关闭窗口后隐藏程序坞图标，程序里不再保留任何界面对象。

import AppKit
import ServiceManagement
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    let core = AppCore.shared
    private var statusController: StatusItemController!
    private var popover: NSPopover?
    private var panel: PanelViewController?
    private var panelExpanded: Set<String> = []
    private var panelMonitors: [Any] = []
    private(set) var windowController: MainWindowController?
    private let contextMenu = NSMenu()
    private let freeMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let scanMenuItem = NSMenuItem(title: "立即扫描", action: #selector(startScan), keyEquivalent: "")
    private var guide: PermissionGuide?
    private var subscriptions: [Subscription] = []
    private var pendingNotificationAppKey: String?
    // 进程交接（见 Handover.swift）
    private var windowUsed = false
    /// 只有菜单栏时（启动后还没打开过任何界面）的内存占用；交接时据此判断面板用后多出了多少。
    private var menuBarFootprintMB: Double?
    private var panelUsed = false
    private var handoverTimer: Timer?
    private var handoverToken: String?
    private var successor: NSRunningApplication?
    private var pendingTakeover: Handover.Takeover?

    /// 扫描状态（窗口副标题与菜单共用）。
    private(set) var scanProcess: Process?
    private(set) var scanStarted = Date()
    let scanChanged = Observers<Bool>()
    /// 清理、删除等维护操作进行中：期间不允许开始新的扫描或清理。
    var maintenanceBusy = false

    // MARK: 启动与退出

    func applicationDidFinishLaunching(_ note: Notification) {
        signal(SIGPIPE, SIG_IGN)
        if let takeover = Handover.takeover(from: CommandLine.arguments) {
            awaitPredecessor(takeover)      // 上一个进程正要交出菜单栏和数据库：等它退出再开始
            return
        }
        start()
    }

    private func start() {
        if Bundle.main.bundleIdentifier != nil { UNUserNotificationCenter.current().delegate = self }
        buildMainMenu()
        core.start()
        statusController = StatusItemController(preferences: core.preferences)
        statusController.onPrimaryClick = { [weak self] in self?.togglePanel() }
        statusController.onSecondaryClick = { [weak self] in self?.showContextMenu() }
        buildContextMenu()
        statusController.apply(core.preferences, alertFree: core.alertFreeBytes)
        core.onStatusChange = { [weak self] sample in self?.statusController.update(sample) }
        subscriptions.append(core.configChanged.add { [weak self] _ in self?.preferencesChanged() })
        subscriptions.append(core.events.add { [weak self] event in self?.notify(event) })
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(systemWillSleep), name: NSWorkspace.willSleepNotification, object: nil)

        let arguments = CommandLine.arguments
        // 登录时自动启动、或轻量模式下由系统拉起时，只留在菜单栏。
        let quiet = arguments.contains("--background") || AppDelegate.launchedAsLoginItem
        if quiet && core.preferences.menubarVisible {
            updateActivationPolicy()
            // 采样稳定之后，记下只有菜单栏时的占用（期间打开过任何界面就不记，沿用估计值）
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self = self, !self.windowUsed, self.windowController == nil, self.popover == nil, !self.panelUsed else { return }
                self.menuBarFootprintMB = Handover.footprintMB()
            }
        } else {
            showWindow()
            // 没有完全磁盘访问权限（或命令行要求）时，打开授权引导
            if arguments.contains("--permission") || !hasFullDiskAccess() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.openPermission() }
            }
        }
    }

    private static var launchedAsLoginItem: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent, event.eventID == kAEOpenApplication else { return false }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if HomebrewService.shared.busy {
            showWindow()
            windowController?.showPage("homebrew")
            let alert = NSAlert()
            alert.messageText = "Homebrew 操作正在进行"
            alert.informativeText = "请等待操作结束后再退出。关闭主窗口不会中断操作。"
            alert.runModal()
            return .terminateCancel
        }
        return .terminateNow
    }

    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow()
        return true
    }

    func applicationWillTerminate(_ note: Notification) {
        core.shutdown()
    }

    @objc private func systemWillSleep() {
        // 睡眠前把内存中的历史落盘，避免长时间睡眠后被强制结束时丢失最近一分钟
        DispatchQueue.global(qos: .utility).async { [core] in core.flush() }
    }

    private func preferencesChanged() {
        statusController.apply(core.preferences, alertFree: core.alertFreeBytes)
        if !core.preferences.menubarVisible { popover?.performClose(nil) }
        updateActivationPolicy()
        updateFreeSpace()
        scheduleHandover()          // 窗口已经关着的时候才打开轻量模式，也要归还界面内存
    }

    // MARK: 主窗口

    var mainWindowOpen: Bool { windowController?.window?.isVisible == true }

    @objc func showWindow() {
        if windowController == nil {
            let controller = MainWindowController(delegate: self)
            controller.onClose = { [weak self] in self?.windowClosed() }
            windowController = controller
        }
        windowUsed = true
        NSApp.setActivationPolicy(core.preferences.dockIcon ? .regular : .accessory)
        windowController?.showWindow(nil)
        windowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        deliverPendingNotification()
    }

    func showPage(_ page: String) {
        showWindow()
        windowController?.showPage(page)
    }

    @objc func openPerformance() { showPage("perf") }

    /// 关闭即释放：窗口、各页面和它们持有的扫描数据全部交还给系统。
    func windowClosed() {
        windowController = nil
        windowUsed = true
        core.attention = Attention(panelOpen: core.attention.panelOpen, panelModules: core.attention.panelModules)
        AppIconCache.shared.removeAll()
        updateActivationPolicy()
        releaseInterfaceMemory()
        scheduleHandover()
    }

    // MARK: 进程交接（轻量模式下关闭主窗口后，由一个干净的新进程接手；原因和过程见 Handover.swift）

    private var handoverState: Handover.State {
        let advisor = AIAdvisor.shared
        return Handover.State(
            bundled: Bundle.main.bundleIdentifier != nil, lightweight: core.preferences.lightweightMode,
            windowUsed: windowUsed, excessMB: Handover.footprintMB() - (menuBarFootprintMB ?? Handover.typicalMenuBarMB),
            windowOpen: windowController != nil, panelOpen: popover != nil,
            busy: scanProcess != nil || maintenanceBusy || TrashActions.busy || advisor.batch != nil || advisor.activeRequests > 0 || guide?.window.isVisible == true)
    }

    /// 安排一次交接。条件暂时不满足（面板开着、正在扫描）时每隔几秒再看；用户重新打开主窗口就作罢，等下次关闭。
    /// 默认等 4 秒：关闭后的内存归还（releaseInterfaceMemory）做完，按面板判断时量到的才是归还之后的占用。
    private func scheduleHandover(after delay: TimeInterval = 4) {
        guard handoverToken == nil, Handover.decide(handoverState) != .no else { return }
        handoverTimer?.invalidate()
        handoverTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.handoverTimer = nil
            switch Handover.decide(self.handoverState) {
            case .no: break
            case .wait: self.scheduleHandover(after: 5)
            case .go: self.beginHandover()
            }
        }
    }

    private func beginHandover() {
        guard handoverToken == nil else { return }
        let token = UUID().uuidString
        handoverToken = token
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(successorReady(_:)), name: Handover.ready, object: token,
                                                            suspensionBehavior: .deliverImmediately)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.arguments = Handover.arguments(token: token, pid: getpid())
        configuration.environment = Handover.inheritedEnvironment(ProcessInfo.processInfo.environment)
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { [weak self] application, _ in
            DispatchQueue.main.async {
                guard let self = self, self.handoverToken == token else {
                    application?.terminate()        // 这次交接已经放弃
                    return
                }
                if let application = application { self.successor = application } else { self.cancelHandover() }
            }
        }
        // 新进程迟迟没有就绪：放弃，本进程照常运行
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self = self, self.handoverToken == token else { return }
            self.successor?.terminate()
            self.cancelHandover()
        }
    }

    private func cancelHandover() {
        if let token = handoverToken {
            DistributedNotificationCenter.default().removeObserver(self, name: Handover.ready, object: token)
        }
        handoverToken = nil
        successor = nil
    }

    /// 新进程已经就绪，在等本进程交出菜单栏和数据库。
    @objc private func successorReady(_ note: Notification) {
        guard let token = handoverToken, note.object as? String == token else { return }
        let center = DistributedNotificationCenter.default()
        guard Handover.decide(handoverState) == .go else {
            // 等待期间情况变了（又打开了窗口或面板、开始了扫描）：让新进程退出，本进程继续
            center.postNotificationName(Handover.cancel, object: token, userInfo: nil, deliverImmediately: true)
            cancelHandover()
            return
        }
        core.shutdown()                 // 停止采样，把内存里的历史写入数据库
        statusController.remove()       // 交出菜单栏上的位置
        center.postNotificationName(Handover.done, object: token, userInfo: nil, deliverImmediately: true)
        // 留一点时间把通知送出去；新进程同时也在看本进程是否已经退出
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { exit(0) }
    }

    /// 以接手方式启动：告诉上一个进程“已就绪”，等它退出（或发来完成的通知）再开始工作，
    /// 免得两个进程同时采样、同时写历史、菜单栏上出现两个图标。
    private func awaitPredecessor(_ takeover: Handover.Takeover) {
        pendingTakeover = takeover
        let center = DistributedNotificationCenter.default()
        center.addObserver(self, selector: #selector(predecessorFinished(_:)), name: Handover.done, object: takeover.token,
                           suspensionBehavior: .deliverImmediately)
        center.addObserver(self, selector: #selector(predecessorCancelled(_:)), name: Handover.cancel, object: takeover.token,
                           suspensionBehavior: .deliverImmediately)
        center.postNotificationName(Handover.ready, object: takeover.token, userInfo: nil, deliverImmediately: true)
        let began = ProcessInfo.processInfo.systemUptime
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] timer in
            guard let self = self, self.pendingTakeover != nil else { timer.invalidate(); return }
            if !Handover.isRunning(takeover.pid) {
                timer.invalidate()
                self.beginAfterTakeover()
            } else if ProcessInfo.processInfo.systemUptime - began > 8 {
                exit(0)                 // 上一个进程没有交出来，它仍在正常运行：不能出现两个 MacPulse
            }
        }
    }

    @objc private func predecessorFinished(_ note: Notification) { beginAfterTakeover() }

    @objc private func predecessorCancelled(_ note: Notification) { exit(0) }

    private func beginAfterTakeover() {
        guard let takeover = pendingTakeover else { return }
        pendingTakeover = nil
        let center = DistributedNotificationCenter.default()
        center.removeObserver(self, name: Handover.done, object: takeover.token)
        center.removeObserver(self, name: Handover.cancel, object: takeover.token)
        start()
    }

    /// 窗口或面板关闭后，把界面占用的内存真正交还给系统。只是不再引用它们还不够：
    ///   1. 关闭过程中，系统会把窗口放进主线程最外层的自动释放池，这个池要等“下一个事件”到来才清空。
    ///      只留菜单栏的程序可能很久都收不到任何事件，窗口和它的整棵视图树就一直活着。
    ///      这里给自己发一个空事件，让事件循环转一圈、清空这个池。
    ///   2. 释放后的内存块留在分配器里备用，仍算在本程序名下：要求分配器把空闲的页交还给系统。
    /// 做两遍：系统在关闭之后还有一些延后的清理（动画收尾、状态保存），第二遍把它们释放的部分也交还。
    func releaseInterfaceMemory() {
        for delay in [0.4, 3.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
                                                  subtype: 0, data1: 0, data2: 0) {
                    NSApp.postEvent(event, atStart: false)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { malloc_zone_pressure_relief(nil, 0) }
            }
        }
    }

    private func updateActivationPolicy() {
        let background = core.preferences.lightweightMode && windowController == nil
        NSApp.setActivationPolicy(background || !core.preferences.dockIcon ? .accessory : .regular)
    }

    // MARK: 菜单栏右键菜单

    private func buildContextMenu() {
        contextMenu.delegate = self
        freeMenuItem.isEnabled = false
        contextMenu.addItem(freeMenuItem)
        contextMenu.addItem(.separator())
        contextMenu.addItem(withTitle: "打开 MacPulse 窗口", action: #selector(showWindow), keyEquivalent: "").target = self
        contextMenu.addItem(withTitle: "打开性能监控", action: #selector(openPerformance), keyEquivalent: "").target = self
        scanMenuItem.target = self
        contextMenu.addItem(scanMenuItem)
        contextMenu.addItem(.separator())
        contextMenu.addItem(withTitle: "退出 MacPulse", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        updateFreeSpace()
    }

    private func showContextMenu() {
        popover?.performClose(nil)
        updateFreeSpace()
        statusController.item.menu = contextMenu
        statusController.button?.performClick(nil)
        statusController.item.menu = nil
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === contextMenu { statusController.item.menu = nil }
    }

    private func updateFreeSpace() {
        if let d = diskSpace() {
            let low = d.free < core.alertFreeBytes
            let percent = Int(((d.total - d.free) / d.total * 100).rounded())
            freeMenuItem.title = "可用 \(formatBytes(d.free))，共 \(formatBytes(d.total))（已用 \(percent)%）" + (low ? " · 空间不足" : "")
        } else {
            freeMenuItem.title = "磁盘空间暂不可用"
        }
    }

    // MARK: 菜单栏面板

    func togglePanel() {
        if let p = popover, p.isShown { p.performClose(nil); return }
        guard let button = statusController.button else { return }
        let controller = PanelViewController(expanded: panelExpanded)
        controller.onOpenWindow = { [weak self] metric in
            self?.popover?.performClose(nil)
            self?.showWindow()
            if let metric = metric { self?.windowController?.showMetric(metric) } else { self?.windowController?.showPage(nil) }
        }
        controller.onScan = { [weak self] in
            self?.popover?.performClose(nil)
            self?.startScan()
        }
        controller.onQuit = { NSApp.terminate(nil) }
        controller.onEmptyTrash = { [weak self] in
            // 与结束进程相同：先收起面板，再弹出独立的确认框
            self?.popover?.performClose(nil)
            NSApp.activate(ignoringOtherApps: true)
            TrashActions.request(in: nil)
        }
        controller.onExpandedChange = { [weak self] modules in self?.core.attention.panelModules = modules }
        controller.onKill = { [weak self] row, completion in
            // 菜单栏可以在主窗口关闭时使用，因此确认框不依赖主窗口。
            self?.popover?.performClose(nil)
            NSApp.activate(ignoringOtherApps: true)
            self?.requestKill(row, in: nil, completion: completion)
        }
        let p = NSPopover()
        controller.onResize = { [weak self, weak p] height in
            guard let p = p else { return }
            let screen = self?.statusController.button?.window?.screen ?? NSScreen.main
            let limit = (screen?.visibleFrame.height ?? 800) - 24
            let size = NSSize(width: PanelViewController.width, height: min(max(120, height), limit))
            if abs(p.contentSize.height - size.height) > 0.5 { p.contentSize = size }
        }
        p.contentViewController = controller
        p.contentSize = NSSize(width: PanelViewController.width, height: 480)
        p.behavior = .applicationDefined
        p.animates = false
        p.delegate = self
        popover = p
        panel = controller
        var attention = core.attention
        attention.panelOpen = true
        attention.panelModules = panelExpanded        // 上次展开的模块会照原样恢复
        core.attention = attention
        panelUsed = true
        p.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // 点按面板以外的位置时关闭（不激活本程序，以免把主窗口带到最前）
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            self?.popover?.performClose(nil)
        }) { panelMonitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            guard let self = self else { return event }
            if event.window !== self.popover?.contentViewController?.view.window && event.window !== self.statusController.button?.window {
                self.popover?.performClose(nil)
            }
            return event
        }) { panelMonitors.append(local) }
    }

    func popoverDidClose(_ note: Notification) {
        panelMonitors.forEach { NSEvent.removeMonitor($0) }
        panelMonitors = []
        if let panel = panel { panelExpanded = panel.expandedModules }
        // 原生视图很轻：关闭即释放，不保留任何面板对象
        panel = nil
        popover = nil
        var attention = core.attention
        attention.panelOpen = false
        attention.panelModules = []
        core.attention = attention
        releaseInterfaceMemory()
        scheduleHandover()          // 关窗时面板正开着的话，交接会推迟到这里
    }

    // MARK: 结束进程

    /// `window` 为 nil 时用独立的确认框（面板、通知）；否则在窗口上以表单呈现。
    func requestKill(_ row: ProcessRow, in window: NSWindow?, completion: @escaping (String, Bool, String) -> Void) {
        guard !row.system else {
            completion(row.displayName, false, "「\(row.displayName)」是以 root 身份运行的系统进程，MacPulse 无法结束它；可在活动监视器中处理或重启 Mac。")
            return
        }
        let environment = ProcessTerminator.Environment.system(
            inform: { title, message in
                let alert = NSAlert()
                alert.messageText = title
                alert.informativeText = message
                alert.alertStyle = .warning
                alert.runModal()
            },
            confirm: { title, message, button, done in
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = title
                alert.informativeText = message
                alert.addButton(withTitle: button).hasDestructiveAction = true
                alert.addButton(withTitle: "取消")
                if let window = window, window.isVisible { alert.beginSheetModal(for: window) { done($0 == .alertFirstButtonReturn) } }
                else { done(alert.runModal() == .alertFirstButtonReturn) }
            })
        ProcessTerminator(environment).request(pid: row.pid, name: row.name, start: row.start) { [weak self] name, ok, message in
            if ok { self?.core.engine.refreshProcessesSoon() }
            completion(name, ok, message)
        }
    }

    // MARK: 扫描

    @objc func startScan() {
        guard scanProcess == nil, !maintenanceBusy else { return }
        scanStarted = Date()
        scanMenuItem.isEnabled = false
        scanMenuItem.title = "正在扫描…"
        scanProcess = Backend.shared.run(["scan"], captureErrors: true) { [weak self] result in
            guard let self = self else { return }
            self.scanProcess = nil
            self.scanMenuItem.isEnabled = true
            self.scanMenuItem.title = "立即扫描"
            self.updateFreeSpace()
            self.scanChanged.notify(false)
            if result.status != 0 {
                let alert = NSAlert()
                alert.messageText = "扫描没有完成"
                alert.informativeText = String((String(data: result.output, encoding: .utf8) ?? "").suffix(1500))
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
        if scanProcess == nil {
            scanMenuItem.isEnabled = true
            scanMenuItem.title = "立即扫描"
        }
        scanChanged.notify(scanProcess != nil)
    }

    @objc func openPermission() {
        if guide == nil { guide = PermissionGuide(onScan: { [weak self] in self?.startScan() }) }
        guide?.show()
    }

    @objc func exportReport() {
        // HTML 报告只在需要导出时生成，不在后台定期重建
        Backend.shared.run(["report"]) { result in
            if result.status != 0 {
                let alert = NSAlert()
                alert.messageText = "无法生成报告"
                alert.informativeText = "还没有扫描数据，或 Python 无法启动。"
                alert.runModal()
            }
        }
    }

    @objc func openDataFolder() { NSWorkspace.shared.open(dataDir) }

    // MARK: 登录启动

    var loginItemStatus: (enabled: Bool, requiresApproval: Bool) {
        let status = SMAppService.mainApp.status
        return (status == .enabled, status == .requiresApproval)
    }

    func setLoginItem(_ enabled: Bool) -> String? {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            return nil
        } catch {
            return "无法修改登录启动：\(error.localizedDescription)"
        }
    }

    // MARK: 系统通知

    func requestNotificationPermission(_ completion: @escaping (_ granted: Bool, _ error: String?) -> Void) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            DispatchQueue.main.async { completion(granted, error?.localizedDescription) }
        }
    }

    /// 发不发、内容是什么、按授权状态怎么处理，都由 EventNotification 判断；这里只负责调用系统通知中心。
    private func notify(_ event: PerfEvent) {
        guard Bundle.main.bundleIdentifier != nil, EventNotification.wanted(event, config: core.config) else { return }
        let center = UNUserNotificationCenter.current()
        let deliver = {
            let notice = EventNotification.content(for: event)
            let content = UNMutableNotificationContent()
            content.title = notice.title
            content.body = notice.body
            content.sound = .default
            content.userInfo = notice.userInfo
            center.add(UNNotificationRequest(identifier: notice.identifier, content: content, trigger: nil))
        }
        center.getNotificationSettings { settings in
            let permission: EventNotification.Permission
            switch settings.authorizationStatus {
            case .notDetermined: permission = .notDetermined
            case .authorized, .provisional: permission = .allowed
            default: permission = .denied
            }
            switch EventNotification.action(for: permission) {
            case .deliver: deliver()
            case .askThenDeliver: center.requestAuthorization(options: [.alert, .sound]) { allowed, _ in if allowed { deliver() } }
            case .drop: break
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let appKey = EventNotification.appKey(from: response.notification.request.content.userInfo)
        DispatchQueue.main.async {
            self.pendingNotificationAppKey = appKey
            self.showWindow()
        }
        completionHandler()
    }

    private func deliverPendingNotification() {
        guard let appKey = pendingNotificationAppKey else { return }
        pendingNotificationAppKey = nil
        if appKey.isEmpty { windowController?.showPage("perf") } else { windowController?.showApplication(appKey) }
    }

    // MARK: 主菜单

    private func buildMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 MacPulse", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 MacPulse", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 MacPulse", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let fileItem = NSMenuItem()
        main.addItem(fileItem)
        let fileMenu = NSMenu(title: "文件")
        fileMenu.addItem(withTitle: "立即扫描", action: #selector(startScan), keyEquivalent: "r").target = self
        fileMenu.addItem(withTitle: "导出报告到浏览器", action: #selector(exportReport), keyEquivalent: "").target = self
        fileMenu.addItem(withTitle: "打开数据目录", action: #selector(openDataFolder), keyEquivalent: "").target = self
        fileMenu.addItem(withTitle: "授予完全磁盘访问权限…", action: #selector(openPermission), keyEquivalent: "").target = self
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        // 标准编辑菜单：没有这些菜单项时，⌘V 等快捷键不会传给输入框
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "删除", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        let winItem = NSMenuItem()
        main.addItem(winItem)
        let winMenu = NSMenu(title: "窗口")
        winMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: "显示主窗口", action: #selector(showWindow), keyEquivalent: "1").target = self
        winItem.submenu = winMenu
        NSApp.mainMenu = main
    }

    @objc private func openSettings() { showPage("settings") }
}
