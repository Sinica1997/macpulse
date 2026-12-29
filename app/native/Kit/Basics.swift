// 界面基础组件：文字、堆叠布局、卡片、按钮与选择控件。
// 颜色都来自 Theme 的动态色；带图层的视图在外观切换时重新取色。

import AppKit

extension NSView {
    /// visibleRect 对尚未进入窗口的视图可能返回无限矩形，实时刷新还需核对窗口状态。
    var isVisibleForUpdates: Bool {
        guard let window, window.isVisible, !window.isMiniaturized else { return false }
        return !isHiddenOrHasHiddenAncestor && !visibleRect.isEmpty
    }
}

class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 只在内容变化时才改写，避免每秒刷新时触发不必要的重绘。
final class Label: NSTextField {
    private var helpText: String?
    private var hoverArea: NSTrackingArea?

    convenience init(_ text: String = "", size: CGFloat = 13, weight: NSFont.Weight = .regular,
                     color: NSColor = Theme.ink, digits: Bool = false, lines: Int = 1) {
        self.init(labelWithString: text)
        font = digits ? Theme.digits(size, weight) : Theme.font(size, weight)
        textColor = color
        maximumNumberOfLines = lines
        lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
        cell?.wraps = lines != 1
        cell?.truncatesLastVisibleLine = true
        allowsExpansionToolTips = false
        translatesAutoresizingMaskIntoConstraints = false
        // 多行文字宁可换行也不把窗口撑宽：优先级要低于“窗口保持当前大小”（500）
        setContentCompressionResistancePriority(lines == 1 ? .defaultLow : NSLayoutConstraint.Priority(200), for: .horizontal)
        if lines != 1 { setContentHuggingPriority(.defaultLow, for: .horizontal) }
    }

    /// 显式提示和被截断的全文都使用即时气泡，避免依赖系统 toolTip 的延迟触发。
    override var toolTip: String? {
        get { helpText }
        set {
            guard helpText != newValue else { return }
            helpText = newValue
            setAccessibilityHelp(newValue)
            HoverBubble.shared.hide(for: self)
        }
    }

    override var stringValue: String {
        didSet { if stringValue != oldValue { HoverBubble.shared.hide(for: self) } }
    }

    override var attributedStringValue: NSAttributedString {
        didSet { if attributedStringValue != oldValue { HoverBubble.shared.hide(for: self) } }
    }

