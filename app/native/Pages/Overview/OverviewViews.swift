// 概览页用到的自绘视图：可点按的卡片、已用空间环、空间去向条、空间变化柱状图、精简列表。

import AppKit

/// 可点按的卡片：悬停时描边加深，点按执行动作。
class TapCard: BoxView {
    var onTap: (() -> Void)?
    private var hovering = false { didSet { if hovering != oldValue { refresh() } } }
    var restingFill: NSColor? = Theme.surface { didSet { refresh() } }
    var restingStroke: NSColor? = Theme.border { didSet { refresh() } }
    /// 悬停时的底色；nil 表示只加深描边。
    var hoverFill: NSColor? { didSet { refresh() } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        radius = Theme.cardRadius
        refresh()
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(tapped)))
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func refresh() {
        fill = hovering ? (hoverFill ?? restingFill) : restingFill
        stroke = hovering && hoverFill == nil ? Theme.alpha(Theme.accent, 0.35) : restingStroke
    }

    @objc private func tapped() { onTap?() }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func accessibilityPerformPress() -> Bool { onTap?(); return true }
}

/// 已用空间环：渐变色随空间紧张程度变化，中间是百分比。
final class DiskRingView: NSView {
    enum Level { case ok, warn, stop }
    var fraction: Double = 0 { didSet { if fraction != oldValue { needsDisplay = true } } }
    var level: Level = .ok { didSet { if level != oldValue { needsDisplay = true } } }
    private let side: CGFloat = 188

    override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityRole(.image)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.midY), radius: CGFloat = 80, width: CGFloat = 16
        context.setLineWidth(width)
        context.setStrokeColor(Theme.track.cgColor)
        context.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
        context.strokePath()
        let value = CGFloat(min(1, max(0, fraction)))
        if value > 0.001 {
            let colors: [NSColor]
            switch level {
            case .ok: colors = [NSColor(hex: 0x3d7bfd), NSColor(hex: 0x20c3a0)]
            case .warn: colors = [NSColor(hex: 0xffb020), NSColor(hex: 0xff7a2f)]
            case .stop: colors = [NSColor(hex: 0xff6b6b), NSColor(hex: 0xd93b3b)]
            }
            // 从正上方顺时针画弧；视图坐标系 y 向上，所以角度递减
            let start = CGFloat.pi / 2, end = start - value * .pi * 2
            let arc = CGMutablePath()
            arc.addArc(center: center, radius: radius, startAngle: start, endAngle: end, clockwise: true)
            let stroked = arc.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 10)
            context.saveGState()
            context.addPath(stroked)
            context.clip()
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors.map(\.cgColor) as CFArray, locations: [0, 1]) {
                context.drawLinearGradient(gradient, start: CGPoint(x: bounds.minX, y: bounds.maxY), end: CGPoint(x: bounds.maxX, y: bounds.minY), options: [])
            }
            context.restoreGState()
        }
        let percent = NSAttributedString(string: String(format: "%.0f%%", fraction * 100),
                                         attributes: [.font: Theme.digits(38, .bold), .foregroundColor: Theme.ink])
        let caption = NSAttributedString(string: "已用空间", attributes: [.font: Theme.font(12.5), .foregroundColor: Theme.ink2])
        let ps = percent.size(), cs = caption.size()
        let total = ps.height + 2 + cs.height
        percent.draw(at: NSPoint(x: center.x - ps.width / 2, y: center.y + total / 2 - ps.height))
        caption.draw(at: NSPoint(x: center.x - cs.width / 2, y: center.y - total / 2))
    }
}

/// 空间去向：一条按占用比例分段的横条，悬停显示说明。
final class SegmentBarView: NSView {
    struct Part {
        var name: String
        var bytes: Double
        var color: NSColor
        var ink: NSColor
        var description: String
        /// 用斜纹表示（未统计）。
        var hatched = false
        /// 汇总项没有独立目录时回到存储感知的磁盘根目录。
        var path = ReportData.rootKey
    }

