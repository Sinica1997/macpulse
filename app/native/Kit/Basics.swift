// 界面基础组件：文字、堆叠布局、卡片、按钮与选择控件。
// 颜色都来自 Theme 的动态色；带图层的视图在外观切换时重新取色。

import AppKit

class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 只在内容变化时才改写，避免每秒刷新时触发不必要的重绘。
final class Label: NSTextField {
    convenience init(_ text: String = "", size: CGFloat = 13, weight: NSFont.Weight = .regular,
                     color: NSColor = Theme.ink, digits: Bool = false, lines: Int = 1) {
        self.init(labelWithString: text)
        font = digits ? Theme.digits(size, weight) : Theme.font(size, weight)
        textColor = color
        maximumNumberOfLines = lines
        lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
        cell?.wraps = lines != 1
        cell?.truncatesLastVisibleLine = true
        translatesAutoresizingMaskIntoConstraints = false
        // 多行文字宁可换行也不把窗口撑宽：优先级要低于“窗口保持当前大小”（500）
        setContentCompressionResistancePriority(lines == 1 ? .defaultLow : NSLayoutConstraint.Priority(200), for: .horizontal)
        if lines != 1 { setContentHuggingPriority(.defaultLow, for: .horizontal) }
    }

    func set(_ text: String) { if stringValue != text { stringValue = text } }
    func set(_ text: String, color: NSColor) {
        set(text)
        if textColor != color { textColor = color }
    }

    /// 可选中、可复制的多行文字（路径、说明等）。
    static func selectable(_ text: String, size: CGFloat = 12, color: NSColor = Theme.ink2) -> Label {
        let label = Label(text, size: size, color: color, lines: 0)
        label.isSelectable = true
        return label
    }
}

final class VStack: NSStackView {
    convenience init(spacing: CGFloat = 8, insets: NSEdgeInsets = NSEdgeInsets(), alignment: NSLayoutConstraint.Attribute = .leading) {
        self.init(frame: .zero)
        orientation = .vertical
        self.alignment = alignment
        self.spacing = spacing
        edgeInsets = insets
        distribution = .fill
        translatesAutoresizingMaskIntoConstraints = false
        setHuggingPriority(.defaultHigh, for: .vertical)
    }

    /// 加入一个子视图；`fill` 为 true 时拉伸到与本栈同宽。
    @discardableResult func add(_ view: NSView, fill: Bool = true, spacingAfter: CGFloat? = nil) -> VStack {
        view.translatesAutoresizingMaskIntoConstraints = false
        addArrangedSubview(view)
        if fill {
            view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: edgeInsets.left).isActive = true
            view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -edgeInsets.right).isActive = true
        }
        if let after = spacingAfter { setCustomSpacing(after, after: view) }
        return self
    }

    @discardableResult func add(_ views: [NSView], fill: Bool = true) -> VStack {
        for view in views { add(view, fill: fill) }
        return self
    }

    func removeAll() {
        for view in arrangedSubviews { removeArrangedSubview(view); view.removeFromSuperview() }
    }
}

final class HStack: NSStackView {
    convenience init(spacing: CGFloat = 8, alignment: NSLayoutConstraint.Attribute = .centerY, insets: NSEdgeInsets = NSEdgeInsets()) {
        self.init(frame: .zero)
        orientation = .horizontal
        self.alignment = alignment
        self.spacing = spacing
        edgeInsets = insets
        distribution = .fill
        translatesAutoresizingMaskIntoConstraints = false
    }

    @discardableResult func add(_ view: NSView) -> HStack {
        view.translatesAutoresizingMaskIntoConstraints = false
        addArrangedSubview(view)
        return self
    }

    @discardableResult func add(_ views: [NSView]) -> HStack {
        for view in views { add(view) }
        return self
    }

    /// 可伸缩的空白，把后面的内容推到右侧。
    @discardableResult func addSpacer(minimum: CGFloat = 0) -> HStack {
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        if minimum > 0 { spacer.widthAnchor.constraint(greaterThanOrEqualToConstant: minimum).isActive = true }
        addArrangedSubview(spacer)
        return self
    }

    func removeAll() {
        for view in arrangedSubviews { removeArrangedSubview(view); view.removeFromSuperview() }
    }
}

