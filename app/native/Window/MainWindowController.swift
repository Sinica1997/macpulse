// 主窗口：左侧导航 + 右侧页面。窗口按需创建，关闭时连同所有页面和扫描数据一起释放。

import AppKit

struct PageDescriptor {
    let id: String
    let title: String
    let symbol: String
    let color: NSColor
    /// 侧栏里的分类标题；nil 表示不属于任何分类（概览单独列在最上面）。
    let group: String?
    /// 固定在侧栏底部、与各分类分开（设置）。
    var pinnedToBottom = false
}

/// 侧栏的页面，按显示顺序排列；同一分类的页面要相邻。
let appPages: [PageDescriptor] = [
    PageDescriptor(id: "overview", title: "概览", symbol: "gauge.with.dots.needle.33percent", color: NSColor(hex: 0x3d7bfd), group: nil),
    PageDescriptor(id: "perf", title: "性能监控", symbol: "waveform.path.ecg", color: NSColor(hex: 0xe8590c), group: "性能"),
    PageDescriptor(id: "growth", title: "增长排行", symbol: "chart.bar.fill", color: NSColor(hex: 0xff8a3d), group: "存储分析"),
    PageDescriptor(id: "app-growth", title: "应用增长", symbol: "app.badge", color: NSColor(hex: 0xb76d40), group: "存储分析"),
    PageDescriptor(id: "browse", title: "存储感知", symbol: "folder.fill", color: NSColor(hex: 0x6c5ce7), group: "存储分析"),
    PageDescriptor(id: "scan-history", title: "扫描历史", symbol: "clock.arrow.circlepath", color: NSColor(hex: 0x78869d), group: "存储分析"),
    PageDescriptor(id: "cleanup", title: "缓存清理", symbol: "sparkles", color: NSColor(hex: 0x34a853), group: "存储清理"),
    PageDescriptor(id: "ai-tools", title: "AI 工具管理", symbol: "brain", color: NSColor(hex: 0x8064d9), group: "存储清理"),
    PageDescriptor(id: "applications", title: "应用卸载", symbol: "app.badge.checkmark", color: NSColor(hex: 0x007aff), group: "存储清理"),
    PageDescriptor(id: "homebrew", title: "Homebrew", symbol: "shippingbox.fill", color: NSColor(hex: 0xb97828), group: "存储清理"),
    PageDescriptor(id: "large-files", title: "大文件", symbol: "doc.fill", color: NSColor(hex: 0x5a83a6), group: "存储清理"),
    PageDescriptor(id: "cleanup-history", title: "清理历史", symbol: "clock.arrow.circlepath", color: NSColor(hex: 0x8e6bbf), group: "存储清理"),
    PageDescriptor(id: "settings", title: "设置", symbol: "gearshape.fill", color: NSColor(hex: 0x7f8fa6), group: nil, pinnedToBottom: true),
]

/// 页面基类。页面只在显示期间订阅数据；隐藏后不做任何周期性工作。
class PageViewController: NSViewController {
    weak var windowController: MainWindowController?
    var core: AppCore { AppCore.shared }
    var appDelegate: AppDelegate? { windowController?.appDelegate }
    var report: ReportStore? { windowController?.report }
    /// 对比时段的选择（概览、增长排行、存储感知共用）。
    var periods: PeriodSelection? { windowController?.periods }
    private(set) var isCurrent = false

    // 页面由 PageFactory 按类名创建，所以无参初始化必须是 required。
    required init() { super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        view = root
    }

    /// 成为当前页面（或窗口重新可见）。
    func pageDidShow() { isCurrent = true }
    /// 切换到其他页面，或窗口被遮挡 / 最小化。
    func pageDidHide() { isCurrent = false }
    /// 扫描数据已重新载入。
    func reportDidChange() {}
    /// 当前页面需要的采样强度；默认不需要实时数据。
    var attention: Attention { Attention() }
    /// 跳到页面内的某个位置（分栏名、路径等，含义由各页面决定）。
    func route(_ target: String) {}

    var aiScope: String { "storage" }