    var parts: [Part] = [] { didSet { hideHover(); needsDisplay = true; updateAccessibility() } }
    var total: Double = 1 { didSet { hideHover(); needsDisplay = true } }
    var onSelect: ((String) -> Void)?
    private var tracking: NSTrackingArea?
    private var hovered: String?
    private var hoverPopover: NSPopover?

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 28) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.group)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func rects() -> [(Part, NSRect)] {
        let shown = parts.filter { $0.bytes > 0 }
        let sum = shown.reduce(0) { $0 + $1.bytes }
        guard sum > 0, bounds.width > 0 else { return [] }
        let gap: CGFloat = 2
        let available = bounds.width - gap * CGFloat(max(0, shown.count - 1))
        var x: CGFloat = 0
        return shown.map { part in
            let width = max(1, available * CGFloat(part.bytes / sum))
            defer { x += width + gap }
            return (part, NSRect(x: x, y: 0, width: width, height: bounds.height))
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { hideHover() }
        super.setFrameSize(newSize)
    }

    private func updateAccessibility() {
        setAccessibilityLabel(parts.map { "\($0.name) \(formatBytes($0.bytes))" }.joined(separator: "，"))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { hideHover() }
        super.viewWillMove(toWindow: newWindow)
    }

    func part(at point: NSPoint) -> Part? { rects().first { $0.1.contains(point) }?.0 }

    func selectPart(at point: NSPoint) {
        guard let part = part(at: point) else { return }
        hideHover()
        onSelect?(part.path)
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { selectPart(at: convert(event.locationInWindow, from: nil)) }
    override func mouseEntered(with event: NSEvent) { showHover(at: convert(event.locationInWindow, from: nil)) }
    override func mouseMoved(with event: NSEvent) { showHover(at: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { hideHover() }

    private func showHover(at point: NSPoint) {
        guard window != nil, let (part, rect) = rects().first(where: { $0.1.contains(point) }) else { hideHover(); return }
        guard hovered != part.name else { return }
        hideHover()
        hovered = part.name
        let body = VStack(spacing: 5, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
        body.add(Label(part.name, size: 13, weight: .semibold))
        body.add(Label(formatBytes(part.bytes) + (total > 0 ? String(format: " · %.1f%%", part.bytes / total * 100) : ""), size: 12, digits: true))
        body.add(Label(part.description, size: 11.5, color: Theme.ink2, lines: 0))
        body.add(Label("点击在存储感知中查看：" + (part.path.isEmpty ? "磁盘根目录" : displayPath(part.path)), size: 11.5, color: Theme.accent, lines: 0))
        body.constrain(width: 340)
        let controller = NSViewController()
        controller.view = body
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.animates = false
        popover.contentSize = body.fittingSize
        hoverPopover = popover
        popover.show(relativeTo: rect, of: self, preferredEdge: .maxY)
    }

    private func hideHover() {
        hovered = nil
        hoverPopover?.close()
        hoverPopover = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        for (part, rect) in rects() {
            let path = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
            if part.hatched {
                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                Theme.track.setFill()
                rect.fill()
                Theme.axis.setStroke()
                let lines = NSBezierPath()
                lines.lineWidth = 2
                var offset = rect.minX - rect.height
                while offset < rect.maxX {
                    lines.move(to: NSPoint(x: offset, y: rect.maxY))
                    lines.line(to: NSPoint(x: offset + rect.height, y: rect.minY))
                    offset += 6
                }
                lines.stroke()
                NSGraphicsContext.restoreGraphicsState()
            } else {
                part.color.setFill()
                path.fill()
            }
            let share = total > 0 ? part.bytes / total * 100 : 0
            guard share >= 1 else { continue }
            let text = NSAttributedString(string: String(format: "%.0f%%", share), attributes: [.font: Theme.digits(11.5, .semibold), .foregroundColor: part.ink])
            let size = text.size()
            if size.width + 14 <= rect.width { text.draw(at: NSPoint(x: rect.minX + 8, y: rect.midY - size.height / 2)) }
        }
    }
}

/// 每小时 / 每日的已用空间变化：增加向上（红），减少向下（绿）。
final class DeltaBarsView: NSView {
    struct Bar { var start: Double; var end: Double; var value: Double }
    var bars: [Bar] = [] { didSet { needsDisplay = true } }
    var hourly = true
    private var hoverX: CGFloat?
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 220) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.image)
        setAccessibilityLabel("每段时间的已用空间变化")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking = tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) { hoverX = convert(event.locationInWindow, from: nil).x; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hoverX = nil; needsDisplay = true }

    private func day(_ t: Double) -> String {
        let f = DateFormatter()
        f.dateFormat = "M月d日"
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    private func stamp(_ t: Double) -> String {
        let f = DateFormatter()
        f.dateFormat = "M月d日 HH:mm"
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    override func draw(_ dirtyRect: NSRect) {
        let W = bounds.width, H = bounds.height
        let ml: CGFloat = 64, mr: CGFloat = 12, mt: CGFloat = 14, mb: CGFloat = 26
        let iw = W - ml - mr, ih = H - mt - mb
        guard iw > 20, ih > 20, !bars.isEmpty else { return }
        var lo = min(0, bars.map(\.value).min() ?? 0), hi = max(0, bars.map(\.value).max() ?? 0)
        if lo == hi { hi = 1e6 }
        let scale = niceTicks(lo, hi, 4)
        lo = scale.ticks.first ?? lo
        hi = scale.ticks.last ?? hi
        func Y(_ v: Double) -> CGFloat { mt + ih - CGFloat((v - lo) / (hi - lo)) * ih }
        let tickFont = Theme.digits(10)
        for value in scale.ticks {
            let y = Y(value).rounded() + 0.5
            (value == 0 ? Theme.axis : Theme.grid).setStroke()
            let line = NSBezierPath()
            line.move(to: NSPoint(x: ml, y: y))
            line.line(to: NSPoint(x: W - mr, y: y))
            line.lineWidth = 1
            line.stroke()
            let text = NSAttributedString(string: (value > 0 ? "+" : "") + scale.bytesFormat(value), attributes: [.font: tickFont, .foregroundColor: Theme.muted])
            text.draw(at: NSPoint(x: ml - 8 - text.size().width, y: y - text.size().height / 2))
        }
        let slot = iw / CGFloat(bars.count), bw = max(2, min(22, slot - 2)), y0 = Y(0)
        for (i, bar) in bars.enumerated() {
            let x = ml + CGFloat(i) * slot + (slot - bw) / 2, y1 = Y(bar.value), height = abs(y1 - y0)
            guard height >= 0.5 else { continue }
            let rect = NSRect(x: x, y: min(y0, y1), width: bw, height: height)
            let r = min(3, bw / 2, height)
            (bar.value > 0 ? Theme.critical : Theme.good).setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
        }
        let n = bars.count
        for i in Set([0, (n - 1) / 2, n - 1]) {
            let label = hourly ? stamp(bars[i].start) : day(bars[i].start)
            let text = NSAttributedString(string: label, attributes: [.font: tickFont, .foregroundColor: Theme.muted])
            let cx = ml + CGFloat(i) * slot + slot / 2
            let x = i == 0 ? cx - slot / 2 : i == n - 1 ? cx + slot / 2 - text.size().width : cx - text.size().width / 2
            text.draw(at: NSPoint(x: x, y: H - 6 - text.size().height))
        }
        if let hx = hoverX, hx >= ml, hx <= W - mr {
            let index = min(n - 1, max(0, Int((hx - ml) / slot)))
            let bar = bars[index]
            let when: String
            if hourly {
                let f = DateFormatter()
                f.dateFormat = "HH"
                when = "\(stamp(bar.start)) – \(f.string(from: Date(timeIntervalSince1970: bar.end))):00"
            } else {
                when = day(bar.start)
            }
            drawTooltip([(abs(bar.value) < 1e3 ? "无变化" : formatBytesSigned(bar.value), bar.value > 0 ? Theme.critical : Theme.good), (when, nil)],
                        near: NSPoint(x: ml + CGFloat(index) * slot + slot / 2, y: mt + 4), bounds: bounds)
        }
    }
}

/// 精简列表的一行：图标、标题、路径、右侧数值；点按跳转。
final class MiniRow: TapCard {
    init(path: String, title: String?, isFile: Bool, right: String, rightColor: NSColor, gone: Bool, action: @escaping () -> Void) {
        super.init(frame: .zero)
        radius = 6
        restingFill = nil
        restingStroke = nil
        hoverFill = Theme.hover
        onTap = action
        let short = displayPath(path)
        let icon = NSImageView(image: .symbol(isFile ? "doc" : "folder.fill", size: 14))
        icon.contentTintColor = isFile ? Theme.muted : Theme.accent
        icon.constrain(width: 18, height: 18)
        let name = Label(title ?? ((short as NSString).lastPathComponent.isEmpty ? short : (short as NSString).lastPathComponent), size: 13)
        let detail = Label(title != nil ? short : (short as NSString).deletingLastPathComponent, size: 12, color: Theme.muted)
        detail.lineBreakMode = .byTruncatingHead
        let texts = VStack(spacing: 0)
        texts.add(name, fill: false).add(detail, fill: false)
        let value = Label(right, size: 13, color: rightColor, digits: true)
        value.setContentCompressionResistancePriority(.required, for: .horizontal)
        value.setContentHuggingPriority(.required, for: .horizontal)
        let row = HStack(spacing: 12)
        row.add(icon).add(texts).addSpacer(minimum: 8).add(value)
        addSubview(row)
        row.pin(to: self, insets: NSEdgeInsets(top: 7, left: 6, bottom: 7, right: 6))
        toolTip = short
        alphaValue = gone ? 0.5 : 1
        setAccessibilityLabel("\(name.stringValue)，\(right)")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