/// 带背景色、圆角和可选描边的视图。
class BoxView: NSView {
    var fill: NSColor? { didSet { needsDisplay = true } }
    var stroke: NSColor? { didSet { needsDisplay = true } }
    var radius: CGFloat = 0 { didSet { needsDisplay = true } }

    // 初始化放在基类入口：无论用哪种写法创建（包括不带参数的 `BoxView()`），都会完成设置。
    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    convenience init(fill: NSColor?, stroke: NSColor? = nil, radius: CGFloat = 0) {
        self.init(frame: .zero)
        self.fill = fill; self.stroke = stroke; self.radius = radius
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer = layer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.backgroundColor = fill?.cgColor
            layer.borderColor = stroke?.cgColor
        }
        layer.borderWidth = stroke == nil ? 0 : 1
        layer.cornerRadius = radius
        layer.cornerCurve = .continuous
    }
}

/// 卡片：圆角底 + 细描边，内容竖向排列。
class CardView: BoxView {
    let content = VStack(spacing: 10)
    private var edges: [NSLayoutConstraint] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = Theme.surface; stroke = Theme.border; radius = Theme.cardRadius
        addSubview(content)
        edges = [
            content.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
        ]
        NSLayoutConstraint.activate(edges)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    convenience init(padding: NSEdgeInsets) {
        self.init(frame: .zero)
        setPadding(padding)
    }

    func setPadding(_ padding: NSEdgeInsets) {
        edges[0].constant = padding.top; edges[1].constant = padding.left
        edges[2].constant = -padding.right; edges[3].constant = -padding.bottom
    }

    /// 标题行：标题、右侧说明或控件。
    @discardableResult func addHeader(_ title: String, caption: String? = nil, tip: String? = nil, trailing: [NSView] = []) -> HStack {
        let row = HStack(spacing: 8)
        row.add(Label(title, size: 15, weight: .semibold))
        if let tip = tip { row.add(InfoTip(tip)) }
        if let caption = caption { row.add(Label(caption, size: 12, color: Theme.muted)) }
        row.addSpacer()
        row.add(trailing)
        content.add(row)
        return row
    }
}

/// 细分隔线。
final class Divider: BoxView {
    convenience init() {
        self.init(fill: Theme.grid)
        heightAnchor.constraint(equalToConstant: 1).isActive = true
    }
}

/// 指针一移上去就出现的说明气泡。系统的 toolTip 要停留一两秒才出现，在小区块之间移动时还常常不出现。
/// 气泡是一个不接收鼠标的小窗口，跟随所在窗口；隐藏时整个释放，不常驻内存。
final class HoverBubble {
    static let shared = HoverBubble()
    private var panel: NSPanel?
    private var label: NSTextField?
    private weak var parent: NSWindow?
    private weak var owner: NSView?
    private var dismissObservers: [NSObjectProtocol] = []
    private var dismissMonitor: Any?

