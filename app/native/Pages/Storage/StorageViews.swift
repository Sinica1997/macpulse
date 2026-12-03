// 增长排行、存储感知、大文件共用的界面部件：热力条、趋势小图、面积图、路径栏等。
// 图形都用 Core Graphics 直接绘制；表格里的每个单元格只有一个视图。

import AppKit

/// 扫描数据还不能用时的说明。
enum ScanDataNotice {
    static let noScan = "暂无扫描记录，扫描后可查看目录占用与增长"

    /// 数据可用时返回 nil。
    static func message(_ store: ReportStore?) -> String? {
        guard let store = store else { return noScan }
        if store.data != nil { return nil }
        if store.loading { return "正在读取扫描数据…" }
        guard let error = store.error, !error.isEmpty else { return noScan }
        return error.contains("扫描数据") ? error : "无法读取扫描数据：" + error
    }
}

/// 页面骨架：页头固定在顶部，下面是内容区。左右留白、内容限宽与 PageScrollView 一致。
enum SpacePageLayout {
    /// 列表页：`body` 与页头同宽，填满页头以下的全部高度（只有表格自己滚动）。
    static func install(head: NSView, filling body: NSView, in root: NSView) {
        head.translatesAutoresizingMaskIntoConstraints = false
        body.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(body)
        root.addSubview(head)
        NSLayoutConstraint.activate(headConstraints(head, in: root) + [
            body.topAnchor.constraint(equalTo: head.bottomAnchor, constant: 12), body.leadingAnchor.constraint(equalTo: head.leadingAnchor),
            body.widthAnchor.constraint(equalTo: head.widthAnchor), body.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
        ])
    }

    fileprivate static func headConstraints(_ head: NSView, in box: NSView) -> [NSLayoutConstraint] {
        let padding = Theme.pagePadding
        let width = head.widthAnchor.constraint(equalTo: box.widthAnchor, constant: -padding * 2)
        width.priority = .defaultHigh
        return [
            head.topAnchor.constraint(equalTo: box.topAnchor, constant: 18),
            head.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: padding),
            head.widthAnchor.constraint(lessThanOrEqualToConstant: Theme.contentMaxWidth),
            width,
        ]
    }

    /// 一行控件：不随页面拉高。
    static func row(spacing: CGFloat = 10) -> HStack {
        let row = HStack(spacing: spacing)
        row.setHuggingPriority(.required, for: .vertical)
        return row
    }

    /// 控件前的小字说明（“类型”“显示”等）。
    static func caption(_ text: String) -> Label { Label(text, size: 12, color: Theme.muted) }
}

/// 固定在滚动页面顶部的页头（标题、时段、路径栏）：内容从它下面滚过。
/// 页头的高度算在滚动内容里（内容顶部留出同样高的空位），整页截图时不会少一截。
final class SpaceStickyHeader: BoxView {
    private let line = Divider()
    private weak var scroll: PageScrollView?
    private var observer: NSObjectProtocol?

    /// 把 `head` 固定在 `root` 顶部，`scroll` 铺满 `root`。要在往 `scroll.stack` 里加内容之前调用。
    convenience init(head: NSView, over scroll: PageScrollView, in root: NSView) {
        self.init(fill: Theme.page)
        self.scroll = scroll
        head.translatesAutoresizingMaskIntoConstraints = false
        addSubview(head)
        addSubview(line)
        line.isHidden = true
        root.addSubview(scroll)
        scroll.pin(to: root)
        root.addSubview(self)
        // 内容顶部的空位：PageScrollView 自己已有 18 点的上边距
        let spacer = NSView()
        scroll.stack.add(spacer)
        NSLayoutConstraint.activate(SpacePageLayout.headConstraints(head, in: self) + [
            bottomAnchor.constraint(equalTo: head.bottomAnchor, constant: 4),
            line.leadingAnchor.constraint(equalTo: leadingAnchor), line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
            topAnchor.constraint(equalTo: root.topAnchor), leadingAnchor.constraint(equalTo: root.leadingAnchor),
            trailingAnchor.constraint(equalTo: root.trailingAnchor),
            spacer.heightAnchor.constraint(equalTo: heightAnchor, constant: -18),
        ])
        // 内容滚到页头下面时，页头底部显示一条分隔线（只在滚动时触发，没有定时任务）
        scroll.contentView.postsBoundsChangedNotifications = true
        observer = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            guard let self = self, let clip = self.scroll?.contentView else { return }
            let scrolled = clip.bounds.minY > 1
            if self.line.isHidden == scrolled { self.line.isHidden = !scrolled }
        }
    }

    deinit {
        if let observer = observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// 页头盖住了滚动区的顶部：滚动条从页头下方开始。
    override func layout() {
        super.layout()
        if let scroll = scroll, abs(scroll.scrollerInsets.top - bounds.height) > 0.5 {
            scroll.scrollerInsets = NSEdgeInsets(top: bounds.height, left: 0, bottom: 0, right: 0)
        }
    }
}