    /// 文件列表与删除、AI 分析需要的环境。
    var fileContext: FileContext {
        var context = FileContext()
        context.aiScope = aiScope
        if let data = report?.data {
            context.roots = data.roots
            context.protectedOwn = data.protectedOwn
            context.scanTime = data.latest.ts
        }
        context.window = view.window
        if let title = title { context.source = title }
        context.openAISettings = { [weak self] in self?.windowController?.showPage("settings", route: "ai") }
        context.navigate = { [weak self] path in self?.windowController?.showPage("browse", route: path) }
        return context
    }

    func toast(_ text: String, seconds: TimeInterval = 1.8) { ToastView.show(text, in: view.window?.contentView, seconds: seconds) }
}

/// 侧栏：品牌、导航、底部的可用空间。
final class SidebarView: BoxView {
    private var buttons: [String: SidebarItem] = [:]
    private let freeValue = Label("—", size: 20, weight: .semibold, digits: true)
    private let freeMeter = MeterView(height: 6)
    private let freeNote = Label("", size: 11.5, color: Theme.muted)
    private let scanNote = Label("", size: 11.5, color: Theme.muted)
    private let updateItem = SidebarUpdateItem()
    var onSelect: ((String) -> Void)?
    var onUpdate: (() -> Void)?

    /// 侧栏的应用图标：直接读取应用包里的图标文件。NSApp.applicationIconImage 会同步等待系统图标服务（IconServices）
    /// 回复，在没有图形会话的环境（例如 CI 上的界面测试）里会一直等下去；没有应用包时（测试、开发运行）用系统符号代替。
    static func brandIcon() -> NSImage {
        if let file = Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
           let url = Bundle.main.url(forResource: (file as NSString).deletingPathExtension, withExtension: "icns"),
           let image = NSImage(contentsOf: url) { return image }
        if Bundle.main.bundleIdentifier != nil, let image = NSApp.applicationIconImage { return image }
        return NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "MacPulse") ?? NSImage()
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        fill = Theme.sidebar
        let icon = NSImageView(image: SidebarView.brandIcon())
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.constrain(width: 30, height: 30)
        let names = VStack(spacing: 0)
        names.add(Label("MacPulse", size: 15, weight: .bold), fill: false).add(Label("存储增长监控与清理", size: 12, color: Theme.ink2), fill: false)
        let brand = HStack(spacing: 10, insets: NSEdgeInsets(top: 2, left: 8, bottom: 6, right: 8))
        brand.add(icon).add(names)
        // 按分类排列：概览单独在最上面，其余每个分类一个标题；设置固定在底部，和各分类分开
        let nav = VStack(spacing: 2)
        let bottom = VStack(spacing: 2)
        updateItem.onClick = { [weak self] in self?.onUpdate?() }
        updateItem.isHidden = true
        var previousGroup: String?
        for page in appPages {
            let item = SidebarItem(page) { [weak self] in self?.onSelect?(page.id) }
            buttons[page.id] = item
            if page.pinnedToBottom {
                bottom.add(item)
                continue
            }
            if let group = page.group, group != previousGroup {
                let caption = Label(group, size: 11, weight: .semibold, color: Theme.muted)
                let row = HStack(insets: NSEdgeInsets(top: 12, left: 10, bottom: 2, right: 10))
                row.add(caption)
                // 不随侧栏变高而拉伸：多出的高度都交给把“设置”推到底部的空白，标题始终紧贴下面这一组
                row.setHuggingPriority(.required, for: .vertical)
                nav.add(row)
            }
            previousGroup = page.group
            nav.add(item)
        }
        // 设置下方的下载图标：有新版本时出现，点一下即可确认更新（与 Codex 的更新按钮相同的用法）
        bottom.add(updateItem)
        let foot = VStack(spacing: 4, insets: NSEdgeInsets(top: 12, left: 10, bottom: 2, right: 10))
        foot.add(Label("可用空间", size: 12, color: Theme.ink2), fill: false).add(freeValue, fill: false, spacingAfter: 8)
        foot.add(freeMeter, spacingAfter: 6).add(freeNote, fill: false).add(scanNote, fill: false)
        let stack = VStack(spacing: 14, insets: NSEdgeInsets(top: 14, left: 12, bottom: 16, right: 12))
        // 导航随窗口高度滚动，新增页面不会把设置和空间摘要挤出窗口。
        let navigationScroll = NSScrollView()
        navigationScroll.translatesAutoresizingMaskIntoConstraints = false
        navigationScroll.drawsBackground = false
        navigationScroll.hasVerticalScroller = true
        navigationScroll.autohidesScrollers = true
        navigationScroll.scrollerStyle = .overlay
        let navigationDocument = FlippedView()
        navigationDocument.translatesAutoresizingMaskIntoConstraints = false
        navigationScroll.documentView = navigationDocument
        navigationDocument.addSubview(nav)
        nav.pin(to: navigationDocument)
        let preferredHeight = navigationScroll.heightAnchor.constraint(equalTo: nav.heightAnchor)
        preferredHeight.priority = .init(490)
        NSLayoutConstraint.activate([
            navigationDocument.topAnchor.constraint(equalTo: navigationScroll.contentView.topAnchor),
            navigationDocument.leadingAnchor.constraint(equalTo: navigationScroll.contentView.leadingAnchor),
            navigationDocument.widthAnchor.constraint(equalTo: navigationScroll.contentView.widthAnchor),
            navigationScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 44), preferredHeight,
        ])
        stack.add(brand).add(navigationScroll)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .vertical)
        stack.add(spacer).add(bottom).add(Divider()).add(foot)
        addSubview(stack)
        stack.pin(to: self)
        let line = Divider()
        addSubview(line)
        line.removeConstraints(line.constraints)
        NSLayoutConstraint.activate([line.trailingAnchor.constraint(equalTo: trailingAnchor), line.topAnchor.constraint(equalTo: topAnchor),
                                     line.bottomAnchor.constraint(equalTo: bottomAnchor), line.widthAnchor.constraint(equalToConstant: 1)])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func select(_ id: String) {
        for (key, item) in buttons { item.isActive = key == id }
    }

    func setBadge(_ id: String, _ text: String?, tip: String = "") { buttons[id]?.setBadge(text, tip: tip) }
    func setWarning(_ id: String, _ tip: String?) { buttons[id]?.setWarning(tip) }

    func showUpdate(_ updater: AppUpdater) {
        updateItem.isHidden = !(updater.showIndicator || [.downloading, .installing].contains(updater.phase))
        updateItem.show(updater)
    }

    func updateFoot(alertFree: Double, scanText: String) {
        guard let space = diskSpace() else { return }
        let used = (space.total - space.free) / space.total
        freeValue.set(formatBytes(space.free))
        freeMeter.fraction = used
        freeMeter.color = space.free < alertFree ? Theme.critical : space.free < alertFree * 2 ? Theme.warning : Theme.accent
        freeNote.set("共 \(formatBytes(space.total)) · 已用 \(Int((used * 100).rounded()))%")
        scanNote.set(scanText)
    }
}