    /// 在屏幕坐标 `point`（通常是指针位置）旁边显示 `text`；`owner` 用来判断该由谁隐藏。
    func show(_ text: NSAttributedString, at point: NSPoint, for owner: NSView) {
        guard let window = owner.window else { return }
        if panel == nil || parent !== window {
            hide()
            let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
            panel.isReleasedWhenClosed = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.ignoresMouseEvents = true
            let box = NSVisualEffectView()
            box.material = .toolTip
            box.state = .active
            box.wantsLayer = true
            box.layer?.cornerRadius = 6
            box.layer?.masksToBounds = true
            let label = NSTextField(wrappingLabelWithString: "")
            label.translatesAutoresizingMaskIntoConstraints = false
            label.preferredMaxLayoutWidth = 340
            box.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
                label.topAnchor.constraint(equalTo: box.topAnchor, constant: 5),
                label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -5),
            ])
            panel.contentView = box
            window.addChildWindow(panel, ordered: .above)
            self.panel = panel
            self.label = label
            parent = window
            let center = NotificationCenter.default
            for name in [NSWindow.willCloseNotification, NSWindow.didResignKeyNotification, NSWindow.didMiniaturizeNotification] {
                dismissObservers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in self?.hide() })
            }
            dismissObservers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.hide() })
            dismissMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown]) { [weak self] event in
                self?.hide()
                return event
            }
        }
        // 创建面板时的 hide() 会清空 owner；必须在面板就绪后记录归属。
        self.owner = owner
        guard let panel = panel, let label = label else { return }
        if label.attributedStringValue != text { label.attributedStringValue = text }
        let size = panel.contentView?.fittingSize ?? .zero
        // 默认放在指针右下方；超出屏幕时翻到另一侧
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(origin: .zero, size: size)
        var origin = NSPoint(x: point.x + 12, y: point.y - 16 - size.height)
        if origin.x + size.width > screen.maxX { origin.x = point.x - 12 - size.width }
        if origin.y < screen.minY { origin.y = point.y + 16 }
        origin.x = max(screen.minX, origin.x)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        if !panel.isVisible { panel.orderFront(nil) }
    }

    /// 隐藏并释放气泡。传入 `owner` 时，只有气泡属于它才隐藏（避免把别的视图刚显示的气泡关掉）。
    func hide(for owner: NSView? = nil) {
        if let owner = owner, self.owner !== owner { return }
        dismissObservers.forEach { NotificationCenter.default.removeObserver($0) }
        dismissObservers.removeAll()
        if let dismissMonitor { NSEvent.removeMonitor(dismissMonitor) }
        dismissMonitor = nil
        if let panel = panel {
            parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
        panel = nil
        label = nil
        parent = nil
        self.owner = nil
    }

    /// 标题加若干行说明的常用格式。
    static func text(title: String, lines: [String]) -> NSAttributedString {
        let out = NSMutableAttributedString(string: title, attributes: [.font: Theme.font(12, .semibold), .foregroundColor: NSColor.labelColor])
        for line in lines where !line.isEmpty {
            out.append(NSAttributedString(string: "\n" + line, attributes: [.font: Theme.digits(11.5), .foregroundColor: NSColor.secondaryLabelColor]))
        }
        return out
    }
}

/// 悬停时立即显示说明的小图标。
final class InfoTip: NSImageView {
    private var text = ""
    private var tracking: NSTrackingArea?

    convenience init(_ text: String) {
        self.init(image: .symbol("info.circle", size: 12))
        contentTintColor = Theme.muted
        toolTip = text
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
    }

    /// 说明文字。沿用 toolTip 这个名字（页面里会在运行中改写它），但不交给系统的慢提示，改由气泡显示。
    override var toolTip: String? {
        get { text.isEmpty ? nil : text }
        set {
            text = newValue ?? ""
            setAccessibilityHelp(newValue)
        }
    }

    override var isHidden: Bool {
        didSet { if isHidden { HoverBubble.shared.hide(for: self) } }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking = tracking { removeTrackingArea(tracking) }
        // 稍微放大感应范围：图标只有 12 点，贴边移动时也能触发
        let area = NSTrackingArea(rect: bounds.insetBy(dx: -3, dy: -3), options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !text.isEmpty, let window = window else { return }
        let anchor = window.convertPoint(toScreen: convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil))
        HoverBubble.shared.show(NSAttributedString(string: text, attributes: [.font: Theme.font(12), .foregroundColor: NSColor.labelColor]),
                                at: anchor, for: self)
    }

    override func mouseExited(with event: NSEvent) { HoverBubble.shared.hide(for: self) }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { HoverBubble.shared.hide(for: self) }
        super.viewWillMove(toWindow: newWindow)
    }
}

/// 用闭包响应点击的按钮。
final class ActionButton: NSButton {
    private var handler: (() -> Void)?
    /// 自己绘制的样式；link、icon 用系统的无边框按钮。
    private var painted: Kind?
    private var hovering = false { didSet { if painted != nil, hovering != oldValue { needsDisplay = true } } }
    private var hoverArea: NSTrackingArea?
    private var isLink = false
    private var restyling = false

    /// 按钮样式。不使用系统强调色，也不用蓝色：
    ///   standard / quiet：白底细边框、深色文字（深色模式为略亮的深灰底）；
    ///   primary / accent：石墨色实底（深色模式为浅灰底、深色文字）；
    ///   destructive：白底、红色文字与淡红边框；
    ///   ai：紫 → 品红 → 珊瑚橙的渐变胶囊、白字、柔和光晕；
    ///   link：深灰文字链接；icon：只有图标。
    enum Style { case standard, link, primary, accent, quiet, ai, destructive, icon }
    private enum Kind { case plain, primary, destructive, ai }