/// 用闭包响应的菜单项。
final class SpaceMenuItem: NSMenuItem {
    private var handler: (() -> Void)?

    convenience init(_ title: String, handler: @escaping () -> Void) {
        self.init(title: title, action: #selector(fire), keyEquivalent: "")
        self.handler = handler
        target = self
    }

    @objc private func fire() { handler?() }
}

/// 表格在当前宽度下放得下哪些列。名称、AI 建议和操作三列始终保留：窗口变窄时宁可少显示几列，也不让操作按钮被挤出去。
enum SpaceColumns {
    /// FileTableView 固定占用的宽度：名称列的最小宽度、AI 建议列、操作列，以及每列之间的间距。
    private static let nameMinimum: CGFloat = 160, fixed: CGFloat = 92 + 108, spacing: CGFloat = 10

    /// 宽度不够时按 `droppable` 的顺序依次去掉几列，返回留下的列。`available` 不大于 0（还没有排版）时全部保留。
    static func fitting(_ columns: [(key: String, width: CGFloat)], droppable: [String], available: CGFloat) -> [String] {
        var kept = columns
        func needed() -> CGFloat { nameMinimum + fixed + kept.reduce(0) { $0 + $1.width } + spacing * CGFloat(kept.count + 3) }
        for key in droppable where available > 0 && needed() > available { kept.removeAll { $0.key == key } }
        return kept.map(\.key)
    }

    /// 某一列右侧各列（含 AI 建议和操作）占用的宽度：列表下方的补充行据此与表格对齐。
    static func trailing(after key: String, in visible: [String], widths: [(key: String, width: CGFloat)]) -> CGFloat {
        guard let index = visible.firstIndex(of: key) else { return 0 }
        let right = visible[(index + 1)...].reduce(0) { total, name in total + (widths.first { $0.key == name }?.width ?? 0) + spacing }
        return right + fixed + spacing * 2 + spacing / 2
    }
}

// MARK: - 热力条

/// 热力色：增长偏红、减少偏绿，由浅到深。
enum HeatPalette {
    static let upLow = NSColor.dynamic(0xf2a99c, 0x5a2622), upHigh = NSColor.dynamic(0xa8201a, 0xff7a6b)
    static let downLow = NSColor.dynamic(0xa9dba9, 0x1f4423), downHigh = NSColor.dynamic(0x1b6e1b, 0x5ad16a)

    /// 某个比例对应的颜色。只在绘制过程中调用（按当前外观取色）。
    static func color(up: Bool, fraction: Double) -> NSColor {
        let low = up ? upLow : downLow, high = up ? upHigh : downHigh
        let from = low.usingColorSpace(.sRGB) ?? low, to = high.usingColorSpace(.sRGB) ?? high
        return from.blended(withFraction: CGFloat(max(0, min(1, fraction))), of: to) ?? to
    }

    /// “新出现”的斜纹。
    static func stripe(_ rect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: rect).addClip()
        NSColor(white: 1, alpha: 0.45).setStroke()
        var x = rect.minX - rect.height
        while x < rect.maxX {
            let line = NSBezierPath()
            line.move(to: NSPoint(x: x, y: rect.maxY))
            line.line(to: NSPoint(x: x + rect.height, y: rect.minY))
            line.lineWidth = 1.6
            line.stroke()
            x += 5
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// 靠右的数值，可带热力条（增长量、增长率、变化）：下方细条的长度和颜色深浅表示它相对本页最大值的比例。
final class HeatValueView: NSView {
    enum Tone { case ink, muted, up, down }

    struct Content: Equatable {
        var text = "—"
        var tone = Tone.muted
        var weight = NSFont.Weight.medium
        /// “新出现”这类标签：加一圈描边。
        var outlined = false
        /// 热力条的长度（0–1）；nil 表示不画。
        var heat: Double?
        /// 热力条画成斜纹（新出现）。
        var striped = false
        /// 数值下方的第二行小字（窗口较窄、放不下“变化”一列时，把变化写在大小下面）。
        var note: String?
        var noteTone = Tone.muted
    }

    var content = Content() {
        didSet {
            guard content != oldValue else { return }
            needsDisplay = true
            setAccessibilityValue([content.text, content.note].compactMap { $0 }.joined(separator: "，"))
        }
    }
    /// 所在的表格行是否高亮（从其他页面定位过来的项目）。每次填入数据都要设置：行视图在滚动时会被复用。
    var rowHighlighted = false { didSet { applyRowHighlight(retry: true) } }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 32) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        // 文字是画出来的：让辅助功能也读得到
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityValue(content.text)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // 单元格在填入数据之后才被放进表格行，所以进入窗口时再设置一次
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyRowHighlight(retry: false)
    }