    override func viewDidHide() {
        super.viewDidHide()
        HoverBubble.shared.hide(for: self)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard hoverArea == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    private var isTextTruncated: Bool {
        guard !stringValue.isEmpty, bounds.width > 0, bounds.height > 0,
              let cell, let measurement = cell.copy() as? NSTextFieldCell else { return false }
        // 副本没有文本框的行数上限，可以测出两行说明被省略的部分。
        measurement.truncatesLastVisibleLine = false
        let size = measurement.wraps
            ? measurement.cellSize(forBounds: NSRect(x: 0, y: 0, width: bounds.width, height: .greatestFiniteMagnitude))
            : measurement.cellSize
        let visibleHeight = min(bounds.height, cell.cellSize(forBounds: bounds).height)
        return size.width > bounds.width + 0.5 || size.height > visibleHeight + 0.5
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isHiddenOrHasHiddenAncestor, let window else { return }
        let text: String
        if let helpText, !helpText.isEmpty { text = helpText }
        else if isTextTruncated { text = stringValue }
        else { return }
        HoverBubble.shared.show(NSAttributedString(string: text, attributes: [.font: Theme.font(12), .foregroundColor: NSColor.labelColor]),
                                at: window.convertPoint(toScreen: event.locationInWindow), for: self)
    }

    override func mouseExited(with event: NSEvent) { HoverBubble.shared.hide(for: self) }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { HoverBubble.shared.hide(for: self) }
        super.viewWillMove(toWindow: newWindow)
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
        if let tip = tip { row.add(InfoTip(tip, label: title + "说明")) }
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

/// 支持悬停、点按和键盘激活的说明按钮。
final class InfoTip: NSButton {
    private var text = ""
    private var tracking: NSTrackingArea?

    convenience init(_ text: String, label: String = "更多信息") {
        self.init(frame: .zero)
        image = .symbol("info.circle", size: 12)
        imagePosition = .imageOnly
        title = ""
        isBordered = false
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(showHelp)
        contentTintColor = Theme.muted
        toolTip = text
        setAccessibilityLabel(label)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        constrain(width: 18, height: 18)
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
        // 稍微放大感应范围：图标只有 12 点，贴边移动时也能触发。尺寸没变（例如只是滚动）时不重建
        let rect = bounds.insetBy(dx: -3, dy: -3)
        if let tracking = tracking, tracking.rect == rect { return }
        if let tracking = tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: rect, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    @objc private func showHelp() {
        guard !text.isEmpty, let window = window else { return }
        let anchor = window.convertPoint(toScreen: convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil))
        HoverBubble.shared.show(NSAttributedString(string: text, attributes: [.font: Theme.font(12), .foregroundColor: NSColor.labelColor]),
                                at: anchor, for: self)
    }

    override func mouseEntered(with event: NSEvent) { showHelp() }

    override func mouseExited(with event: NSEvent) { HoverBubble.shared.hide(for: self) }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { HoverBubble.shared.hide(for: self) }
        return resigned
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { HoverBubble.shared.hide(for: self) }
        super.viewWillMove(toWindow: newWindow)
    }
}

/// 用闭包响应点击的按钮。
final class ActionButton: NSButton {
    private var handler: (() -> Void)?
    /// 自己绘制的样式（accent、quiet）；其余样式用系统按钮外观。
    private var painted: Style?
    /// 主按钮的原始图标（未着色）：低调样式按灰色重新着色。
    private var plainSymbol: NSImage?
    private var hovering = false { didSet { if painted == .quiet || painted == .ai, hovering != oldValue { needsDisplay = true } } }
    private var hoverArea: NSTrackingArea?

    /// quiet：沿用旧版网页的次要操作按钮——白底、细边框、深色文字、主题色图标，悬停时边框变成主题色。
    /// ai：旧版网页的 AI 按钮——紫到蓝的斜向渐变胶囊、白字、淡紫色光晕。
    enum Style { case standard, link, primary, accent, quiet, ai, destructive, icon }

    /// ai 样式的状态色：normal 渐变；subdued 灰底（分析进行中）；warning 橙底（再点一次确认）。
    enum Tone { case normal, subdued, warning }
    var tone = Tone.normal { didSet { if tone != oldValue { needsDisplay = true } } }

    /// 主按钮暂时退为低调样式（灰底、细边框、灰色文字），例如操作已在进行中：
    /// 只是禁用时仍是一块蓝色，看起来像还能点、或者像在提示“去点这里”。
    var muted = false { didSet { if muted != oldValue, painted == .accent { needsDisplay = true } } }
    /// 低调样式的按钮是否处于这种状态（回归检查用）。
    var isMutedPrimary: Bool { painted == .accent && muted }

    private static let aiStart = NSColor(hex: 0x7b61ff), aiEnd = NSColor(hex: 0x3d7bfd)
    private static let aiGlow = NSColor(srgbRed: 91 / 255, green: 97 / 255, blue: 1, alpha: 0.28)
    private static let subduedFill = NSColor.dynamic(0xeceff5, 0x22262e)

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
        // 自绘的按钮（AI、恢复等）锁定高度：所在行再紧也不会被压扁（压扁后底色比文字还矮）
        if [.primary, .accent, .quiet, .ai].contains(style) { setContentCompressionResistancePriority(.required, for: .vertical) }
        switch style {
        case .standard:
            bezelStyle = .rounded
            controlSize = .regular
        case .primary, .accent:
            // 原生 bezelColor 在窗口未激活时会恢复成灰白色；此样式始终保留主题色。
            painted = .accent
            isBordered = false
            font = Theme.font(12.5, .medium)
            focusRingType = .exterior
            if let symbol = image {
                plainSymbol = symbol
                image = NSImage(size: symbol.size, flipped: false) { rect in
                    symbol.draw(in: rect)
                    NSColor.white.setFill()
                    rect.fill(using: .sourceAtop)
                    return true
                }
            }
        case .ai:
            painted = .ai
            isBordered = false
            font = Theme.font(13, .semibold)
            focusRingType = .exterior
        case .quiet:
            painted = .quiet
            isBordered = false
            font = Theme.font(12.5, .semibold)
            focusRingType = .exterior
        case .destructive:
            bezelStyle = .rounded
            hasDestructiveAction = true
        case .link:
            isBordered = false
            contentTintColor = Theme.accent
            attributedTitle = NSAttributedString(string: title, attributes: [.foregroundColor: Theme.accent, .font: Theme.font(12.5)])
        case .icon:
            isBordered = false
            contentTintColor = Theme.ink2
            setAccessibilityLabel(tip)
        }
    }