/// 侧栏更新图标。使用与其他导航项相同的柔和色块，避免更新入口抢占视觉焦点。
final class UpdateIndicatorButton: NSButton {
    static let size: CGFloat = 22

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        title = ""
        constrain(width: Self.size, height: Self.size)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6)
        Theme.alpha(Theme.accent, isHighlighted ? 0.22 : 0.14).setFill()
        shape.fill()
        let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [Theme.accent]))
        if let image = NSImage(systemSymbolName: "arrow.down", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
            let size = image.size
            image.draw(in: NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                                  width: size.width, height: size.height))
        }
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill() }
    override var focusRingMaskBounds: NSRect { bounds }
}

/// 侧栏“设置”下方的更新入口：只在有新版本、正在下载或等待重启时出现。
/// 整行可点（悬停高亮与上面的“设置”一致），点一下弹出“现在更新 MacPulse？”确认。
final class SidebarUpdateItem: BoxView {
    let icon = UpdateIndicatorButton()
    private let label = Label("", size: 13, weight: .medium, lines: 2)
    private let spinner = NSProgressIndicator()
    var onClick: (() -> Void)?
    private var hovering = false { didSet { fill = hovering ? Theme.hover : nil } }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        radius = 8
        icon.target = self
        icon.action = #selector(clicked)
        label.lineBreakMode = .byWordWrapping
        label.cell?.truncatesLastVisibleLine = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.constrain(width: 14, height: 14)
        let row = HStack(spacing: 10)
        row.add(icon).add(label).addSpacer().add(spinner)
        addSubview(row)
        row.pin(to: self, insets: NSEdgeInsets(top: 6, left: 9, bottom: 6, right: 9))
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(clicked)))
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func clicked() { onClick?() }
    /// 鼠标点击全部交给整行的手势（图标按钮不单独接收，避免一次点击触发两次）；键盘与辅助功能仍可直接按图标。
    override func hitTest(_ point: NSPoint) -> NSView? { !isHidden && bounds.contains(point) ? self : nil }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }

    var title: String { label.stringValue }

    func show(_ updater: AppUpdater) {
        let version = updater.release?.version ?? ""
        let busy = [.downloading, .installing].contains(updater.phase)
        label.set(UpdatePrompt.title(for: updater))
        label.textColor = updater.phase == .failed ? Theme.warning : Theme.ink
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        let tip: String
        switch updater.phase {
        case .downloading: tip = "正在下载并校验 MacPulse \(version)，点击查看进度"
        case .installing: tip = "正在准备重启以安装 MacPulse \(version)"
        case .ready: tip = "MacPulse \(version) 已下载，点击重启并完成更新"
        case .failed: tip = updater.message.isEmpty ? "更新失败，点击重试" : updater.message
        default: tip = "MacPulse \(version) 已发布，点击下载并更新"
        }
        toolTip = tip
        icon.toolTip = tip
        setAccessibilityLabel(tip)
    }
}