    /// 给所在的表格行铺上（或去掉）高亮底色。
    private func applyRowHighlight(retry: Bool) {
        var ancestor = superview
        while let candidate = ancestor, !(candidate is NSTableRowView) { ancestor = candidate.superview }
        guard let row = ancestor as? NSTableRowView else {
            // 还没有放进表格行：等表格把它放好之后再试一次
            if retry { DispatchQueue.main.async { [weak self] in self?.applyRowHighlight(retry: false) } }
            return
        }
        let wanted: NSColor = rowHighlighted ? Theme.highlight : .clear
        if row.backgroundColor != wanted { row.backgroundColor = wanted }
    }

    private func color(_ tone: Tone) -> NSColor {
        switch tone {
        case .ink: return Theme.ink
        case .muted: return Theme.muted
        case .up: return Theme.upText
        case .down: return Theme.downText
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let color = self.color(content.tone)
        let font = content.outlined ? Theme.font(12) : Theme.digits(12.5, content.weight)
        let text = NSAttributedString(string: content.text, attributes: [.font: font, .foregroundColor: color])
        let size = text.size()
        let textHeight: CGFloat = content.outlined ? 18 : ceil(size.height)
        let note = content.note.map { NSAttributedString(string: $0, attributes: [.font: Theme.digits(10.5, .medium), .foregroundColor: self.color(content.noteTone)]) }
        let noteSize = note?.size() ?? .zero
        let noteHeight = note == nil ? 0 : ceil(noteSize.height)
        let barHeight: CGFloat = 5, gap: CGFloat = 4
        let top = floor((bounds.height - textHeight - noteHeight - (content.heat == nil ? 0 : gap + barHeight)) / 2)
        if content.outlined {
            let box = NSRect(x: bounds.maxX - size.width - 14, y: top, width: size.width + 14, height: 18)
            let outline = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 8.5, yRadius: 8.5)
            color.withAlphaComponent(0.45).setStroke()
            outline.lineWidth = 1
            outline.stroke()
            text.draw(at: NSPoint(x: box.minX + 7, y: top + (18 - size.height) / 2))
        } else {
            text.draw(at: NSPoint(x: bounds.maxX - size.width, y: top))
        }
        note?.draw(at: NSPoint(x: bounds.maxX - noteSize.width, y: top + textHeight))
        guard let heat = content.heat else { return }
        let trackWidth = min(88, bounds.width)
        let track = NSRect(x: bounds.maxX - trackWidth, y: top + textHeight + noteHeight + gap, width: trackWidth, height: barHeight)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: track, xRadius: barHeight / 2, yRadius: barHeight / 2).addClip()
        Theme.track.setFill()
        track.fill()
        let width = max(3, trackWidth * CGFloat(heat))
        let bar = NSRect(x: track.maxX - width, y: track.minY, width: width, height: barHeight)
        HeatPalette.color(up: content.tone != .down, fraction: heat).setFill()
        NSBezierPath(roundedRect: bar, xRadius: barHeight / 2, yRadius: barHeight / 2).fill()
        if content.striped { HeatPalette.stripe(bar) }
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// 热力条的图例。
final class HeatLegendView: NSView {
    private final class Swatch: NSView {
        enum Style { case up, down, new }
        private var style = Style.up

        override var intrinsicContentSize: NSSize { NSSize(width: 44, height: 5) }

        convenience init(_ style: Style) {
            self.init(frame: .zero)
            self.style = style
            translatesAutoresizingMaskIntoConstraints = false
            setContentHuggingPriority(.required, for: .horizontal)
        }