    /// ai 样式的状态色：normal 渐变；subdued 灰底（分析进行中）；warning 橙底（再点一次确认）。
    enum Tone { case normal, subdued, warning }
    var tone = Tone.normal { didSet { if tone != oldValue { needsDisplay = true } } }

    // 配色
    private static let plainFill = NSColor.dynamic(0xffffff, 0x262b35)
    private static let plainHover = NSColor.dynamic(0xf4f6fa, 0x2d3340)
    private static let plainPressed = NSColor.dynamic(0xe9edf3, 0x343a48)
    private static let plainStroke = NSColor.dynamic(NSColor(hex: 0x141e3c, alpha: 0.16), NSColor(hex: 0xffffff, alpha: 0.12))
    private static let plainStrokeHover = NSColor.dynamic(NSColor(hex: 0x141e3c, alpha: 0.28), NSColor(hex: 0xffffff, alpha: 0.22))
    private static let primaryTop = NSColor.dynamic(0x3a4255, 0xf3f5f9), primaryBottom = NSColor.dynamic(0x1d2433, 0xd9dee8)
    private static let primaryText = NSColor.dynamic(0xffffff, 0x141821)
    private static let dropShadow = NSColor(hex: 0x101828, alpha: 0.08)
    private static let aiColors = [NSColor(hex: 0x8b5cf6), NSColor(hex: 0xd946ef), NSColor(hex: 0xf97362)]
    private static let aiGlow = NSColor(hex: 0xc04ae8, alpha: 0.32)
    private static let subduedFill = NSColor.dynamic(0xeceff5, 0x2a2f3a)
    static let linkColor = NSColor.dynamic(0x3c4558, 0xc9d0dc)

    convenience init(_ title: String, symbol: String? = nil, style: Style = .standard, tip: String? = nil, handler: @escaping () -> Void) {
        self.init(frame: .zero)
        self.title = title
        self.handler = handler
        target = self
        action = #selector(fire)
        toolTip = tip
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        if let symbol = symbol {
            image = .symbol(symbol, size: style == .icon ? 13 : 12)
            imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        }
        switch style {
        case .standard, .quiet: painted = .plain
        case .primary, .accent: painted = .primary
        case .destructive: painted = .destructive
        case .ai: painted = .ai
        case .link:
            isBordered = false
            isLink = true
            contentTintColor = ActionButton.linkColor
            restyleLink()
        case .icon:
            isBordered = false
            contentTintColor = Theme.ink2
            setAccessibilityLabel(tip)
        }
        if painted != nil {
            isBordered = false
            font = Theme.font(style == .ai ? 13 : 12.5, style == .ai ? .semibold : .medium)
            focusRingType = .exterior
            // 所在行再紧也不能把按钮压扁（压扁后底色比文字还矮）
            setContentCompressionResistancePriority(.required, for: .vertical)
        }
    }

    /// 字号不大于 11.5 的是小号按钮（页面侧栏里的“刷新”等）。
    private var small: Bool { (font?.pointSize ?? 12.5) <= 11.5 }

    override var intrinsicContentSize: NSSize {
        guard let kind = painted else { return super.intrinsicContentSize }
        let width = (title as NSString).size(withAttributes: [.font: font ?? Theme.font(12.5)]).width
        let icon: CGFloat = image == nil ? 0 : (kind == .ai ? 20 : 18)
        if kind == .ai { return NSSize(width: ceil(width) + icon + 32, height: 32) }     // 四周留出光晕
        return NSSize(width: ceil(width) + icon + (small ? 18 : 26), height: small ? 24 : 28)
    }

    // 自绘的按钮改了文字、字号或可用状态后要重画（例如“AI 分析建议（3 项）”→“重新分析”）
    override var title: String {
        didSet {
            if painted != nil { invalidateIntrinsicContentSize(); needsDisplay = true }
            if isLink { restyleLink() }       // 改了文字的链接重新上色
        }
    }
    override var font: NSFont? { didSet { if painted != nil { invalidateIntrinsicContentSize(); needsDisplay = true } } }
    override var isEnabled: Bool { didSet { if painted != nil { needsDisplay = true } } }

