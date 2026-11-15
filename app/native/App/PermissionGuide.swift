// 完全磁盘访问权限的授权引导（原生窗口，自旧版界面原样迁入）。

import AppKit

let fdaURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

/// 可以直接拖进“系统设置 → 完全磁盘访问权限”列表的 App 图标
final class DragAppView: NSView, NSDraggingSource {
    let url: URL
    let icon: NSImage

    init(url: URL) {
        self.url = url
        icon = NSWorkspace.shared.icon(forFile: url.path)
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: 108))
        toolTip = "把这个图标拖进系统设置的「完全磁盘访问权限」列表"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { NSSize(width: 220, height: 108) }
    private var iconRect: NSRect { NSRect(x: (bounds.width - 64) / 2, y: 32, width: 64, height: 64) }

    override func draw(_ dirtyRect: NSRect) {
        let box = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 12, yRadius: 12)
        NSColor.controlAccentColor.withAlphaComponent(0.07).setFill()
        box.fill()
        box.setLineDash([5, 4], count: 2, phase: 0)
        box.lineWidth = 1.5
        NSColor.controlAccentColor.withAlphaComponent(0.55).setStroke()
        box.stroke()
        icon.draw(in: iconRect)
        let label = "拖动我 · MacPulse" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .medium),
                                                    .foregroundColor: NSColor.secondaryLabelColor]
        let size = label.size(withAttributes: attrs)
        label.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: 11), withAttributes: attrs)
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    override func mouseDown(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(iconRect, contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

/// 授权引导窗口：打开系统设置、拖入图标，并自动检测授权是否生效
final class PermissionGuide: NSObject, NSWindowDelegate {
    let window: NSWindow
    let statusLabel = NSTextField(labelWithString: "")
    let spinner = NSProgressIndicator()
    let primary = NSButton(title: "打开系统设置", target: nil, action: nil)
    var timer: Timer?
    var granted = false
    let onScan: () -> Void

    init(onScan: @escaping () -> Void) {
        self.onScan = onScan
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 480),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "完全磁盘访问权限"
        window.isReleasedWhenClosed = false
        window.delegate = self

        let width: CGFloat = 472
        func wrapping(_ text: String, size: CGFloat = 13, color: NSColor = .labelColor) -> NSTextField {
            let f = NSTextField(wrappingLabelWithString: text)
            f.font = .systemFont(ofSize: size)
            f.textColor = color
            f.isSelectable = false
            f.preferredMaxLayoutWidth = width
            f.widthAnchor.constraint(equalToConstant: width).isActive = true
            return f
        }
        let title = NSTextField(labelWithString: "让 MacPulse 统计所有文件夹")
        title.font = .systemFont(ofSize: 18, weight: .semibold)
        let body = wrapping("邮件、信息、Safari、废纸篓等位置受 macOS 保护，需要「完全磁盘访问权限」才能统计它们占用的空间。"
                            + "MacPulse 只读取文件大小，不读取文件内容，也不会修改或删除任何文件。",
                            color: .secondaryLabelColor)
        let steps = wrapping("1. 点下面的「打开系统设置」\n"
                             + "2. 把下方的 MacPulse 图标拖进系统设置右侧的列表\n"
                             + "    （也可以点列表下方的 +，在「应用程序」里选择 MacPulse）\n"
                             + "3. 确认 MacPulse 旁边的开关已打开")
        let note = wrapping("如果列表里已经有 MacPulse，开关也开着，这里却一直没有变化：选中它点 − 删除，再重新拖入一次。",
                            size: 12, color: .tertiaryLabelColor)

        let drag = DragAppView(url: Bundle.main.bundleURL)
        let dragRow = NSStackView(views: [drag])
        dragRow.widthAnchor.constraint(equalToConstant: width).isActive = true
        dragRow.alignment = .centerY
        dragRow.distribution = .gravityAreas

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        statusLabel.font = .systemFont(ofSize: 13, weight: .medium)
        let statusRow = NSStackView(views: [spinner, statusLabel])
        statusRow.spacing = 8

        let later = NSButton(title: "稍后", target: self, action: #selector(closeWindow))
        later.keyEquivalent = "\u{1b}"
        primary.target = self
        primary.action = #selector(primaryClicked)
        primary.keyEquivalent = "\r"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [spacer, later, primary])
        buttons.widthAnchor.constraint(equalToConstant: width).isActive = true

        let stack = NSStackView(views: [title, body, steps, dragRow, note, statusRow, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.setCustomSpacing(6, after: title)
        stack.setCustomSpacing(18, after: note)
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 20, right: 24)
        window.contentView = stack
        window.center()
    }

    func show() {
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        timer?.invalidate()
        if !granted {
            timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.refresh() }
        }
    }

    func refresh() {
        granted = hasFullDiskAccess()
        if granted {
            timer?.invalidate()
            spinner.stopAnimation(nil)
            statusLabel.stringValue = "✅ 已获得完全磁盘访问权限，可以开始完整扫描了"
            statusLabel.textColor = .systemGreen
            primary.title = "立即扫描"
        } else {
            spinner.startAnimation(nil)
            statusLabel.stringValue = "正在等待授权…授权后这里会自动更新"
            statusLabel.textColor = .secondaryLabelColor
            primary.title = "打开系统设置"
        }
    }

    @objc func primaryClicked() {
        if granted {
            window.close()
            onScan()
        } else {
            NSWorkspace.shared.open(fdaURL)
        }
    }

    @objc func closeWindow() { window.close() }

    func windowWillClose(_ note: Notification) { timer?.invalidate() }
}