        override func draw(_ dirtyRect: NSRect) {
            NSBezierPath(roundedRect: bounds, xRadius: 2.5, yRadius: 2.5).addClip()
            switch style {
            case .up: NSGradient(starting: HeatPalette.upLow, ending: HeatPalette.upHigh)?.draw(in: bounds, angle: 0)
            case .down: NSGradient(starting: HeatPalette.downLow, ending: HeatPalette.downHigh)?.draw(in: bounds, angle: 0)
            case .new:
                HeatPalette.upHigh.setFill()
                bounds.fill()
                HeatPalette.stripe(bounds)
            }
        }
    }

    private let row = HStack(spacing: 6)
    private var signature = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        row.pin(to: self)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// `rate` 为 true 时是增长率的图例（只有增长）；否则是变化量的图例（增长与减少）。
    func show(rate: Bool, hasNew: Bool = false) {
        isHidden = false
        let wanted = "\(rate)|\(hasNew)"
        guard wanted != signature else { return }
        signature = wanted
        row.removeAll()
        func item(_ style: Swatch.Style, _ text: String, gap: Bool) {
            row.add(Swatch(style)).add(Label(text, size: 12, color: Theme.ink2))
            if gap, let last = row.arrangedSubviews.last { row.setCustomSpacing(14, after: last) }
        }
        item(.up, rate ? "增长率" : "增长", gap: !rate || hasNew)
        if !rate { item(.down, "减少", gap: hasNew) }
        if hasNew { item(.new, "新出现", gap: false) }
    }

    func hide() { isHidden = true }
}

// MARK: - 趋势小图与占比条

/// 迷你走势线：按时间画一条线，末端一个圆点（每一项用自己的刻度）。
final class TrendSparkView: NSView {
    private var points: [(t: Double, value: Double)] = []
    private var fixedWidth: CGFloat?
    private var fixedHeight: CGFloat = 24

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: fixedWidth ?? NSView.noIntrinsicMetric, height: fixedHeight) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    convenience init(width: CGFloat?, height: CGFloat) {
        self.init(frame: .zero)
        fixedWidth = width
        fixedHeight = height
    }

    func set(_ newPoints: [(t: Double, value: Double)]) {
        let same = newPoints.count == points.count && zip(newPoints, points).allSatisfy { $0.t == $1.t && $0.value == $1.value }
        guard !same else { return }
        points = newPoints
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard points.count > 1, let first = points.first, let last = points.last else { return }
        let pad: CGFloat = 4
        var low = points.map(\.value).min() ?? 0, high = points.map(\.value).max() ?? 0
        if high == low { high += 1; low -= 1 }
        let span = last.t - first.t == 0 ? 1 : last.t - first.t
        func position(_ point: (t: Double, value: Double)) -> NSPoint {
            NSPoint(x: pad + CGFloat((point.t - first.t) / span) * (bounds.width - 2 * pad),
                    y: pad + CGFloat(1 - (point.value - low) / (high - low)) * (bounds.height - 2 * pad))
        }
        let line = NSBezierPath()
        for (index, point) in points.enumerated() {
            if index == 0 { line.move(to: position(point)) } else { line.line(to: position(point)) }
        }
        line.lineWidth = 1.5
        line.lineJoinStyle = .round
        line.lineCapStyle = .round
        Theme.muted.setStroke()
        line.stroke()
        let end = position(last)
        let dot = NSBezierPath(ovalIn: NSRect(x: end.x - 3, y: end.y - 3, width: 6, height: 6))
        Theme.accent.setFill()
        dot.fill()
        Theme.surface.setStroke()
        dot.lineWidth = 1.5
        dot.stroke()
    }
}

/// 占比条：长度表示这一项相对列表中最大一项的大小。
final class ShareBarView: NSView {
    var fraction: Double? { didSet { if fraction != oldValue { needsDisplay = true } } }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 10) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        guard let fraction = fraction, fraction > 0 else { return }
        let width = max(2, bounds.width * CGFloat(min(1, fraction)))
        let bar = NSRect(x: 0, y: 0, width: width, height: bounds.height)
        Theme.accent.setFill()
        // 左端平直、右端圆角
        let radius = min(4, width / 2)
        let path = NSBezierPath()
        path.move(to: NSPoint(x: bar.minX, y: bar.minY))
        path.line(to: NSPoint(x: bar.maxX - radius, y: bar.minY))
        path.appendArc(withCenter: NSPoint(x: bar.maxX - radius, y: bar.minY + radius), radius: radius, startAngle: 270, endAngle: 0)
        path.line(to: NSPoint(x: bar.maxX, y: bar.maxY - radius))
        path.appendArc(withCenter: NSPoint(x: bar.maxX - radius, y: bar.maxY - radius), radius: radius, startAngle: 0, endAngle: 90)
        path.line(to: NSPoint(x: bar.minX, y: bar.maxY))
        path.close()
        path.fill()
    }
}