    override func draw(_ dirtyRect: NSRect) {
        guard let kind = painted else { super.draw(dirtyRect); return }
        if !isEnabled { NSGraphicsContext.current?.cgContext.setAlpha(0.45) }
        let active = isEnabled && hovering, pressed = isEnabled && isHighlighted
        let textColor: NSColor, iconColor: NSColor
        switch kind {
        case .ai:
            let pill = bounds.insetBy(dx: 3, dy: 3)
            let shape = NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2)
            switch tone {
            case .normal:
                // 光晕下先填一层底色（渐变是裁剪绘制，带不出阴影），再画三段渐变
                NSGraphicsContext.saveGraphicsState()
                let glow = NSShadow()
                glow.shadowColor = ActionButton.aiGlow
                glow.shadowOffset = NSSize(width: 0, height: -2)
                glow.shadowBlurRadius = 6
                glow.set()
                ActionButton.aiColors[1].setFill()
                shape.fill()
                NSGraphicsContext.restoreGraphicsState()
                NSGradient(colors: ActionButton.aiColors)?.draw(in: shape, angle: -12)
                // 上半部分一层淡淡的高光，显得通透
                NSGraphicsContext.saveGraphicsState()
                shape.addClip()
                NSGradient(starting: NSColor.white.withAlphaComponent(0.22), ending: NSColor.white.withAlphaComponent(0))?
                    .draw(in: NSRect(x: pill.minX, y: pill.midY, width: pill.width, height: pill.height / 2), angle: -90)
                NSGraphicsContext.restoreGraphicsState()
                if pressed { NSColor.black.withAlphaComponent(0.12).setFill(); shape.fill() }
                else if active { NSColor.white.withAlphaComponent(0.10).setFill(); shape.fill() }
                textColor = .white
                iconColor = .white
            case .subdued:
                ActionButton.subduedFill.setFill()
                shape.fill()
                textColor = Theme.ink
                iconColor = NSColor(hex: 0xa855f7)
            case .warning:
                Theme.warning.setFill()
                shape.fill()
                textColor = .white
                iconColor = .white
            }
        case .primary:
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1.5), xRadius: small ? 7 : 8, yRadius: small ? 7 : 8)
            drawDropShadow(shape)
            NSGradient(starting: ActionButton.primaryTop, ending: ActionButton.primaryBottom)?.draw(in: shape, angle: -90)
            if pressed { NSColor.black.withAlphaComponent(0.14).setFill(); shape.fill() }
            else if active { NSColor.white.withAlphaComponent(0.08).setFill(); shape.fill() }
            textColor = ActionButton.primaryText
            iconColor = ActionButton.primaryText
        case .plain, .destructive:
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 2), xRadius: small ? 7 : 8, yRadius: small ? 7 : 8)
            drawDropShadow(shape)
            let destructive = kind == .destructive
            (pressed ? ActionButton.plainPressed : active ? ActionButton.plainHover : ActionButton.plainFill).setFill()
            shape.fill()
            if destructive && active { Theme.critical.withAlphaComponent(pressed ? 0.12 : 0.07).setFill(); shape.fill() }
            (destructive ? Theme.critical.withAlphaComponent(active ? 0.55 : 0.32) : active ? ActionButton.plainStrokeHover : ActionButton.plainStroke).setStroke()
            shape.lineWidth = 1
            shape.stroke()
            textColor = destructive ? Theme.critical : Theme.ink
            iconColor = destructive ? Theme.critical : Theme.ink2
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: font ?? Theme.font(12.5), .foregroundColor: textColor]
        let size = (title as NSString).size(withAttributes: attributes)
        let iconWidth: CGFloat = image == nil ? 0 : (kind == .ai ? 20 : 18)
        let start = bounds.midX - (size.width + iconWidth - (title.isEmpty ? 6 : 0)) / 2
        if let image = image {
            let side: CGFloat = kind == .ai ? 14 : (small ? 11 : 12)
            let icon = NSRect(x: start, y: bounds.midY - side / 2, width: side, height: side)
            // 系统图标按文字的颜色着色（在当前外观下取色）
            let color = iconColor.usingColorSpace(.sRGB) ?? iconColor
            NSImage(size: image.size, flipped: false) { rect in
                image.draw(in: rect)
                color.setFill()
                rect.fill(using: .sourceAtop)
                return true
            }.draw(in: icon)
        }
        (title as NSString).draw(at: NSPoint(x: start + iconWidth, y: bounds.midY - size.height / 2), withAttributes: attributes)
    }

    /// 按钮下方一道很淡的投影，让按钮从卡片上浮起来。
    private func drawDropShadow(_ shape: NSBezierPath) {
        guard isEnabled else { return }
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = ActionButton.dropShadow
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 2
        shadow.set()
        ActionButton.plainFill.setFill()
        shape.fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = hoverArea { removeTrackingArea(old) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        if isLink { restyleLink() }
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        if isLink { restyleLink() }
    }

    /// 链接文字：深灰，悬停时加深。
    private func restyleLink() {
        guard !restyling else { return }
        restyling = true
        let color = hovering ? Theme.ink : ActionButton.linkColor
        contentTintColor = color
        attributedTitle = NSAttributedString(string: attributedTitle.string, attributes: [.foregroundColor: color, .font: Theme.font(12.5, .medium)])
        restyling = false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if painted != nil { needsDisplay = true }
    }

    @objc private func fire() { handler?() }

    override func resetCursorRects() {
        if !isBordered { addCursorRect(bounds, cursor: .pointingHand) }
    }
}

