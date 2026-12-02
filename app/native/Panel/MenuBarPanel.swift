// 透明的菜单栏浮动面板：使用公开的 AppKit API，避免 NSPopover 自带的实色背景。

import AppKit

final class MenuBarPanel: NSPanel, NSWindowDelegate {
    private weak var anchor: NSView?
    private var closed = false
    var onClose: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(controller: NSViewController) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: PanelViewController.width, height: 480),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        level = .popUpMenu
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        delegate = self
        contentViewController = controller
    }

    func show(below button: NSView) {
        anchor = button
        resizeContent(height: frame.height)
        makeKeyAndOrderFront(nil)
    }

    /// 每次展开都重新按菜单栏按钮定位，并把底部限制在当前屏幕内。
    func resizeContent(height: CGFloat) {
        guard let anchor = anchor, let window = anchor.window else { return }
        let screen = window.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? window.frame
        let button = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let top = min(button.minY - 6, visible.maxY - 6)
        let available = max(1, top - visible.minY - 6)
        let size = NSSize(width: PanelViewController.width, height: min(max(120, height), available))
        let x = min(max(button.midX - size.width / 2, visible.minX + 6), visible.maxX - size.width - 6)
        let target = NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
        if frame != target { setFrame(target, display: isVisible) }
    }

    override func cancelOperation(_ sender: Any?) { close() }
    override func performClose(_ sender: Any?) { close() }

    override func close() {
        guard !closed else { return }
        closed = true
        super.close()
        let handler = onClose
        onClose = nil
        handler?()
    }

    func windowDidResignKey(_ notification: Notification) {
        // 菜单栏按钮本身负责切换开关，按下时先失焦不能提前关闭，否则松开又会重新打开。
        if let anchor = anchor, let window = anchor.window,
           let event = NSApp.currentEvent, [.leftMouseDown, .rightMouseDown].contains(event.type) {
            let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
            if rect.contains(NSEvent.mouseLocation) { return }
        }
        close()
    }
}

/// 玻璃与内容分开叠放：透明度只作用于材质，读数、图表和按钮不跟着变淡。
final class MenuBarGlassView: NSView {
    private let glass: NSView
    private var transparency = 20.0
    private var accessibilityObserver: NSObjectProtocol?

    override init(frame: NSRect) {
        if #available(macOS 26.0, *) {
            let effect = NSGlassEffectView()
            effect.style = .regular
            effect.tintColor = nil
            effect.cornerRadius = 18
            effect.contentView = NSView()
            glass = effect
        } else {
            let effect = NSVisualEffectView()
            effect.material = .menu
            effect.blendingMode = .behindWindow
            effect.state = .active
            glass = effect
        }
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 18
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        addSubview(glass)
        glass.pin(to: self)
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.updateTransparency() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let observer = accessibilityObserver { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    func setTransparency(_ percent: Double) {
        transparency = percent.isFinite ? min(100, max(0, percent)) : 20
        updateTransparency()
    }

    private func updateTransparency() {
        glass.alphaValue = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1 : CGFloat(1 - transparency / 100)
    }
}