// MARK: - 面积图

/// 矩形树图：每一块的面积与大小成正比。点击文件夹进入，悬停显示完整名称与大小，右键是 Finder 相关操作。
final class TreemapView: NSView {
    private static let palette: [NSColor] = [Theme.series[6], Theme.series[0], Theme.series[2], Theme.series[4], Theme.series[1], Theme.series[3]]

    var tiles: [BrowseTile] = [] { didSet { placed = nil; needsDisplay = true; needsLayout = true; HoverBubble.shared.hide(for: self) } }
    /// 没有可画的内容时显示的说明。
    var emptyText = "" { didSet { if emptyText != oldValue { needsDisplay = true } } }
    var onOpen: ((BrowseTile) -> Void)?
    /// 右键菜单；参数是指针下的那一块（空白处为 nil）。
    var menuProvider: ((BrowseTile?) -> NSMenu?)?
    private var placed: [(tile: Int, rect: NSRect, color: NSColor)]?
    private var placedSize = NSSize.zero
    private var hovered: Int?
    private var pressed: Int?
    private var tracking: NSTrackingArea?
    private var mapHeight: CGFloat = 192

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: mapHeight) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.group)
        setAccessibilityLabel("磁盘空间面积图")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var total: Double { tiles.reduce(0) { $0 + max(0, $1.bytes) } }

    private func detail(_ tile: BrowseTile) -> String {
        formatBytes(tile.bytes) + " · " + SpaceText.share(tile.bytes, of: total)
    }

    /// 各块的位置（按当前大小排好）；视图大小或内容变化后重新计算。
    private func layoutTiles() -> [(tile: Int, rect: NSRect, color: NSColor)] {
        if let placed = placed, placedSize == bounds.size { return placed }
        var result: [(tile: Int, rect: NSRect, color: NSColor)] = []
        for (order, item) in Treemap.layout(tiles.map(\.bytes), width: Double(bounds.width), height: Double(bounds.height)).enumerated() {
            let tile = tiles[item.index]
            let color = tile.kind == .item ? TreemapView.palette[order % TreemapView.palette.count] : Theme.muted
            result.append((item.index, item.rect, color))
        }
        placed = result
        placedSize = bounds.size
        return result
    }

    private func index(at point: NSPoint) -> Int? {
        layoutTiles().first { $0.rect.contains(point) }?.tile
    }

    override func layout() {
        super.layout()
        if placedSize != bounds.size { needsDisplay = true }
        window?.invalidateCursorRects(for: self)
    }

    /// 悬停气泡：每一块（包括太小、没有写名字的块）都显示完整名称、大小、占比和位置。
    private func showBubble(for index: Int?, event: NSEvent) {
        guard let index = index, index < tiles.count, let window = window else {
            HoverBubble.shared.hide(for: self)
            return
        }
        let tile = tiles[index]
        var lines = [detail(tile)]
        if let path = tile.path { lines.append(FinderLayout.finderPath(path)) }
        HoverBubble.shared.show(HoverBubble.text(title: tile.name.isEmpty ? "未命名项目" : tile.name, lines: lines),
                                at: window.convertPoint(toScreen: event.locationInWindow), for: self)
    }

    override func resetCursorRects() {
        for item in layoutTiles() where tiles[item.tile].path != nil { addCursorRect(item.rect, cursor: .pointingHand) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking = tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    private func setHovered(_ index: Int?) {
        guard index != hovered else { return }
        hovered = index
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        let index = index(at: convert(event.locationInWindow, from: nil))
        setHovered(index)
        showBubble(for: index, event: event)
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(nil)
        HoverBubble.shared.hide(for: self)
    }

    override func mouseDown(with event: NSEvent) {
        HoverBubble.shared.hide(for: self)
        pressed = index(at: convert(event.locationInWindow, from: nil))
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { HoverBubble.shared.hide(for: self) }
        super.viewWillMove(toWindow: newWindow)
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = nil }
        guard let index = index(at: convert(event.locationInWindow, from: nil)), index == pressed, index < tiles.count else { return }
        onOpen?(tiles[index])
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let index = self.index(at: convert(event.locationInWindow, from: nil))
        return menuProvider?(index.flatMap { $0 < tiles.count ? tiles[$0] : nil })
    }

    override func draw(_ dirtyRect: NSRect) {
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).addClip()
        Theme.hover.setFill()
        bounds.fill()
        let items = layoutTiles()
        guard !items.isEmpty else {
            let text = NSAttributedString(string: emptyText, attributes: [.font: Theme.font(13), .foregroundColor: Theme.muted])
            let size = text.size()
            text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
            return
        }
        let surface = Theme.surface.usingColorSpace(.sRGB) ?? Theme.surface
        let nameAttributes: [NSAttributedString.Key: Any] = [.font: Theme.font(13, .semibold), .foregroundColor: Theme.ink]
        let detailAttributes: [NSAttributedString.Key: Any] = [.font: Theme.digits(12), .foregroundColor: Theme.ink2]
        for item in items {
            let tile = tiles[item.tile]
            // 每块留 2 点的边，相邻两块之间露出卡片底色
            let inset = min(2, item.rect.width / 4, item.rect.height / 4)
            let box = item.rect.insetBy(dx: inset, dy: inset)
            guard box.width > 0.5, box.height > 0.5 else { continue }
            let radius = min(6, box.width / 2, box.height / 2)
            let color = item.color.usingColorSpace(.sRGB) ?? item.color
            let active = hovered == item.tile
            (surface.blended(withFraction: active ? 0.30 : 0.18, of: color) ?? color).setFill()
            let shape = NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius)
            shape.fill()
            if active {
                let outline = NSBezierPath(roundedRect: box.insetBy(dx: 1, dy: 1), xRadius: max(0, radius - 1), yRadius: max(0, radius - 1))
                outline.lineWidth = 2
                color.setStroke()
                outline.stroke()
            }
            // 太小的块不写字，名称在悬停提示里
            guard item.rect.width >= 85, item.rect.height >= 54 else { continue }
            let width = box.width - 20
            let name = NSMutableAttributedString(string: tile.name, attributes: nameAttributes)
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            name.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: name.length))
            name.draw(with: NSRect(x: box.minX + 10, y: box.minY + 9, width: width, height: 18), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            // 第二行放不下“大小 · 占比”时只写大小（完整内容在悬停提示里）
            var summary = detail(tile)
            if NSAttributedString(string: summary, attributes: detailAttributes).size().width > width { summary = formatBytes(tile.bytes) }
            let line = NSMutableAttributedString(string: summary, attributes: detailAttributes)
            line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
            line.draw(with: NSRect(x: box.minX + 10, y: box.minY + 29, width: width, height: 16), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }
}