/// 开关。
final class ToggleSwitch: NSSwitch {
    private var handler: ((Bool) -> Void)?

    convenience init(_ on: Bool, label: String? = nil, small: Bool = true, handler: @escaping (Bool) -> Void) {
        self.init(frame: .zero)
        state = on ? .on : .off
        controlSize = small ? .small : .regular
        self.handler = handler
        target = self
        action = #selector(changed)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        if let label = label { setAccessibilityLabel(label) }
    }

    var isOn: Bool {
        get { state == .on }
        set { state = newValue ? .on : .off }
    }

    @objc private func changed() { handler?(state == .on) }
}

/// 分段切换（页内分栏、视图模式）。
final class SegmentedTabs: NSSegmentedControl {
    private var keys: [String] = []
    private var handler: ((String) -> Void)?

    convenience init(_ items: [(key: String, title: String)], selected: String, handler: @escaping (String) -> Void) {
        self.init(labels: items.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
        keys = items.map(\.key)
        self.handler = handler
        target = self
        action = #selector(changed)
        selectedSegment = keys.firstIndex(of: selected) ?? 0
        // 选中的一格用石墨色，不用系统强调色
        selectedSegmentBezelColor = NSColor.dynamic(0x2f3647, 0x4a5366)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
    }

    var selectedKey: String {
        get { keys.indices.contains(selectedSegment) ? keys[selectedSegment] : keys.first ?? "" }
        set { selectedSegment = keys.firstIndex(of: newValue) ?? selectedSegment }
    }

    @objc private func changed() { handler?(selectedKey) }
}

/// 下拉选择。
final class PopupSelect: NSPopUpButton {
    private var values: [String] = []
    private var handler: ((String) -> Void)?

    convenience init(_ items: [(value: String, title: String)], selected: String, small: Bool = true, handler: @escaping (String) -> Void) {
        self.init(frame: .zero, pullsDown: false)
        controlSize = small ? .small : .regular
        font = Theme.font(small ? 11.5 : 13)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        self.handler = handler
        target = self
        action = #selector(changed)
        setItems(items, selected: selected)
    }

    func setItems(_ items: [(value: String, title: String)], selected: String) {
        removeAllItems()
        values = items.map(\.value)
        addItems(withTitles: items.map(\.title))
        if let index = values.firstIndex(of: selected) { selectItem(at: index) }
    }

    var selectedValue: String { values.indices.contains(indexOfSelectedItem) ? values[indexOfSelectedItem] : "" }

    @objc private func changed() { handler?(selectedValue) }
}

/// 圆角小标签（状态、数量）。
final class Pill: BoxView {
    let label = Label("", size: 11, weight: .semibold)