final class SidebarItem: BoxView {
    private let label: Label
    private let iconBox: BoxView
    private let icon: NSImageView
    private let color: NSColor
    private let badge = Pill("")
    private let warning = BoxView(fill: Theme.warning, radius: 4)
    private let action: () -> Void
    private var hovering = false { didSet { refresh() } }
    var isActive = false { didSet { refresh() } }

    init(_ page: PageDescriptor, action: @escaping () -> Void) {
        self.action = action
        color = page.color
        label = Label(page.title, size: 13.5)
        iconBox = BoxView(fill: Theme.alpha(page.color, 0.14), radius: 6)
        icon = NSImageView(image: .symbol(page.symbol, size: 11, weight: .semibold))
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        radius = 8
        icon.contentTintColor = page.color
        iconBox.constrain(width: 22, height: 22)
        iconBox.addSubview(icon)
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([icon.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor), icon.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor)])
        badge.isHidden = true
        warning.constrain(width: 8, height: 8)
        warning.isHidden = true
        let row = HStack(spacing: 10)
        row.add(iconBox).add(label).addSpacer().add(badge).add(warning)
        addSubview(row)
        row.pin(to: self, insets: NSEdgeInsets(top: 6, left: 9, bottom: 6, right: 9))
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(clicked)))
        setAccessibilityRole(.button)
        setAccessibilityLabel(page.title)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func clicked() { action() }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    /// 当前页：整行高亮，图标填满本页的颜色、图形变白；其余：淡色底、彩色图形（与旧版网页界面相同）。
    private func refresh() {
        fill = isActive ? Theme.highlight : hovering ? Theme.hover : nil
        label.font = Theme.font(13.5, isActive ? .semibold : .regular)
        iconBox.fill = isActive ? color : Theme.alpha(color, 0.14)
        icon.contentTintColor = isActive ? .white : color
    }

    func setBadge(_ text: String?, tip: String) {
        badge.isHidden = text == nil
        if let text = text { badge.label.set(text) }
        badge.toolTip = tip
    }

    func setWarning(_ tip: String?) {
        warning.isHidden = tip == nil
        warning.toolTip = tip
    }
}

