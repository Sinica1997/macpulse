// 菜单栏面板的组成部件：键值列表、进程小表、可折叠的监控模块、双轴占用图。

import AppKit

/// 面板不激活应用：原生 NSSwitch 会把开启状态画成灰色，使用主题色明确表示开关状态。
/// 保留 NSButton 的点击、空格键与辅助功能行为，不改变面板的激活策略。
final class PanelToggleSwitch: NSButton {
    private var handler: ((Bool) -> Void)?

    convenience init(_ on: Bool, label: String, handler: @escaping (Bool) -> Void) {
        self.init(frame: .zero)
        self.handler = handler
        setButtonType(.switch)
        title = ""
        isBordered = false
        focusRingType = .exterior
        state = on ? .on : .off
        target = self
        action = #selector(changed)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityLabel(label)
        setAccessibilitySubrole(.switch)
    }

    override var intrinsicContentSize: NSSize { NSSize(width: 32, height: 18) }
    override var state: NSControl.StateValue { didSet { needsDisplay = true } }
    override var isEnabled: Bool { didSet { needsDisplay = true } }
    override var isHighlighted: Bool { didSet { needsDisplay = true } }

    var isOn: Bool {
        get { state == .on }
        set { state = newValue ? .on : .off }
    }

    override func draw(_ dirtyRect: NSRect) {
        let track = NSRect(x: bounds.midX - 16, y: bounds.midY - 9, width: 32, height: 18)
        let alpha: CGFloat = isEnabled ? (isHighlighted ? 0.8 : 1) : 0.5
        (isOn ? Theme.accent : Theme.axis).withAlphaComponent(alpha).setFill()
        NSBezierPath(roundedRect: track, xRadius: 9, yRadius: 9).fill()
        NSColor.white.withAlphaComponent(isEnabled ? 1 : 0.8).setFill()
        let thumb = NSRect(x: isOn ? track.maxX - 17 : track.minX + 1, y: track.minY + 1, width: 16, height: 16)
        NSBezierPath(ovalIn: thumb).fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    @objc private func changed() { handler?(isOn) }
}

/// 键值列表：左侧可带色块的标签，右侧数值。
final class KeyValueList: NSView {
    private var values: [String: Label] = [:]
    private var titles: [String: Label] = [:]

    convenience init(_ rows: [(key: String, title: String, swatch: NSColor?)], valueAlignment: NSTextAlignment = .right) {
        self.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = VStack(spacing: 5)
        let titleWidth = rows.map { ceil(($0.title as NSString).size(withAttributes: [.font: Theme.font(12)]).width) }.max() ?? 0
        for row in rows {
            let line = HStack(spacing: 6)
            if let swatch = row.swatch { line.add(BoxView(fill: swatch, radius: 2).constrain(width: 8, height: 8)) }
            let value = Label("—", size: 12, weight: .medium, digits: true)
            value.alignment = valueAlignment
            value.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            let title = Label(row.title, size: 12, color: Theme.ink2)
            if valueAlignment == .left {
                title.constrain(width: titleWidth)
                line.add(title).add(value).addSpacer(minimum: 6)
            } else {
                line.add(title).addSpacer(minimum: 6).add(value)
            }
            values[row.key] = value
            titles[row.key] = title
            stack.add(line)
        }
        addSubview(stack)
        stack.pin(to: self)
    }

    func set(_ key: String, _ text: String, color: NSColor = Theme.ink, tip: String? = nil) {
        guard let label = values[key] else { return }
        label.set(text, color: color)
        if let tip = tip, label.toolTip != tip { label.toolTip = tip }
    }

    func setTitle(_ key: String, _ text: String) { titles[key]?.set(text) }
}

/// 面板里的进程排行：固定显示占用最多的前 5 个，不滚动。行视图固定复用，只更新内容；
/// 不足 5 个时只显示实际的行，从上往下紧挨着排列。
final class PanelProcessList: NSView {
    static let maximumEntries = 5

