// 设置类型入口共用的小窗口；关闭主窗口时一并释放。
import AppKit

final class SettingsDetailWindow: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private let tab: SettingsFormTab
    private let scroll = PageScrollView()
    private weak var parent: NSWindow?
    private var subscription: Subscription?
    private var parentClosed: NSObjectProtocol?
    private var onClose: (() -> Void)?

    init(title: String, tab: SettingsFormTab, page: SettingsPage, onClose: @escaping () -> Void) {
        self.tab = tab
        self.onClose = onClose
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 520),
                        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        super.init()
        panel.title = title
        panel.backgroundColor = Theme.page
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.minSize = NSSize(width: 560, height: 300)
        tab.page = page
        tab.buildIfNeeded()
        scroll.stack.add(tab.stack)
        panel.contentView = scroll
        subscription = AppCore.shared.configChanged.add { [weak self] _ in self?.tab.configChanged() }
    }

    func present(in window: NSWindow) {
        parent = window
        let available = window.screen?.visibleFrame ?? window.frame
        let width = min(620, available.width - 40)
        panel.setContentSize(NSSize(width: width, height: 620))
        panel.contentView?.layoutSubtreeIfNeeded()
        let contentHeight = scroll.documentView?.fittingSize.height ?? 520
        panel.setContentSize(NSSize(width: width, height: min(max(260, contentHeight), min(720, available.height - 100))))
        panel.setFrameOrigin(NSPoint(x: window.frame.midX - panel.frame.width / 2,
                                     y: max(available.minY + 20, window.frame.midY - panel.frame.height / 2)))
        window.addChildWindow(panel, ordered: .above)
        parentClosed = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in self?.close() }
        panel.makeKeyAndOrderFront(nil)
        tab.tabDidShow()
    }

    func close() {
        panel.makeFirstResponder(nil)
        panel.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // 红色关闭按钮不会保证结束字段编辑；先提交最后一个输入框。
        sender.makeFirstResponder(nil)
    }

    func windowWillClose(_ notification: Notification) {
        panel.makeFirstResponder(nil)
        tab.tabDidHide()
        parent?.removeChildWindow(panel)
        subscription = nil
        if let observer = parentClosed { NotificationCenter.default.removeObserver(observer) }
        parentClosed = nil
        let completion = onClose
        onClose = nil
        completion?()
    }

    deinit {
        if let observer = parentClosed { NotificationCenter.default.removeObserver(observer) }
    }
}