// MARK: - 路径栏

/// 路径栏：从磁盘开始逐级列出，点击任意一级返回；层级太多时中间的几级收进“•••”菜单。
final class BreadcrumbBar: NSView {
    var onOpen: ((String) -> Void)?
    private let row = HStack(spacing: 2)
    private var crumbs: [FinderLayout.Crumb] = []
    private var folded: [FinderLayout.Crumb] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        row.pin(to: self)
        setAccessibilityLabel("当前位置")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(_ newCrumbs: [FinderLayout.Crumb]) {
        guard newCrumbs != crumbs else { return }
        crumbs = newCrumbs
        row.removeAll()
        folded = crumbs.count > 4 ? Array(crumbs[1..<(crumbs.count - 2)]) : []
        let shown: [FinderLayout.Crumb?] = crumbs.count > 4 ? [crumbs[0], nil] + crumbs.suffix(2).map { Optional($0) } : crumbs.map { Optional($0) }
        for (index, crumb) in shown.enumerated() {
            if index > 0 {
                let separator = Label("›", size: 13, color: Theme.muted)
                separator.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.add(separator)
            }
            guard let crumb = crumb else {
                let more = ActionButton("•••", style: .link, tip: "显示所有上级文件夹") { [weak self] in self?.showFolded() }
                more.setAccessibilityLabel("显示所有上级文件夹")
                foldedButton = more
                row.add(more)
                continue
            }
            if index == shown.count - 1 {
                let current = Label(crumb.label, size: 13, weight: .semibold)
                current.toolTip = crumb.path.isEmpty ? crumb.label : FinderLayout.finderPath(crumb.path)
                row.add(current)
            } else {
                let target = crumb.path
                let button = ActionButton(crumb.label, style: .link, tip: target.isEmpty ? crumb.label : FinderLayout.finderPath(target)) { [weak self] in
                    self?.onOpen?(target)
                }
                button.attributedTitle = NSAttributedString(string: crumb.label, attributes: [.foregroundColor: Theme.accent, .font: Theme.font(13)])
                button.cell?.lineBreakMode = .byTruncatingMiddle
                button.setContentCompressionResistancePriority(.init(260), for: .horizontal)
                button.widthAnchor.constraint(lessThanOrEqualToConstant: 150).isActive = true
                row.add(button)
            }
        }
        row.addSpacer()
    }