    struct Entry {
        var key: String
        var name: String
        var appPath: String?
        var values: [String]
        var tip: String
        var row: ProcessRow?
    }

    private final class RowView: NSView {
        let icon = NSImageView()
        let name = Label("", size: 11.5)
        var values: [Label] = []
        var kill: ActionButton!
        var entry: Entry?

        init(columns: Int, onKill: @escaping (Entry) -> Void) {
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.constrain(width: 18, height: 18)
            let row = HStack(spacing: 6)
            row.add(icon).add(name).addSpacer(minimum: 4)
            for _ in 0..<columns {
                let value = Label("", size: columns > 1 ? 10.5 : 11.5, digits: true)
                value.alignment = .right
                value.constrain(width: columns > 1 ? 70 : 78)
                values.append(value)
                row.add(value)
            }
            kill = ActionButton("结束", style: .link) { [weak self] in if let entry = self?.entry { onKill(entry) } }
            kill.attributedTitle = NSAttributedString(string: "结束", attributes: [.foregroundColor: Theme.critical, .font: Theme.font(11)])
            kill.constrain(width: 34)
            row.add(kill)
            addSubview(row)
            row.pin(to: self, insets: NSEdgeInsets(top: 3, left: 0, bottom: 3, right: 0))
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }

    private let title = Label("", size: 11, color: Theme.muted)
    private var rows: [RowView] = []
    private let showsKill: Bool
    private let columnCount: Int
    private let rowStack = VStack(spacing: 0)
    private let emptyNote = Label("", size: 11, color: Theme.muted, lines: 2)
    private var shownCount = -1
    var onKill: ((ProcessRow) -> Void)?
    /// 显示的行数变了（列表变高或变矮）：面板据此重新计算高度。
    var onLayoutChange: (() -> Void)?

    init(columns: [String], showsKill: Bool = true) {
        self.showsKill = showsKill
        self.columnCount = columns.count
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = VStack(spacing: 0)
        let header = HStack(spacing: 6)
        header.add(title).addSpacer()
        for column in columns {
            let label = Label(column, size: 10.5, color: Theme.muted)
            label.alignment = .left
            label.constrain(width: columns.count > 1 ? 70 : 78)
            header.add(label)
        }
        header.add(Label(showsKill ? "操作" : "", size: 10.5, color: Theme.muted).constrain(width: 34))
        stack.add(header, spacingAfter: 3)
        // 行直接排在标题下面：之前放在固定高度的滚动区里，行数少时被居中，上方空出一大块
        stack.add(rowStack, spacingAfter: 3).add(emptyNote)
        addSubview(stack)
        stack.pin(to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ entries: [Entry], emptyNote: String) {
        let shown = Array(entries.prefix(Self.maximumEntries))
        title.set(shown.isEmpty ? "程序占用" : "占用最多的 \(shown.count) 项")
        self.emptyNote.set(emptyNote)
        self.emptyNote.isHidden = !shown.isEmpty
        rowStack.isHidden = shown.isEmpty
        while rows.count < shown.count {
            let row = RowView(columns: columnCount) { [weak self] entry in
                if let process = entry.row { self?.onKill?(process) }
            }
            row.kill.isHidden = !showsKill
            rows.append(row)
            rowStack.add(row)
        }
        for (index, row) in rows.enumerated() {
            guard index < shown.count else { row.isHidden = true; row.entry = nil; continue }
            let entry = shown[index]
            row.isHidden = false
            if row.entry?.key != entry.key || row.entry?.name != entry.name {
                AppIconCache.shared.load(into: row.icon, forApp: entry.appPath)
                row.name.set(entry.name)
                row.name.toolTip = entry.tip
            }
            row.entry = entry
            for (label, value) in zip(row.values, entry.values) { label.set(value) }
            row.kill.isEnabled = entry.row != nil
        }
        if shown.count != shownCount {
            shownCount = shown.count
            onLayoutChange?()
        }
    }
}

/// CPU 与内存的占用走势（两条曲线共用时间轴，数值各用一侧的刻度）。
/// 面板里显示最近 10 分钟；主窗口里横轴跟随性能页所选的时段。
final class DualAxisChartView: NSView {
    struct Point { var t: Double; var cpu: Double?; var memory: Double?; var gap: Bool }
    var points: [Point] = [] { didSet { dataChanged() } }
    /// 横轴覆盖的时长（秒）与右端时间。
    var seconds: Double = 600 { didSet { dataChanged() } }
    var end: Double = Date().timeIntervalSince1970 { didSet { dataChanged() } }
    var emptyText = "正在采集程序占用…"
    var chartHeight: CGFloat = 126 { didSet { invalidateIntrinsicContentSize() } }
    var onHover: ((Point?) -> Void)?
    private var tracking: NSTrackingArea?
    /// 悬停光标与圆点画在单独的透明层上：鼠标移动不再重画曲线、刻度和文字
    /// （之前每个鼠标事件都整张重画，在这张图上移动鼠标约占 20–28% CPU）。
    private let overlay = ChartHoverView()
    private var hovered: Point?
    private var hoverX: CGFloat?
    private let hoverThrottle = HoverThrottle()
    /// 上次绘制底图时的数据与刻度，悬停层沿用同一套坐标。
    private var layout: (rows: [Point], from: Double, cpuHigh: Double, memoryHigh: Double)?
    private static let margin = (left: CGFloat(33), right: CGFloat(46), top: CGFloat(12), bottom: CGFloat(20))

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: chartHeight) }