    convenience init(_ text: String, color: NSColor = Theme.ink2, background: NSColor = Theme.hover) {
        self.init(fill: background, radius: 9)
        label.set(text, color: color)
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7), label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2), label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
    }

    func set(_ text: String, color: NSColor, background: NSColor) {
        label.set(text, color: color)
        fill = background
    }

    /// 状态标签：正常 / 警告 / 严重。
    static func status(_ text: String, _ color: NSColor) -> Pill {
        Pill(text, color: color, background: Theme.alpha(color, 0.14))
    }
}

/// 提示条（信息、警告）。
final class NoticeView: BoxView {
    convenience init(_ text: String, symbol: String = "info.circle", color: NSColor = Theme.accent, trailing: [NSView] = []) {
        self.init(fill: Theme.alpha(color, 0.10), radius: 9)
        let icon = NSImageView(image: .symbol(symbol, size: 13))
        icon.contentTintColor = color
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let row = HStack(spacing: 8, alignment: .centerY)
        row.add(icon).add(Label(text, size: 12.5, color: Theme.ink, lines: 0)).addSpacer()
        row.add(trailing)
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 9), row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -9),
        ])
    }
}

/// 页面骨架：可滚动的竖向内容区，左右留白，内容限宽。
final class PageScrollView: NSScrollView {
    let stack = VStack(spacing: 14)
    private let document = FlippedView()

    convenience init() {
        self.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        document.translatesAutoresizingMaskIntoConstraints = false
        documentView = document
        document.addSubview(stack)
        let padding = Theme.pagePadding
        let width = stack.widthAnchor.constraint(equalTo: document.widthAnchor, constant: -padding * 2)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: padding),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: Theme.contentMaxWidth),
            width,
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -40),
        ])
    }

    func scrollToTop() { contentView.scroll(to: .zero); reflectScrolledClipView(contentView) }
}

/// 页面标题区：大标题、副标题和右侧控件。
final class PageHeader: NSView {
    let title = Label("", size: 24, weight: .bold)
    let subtitle = Label("", size: 13, color: Theme.ink2, lines: 2)
    let tools = HStack(spacing: 8)

    convenience init(_ text: String, subtitle sub: String = "") {
        self.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        title.set(text)
        subtitle.set(sub)
        subtitle.isHidden = sub.isEmpty
        // 副标题尽量排成一行：多行文字默认很容易被压缩（免得撑宽窗口），在这里会被挤到和标题一样窄。
        // 300 高于堆叠视图贴紧内容的优先级（250），仍低于“窗口保持大小”（500），窗口很窄时照样可以换行。
        subtitle.setContentCompressionResistancePriority(.init(300), for: .horizontal)
        let texts = VStack(spacing: 2)
        texts.add(title, fill: false).add(subtitle, fill: false)
        let row = HStack(spacing: 12, alignment: .bottom)
        row.add(texts).addSpacer().add(tools)
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    func setSubtitle(_ text: String) {
        subtitle.set(text)
        subtitle.isHidden = text.isEmpty
    }
}

/// 把子视图排成若干等宽列；各项按内容确定高度，宽度不足时自动减少列数。
final class AdaptiveGrid: NSView {
    private var items: [NSView] = []
    private var columns = 0
    private let rows = VStack(spacing: 14)
    var minimumColumnWidth: CGFloat = 360
    var maximumColumns = 2
    var spacing: CGFloat = 14 { didSet { rows.spacing = spacing } }