    private weak var foldedButton: NSView?

    private func showFolded() {
        guard let anchor = foldedButton else { return }
        let menu = NSMenu()
        for crumb in folded {
            let target = crumb.path
            menu.addItem(SpaceMenuItem(crumb.label) { [weak self] in self?.onOpen?(target) })
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 4), in: anchor)
    }
}

// MARK: - 存储感知的其他部件

/// 一个子项的走势：名称、趋势线、当前大小与变化。
final class TrendTileView: BoxView {
    private let name = Label("", size: 12)
    private let spark = TrendSparkView(width: nil, height: 32)
    private let size = Label("", size: 11, weight: .semibold, digits: true)
    private let change = Label("", size: 11, weight: .medium, digits: true)
    private let values = HStack(spacing: 4)
    private var hovering = false { didSet { refresh() } }
    var onClick: (() -> Void)?
    /// “大小”和“变化”改成上下两行：窗口较窄、一行放不下时使用。由所在的一排（TrendTileRow）统一切换，各块高度保持一致。
    var stacked = false {
        didSet {
            guard stacked != oldValue else { return }
            values.orientation = stacked ? .vertical : .horizontal
            values.alignment = stacked ? .leading : .centerY
            values.spacing = stacked ? 1 : 4
            values.arrangedSubviews[1].isHidden = stacked       // 两者之间的空白
        }
    }
    /// “大小”和“变化”排成一行时，整个走势块需要的宽度。
    var singleLineWidth: CGFloat { size.intrinsicContentSize.width + change.intrinsicContentSize.width + 4 + 20 }

    override init(frame: NSRect) {
        super.init(frame: frame)
        radius = 8
        values.add(size).addSpacer().add(change)
        let stack = VStack(spacing: 4)
        stack.add(name).add(spark).add(values)
        addSubview(stack)
        stack.pin(to: self, insets: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(clicked)))
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        setAccessibilityRole(.button)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(name text: String, points: [(t: Double, value: Double)], bytes: Double?, delta: Double?, tip: String, isFile: Bool = false) {
        name.set(text)
        spark.set(points)
        size.set(bytes.map(formatBytes) ?? "计算中…")
        let shown = formatDelta(bytes: delta)
        let value = delta ?? 0
        let color = isFile && value != 0 ? (value > 0 ? Theme.upText : Theme.downText) : shown.color
        change.set(BrowseModel.changeText(bytes: delta, isFile: isFile), color: color)
        toolTip = tip
        setAccessibilityLabel(text)
    }

    private func refresh() {
        fill = hovering ? Theme.hover : Theme.surface
        stroke = hovering ? Theme.accent : Theme.border
    }

    @objc private func clicked() { onClick?() }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

/// 一排等宽的走势块。宽度不够（窗口较窄）时整排的“大小 / 变化”改成上下两行，数字不被截断。
final class TrendTileRow: NSView {
    private let stack = HStack(spacing: 8, alignment: .top)
    private var tiles: [TrendTileView] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        stack.distribution = .fillEqually
        addSubview(stack)
        stack.pin(to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 准备好 `count` 个走势块并返回它们（已有的重复使用，多余的隐藏）。
    func prepare(_ count: Int) -> [TrendTileView] {
        while tiles.count < count {
            let tile = TrendTileView()
            tiles.append(tile)
            stack.add(tile)
        }
        for (index, tile) in tiles.enumerated() { tile.isHidden = index >= count }
        needsLayout = true          // 内容随后会变：排版时重新判断一行是否放得下
        return Array(tiles.prefix(count))
    }

    override func layout() {
        super.layout()
        let shown = tiles.filter { !$0.isHidden }
        guard !shown.isEmpty, bounds.width > 0 else { return }
        let width = (bounds.width - stack.spacing * CGFloat(shown.count - 1)) / CGFloat(shown.count)
        let stacked = shown.contains { $0.singleLineWidth > width }
        for tile in shown { tile.stacked = stacked }
    }
}

/// 列表末尾的补充行：不对应 Finder 中某个文件夹的空间（系统保留、未统计等）。
final class BrowseRestRow: BoxView {
    private var action: (() -> Void)?
    private var hovering = false { didSet { fill = hovering && action != nil ? Theme.hover : nil } }