    convenience init() {
        self.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        overlay.frame = bounds
        overlay.autoresizingMask = [.width, .height]
        overlay.drawContent = { [weak self] in self?.drawHover() }
        addSubview(overlay)
    }

    convenience init(height: CGFloat) {
        self.init()
        chartHeight = height
    }

    private func dataChanged() {
        needsDisplay = true
        overlay.needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // .inVisibleRect 会自动跟随可见区域：只建一次。滚动时 AppKit 每一步都会调用这里，重建会拖慢滚动
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    /// 只有对应的读数换了才更新：重画旧、新两处光标所在的窄条，并通知读数显示。
    override func mouseMoved(with event: NSEvent) {
        hoverX = convert(event.locationInWindow, from: nil).x
        hoverThrottle.schedule { [weak self] in self?.applyHover() }
    }

    private func applyHover() {
        let row = hoverX.flatMap(nearest(to:))
        guard row?.t != hovered?.t else { return }
        invalidateCursor(hovered)
        hovered = row
        invalidateCursor(row)
        onHover?(row)
    }

    override func mouseExited(with event: NSEvent) {
        hoverX = nil
        guard hovered != nil else { return }
        invalidateCursor(hovered)
        hovered = nil
        onHover?(nil)
    }

    private func x(of t: Double, from: Double) -> CGFloat {
        let m = DualAxisChartView.margin
        return m.left + CGFloat((t - from) / seconds) * (bounds.width - m.left - m.right)
    }

    private func nearest(to hover: CGFloat) -> Point? {
        let m = DualAxisChartView.margin
        let width = bounds.width - m.left - m.right
        guard let layout, !layout.rows.isEmpty, width > 20 else { return nil }
        let target = layout.from + Double(max(0, min(1, (hover - m.left) / width))) * seconds
        return layout.rows.min { abs($0.t - target) < abs($1.t - target) }
    }

    private func invalidateCursor(_ row: Point?) {
        guard let row, let layout else { return }
        let x = x(of: row.t, from: layout.from)
        overlay.setNeedsDisplay(NSRect(x: x - 5, y: 0, width: 10, height: bounds.height))
    }

    private func drawHover() {
        let m = DualAxisChartView.margin
        let height = bounds.height - m.top - m.bottom
        guard let row = hovered, let layout, height > 20 else { return }
        let x = x(of: row.t, from: layout.from)
        func y(_ value: Double, _ high: Double) -> CGFloat { m.top + height * CGFloat(1 - max(0, min(1, value / high))) }
        Theme.muted.setStroke()
        let cursor = NSBezierPath()
        cursor.move(to: NSPoint(x: x, y: m.top)); cursor.line(to: NSPoint(x: x, y: bounds.height - m.bottom))
        cursor.setLineDash([2, 3], count: 2, phase: 0)
        cursor.stroke()
        for (value, high, color) in [(row.cpu, layout.cpuHigh, Theme.color(for: .cpu)), (row.memory, layout.memoryHigh, Theme.color(for: .mem))] {
            guard let value = value else { continue }
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: x - 3, y: y(value, high) - 3, width: 6, height: 6)).fill()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let W = bounds.width, H = bounds.height
        let ml = DualAxisChartView.margin.left, mr = DualAxisChartView.margin.right
        let mt = DualAxisChartView.margin.top, mb = DualAxisChartView.margin.bottom
        let width = W - ml - mr, height = H - mt - mb
        guard width > 20, height > 20 else { layout = nil; return }
        let now = end, from = now - seconds
        let rows = points.filter { $0.t >= from && $0.t <= now + 1 }
        let maximumCPU = rows.compactMap(\.cpu).max() ?? 0
        let cpuHigh = [1.0, 2, 5, 10, 20, 50, 100].first { $0 >= maximumCPU * 1.1 } ?? 100
        let maximumMemory = max(1e6, rows.compactMap(\.memory).max() ?? 0)
        let step = pow(10, floor(log10(maximumMemory)))
        let memoryHigh = ceil(maximumMemory * 1.1 / step) * step
        layout = (rows, from, cpuHigh, memoryHigh)
        func X(_ t: Double) -> CGFloat { ml + CGFloat((t - from) / seconds) * width }
        func Y(_ value: Double, _ high: Double) -> CGFloat { mt + height * CGFloat(1 - max(0, min(1, value / high))) }
        func text(_ string: String, _ point: NSPoint, _ anchor: NSTextAlignment = .left, _ color: NSColor = Theme.muted) {
            let attributed = NSAttributedString(string: string, attributes: [.font: Theme.digits(9), .foregroundColor: color])
            let size = attributed.size()
            attributed.draw(at: NSPoint(x: anchor == .right ? point.x - size.width : anchor == .center ? point.x - size.width / 2 : point.x, y: point.y))
        }
        for fraction in [0.0, 0.5, 1.0] {
            let y = Y(fraction, 1).rounded() + 0.5
            Theme.grid.setStroke()
            let line = NSBezierPath()
            line.move(to: NSPoint(x: ml, y: y)); line.line(to: NSPoint(x: W - mr, y: y))
            line.stroke()
            let cpuLabel = cpuHigh * fraction
            text((cpuLabel == cpuLabel.rounded() ? String(format: "%.0f", cpuLabel) : String(format: "%.1f", cpuLabel)) + "%",
                 NSPoint(x: ml - 5, y: y - 6), .right, Theme.color(for: .cpu))
            text(formatBytes(memoryHigh * fraction), NSPoint(x: W - mr + 5, y: y - 6), .left, Theme.color(for: .mem))
        }
        // 面板的 10 分钟窗口用“N 分钟前”，更长的时段（主窗口可切换到 1 小时、1 天、保留期）用钟点。
        let formatter = seconds > 86_400 ? ChartFormatters.dayTime : ChartFormatters.time
        func timeLabel(_ age: Double) -> String {
            if age == 0 { return "现在" }
            if seconds <= 1200 { return "\(Int((seconds * age / 60).rounded())) 分钟前" }
            return formatter.string(from: Date(timeIntervalSince1970: now - seconds * age))
        }
        text(timeLabel(1), NSPoint(x: ml, y: H - 13))
        text(timeLabel(0.5), NSPoint(x: X(now - seconds / 2), y: H - 13), .center)
        text(timeLabel(0), NSPoint(x: W - mr, y: H - 13), .right)
        for (useCPU, high, color) in [(true, cpuHigh, Theme.color(for: .cpu)), (false, memoryHigh, Theme.color(for: .mem))] {
            let path = NSBezierPath()
            var active = false
            var last: NSPoint?
            for row in rows {
                guard let value = useCPU ? row.cpu : row.memory, value.isFinite else { active = false; continue }
                let point = NSPoint(x: X(row.t), y: Y(value, high))
                // 历史点可能按分钟或更长间隔汇总，断线由数据的中断标记决定。
                if !active || row.gap { path.move(to: point) } else { path.line(to: point) }
                active = true
                last = point
            }
            guard !path.isEmpty else { continue }
            path.lineWidth = 1.8
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            color.setStroke()
            path.stroke()
            if let last = last {
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: last.x - 2.4, y: last.y - 2.4, width: 4.8, height: 4.8)).fill()
            }
        }
        if rows.isEmpty {
            text(emptyText, NSPoint(x: ml + width / 2, y: mt + height / 2 - 6), .center)
        }
    }
}