    convenience init(minimumColumnWidth: CGFloat = 360, maximumColumns: Int = 2) {
        self.init(frame: .zero)
        self.minimumColumnWidth = minimumColumnWidth
        self.maximumColumns = maximumColumns
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(rows)
        NSLayoutConstraint.activate([
            rows.topAnchor.constraint(equalTo: topAnchor), rows.bottomAnchor.constraint(equalTo: bottomAnchor),
            rows.leadingAnchor.constraint(equalTo: leadingAnchor), rows.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    func setItems(_ views: [NSView]) {
        items = views
        columns = 0
        needsLayout = true
        rebuildIfNeeded()
    }

    override func layout() {
        rebuildIfNeeded()
        super.layout()
    }

    private func rebuildIfNeeded() {
        let width = bounds.width > 0 ? bounds.width : minimumColumnWidth * CGFloat(maximumColumns)
        let wanted = max(1, min(maximumColumns, Int((width + spacing) / (minimumColumnWidth + spacing))))
        guard wanted != columns else { return }
        columns = wanted
        rows.removeAll()
        var index = 0
        while index < items.count {
            let row = HStack(spacing: spacing, alignment: .top)
            row.distribution = .fillEqually
            for item in items[index..<min(items.count, index + columns)] {
                // NSStackView 会把同一行的排列视图拉到行高。用容器承接这部分高度，
                // 避免展开某张卡片时，把相邻卡片的读数区和图表间距一起拉伸。
                let cell = NSView()
                cell.translatesAutoresizingMaskIntoConstraints = false
                item.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(item)
                let bottom = item.bottomAnchor.constraint(equalTo: cell.bottomAnchor)
                bottom.priority = .init(1)
                NSLayoutConstraint.activate([
                    item.topAnchor.constraint(equalTo: cell.topAnchor),
                    item.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                    item.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                    item.bottomAnchor.constraint(lessThanOrEqualTo: cell.bottomAnchor),
                    bottom,
                ])
                row.add(cell)
            }
            // 末行不足一行时补空位，保持列宽一致
            for _ in 0..<max(0, columns - (items.count - index)) {
                let filler = NSView()
                filler.translatesAutoresizingMaskIntoConstraints = false
                row.add(filler)
            }
            rows.add(row)
            index += columns
        }
    }
}

/// 短暂浮现的提示（窗口底部居中）。
final class ToastView: BoxView {
    private let label = Label("", size: 12.5, color: .white, lines: 3)
    private var hideWork: DispatchWorkItem?

    static func show(_ text: String, in host: NSView?, seconds: TimeInterval = 1.8) {
        guard let host = host else { return }
        let existing = host.subviews.compactMap { $0 as? ToastView }.first
        let toast = existing ?? ToastView(fill: NSColor(white: 0.12, alpha: 0.92), radius: 9)
        if existing == nil {
            toast.addSubview(toast.label)
            host.addSubview(toast)
            NSLayoutConstraint.activate([
                toast.label.leadingAnchor.constraint(equalTo: toast.leadingAnchor, constant: 14),
                toast.label.trailingAnchor.constraint(equalTo: toast.trailingAnchor, constant: -14),
                toast.label.topAnchor.constraint(equalTo: toast.topAnchor, constant: 8),
                toast.label.bottomAnchor.constraint(equalTo: toast.bottomAnchor, constant: -8),
                toast.centerXAnchor.constraint(equalTo: host.centerXAnchor),
                toast.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -24),
                toast.widthAnchor.constraint(lessThanOrEqualTo: host.widthAnchor, constant: -80),
            ])
        }
        toast.label.set(text)
        toast.isHidden = false
        toast.hideWork?.cancel()
        let work = DispatchWorkItem { [weak toast] in toast?.removeFromSuperview() }
        toast.hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}

/// 空状态说明。
func emptyState(_ text: String) -> NSView {
    let label = Label(text, size: 13, color: Theme.muted, lines: 0)
    label.alignment = .center
    let box = NSView()
    box.translatesAutoresizingMaskIntoConstraints = false
    box.addSubview(label)
    NSLayoutConstraint.activate([
        label.centerXAnchor.constraint(equalTo: box.centerXAnchor), label.topAnchor.constraint(equalTo: box.topAnchor, constant: 28),
        label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -28),
        label.widthAnchor.constraint(lessThanOrEqualTo: box.widthAnchor, constant: -40),
    ])
    return box
}

extension NSView {
    @discardableResult func constrain(width: CGFloat? = nil, height: CGFloat? = nil) -> Self {
        translatesAutoresizingMaskIntoConstraints = false
        if let width = width { widthAnchor.constraint(equalToConstant: width).isActive = true }
        if let height = height { heightAnchor.constraint(equalToConstant: height).isActive = true }
        return self
    }

    func pin(to other: NSView, insets: NSEdgeInsets = NSEdgeInsets()) {
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            topAnchor.constraint(equalTo: other.topAnchor, constant: insets.top),
            leadingAnchor.constraint(equalTo: other.leadingAnchor, constant: insets.left),
            trailingAnchor.constraint(equalTo: other.trailingAnchor, constant: -insets.right),
            bottomAnchor.constraint(equalTo: other.bottomAnchor, constant: -insets.bottom),
        ])
    }
}