    override var intrinsicContentSize: NSSize {
        guard painted != nil else { return super.intrinsicContentSize }
        let width = (title as NSString).size(withAttributes: [.font: font ?? Theme.font(12.5)]).width
        if painted == .ai { return NSSize(width: ceil(width) + (image == nil ? 0 : 20) + 32, height: 32) }   // 四周留出光晕
        return NSSize(width: ceil(width) + (image == nil ? 0 : 18) + 24, height: 28)
    }

    // 自绘的按钮改了文字或可用状态后要重画（例如“AI 分析建议（3 项）”→“重新分析”）
    override var title: String { didSet { if painted != nil { invalidateIntrinsicContentSize(); needsDisplay = true } } }
    override var isEnabled: Bool { didSet { if painted != nil { needsDisplay = true } } }

    override func draw(_ dirtyRect: NSRect) {
        guard let style = painted else { super.draw(dirtyRect); return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let textColor: NSColor
        var iconColor: NSColor?
        if !isEnabled { NSGraphicsContext.current?.cgContext.setAlpha(style == .ai ? 0.5 : 1) }
        if style == .ai {
            let pill = bounds.insetBy(dx: 3, dy: 3)
            let shape = NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2)
            switch tone {
            case .normal:
                // 先在光晕下填一层底色（渐变是裁剪绘制，带不出阴影），再画 135° 的紫蓝渐变
                NSGraphicsContext.saveGraphicsState()
                let glow = NSShadow()
                glow.shadowColor = ActionButton.aiGlow
                glow.shadowOffset = NSSize(width: 0, height: -2)
                glow.shadowBlurRadius = 5
                glow.set()
                ActionButton.aiEnd.setFill()
                shape.fill()
                NSGraphicsContext.restoreGraphicsState()
                NSGradient(starting: ActionButton.aiStart, ending: ActionButton.aiEnd)?.draw(in: shape, angle: -45)
                if isHighlighted { NSColor.black.withAlphaComponent(0.12).setFill(); shape.fill() }
                else if hovering && isEnabled { NSColor.white.withAlphaComponent(0.08).setFill(); shape.fill() }
                textColor = .white
                iconColor = .white
            case .subdued:
                ActionButton.subduedFill.setFill()
                shape.fill()
                textColor = Theme.ink
                iconColor = Theme.accent
            case .warning:
                Theme.warning.setFill()
                shape.fill()
                textColor = .white
                iconColor = .white
            }
        } else if style == .quiet {
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 8, yRadius: 8)
            Theme.surface.setFill()
            shape.fill()
            if isEnabled && (hovering || isHighlighted) {
                Theme.accent.withAlphaComponent(isHighlighted ? 0.12 : 0.06).setFill()
                shape.fill()
            }
            (isEnabled && hovering ? Theme.accent : Theme.border).setStroke()
            shape.lineWidth = 1
            shape.stroke()
            textColor = Theme.ink.withAlphaComponent(isEnabled ? 1 : 0.5)
            iconColor = Theme.accent.withAlphaComponent(isEnabled ? 1 : 0.5)
        } else if muted {
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 7, yRadius: 7)
            ActionButton.subduedFill.setFill()
            shape.fill()
            Theme.border.setStroke()
            shape.lineWidth = 1
            shape.stroke()
            textColor = Theme.muted
            iconColor = Theme.muted
        } else {
            Theme.accent.withAlphaComponent(isEnabled ? (isHighlighted ? 0.8 : 1) : 0.45).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7).fill()
            textColor = .white
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: font ?? Theme.font(12.5), .foregroundColor: textColor]
        let size = (title as NSString).size(withAttributes: attributes)
        let iconWidth: CGFloat = image == nil ? 0 : (style == .ai ? 20 : 18)
        let start = bounds.midX - (size.width + iconWidth) / 2
        if let image = (style == .accent && muted ? plainSymbol : nil) ?? image {
            let side: CGFloat = style == .ai ? 14 : 12
            let icon = NSRect(x: start, y: bounds.midY - side / 2, width: side, height: side)
            if let color = iconColor?.usingColorSpace(.sRGB) {
                // 系统图标按主题色着色（在当前外观下取色）
                NSImage(size: image.size, flipped: false) { rect in
                    image.draw(in: rect)
                    color.setFill()
                    rect.fill(using: .sourceAtop)
                    return true
                }.draw(in: icon)
            } else {
                image.draw(in: icon)
            }
        }
        (title as NSString).draw(at: NSPoint(x: start + iconWidth, y: bounds.midY - size.height / 2), withAttributes: attributes)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard painted == .quiet || painted == .ai, hoverArea == nil else { return }      // .inVisibleRect：建一次即可
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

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

    var selectedValue: String {
        get { values.indices.contains(indexOfSelectedItem) ? values[indexOfSelectedItem] : "" }
        set { if let index = values.firstIndex(of: newValue) { selectItem(at: index) } }
    }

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
        if fill != background { fill = background }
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
        // 文档宽度取固定值，由 tile() 跟随窗口更新。若像原先那样把左右两边都钉在窗口上，
        // AppKit 每秒重算窗口最小尺寸时（见 NSWindow _fromConstraintsCalculateWindowMinSize），
        // 整页几百个视图的约束都要耦合到窗口宽度、重新求解一遍：性能监控页实测因此多花约 6% CPU（单核）。
        let documentWidth = document.widthAnchor.constraint(equalToConstant: 0)
        documentWidth.priority = NSLayoutConstraint.Priority(999)
        self.documentWidth = documentWidth
        // 与原先一致：窗口拖宽时内容区（含左右留白）不超过 contentMaxWidth + 2 * padding
        let maximum = widthAnchor.constraint(lessThanOrEqualToConstant: Theme.contentMaxWidth + padding * 2)
        maximum.priority = .defaultHigh
        NSLayoutConstraint.activate([
            maximum,
            document.topAnchor.constraint(equalTo: contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            documentWidth,
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: padding),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: Theme.contentMaxWidth),
            width,
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -40),
        ])
    }

    private var documentWidth: NSLayoutConstraint?

    /// 窗口尺寸变化（以及滚动条样式变化）时更新文档宽度。
    override func tile() {
        super.tile()
        let width = contentView.bounds.width
        if let documentWidth, width > 0, abs(documentWidth.constant - width) > 0.5 { documentWidth.constant = width }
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
    private var equalHeightGroups: [[NSView]] = []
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

    func setItems(_ views: [NSView], equalHeightGroups: [[NSView]] = []) {
        items = views
        self.equalHeightGroups = equalHeightGroups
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
            let rowItems = Array(items[index..<min(items.count, index + columns)])
            let aligned = equalHeightGroups.filter { group in
                group.count > 1 && group.allSatisfy { member in rowItems.contains { $0 === member } }
            }.flatMap { $0 }
            for item in rowItems {
                // NSStackView 会把同一行的排列视图拉到行高。用容器承接这部分高度，
                // 避免展开某张卡片时，把相邻卡片的读数区和图表间距一起拉伸。
                let cell = NSView()
                cell.translatesAutoresizingMaskIntoConstraints = false
                item.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(item)
                let bottom = item.bottomAnchor.constraint(equalTo: cell.bottomAnchor)
                bottom.priority = aligned.contains { $0 === item } ? .required : .init(1)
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