/// 面板中的一个可折叠模块：摘要行（图标、标题、小图、数值）+ 展开后的详情。
final class PanelModule: BoxView {
    let metric: Metric?
    private let titleLabel: Label
    private let subLabel: Label
    private let valueLabel = Label("—", size: 17, weight: .semibold, digits: true)
    private let secondaryValue = Label("", size: 10.5, weight: .medium, digits: true)
    private let chevron = NSImageView(image: .symbol("chevron.right", size: 10, weight: .semibold))
    let mini: SparklineView
    private let header = NSView()
    /// 头部 + 展开后的内容。收起时把内容整个摘下来，不只是隐藏：隐藏的内容仍带着按整行宽度建好的约束，
    /// 会把半宽卡片撑宽、把同排另一张挤窄（展开再收起后同排两张卡片不再等宽）。
    private let column = VStack(spacing: 0)
    private let bodyHost = VStack(spacing: 10)
    private var bodyBuilt = false
    private var buildBody: (() -> [NSView])?
    private let icon: NSImageView
    private let trailing: NSView?
    private var halfWidth = false
    private var smallValue = false
    private var miniWidth: NSLayoutConstraint!
    private var valueWidth: NSLayoutConstraint!
    var onToggle: (() -> Void)?
    private(set) var isExpanded = false