final class MainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    weak var appDelegate: AppDelegate?
    var onClose: (() -> Void)?
    let report = ReportStore()
    let periods = PeriodSelection()
    private let sidebar = SidebarView()
    private let container = NSView()
    private var pages: [String: PageViewController] = [:]
    private(set) var currentPage = ""
    var currentPageController: PageViewController? { pages[currentPage] }
    private var subscriptions: [Subscription] = []
    private var scanTimer: Timer?
    private var visible = true
    /// 用户正在看窗口：本程序在前台，或鼠标在窗口上。都不是时实时页面按后台节奏采样（Attention.passive）。
    private var interactive = true
    private var mouseInside = false
    private var passiveWork: DispatchWorkItem?
    private var activationObservers: [NSObjectProtocol] = []
    private let usageCard = UsageCard()
    private var usageSubscription: Subscription?
    private var reportWatcher: DirectoryWatcher?
    private var reportRequested = false

    private let scanID = NSToolbarItem.Identifier("scan"), refreshID = NSToolbarItem.Identifier("refresh")
    private let folderID = NSToolbarItem.Identifier("folder")
    private let usageID = NSToolbarItem.Identifier("usage")
    private var scanItem: NSToolbarItem?

    init(delegate: AppDelegate) {
        appDelegate = delegate
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 860),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        super.init(window: window)
        window.title = "MacPulse"
        window.subtitle = ""
        window.minSize = NSSize(width: 820, height: 520)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.backgroundColor = Theme.page
        window.setFrameAutosaveName("MacPulseMain")
        if !window.setFrameUsingName("MacPulseMain") { window.center() }

        // 窗口背景：透出桌面的毛玻璃；内容区盖一层半透明的页面底色，卡片仍是实色
        let root = NSVisualEffectView()
        root.material = .underWindowBackground
        root.blendingMode = .behindWindow
        root.state = .followsWindowActiveState
        let pageBacking = BoxView(fill: Theme.pageGlass)
        container.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(pageBacking)
        root.addSubview(container)
        let sidebarHost: NSView
        if #available(macOS 26.0, *) {
            // 侧栏是悬浮在背景上的玻璃面板
            let glass = NSGlassEffectView()
            glass.cornerRadius = 16
            glass.style = .regular
            let holder = NSView()
            holder.autoresizingMask = [.width, .height]
            holder.addSubview(sidebar)
            sidebar.pin(to: holder)
            sidebar.fill = nil
            glass.contentView = holder
            sidebarHost = glass
        } else {
            sidebarHost = sidebar
        }
        sidebarHost.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sidebarHost)
        let inset: CGFloat = sidebarHost === sidebar ? 0 : 8
        NSLayoutConstraint.activate([
            sidebarHost.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: inset),
            sidebarHost.topAnchor.constraint(equalTo: root.topAnchor, constant: inset),
            sidebarHost.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -inset),
            sidebarHost.widthAnchor.constraint(equalToConstant: 216),
            container.leadingAnchor.constraint(equalTo: sidebarHost.trailingAnchor, constant: inset / 2),
            container.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            container.topAnchor.constraint(equalTo: root.topAnchor), container.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            pageBacking.leadingAnchor.constraint(equalTo: container.leadingAnchor), pageBacking.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            pageBacking.topAnchor.constraint(equalTo: container.topAnchor), pageBacking.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        window.contentView = root
        root.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        activationObservers = [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.interactionChanged() }
        }
        // 窗口显示后按当时状态判断一次（例如不经激活打开的窗口），之后随前台切换与鼠标进出更新
        DispatchQueue.main.async { [weak self] in self?.interactionChanged() }
        sidebar.onSelect = { [weak self] id in self?.showPage(id) }
        sidebar.onUpdate = { [weak self] in self?.promptUpdate() }
        sidebar.showUpdate(delegate.updater)
        subscriptions.append(delegate.updater.changed.add { [weak self, weak delegate] in
            if let updater = delegate?.updater { self?.sidebar.showUpdate(updater) }
        })

        let toolbar = NSToolbar(identifier: "MacPulseToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        usageCard.onOpen = { [weak self] in self?.showMetric("usage") }

        subscriptions.append(delegate.scanChanged.add { [weak self] scanning in self?.scanStateChanged(scanning) })
        subscriptions.append(report.changed.add { [weak self] in self?.reportChanged() })
        subscriptions.append(AppCore.shared.configChanged.add { [weak self] _ in
            self?.updateChrome()
            self?.updateBadges()
        })
        subscriptions.append(periods.changed.add { [weak self] in self?.updateBadges() })
        usageSubscription = AppCore.shared.samples.add { [weak self] sample in self?.updateUsage(sample) }
        // 后台扫描更新了数据：窗口打开期间自动载入，没有轮询
        reportWatcher = DirectoryWatcher(url: cacheDir, debounce: 0.6) { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.reportRequested else { return }
                self.report.reloadIfChanged()
            }
        }
        let saved = UserDefaults.standard.string(forKey: "MacPulsePage") ?? "overview"
        showPage(appPages.contains { $0.id == saved } ? saved : "overview")
        updateChrome()
        scanStateChanged(delegate.scanProcess != nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: 页面

    private func makePage(_ id: String) -> PageViewController {
        let page = PageFactory.make(id)
        page.windowController = self
        return page
    }

    /// 切换页面；`id` 为 nil 时保持当前页面。
    func showPage(_ id: String?) {
        guard let id = id, appPages.contains(where: { $0.id == id }) else { return }
        if id == currentPage { return }
        // 性能监控、设置和应用卸载不依赖扫描报告，直接打开时省去整份报告和自定义时段查询。
        if !reportRequested, !["perf", "settings", "applications", "homebrew", "app-growth", "scan-history", "ai-tools"].contains(id) {
            reportRequested = true
            report.load()
            periods.loadCustomIfNeeded()
        }
        pages[currentPage]?.pageDidHide()
        pages[currentPage]?.view.removeFromSuperview()
        let page = pages[id] ?? makePage(id)
        pages[id] = page
        currentPage = id
        UserDefaults.standard.set(id, forKey: "MacPulsePage")
        container.addSubview(page.view)
        page.view.pin(to: container)
        sidebar.select(id)
        if visible { page.pageDidShow() }
        syncAttention()
    }

    /// 切换页面并定位到页面内的某个位置（例如设置里的“AI 模型”分栏、存储感知里的某个路径）。
    func showPage(_ id: String, route: String) {
        showPage(id)
        pages[id]?.route(route)
    }

    /// 侧栏下载图标、状态栏菜单共用：有新版本时直接弹出更新确认；下载中、失败时打开软件更新页查看进度和原因。
    func promptUpdate() {
        guard let updater = appDelegate?.updater else { return }
        switch updater.phase {
        case .available, .ready:
            // 确认更新后进入更新页：下载进度条显示在那里
            UpdatePrompt.confirm(updater, window: window, details: { [weak self] in self?.showPage("settings", route: "about") },
                                 started: { [weak self] in self?.showPage("settings", route: "about") })
        default:
            showPage("settings", route: "about")
        }
    }

    func page<T: PageViewController>(_ id: String, as type: T.Type) -> T? {
        showPage(id)
        return pages[id] as? T
    }

    /// 从面板或通知跳转到性能监控中的某一项。
    func showMetric(_ key: String) {
        showPage("perf")
        (pages["perf"] as? PerformanceNavigating)?.showMetric(key)
    }

    func showApplication(_ appKey: String) {
        showPage("perf")
        (pages["perf"] as? PerformanceNavigating)?.showApplication(appKey)
    }

    func syncAttention() {
        var attention = visible ? (pages[currentPage]?.attention ?? Attention()) : Attention()
        attention.passive = !interactive
        attention.panelOpen = AppCore.shared.attention.panelOpen
        attention.panelModules = AppCore.shared.attention.panelModules
        AppCore.shared.attention = attention
    }

    // MARK: 窗口状态

    override func mouseEntered(with event: NSEvent) { mouseInside = true; interactionChanged() }
    override func mouseExited(with event: NSEvent) { mouseInside = false; interactionChanged() }

    /// 回到窗口（本程序到前台或鼠标移入）立即恢复实时采样；离开 5 秒后才放慢，鼠标掠过窗口边缘时不来回切换。
    private func interactionChanged() {
        passiveWork?.cancel()
        passiveWork = nil
        if NSApp.isActive || mouseInside {
            guard !interactive else { return }
            interactive = true
            syncAttention()
        } else if interactive {
            let work = DispatchWorkItem { [weak self] in
                guard let self, !(NSApp.isActive || self.mouseInside) else { return }
                self.interactive = false
                self.syncAttention()
            }
            passiveWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) { visibilityChanged() }
    func windowDidMiniaturize(_ notification: Notification) { visibilityChanged() }
    func windowDidDeminiaturize(_ notification: Notification) { visibilityChanged() }

    /// 被完全遮挡或最小化时停止实时刷新，等同于页面隐藏。
    private func visibilityChanged() {
        guard let window = window else { return }
        let now = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        guard now != visible else { return }
        visible = now
        if now { pages[currentPage]?.pageDidShow() } else { pages[currentPage]?.pageDidHide() }
        syncAttention()
    }

    func windowWillClose(_ notification: Notification) {
        passiveWork?.cancel()
        activationObservers.forEach { NotificationCenter.default.removeObserver($0) }
        activationObservers = []
        pages[currentPage]?.pageDidHide()
        scanTimer?.invalidate()
        subscriptions.removeAll()
        usageSubscription = nil
        reportWatcher = nil
        pages.removeAll()
        onClose?()
    }

    // MARK: 状态文字与侧栏

    private func scanStateChanged(_ scanning: Bool) {
        scanItem?.isEnabled = !scanning
        scanTimer?.invalidate()
        scanTimer = nil
        if scanning {
            scanTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.updateChrome() }
        } else {
            if reportRequested { report.reloadIfChanged() }
        }
        updateChrome()
    }

    private func reportChanged() {
        if let data = report.data {
            AIAdvisor.shared.seed(configured: data.ai["configured"] as? Bool == true, cache: data.ai["cache"] as? [String: Any] ?? [:])
            DeletedRegistry.shared.prune(before: data.latest.ts)
        }
        periods.invalidate()
        updateChrome()
        updateBadges()
        for page in pages.values { page.reportDidChange() }
    }

    func updateChrome() {
        guard let window = window else { return }
        var text = reportRequested ? "还没有扫描数据" : "系统状态与空间管理"
        if let delegate = appDelegate, delegate.scanProcess != nil {
            text = "正在扫描…（已进行 \(Int(Date().timeIntervalSince(delegate.scanStarted))) 秒）"
        } else if let generated = report.data?.generated {
            text = "数据更新于 " + formatDateTime(generated)
        }
        if window.subtitle != text { window.subtitle = text }
        let data = report.data
        sidebar.updateFoot(alertFree: AppCore.shared.alertFreeBytes,
                           scanText: (data?.scanCount ?? 0) > 0 ? "最近扫描 " + formatDateTime(data!.latest.ts) : "暂无扫描记录")
        sidebar.setWarning("overview", data?.limited == true ? "缺少完全磁盘访问权限" : nil)
    }

    /// 侧栏的角标。只在扫描数据、时间范围或筛选条件变化时重算（不随每秒的状态刷新）。
    func updateBadges() {
        let data = report.data
        sidebar.setBadge("cleanup", data.flatMap { $0.hintsTotalBytes > 0 ? formatBytes($0.hintsTotalBytes) : nil }, tip: "可清理项目占用（已去重）")
        let growth = data.flatMap { GrowthRanking.badgeBytes(data: $0, periods: periods, config: AppCore.shared.config) }
        sidebar.setBadge("growth", growth.map { formatBytes($0) }, tip: "增长项目当前占用")
    }

    private func updateUsage(_ sample: Sample) {
        guard let usage = sample.selfUsage else { return }
        if let page = pages[currentPage] as? PerformancePage {
            page.performWhenIdle(key: "window-usage") { [weak self] in self?.showUsage(usage) }
        } else {
            showUsage(usage)
        }
    }

    private func showUsage(_ usage: SelfUsage) {
        let cpu = usage.cpu.map { $0 < 9.95 ? String(format: "%.1f%%", $0) : String(format: "%.0f%%", $0) }
        usageCard.show(cpu: cpu, mem: formatBytes(usage.memory))
        var tip = ["MacPulse 当前占用（CPU：整机全部核心占满为 100%；内存：实际占用）"]
        for part in usage.parts { tip.append("\(part.name)：CPU \(String(format: "%.1f%%", part.cpu)) · 内存 \(formatBytes(part.memory))") }
        usageCard.toolTip = tip.joined(separator: "\n") + "\n点击查看 MacPulse 程序占用历史"
    }

    // MARK: 工具栏

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, scanID, refreshID, folderID, .space, usageID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        func button(_ label: String, _ symbol: String, _ action: Selector, _ tip: String) {
            item.label = label
            item.paletteLabel = label
            item.toolTip = tip
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            item.target = self
            item.action = action
            item.isBordered = true
        }
        switch id {
        case scanID:
            button("立即扫描", "arrow.triangle.2.circlepath", #selector(scan), "重新统计各目录的大小")
            scanItem = item
            item.isEnabled = appDelegate?.scanProcess == nil
        case refreshID: button("刷新", "arrow.clockwise", #selector(refresh), "重新载入扫描数据")
        case folderID: button("数据目录", "folder", #selector(openFolder), "在 Finder 中打开 MacPulse 的应用支持目录")
        case usageID:
            item.view = usageCard
            item.label = "程序占用"
            item.paletteLabel = "MacPulse 程序占用"
        default: return nil
        }
        return item
    }

    @objc private func scan() { appDelegate?.startScan() }
    @objc private func refresh() {
        if currentPage == "scan-history" {
            pages[currentPage]?.route("refresh")
            return
        }
        reportRequested = true
        report.load(force: true)
    }
    @objc private func openFolder() { appDelegate?.openDataFolder() }
}

/// 性能监控页支持的跳转。
protocol PerformanceNavigating: AnyObject {
    func showMetric(_ key: String)
    func showApplication(_ appKey: String)
}

/// 工具栏右上角的“当前程序占用”小卡片：标题在上，CPU 和内存在下。
/// macOS 26 上用系统玻璃材质，与工具栏按钮的底座一致；更早的系统用浅色圆角底。
final class UsageCard: NSView {
    let title = NSTextField(labelWithString: "当前程序占用")
    let value = NSTextField(labelWithString: "CPU –  内存 –")
    private let content = NSView()
    var onOpen: (() -> Void)?
    private let openButton = NSButton(title: "", target: nil, action: nil)

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 188, height: 36))
        title.font = .systemFont(ofSize: 10, weight: .medium)
        title.textColor = .secondaryLabelColor
        value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        value.textColor = .secondaryLabelColor
        value.lineBreakMode = .byClipping
        let stack = NSStackView(views: [title, value])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        content.autoresizingMask = [.width, .height]
        let host: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = 18
            glass.contentView = content
            host = glass
        } else {
            content.wantsLayer = true
            content.layer?.cornerRadius = 10
            host = content
        }
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor), host.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.topAnchor.constraint(equalTo: topAnchor), host.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: 188), heightAnchor.constraint(equalToConstant: 36),
        ])
        openButton.isBordered = false
        openButton.target = self
        openButton.action = #selector(openDetails)
        openButton.setAccessibilityLabel("打开 MacPulse 程序占用")
        openButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(openButton)
        NSLayoutConstraint.activate([
            openButton.leadingAnchor.constraint(equalTo: leadingAnchor), openButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            openButton.topAnchor.constraint(equalTo: topAnchor), openButton.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func openDetails() { onOpen?() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if #available(macOS 26.0, *) { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            content.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.12).cgColor
        }
    }

    private var shown = ""

    func show(cpu: String?, mem: String) {
        let signature = "\(cpu ?? "–")|\(mem)"
        guard signature != shown else { return }
        shown = signature
        openButton.setAccessibilityLabel("MacPulse 程序占用，CPU \(cpu ?? "未知")，内存 \(mem)。点击查看历史。")
        let dim: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.secondaryLabelColor, .font: value.font!]
        let strong: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.labelColor,
                                                     .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)]
        let text = NSMutableAttributedString(string: "CPU ", attributes: dim)
        text.append(NSAttributedString(string: cpu ?? "–", attributes: strong))
        text.append(NSAttributedString(string: "  内存 ", attributes: dim))
        text.append(NSAttributedString(string: mem, attributes: strong))
        value.attributedStringValue = text
    }
}