    /// `trailing` 是大小右侧留出的宽度（与表格右边几列对齐）；`share` 为 nil 时不显示占比。
    /// `sizeWidth`、`shareWidth` 跟随表格里这两列的实际宽度（列宽可以拖动调节）。
    convenience init(_ rest: BrowseRest, share: String?, trailing: CGFloat, sizeWidth: CGFloat = 92, shareWidth: CGFloat = 56,
                     action: (() -> Void)?) {
        self.init(frame: .zero)
        self.action = action
        let icon = NSImageView(image: .symbol(rest.cleanupTab == nil ? "folder" : "clock", size: 13))
        icon.contentTintColor = Theme.muted
        icon.constrain(width: 18, height: 18)
        let size = Label(rest.bytes.map(formatBytes) ?? "—", size: 12.5, color: Theme.muted, digits: true)
        size.alignment = .right
        size.constrain(width: sizeWidth)
        // 窗口较窄时说明文字折成两行
        let title = Label(rest.label, size: 13, color: Theme.muted, lines: 2)
        let row = HStack(spacing: 9)
        row.add(icon).add(title).addSpacer(minimum: 8).add(size)
        var last: NSView = size
        if let share = share {
            row.setCustomSpacing(10, after: size)
            let label = Label(share, size: 12.5, color: Theme.muted, digits: true)
            label.alignment = .right
            row.add(label.constrain(width: shareWidth))
            last = label
        }
        // 右侧的留白与表格的列对齐；优先级低于“窗口保持当前大小”（500），实在放不下时让出留白，不会把窗口撑宽
        let filler = NSView()
        let gap = filler.widthAnchor.constraint(equalToConstant: trailing)
        gap.priority = .init(480)
        gap.isActive = true
        row.setCustomSpacing(0, after: last)
        row.add(filler)
        addSubview(row)
        row.pin(to: self, insets: NSEdgeInsets(top: 4, left: 2, bottom: 4, right: 0))
        heightAnchor.constraint(greaterThanOrEqualToConstant: 34).isActive = true
        toolTip = rest.tip
        if action != nil {
            addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(clicked)))
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
            setAccessibilityRole(.button)
            setAccessibilityLabel(rest.label)
        }
    }

    @objc private func clicked() { action?() }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func resetCursorRects() { if action != nil { addCursorRect(bounds, cursor: .pointingHand) } }
}

/// 表格的容器：列有变化时换上一张新表格；列表为空时显示一段说明并隐藏表格
/// （空表格的行线会从 FileTableView 自带的说明文字中间穿过）。
final class SpaceTableHost: NSView {
    private(set) var table: FileTableView?
    private let message = Label("", size: 13, color: Theme.muted, lines: 0)
    /// 列表为空时的说明；nil 表示显示表格。
    var emptyText: String? { didSet { if emptyText != oldValue { apply() } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        message.alignment = .center
        message.isHidden = true
        addSubview(message)
        let top = message.topAnchor.constraint(equalTo: topAnchor, constant: 26)
        top.priority = .defaultHigh
        let bottom = message.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -8)
        bottom.priority = .init(600)
        NSLayoutConstraint.activate([
            top, bottom, message.centerXAnchor.constraint(equalTo: centerXAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 换上一张新的表格（列有变化时整张重建）。
    func install(_ fresh: FileTableView) {
        table?.removeFromSuperview()
        addSubview(fresh, positioned: .below, relativeTo: message)
        fresh.pin(to: self)
        table = fresh
        apply()
    }

    private func apply() {
        message.set(emptyText ?? "")
        message.isHidden = emptyText == nil
        table?.isHidden = emptyText != nil
    }
}