    init(metric: Metric?, title: String, symbol: String, color: NSColor, trailing: NSView? = nil,
         subtitle: Label? = nil, showsSubtitle: Bool = true, body: @escaping () -> [NSView]) {
        self.metric = metric
        self.trailing = trailing
        subLabel = subtitle ?? Label("正在采集…", size: 11, color: Theme.muted)
        titleLabel = Label(title, size: 12, weight: .semibold)
        icon = NSImageView(image: .symbol(symbol, size: 14))
        mini = SparklineView(width: 50, height: 20, color: color)
        buildBody = body
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        fill = nil; stroke = Theme.border; radius = 10
        icon.contentTintColor = color
        icon.constrain(width: 17, height: 17)
        chevron.contentTintColor = Theme.muted
        chevron.constrain(width: 10)
        valueLabel.alignment = metric == .disk || metric == .net ? .left : .right
        secondaryValue.alignment = .right
        secondaryValue.isHidden = true
        miniWidth = mini.widthAnchor.constraint(equalToConstant: 50)
        miniWidth.isActive = true
        mini.constrain(height: 20)
        valueWidth = valueLabel.widthAnchor.constraint(equalToConstant: 80)
        valueWidth.priority = .defaultHigh
        valueLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        // 标题与副标题优先完整显示（弹窗宽度固定，不会因此撑宽）；之前与文字列的贴合优先级相同，
        // 整行卡片的多余宽度全给了中间的空白，“网络”“8 个核心”等被截成省略号
        titleLabel.setContentCompressionResistancePriority(.init(300), for: .horizontal)
        subLabel.setContentCompressionResistancePriority(.init(300), for: .horizontal)
        header.translatesAutoresizingMaskIntoConstraints = false
        subLabel.isHidden = !showsSubtitle
        buildHeader()
        column.add(header)
        bodyHost.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 10, right: 10)
        addSubview(column)
        column.pin(to: self)
        header.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(toggle)))
        header.setAccessibilityRole(.disclosureTriangle)
        header.setAccessibilityLabel(title)
        setAccessibilityLabel(title)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func toggle() { setExpanded(!isExpanded) }

    func setEditing(_ editing: Bool) { chevron.isHidden = editing }

    func setHalfWidth(_ half: Bool) {
        guard halfWidth != half else { return }
        halfWidth = half
        buildHeader()
        updateValueFont()
    }

    private func buildHeader() {
        for view in header.subviews { view.removeFromSuperview() }
        valueWidth.isActive = false
        miniWidth.constant = halfWidth ? 40 : 50
        let content: NSView
        if halfWidth {
            let heading = HStack(spacing: 5)
            heading.add(icon).add(titleLabel).addSpacer().add(chevron)
            let stack = VStack(spacing: 3)
            stack.add(heading)
            if let trailing = trailing {
                stack.add(trailing)
            } else {
                valueLabel.alignment = .left
                let reading = HStack(spacing: 4)
                reading.add(valueLabel).addSpacer().add(mini)
                stack.add(reading)
            }
            stack.add(subLabel).add(secondaryValue)
            content = stack
        } else {
            valueLabel.alignment = metric == .disk || metric == .net ? .left : .right
            valueWidth.isActive = true
            let texts = VStack(spacing: 0)
            texts.add(titleLabel).add(subLabel)
            let row = HStack(spacing: 7)
            row.add(icon).add(texts).addSpacer(minimum: 2)
            if let trailing = trailing {
                row.add(trailing)
            } else {
                let values = VStack(spacing: 1)
                values.add(valueLabel).add(secondaryValue)
                row.add(mini).add(values)
            }
            row.add(chevron)
            content = row
        }
        header.addSubview(content)
        content.pin(to: header, insets: NSEdgeInsets(top: halfWidth ? 8 : 6, left: 9, bottom: halfWidth ? 8 : 6, right: 9))
    }

    private func updateValueFont() {
        valueLabel.font = smallValue ? Theme.digits(11, .medium) : Theme.digits(halfWidth ? 22 : 17, .semibold)
        valueLabel.maximumNumberOfLines = smallValue ? 2 : 1
    }

    func setExpanded(_ expanded: Bool) {
        guard expanded != isExpanded else { return }
        isExpanded = expanded
        if expanded, !bodyBuilt {
            bodyBuilt = true
            bodyHost.add(Divider())
            for view in buildBody?() ?? [] { bodyHost.add(view) }
            buildBody = nil
        }
        if expanded { column.add(bodyHost) }
        else { column.removeArrangedSubview(bodyHost); bodyHost.removeFromSuperview() }
        chevron.image = .symbol(expanded ? "chevron.down" : "chevron.right", size: 10, weight: .semibold)
        onToggle?()
    }

    func setSummary(value: String, sub: String, small: Bool = false, color: NSColor = Theme.ink, subColor: NSColor = Theme.muted) {
        valueLabel.set(value, color: color)
        subLabel.set(sub, color: subColor)
        if smallValue != small || valueLabel.font?.pointSize != (small ? 11 : halfWidth ? 22 : 17) {
            smallValue = small
            updateValueFont()
        }
    }

    func setSecondaryValue(_ text: String, color: NSColor = Theme.muted) {
        secondaryValue.set(text, color: color)
        secondaryValue.isHidden = text.isEmpty
    }
}
