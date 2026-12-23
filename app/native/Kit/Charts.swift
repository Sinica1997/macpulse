// 图表组件：全部用 Core Graphics 直接绘制，没有隐式动画；数据变化时才重绘。

import AppKit

/// 取整的刻度（与原界面一致：步长为 1 / 2 / 2.5 / 5 / 10 的十进倍数）。
func niceTicks(_ lo: Double, _ hi: Double, _ n: Int) -> (ticks: [Double], bytesFormat: (Double) -> String) {
    let raw = (hi - lo) / Double(n) == 0 ? 1 : (hi - lo) / Double(n)
    let e = pow(10, floor(log10(raw)))
    let f = raw / e
    let step = (f <= 1 ? 1 : f <= 2 ? 2 : f <= 2.5 ? 2.5 : f <= 5 ? 5 : 10) * e
    let start = floor(lo / step) * step, end = ceil(hi / step) * step
    var ticks: [Double] = []
    var i = 0.0
    while start + i * step <= end + step / 2 { ticks.append(start + i * step); i += 1 }
    let top = max(abs(start), abs(end))
    let (ud, un): (Double, String) = top >= 1e9 ? (1e9, "GB") : top >= 1e6 ? (1e6, "MB") : (1e3, "KB")
    var dec = 0
    func exact(_ d: Int) -> Bool {
        ticks.allSatisfy { v in
            let scaled = v / ud
            let p = pow(10, Double(d))
            return abs((scaled * p).rounded() / p - scaled) <= 1e-9
        }
    }
    while dec < 3 && !exact(dec) { dec += 1 }
    return (ticks, { v in String(format: "%.\(dec)f %@", v / ud, un) })
}

private func drawText(_ text: String, at point: NSPoint, font: NSFont = Theme.digits(10), color: NSColor = Theme.muted,
                      anchor: NSTextAlignment = .left) {
    let attributed = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
    let size = attributed.size()
    let x = anchor == .right ? point.x - size.width : anchor == .center ? point.x - size.width / 2 : point.x
    attributed.draw(at: NSPoint(x: x, y: point.y))
}

/// 图表用的日期格式器。DateFormatter 创建很慢（要加载 ICU），之前每次绘制都新建两个，滚动时图表一露出来就要重画，拖慢滚动。
enum ChartFormatters {
    static let time: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()
    static let timeWithSeconds: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()
    static let dayTime: DateFormatter = { let f = DateFormatter(); f.dateFormat = "M/d HH:mm"; return f }()
    static let stamp: DateFormatter = { let f = DateFormatter(); f.dateFormat = "M月d日 HH:mm:ss"; return f }()
    static let monthDay: DateFormatter = { let f = DateFormatter(); f.dateFormat = "M月d日"; return f }()
}

struct ChartPoint {
    var t: Double
    var value: Double?
    var peak: Double?
    var gap = false
}

struct ChartSeries {
    var name: String
    var color: NSColor
    var points: [ChartPoint]
}

/// 时间轴图表多久值得重画一次：曲线向左移动满 2pt 才有可见变化，且至少隔 30 秒。
/// 1 小时范围、约 480pt 宽时为 30 秒，24 小时约 6 分钟；读数、圆环不受影响，仍按采样间隔刷新。
/// （之前每 3–5 秒就把整张图从头重画一次，曲线实际只移动了不到 1pt。）
enum ChartCadence {
    static let minimumSeconds: Double = 30
    /// 每个数据点、每次推进对应的屏幕宽度（pt）。
    static let stepPoints: Double = 2

    static func interval(range: Double, plotWidth: Double, minimum: Double = 0) -> Double {
        guard range.isFinite, range > 0 else { return max(minimum, minimumSeconds) }
        return max(minimum, minimumSeconds, range / max(40, plotWidth) * stepPoints)
    }
}

/// 按像素列保留首末点及均值、峰值极值。缺失值和采集中断分别划分连续段。
enum ChartSampling {
    static func lowerBound(_ points: [ChartPoint], time: Double) -> Int {
        var low = 0, high = points.count
        while low < high {
            let middle = low + (high - low) / 2
            if points[middle].t < time { low = middle + 1 } else { high = middle }
        }
        return low
    }

    static func nearest(_ points: [ChartPoint], time: Double) -> ChartPoint? {
        guard !points.isEmpty else { return nil }
        let next = lowerBound(points, time: time)
        if next == 0 { return points[0] }
        if next == points.count { return points[next - 1] }
        return time - points[next - 1].t <= points[next].t - time ? points[next - 1] : points[next]
    }

    static func ordered(_ points: [ChartPoint]) -> [ChartPoint] {
        let finite = points.allSatisfy { $0.t.isFinite } ? points : points.filter { $0.t.isFinite }
        let sorted = zip(finite, finite.dropFirst()).allSatisfy { $0.t <= $1.t }
        return sorted ? finite : finite.sorted { $0.t < $1.t }
    }

    /// 绘制用的降采样：每个时间桶只留一个点，均值取平均、峰值取最大（尖峰不丢）；缺失值与采集中断仍分段。
    /// 描线耗时与线段数成正比，每 2pt 一个点比按设备像素保留极值少画约四成线段，肉眼看不出差别。
    static func aggregated(_ points: [ChartPoint], from: Double, to: Double, buckets: Int) -> [ChartPoint] {
        guard to > from, buckets > 0 else { return [] }
        let start = lowerBound(points, time: from)
        var end = lowerBound(points, time: to)
        while end < points.count, points[end].t == to { end += 1 }
        guard start < end else { return [] }
        if end - start <= buckets { return Array(points[start..<end]) }
        var output: [ChartPoint] = []
        output.reserveCapacity(buckets + 16)
        var bucket = Int.min, sumT = 0.0, count = 0, sumValue = 0.0, valued = 0
        var maximumPeak: Double?, gap = false, hadValue: Bool?
        func flush() {
            guard count > 0 else { return }
            output.append(ChartPoint(t: sumT / Double(count), value: valued > 0 ? sumValue / Double(valued) : nil, peak: maximumPeak, gap: gap))
            sumT = 0; count = 0; sumValue = 0; valued = 0; maximumPeak = nil; gap = false
        }
        let scale = Double(buckets) / (to - from)
        for index in start..<end {
            let point = points[index]
            let value = point.value.flatMap { $0.isFinite ? $0 : nil }
            let peak = (point.peak ?? point.value).flatMap { $0.isFinite ? $0 : nil }
            let current = Int(floor((point.t - from) * scale))
            // 采集中断、有无读数切换时另起一段，不与前面的点合并
            let breaks = point.gap || (hadValue.map { $0 != (value != nil) } ?? false)
            if current != bucket || breaks { flush(); bucket = current; gap = point.gap }
            hadValue = value != nil
            sumT += point.t; count += 1
            if let value { sumValue += value; valued += 1 }
            if let peak { maximumPeak = max(maximumPeak ?? peak, peak) }
        }
        flush()
        return output
    }

    static func reduced(_ points: [ChartPoint], from: Double, to: Double, pixelWidth: Int) -> [ChartPoint] {
        guard to > from, pixelWidth > 0 else { return [] }
        let start = lowerBound(points, time: from)
        var end = lowerBound(points, time: to)
        while end < points.count, points[end].t == to { end += 1 }
        guard start < end else { return [] }
        if end - start <= pixelWidth { return Array(points[start..<end]) }

        var output: [ChartPoint] = []
        output.reserveCapacity(min(end - start, pixelWidth * 6))
        var first = start, last = start
        var meanMin = start, meanMax = start, peakMin = start, peakMax = start
        func mean(_ index: Int) -> Double? { points[index].value.flatMap { $0.isFinite ? $0 : nil } }
        func peak(_ index: Int) -> Double? { (points[index].peak ?? points[index].value).flatMap { $0.isFinite ? $0 : nil } }
        func pixel(_ index: Int) -> Int { Int(floor((points[index].t - from) / (to - from) * Double(pixelWidth))) }
        func flush() {
            var previous = -1
            for index in [first, last, meanMin, meanMax, peakMin, peakMax].sorted() where index != previous {
                output.append(points[index])
                previous = index
            }
        }
        for index in (start + 1)..<end {
            let beginsSegment = points[index].gap || (mean(index) == nil) != (mean(last) == nil)
                || (peak(index) == nil) != (peak(last) == nil)
            if beginsSegment || pixel(index) != pixel(first) {
                flush()
                first = index
                meanMin = index; meanMax = index; peakMin = index; peakMax = index
            } else {
                if let value = mean(index) {
                    if value < (mean(meanMin) ?? value) { meanMin = index }
                    if value > (mean(meanMax) ?? value) { meanMax = index }
                }
                if let value = peak(index) {
                    if value < (peak(peakMin) ?? value) { peakMin = index }
                    if value > (peak(peakMax) ?? value) { peakMax = index }
                }
            }
            last = index
        }
        flush()
        return output
    }
}

/// 每张图只允许一份底图在途；生成期间的变化合并成下一次最新版本。
struct ChartRenderState {
    private(set) var revision = 0
    private(set) var displayedRevision: Int?
    private(set) var inFlightRevision: Int?
    private var attemptedRevision: Int?

    var isCurrent: Bool { displayedRevision == revision }

    mutating func invalidate() { revision &+= 1 }

    mutating func begin() -> Int? {
        guard inFlightRevision == nil, attemptedRevision != revision else { return nil }
        inFlightRevision = revision
        attemptedRevision = revision
        return revision
    }

    mutating func finish(_ completed: Int, success: Bool) -> Bool {
        guard inFlightRevision == completed else { return false }
        inFlightRevision = nil
        guard completed == revision, success else { return false }
        displayedRevision = completed
        return true
    }
}

/// 字体、颜色和格式化文案已在主线程解析，后台绘制只读取这份不可变快照。
private struct ChartBaseSnapshot {
    let bounds: NSRect
    let scale: CGFloat
    let range: Double
    let end: Double
    let leftMargin: CGFloat
    let newestOnLeft: Bool
    let series: [ChartSeries]
    let ticks: [Double]
    let tickLabels: [String]
    let timeLabels: [String]
    let emptyText: String
    let axisColor: NSColor
    let gridColor: NSColor
    let textColor: NSColor
    let axisFont: NSFont
    let emptyFont: NSFont
    let appearance: NSAppearance

    func render() -> CGImage? {
        guard bounds.width > 0, bounds.height > 0, bounds.width.isFinite, bounds.height.isFinite,
              scale > 0, scale.isFinite,
              let bitmap = CGContext(data: nil, width: Int(ceil(bounds.width * scale)), height: Int(ceil(bounds.height * scale)),
                                     bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        bitmap.scaleBy(x: scale, y: scale)
        bitmap.translateBy(x: -bounds.minX, y: bounds.maxY)
        bitmap.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: true)
        appearance.performAsCurrentDrawingAppearance { drawBase() }
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.makeImage()
    }

    private func drawBase() {
        let W = bounds.width, H = bounds.height
        let ml = leftMargin, mr: CGFloat = 8, mt: CGFloat = 8, mb: CGFloat = 24
        let iw = W - ml - mr, ih = H - mt - mb
        guard iw > 20, ih > 20, range > 0, range.isFinite, end.isFinite else { return }
        let from = end - range
        let high = max(ticks.last ?? 1, 1e-9)
        func X(_ time: Double) -> CGFloat {
            let fraction = CGFloat((time - from) / range)
            return ml + (newestOnLeft ? 1 - fraction : fraction) * iw
        }
        func Y(_ value: Double) -> CGFloat { mt + ih - CGFloat(min(1, max(0, value) / high)) * ih }
        for (value, label) in zip(ticks, tickLabels) {
            let y = Y(value).rounded() + 0.5
            (value == 0 ? axisColor : gridColor).setStroke()
            let line = NSBezierPath()
            line.move(to: NSPoint(x: ml, y: y)); line.line(to: NSPoint(x: W - mr, y: y))
            line.lineWidth = 1
            line.stroke()
            drawText(label, at: NSPoint(x: ml - 6, y: y - 7), font: axisFont, color: textColor, anchor: .right)
        }
        let positions: [(Double, NSTextAlignment)] = [(0, .left), (0.5, .center), (1, .right)]
        for ((position, anchor), label) in zip(positions, timeLabels) {
            drawText(label, at: NSPoint(x: ml + iw * CGFloat(position), y: H - 15), font: axisFont, color: textColor, anchor: anchor)
        }
        var hasData = false
        let buckets = max(1, Int(Double(iw) / ChartCadence.stepPoints))
        for item in series {
            let points = ChartSampling.aggregated(item.points, from: from - range * 0.01, to: end + 1, buckets: buckets)
            for usePeak in [true, false] {
                let path = NSBezierPath()
                var active = false
                for point in points {
                    guard let value = usePeak ? (point.peak ?? point.value) : point.value, value.isFinite else { active = false; continue }
                    hasData = true
                    let position = NSPoint(x: X(point.t), y: Y(value))
                    if !active || point.gap { path.move(to: position) } else { path.line(to: position) }
                    if !usePeak, !active || point.gap {
                        item.color.setFill()
                        NSBezierPath(ovalIn: NSRect(x: position.x - 1.8, y: position.y - 1.8, width: 3.6, height: 3.6)).fill()
                    }
                    active = true
                }
                guard !path.isEmpty else { continue }
                path.lineWidth = 1.6
                path.lineJoinStyle = .round
                // 虚线每一小段都有两个端点，圆头比平头多一倍描边开销，看起来几乎一样
                path.lineCapStyle = usePeak ? .butt : .round
                if usePeak {
                    path.setLineDash([3, 3], count: 2, phase: 0)
                    item.color.withAlphaComponent(0.35).setStroke()
                } else { item.color.setStroke() }
                path.stroke()
            }
        }
        if !hasData {
            drawText(emptyText, at: NSPoint(x: ml + iw / 2, y: mt + ih / 2 - 7), font: emptyFont, color: textColor, anchor: .center)
        }
    }
}

/// 悬停层单独保留透明内容，移动鼠标时复用下面已经绘制的曲线和刻度。
/// 把鼠标移动合并为最多每秒 30 次处理：高刷新率屏幕上鼠标事件每秒可达 120 次，
/// 悬停读数每次都重画会占用一成以上的 CPU；期间只记下最后的位置，到点时按最新位置处理一次。
final class HoverThrottle {
    private var pending = false
    private var last = -Double.infinity
    static let interval = 1.0 / 30

    func schedule(_ action: @escaping () -> Void) {
        guard !pending else { return }
        pending = true
        let wait = max(0, last + HoverThrottle.interval - ProcessInfo.processInfo.systemUptime)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.pending = false
            self.last = ProcessInfo.processInfo.systemUptime
            action()
        }
    }
}

/// 图表上方的透明悬停层：只画光标与读数，底图不随鼠标移动重画。
final class ChartHoverView: NSView {
    var drawContent: (() -> Void)?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { drawContent?() }
}

/// 时间轴折线图：实线为均值，虚线为峰值；采集间断处断开；悬停显示读数。
final class TimeChartView: NSView {
    var series: [ChartSeries] = [] {
        didSet {
            orderedSeries = series.map { ChartSeries(name: $0.name, color: $0.color, points: ChartSampling.ordered($0.points)) }
            hoverPoints = orderedSeries.map { $0.points.filter { $0.value?.isFinite == true } }
            invalidateBase()
        }
    }
    /// 横轴覆盖的时长（秒）与右端时间。
    var range: Double = 3600 { didSet { if range != oldValue { invalidateBase() } } }
    var end: Double = Date().timeIntervalSince1970 { didSet { if end != oldValue { invalidateBase() } } }
    var percent = false { didSet { if percent != oldValue { invalidateBase() } } }
    /// 纵轴上限的最小值（避免读数很小时把噪声放大到满屏）。
    var floorTop: Double = 10e3 { didSet { if floorTop != oldValue { invalidateBase() } } }
    var format: ((Double) -> String)? { didSet { invalidateBase() } }
    /// 单指标小图的读数精度可高于纵轴刻度，标题已标明指标名称。
    var compactHoverFormat: ((Double) -> String)?
    var emptyText = "此时段暂无记录" { didSet { if emptyText != oldValue { invalidateBase() } } }
    var chartHeight: CGFloat = 156 { didSet { invalidateIntrinsicContentSize() } }
    var leftMargin: CGFloat = 54 { didSet { if leftMargin != oldValue { invalidateBase() } } }
    /// 时间轴方向：false 为左旧右新（默认）；true 为“现在”在最左边，越往右越早。
    var newestOnLeft = false { didSet { if newestOnLeft != oldValue { invalidateBase() } } }
    private var orderedSeries: [ChartSeries] = []
    private var hoverPoints: [[ChartPoint]] = []
    private let hoverView = ChartHoverView()
    private var hoverX: CGFloat?
    private var shownHoverTime: Double?
    private let hoverThrottle = HoverThrottle()
    private var tracking: NSTrackingArea?
    private var baseImage: NSImage?
    private var cachedBounds = NSRect.zero
    private var cachedScale: CGFloat = 0
    private var requestedBounds = NSRect.zero
    private var requestedScale: CGFloat = 0
    private var renderState = ChartRenderState()
    /// 串行、低优先级：几张图同时到点时依次绘制，不再一起占用多个性能核心、和前台程序抢资源。
    private static let renderQueue = DispatchQueue(label: "com.macpulse.chart-render", qos: .utility)
    private var advancedAt = -Double.infinity

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: chartHeight) }

    /// 距上次随时间推进重画是否已满一个可见步长（见 ChartCadence）。
    func advanceDue(now: Double, minimum: Double = 0) -> Bool {
        now - advancedAt >= ChartCadence.interval(range: range, plotWidth: Double(bounds.width - leftMargin - 8), minimum: minimum)
    }

    func markAdvanced(_ now: Double) { advancedAt = now }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.defaultHigh, for: .vertical)
        wantsLayer = true
        hoverView.wantsLayer = true
        hoverView.frame = bounds
        hoverView.autoresizingMask = [.width, .height]
        hoverView.drawContent = { [weak self] in self?.drawHover() }
        addSubview(hoverView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    convenience init(height: CGFloat) {
        self.init(frame: .zero)
        chartHeight = height
    }

    override func layout() {
        super.layout()
        if hoverView.frame != bounds { hoverView.frame = bounds }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        invalidateBase()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        invalidateBase()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        invalidateBase()
    }

    private func invalidateBase() {
        renderState.invalidate()
        needsDisplay = true
        hoverView.needsDisplay = true
        shownHoverTime = nil            // 数据变了：下一次鼠标移动按新数据重画读数
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    /// 鼠标移动时只有对应的读数换了才重画悬停层：在同一个读数上移动、或移出绘图区不再反复重画
    /// （之前每个鼠标事件都重画，在一张图上移动鼠标约占 3–4% CPU）。
    override func mouseMoved(with event: NSEvent) {
        hoverX = convert(event.locationInWindow, from: nil).x
        hoverThrottle.schedule { [weak self] in self?.applyHover() }
    }

    private func applyHover() {
        let time = hoverX.flatMap(hoverPoint(at:))?.t
        guard time != shownHoverTime else { return }
        shownHoverTime = time
        hoverView.needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hoverX = nil
        shownHoverTime = nil
        hoverView.needsDisplay = true
    }

    /// 鼠标横坐标对应的最近读数；不在绘图区或离得太远（采集间断）时为 nil。
    private func hoverPoint(at hover: CGFloat) -> ChartPoint? {
        let width = bounds.width - leftMargin - 8
        guard width > 20, range > 0, range.isFinite, end.isFinite, hover >= leftMargin - 4, hover <= bounds.width - 4 else { return nil }
        let position = Double(max(0, min(1, (hover - leftMargin) / width)))
        let target = end - range + (newestOnLeft ? 1 - position : position) * range
        var nearest: ChartPoint?
        for points in hoverPoints {
            guard let point = ChartSampling.nearest(points, time: target) else { continue }
            if nearest == nil || abs(point.t - target) < abs(nearest!.t - target) { nearest = point }
        }
        guard let point = nearest, abs(point.t - target) <= max(15, range / Double(width) * 10) else { return nil }
        return point
    }

    private func text(_ value: Double) -> String {
        if let format = format { return format(value) }
        return percent ? String(format: "%.1f%%", value) : formatBytes(value) + "/s"
    }

    override func draw(_ dirtyRect: NSRect) {
        let transform = NSGraphicsContext.current?.cgContext.ctm ?? .identity
        let scale = window?.backingScaleFactor ?? max(1, hypot(transform.a, transform.b))
        if requestedBounds != bounds || requestedScale != scale {
            requestedBounds = bounds
            requestedScale = scale
            invalidateBase()
        }
        if let revision = renderState.begin() {
            let snapshot = makeSnapshot(scale: scale)
            if window?.isVisible == true {
                let complete: (CGImage?) -> Void = { [weak self] image in
                    self?.completeRender(image, snapshot: snapshot, revision: revision)
                    self?.needsDisplay = true
                }
                TimeChartView.renderQueue.async {
                    let image = autoreleasepool { snapshot.render() }
                    DispatchQueue.main.async { complete(image) }
                }
            } else {
                completeRender(snapshot.render(), snapshot: snapshot, revision: revision)
            }
        }
        if let image = baseImage, cachedBounds == bounds, cachedScale == scale {
            image.draw(in: bounds, from: NSRect(origin: .zero, size: image.size), operation: .sourceOver,
                       fraction: 1, respectFlipped: true, hints: nil)
        }
    }

    private func completeRender(_ image: CGImage?, snapshot: ChartBaseSnapshot, revision: Int) {
        let sameGeometry = bounds == snapshot.bounds && (window?.backingScaleFactor ?? snapshot.scale) == snapshot.scale
        let sameAppearance = effectiveAppearance.name == snapshot.appearance.name
        if (!sameGeometry || !sameAppearance), renderState.revision == revision { renderState.invalidate() }
        if renderState.finish(revision, success: image != nil && sameGeometry && sameAppearance), let image {
            baseImage = NSImage(cgImage: image, size: snapshot.bounds.size)
            cachedBounds = snapshot.bounds
            cachedScale = snapshot.scale
        }
        // 过期任务结束后由下一次显示请求最新版本，失败的同一版本不再重复提交。
        hoverView.needsDisplay = true
    }

    private func makeSnapshot(scale: CGFloat) -> ChartBaseSnapshot {
        var maximum = 0.0
        for item in orderedSeries {
            for point in item.points {
                if let value = point.value, value.isFinite { maximum = max(maximum, value) }
                if let peak = point.peak, peak.isFinite { maximum = max(maximum, peak) }
            }
        }
        let ticks: [Double], tickText: (Double) -> String
        if percent {
            ticks = [0, 50, 100]
            tickText = { String(format: "%.0f%%", $0) }
        } else {
            let nice = niceTicks(0, max(floorTop.isFinite ? floorTop : 1, maximum), 3)
            ticks = nice.ticks
            tickText = format ?? { nice.bytesFormat($0) + "/s" }
        }
        let tickLabels = ticks.map(tickText)
        let formatter = range > 86_400 ? ChartFormatters.dayTime : ChartFormatters.time
        let timeLabels: [String] = range > 0 && range.isFinite && end.isFinite ? [0.0, 0.5, 1.0].map { position in
            let age = newestOnLeft ? position : 1 - position
            return age == 0 ? "现在" : formatter.string(from: Date(timeIntervalSince1970: end - range * age))
        } : []
        let appearance = effectiveAppearance
        var snapshot: ChartBaseSnapshot?
        appearance.performAsCurrentDrawingAppearance {
            func resolved(_ color: NSColor) -> NSColor { color.usingColorSpace(.sRGB) ?? color }
            snapshot = ChartBaseSnapshot(bounds: bounds, scale: scale, range: range, end: end, leftMargin: leftMargin,
                newestOnLeft: newestOnLeft,
                series: orderedSeries.map { ChartSeries(name: $0.name, color: resolved($0.color), points: $0.points) },
                ticks: ticks, tickLabels: tickLabels, timeLabels: timeLabels, emptyText: emptyText,
                axisColor: resolved(Theme.axis), gridColor: resolved(Theme.grid), textColor: resolved(Theme.muted),
                axisFont: Theme.digits(10), emptyFont: Theme.font(11), appearance: appearance)
        }
        return snapshot!
    }

    func compactReading(_ point: ChartPoint, availableWidth: CGFloat = .infinity) -> (value: String, time: String)? {
        guard let format = compactHoverFormat, let value = point.value, value.isFinite else { return nil }
        var line = format(value)
        if let peak = point.peak, peak.isFinite, peak > value {
            let peakText = format(peak)
            let combined = line + " · 峰值 " + peakText
            if peakText != line, tooltipLineWidth(combined, marker: true) <= availableWidth { line = combined }
        }
        let date = Date(timeIntervalSince1970: point.t)
        let today = Calendar.current.isDate(date, inSameDayAs: Date(timeIntervalSince1970: end))
        let formatter = today ? ChartFormatters.timeWithSeconds : ChartFormatters.dayTime
        return (line, formatter.string(from: date))
    }

    private func drawHover() {
        let width = bounds.width - leftMargin - 8
        let height = bounds.height - 8 - 24
        guard renderState.isCurrent, cachedBounds == bounds, width > 20, height > 20,
              let point = hoverX.flatMap(hoverPoint(at:)) else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current?.cgContext.translateBy(x: -bounds.minX, y: -bounds.minY)
        let fraction = CGFloat((point.t - (end - range)) / range)
        let x = leftMargin + (newestOnLeft ? 1 - fraction : fraction) * width
        Theme.muted.setStroke()
        let cross = NSBezierPath()
        cross.move(to: NSPoint(x: x, y: 8)); cross.line(to: NSPoint(x: x, y: 8 + height))
        cross.lineWidth = 1
        cross.setLineDash([2, 3], count: 2, phase: 0)
        cross.stroke()
        let room = max(x - bounds.minX, bounds.maxX - x) - 10
        if orderedSeries.count == 1, let reading = compactReading(point, availableWidth: room) {
            drawTooltip([(reading.value, orderedSeries[0].color), (reading.time, nil)],
                        near: NSPoint(x: x, y: 2), bounds: bounds)
            return
        }
        var lines: [(String, NSColor?)] = []
        for item in orderedSeries {
            guard let reading = ChartSampling.nearest(item.points, time: point.t), abs(reading.t - point.t) < 1,
                  let value = reading.value, value.isFinite else { continue }
            var line = (item.name.isEmpty ? "" : item.name + " ") + text(value)
            if let peak = reading.peak, peak.isFinite, abs(peak - value) > 1e-9 { line += " · 峰值 " + text(peak) }
            lines.append((line, item.color))
        }
        lines.append((ChartFormatters.stamp.string(from: Date(timeIntervalSince1970: point.t)), nil))
        drawTooltip(lines, near: NSPoint(x: x, y: 12), bounds: bounds)
    }
}

private func tooltipLineWidth(_ text: String, marker: Bool) -> CGFloat {
    let width = (text as NSString).size(withAttributes: [.font: Theme.digits(11)]).width
    return ceil(width) + (marker ? 28 : 16)
}

/// 在图表内绘制读数气泡。
func drawTooltip(_ lines: [(String, NSColor?)], near point: NSPoint, bounds: NSRect) {
    let font = Theme.digits(11)
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Theme.ink]
    let width = lines.map { tooltipLineWidth($0.0, marker: $0.1 != nil) }.max() ?? 0
    let lineHeight: CGFloat = 15
    let height = CGFloat(lines.count) * lineHeight + 10
    var origin = NSPoint(x: point.x + 10, y: point.y)
    if origin.x + width > bounds.maxX { origin.x = point.x - 10 - width }
    origin.x = max(bounds.minX, origin.x)
    let rect = NSRect(x: origin.x, y: origin.y, width: width, height: height)
    let box = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
    Theme.surface.setFill()
    box.fill()
    Theme.border.setStroke()
    box.lineWidth = 1
    box.stroke()
    for (i, line) in lines.enumerated() {
        let y = rect.minY + 5 + CGFloat(i) * lineHeight
        if let color = line.1 {
            color.setFill()
            NSBezierPath(roundedRect: NSRect(x: rect.minX + 8, y: y + 4, width: 7, height: 7), xRadius: 2, yRadius: 2).fill()
        }
        (line.0 as NSString).draw(at: NSPoint(x: rect.minX + (line.1 == nil ? 8 : 20), y: y),
                                  withAttributes: line.1 == nil ? [.font: font, .foregroundColor: Theme.ink2] : attributes)
    }
}

/// 容量走势图（按扫描时间）：可选总容量参考线、末端读数、悬停读数。
final class TrendChartView: NSView {
    var points: [(t: Double, value: Double)] = [] { didSet { hoverIndex = nil; needsDisplay = true } }
    var cap: Double? { didSet { needsDisplay = true } }
    var color: NSColor = Theme.accent
    var tipLabel = ""
    var emptyText = "暂无数据"
    var chartHeight: CGFloat = 220 { didSet { invalidateIntrinsicContentSize() } }
    private var hoverX: CGFloat?
    private var hoverIndex: Int?
    private let hoverThrottle = HoverThrottle()
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: chartHeight) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    convenience init(height: CGFloat) {
        self.init(frame: .zero)
        chartHeight = height
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // .inVisibleRect 会自动跟随可见区域：只建一次。滚动时 AppKit 每一步都会调用这里，重建会拖慢滚动
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    /// 只有指向的读数换了才重画（整张图在一个绘制方法里，之前每个鼠标事件都整张重画）。
    override func mouseMoved(with event: NSEvent) {
        hoverX = convert(event.locationInWindow, from: nil).x
        hoverThrottle.schedule { [weak self] in
            guard let self else { return }
            let index = self.hoverX.flatMap(self.hoverIndex(at:))
            guard index != self.hoverIndex else { return }
            self.hoverIndex = index
            self.needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        hoverX = nil
        guard hoverIndex != nil else { return }
        hoverIndex = nil
        needsDisplay = true
    }

    private func hoverIndex(at hover: CGFloat) -> Int? {
        let ml: CGFloat = 64, mr: CGFloat = 12
        let iw = bounds.width - ml - mr
        guard iw > 20, let first = points.first, let last = points.last, hover >= ml, hover <= bounds.width - mr else { return nil }
        var x0 = first.t, x1 = last.t
        if x1 - x0 < 60 { x0 -= 3600; x1 += 3600 }
        let v = x0 + Double((hover - ml) / iw) * (x1 - x0)
        return points.indices.min { abs(points[$0].t - v) < abs(points[$1].t - v) }
    }

    override func draw(_ dirtyRect: NSRect) {
        let W = bounds.width, H = bounds.height
        let ml: CGFloat = 64, mr: CGFloat = 12, mt: CGFloat = 22, mb: CGFloat = 26
        let iw = W - ml - mr, ih = H - mt - mb
        guard iw > 20, ih > 20 else { return }
        guard !points.isEmpty else {
            drawText(emptyText, at: NSPoint(x: W / 2, y: H / 2 - 7), font: Theme.font(12), anchor: .center)
            return
        }
        var x0 = points.first!.t, x1 = points.last!.t
        if x1 - x0 < 60 { x0 -= 3600; x1 += 3600 }
        var lo = points.map(\.value).min()!, hi = points.map(\.value).max()!
        if let cap = cap {
            hi = cap
            lo = max(0, min(lo - (cap - lo) * 0.6, cap * 0.85))
        } else {
            let pad = (hi - lo) * 0.2 != 0 ? (hi - lo) * 0.2 : (hi * 0.1 != 0 ? hi * 0.1 : 1e6)
            lo = max(0, lo - pad); hi += pad
        }
        let nice = niceTicks(lo, hi, 4)
        lo = nice.ticks.first!; hi = nice.ticks.last!
        func X(_ v: Double) -> CGFloat { ml + CGFloat((v - x0) / (x1 - x0)) * iw }
        func Y(_ v: Double) -> CGFloat { mt + ih - CGFloat((v - lo) / max(1e-9, hi - lo)) * ih }
        for (i, v) in nice.ticks.enumerated() {
            let y = Y(v).rounded() + 0.5
            (i == 0 ? Theme.axis : Theme.grid).setStroke()
            let line = NSBezierPath()
            line.move(to: NSPoint(x: ml, y: y)); line.line(to: NSPoint(x: W - mr, y: y))
            line.stroke()
            drawText(nice.bytesFormat(v), at: NSPoint(x: ml - 8, y: y - 7), anchor: .right)
        }
        let span = x1 - x0, nx = max(2, min(6, Int(iw / 110)))
        let formatter = span < 36 * 3600 ? ChartFormatters.time : span < 5 * 86_400 ? ChartFormatters.dayTime : ChartFormatters.monthDay
        // 跨度只有几天时带上钟点，否则相邻刻度会显示成同一个日期
        for i in 0...nx {
            let v = x0 + span * Double(i) / Double(nx)
            drawText(formatter.string(from: Date(timeIntervalSince1970: v)), at: NSPoint(x: X(v), y: H - 17),
                     anchor: i == 0 ? .left : i == nx ? .right : .center)
        }
        if let cap = cap {
            let y = Y(cap).rounded() + 0.5
            Theme.muted.setStroke()
            let ref = NSBezierPath()
            ref.move(to: NSPoint(x: ml, y: y)); ref.line(to: NSPoint(x: W - mr, y: y))
            ref.setLineDash([4, 4], count: 2, phase: 0)
            ref.stroke()
            drawText("总容量 " + formatBytes(cap), at: NSPoint(x: ml + 4, y: y - 16), font: Theme.font(10.5))
        }
        let path = NSBezierPath()
        for (i, p) in points.enumerated() {
            let point = NSPoint(x: X(p.t), y: Y(p.value))
            if i == 0 { path.move(to: point) } else { path.line(to: point) }
        }
        path.lineWidth = 2
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
        let last = points.last!, ex = X(last.t), ey = Y(last.value)
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: ex - 4, y: ey - 4, width: 8, height: 8)).fill()
        drawText(formatBytes(last.value), at: NSPoint(x: ex, y: ey - mt < 24 ? ey + 8 : ey - 22), font: Theme.digits(11.5, .semibold),
                 color: Theme.ink, anchor: .right)
        guard let hover = hoverX, hover >= ml, hover <= W - mr else { return }
        let v = x0 + Double((hover - ml) / iw) * (x1 - x0)
        guard let p = points.min(by: { abs($0.t - v) < abs($1.t - v) }) else { return }
        let x = X(p.t), y = Y(p.value)
        Theme.muted.setStroke()
        let cross = NSBezierPath()
        cross.move(to: NSPoint(x: x, y: mt)); cross.line(to: NSPoint(x: x, y: mt + ih))
        cross.setLineDash([2, 3], count: 2, phase: 0)
        cross.stroke()
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: x - 4, y: y - 4, width: 8, height: 8)).fill()
        drawTooltip([(formatBytes(p.value), color), ((tipLabel.isEmpty ? "" : tipLabel + " · ") + formatDateTime(p.t), nil)],
                    near: NSPoint(x: x, y: max(mt, y - 44)), bounds: bounds)
    }
}

/// 迷你走势线：只画一条线和末端圆点。
final class SparklineView: NSView {
    var values: [Double?] = [] { didSet { needsDisplay = true } }
    var color: NSColor = Theme.accent { didSet { needsDisplay = true } }
    /// 固定的样本位数；不足时靠右排列。
    var capacity = 60
    var showsBackground = false
    private var size = NSSize(width: 62, height: 29)

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { size }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    convenience init(width: CGFloat, height: CGFloat = 29, color: NSColor = Theme.accent, background: Bool = false) {
        self.init(frame: .zero)
        size = NSSize(width: width, height: height)
        self.color = color
        showsBackground = background
    }

    override func draw(_ dirtyRect: NSRect) {
        if showsBackground {
            Theme.hover.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        let valid = values.compactMap { $0 }.filter(\.isFinite)
        guard !valid.isEmpty else {
            drawText(values.isEmpty ? "采集中" : "暂无数据", at: NSPoint(x: bounds.midX, y: bounds.midY - 6), font: Theme.font(9), anchor: .center)
            return
        }
        let maximum = max(1e-9, valid.max()!), minimum = min(0, valid.min()!)
        let pad: CGFloat = 3, w = bounds.width - pad * 2, h = bounds.height - pad * 2
        let n = max(capacity, values.count)
        let path = NSBezierPath()
        var active = false
        var lastPoint: NSPoint?
        for (i, value) in values.enumerated() {
            guard let v = value, v.isFinite else { active = false; continue }
            let x = pad + w * CGFloat(n - values.count + i) / CGFloat(max(1, n - 1))
            let y = pad + h - CGFloat((v - minimum) / (maximum - minimum)) * h
            let point = NSPoint(x: x, y: y)
            if active { path.line(to: point) } else { path.move(to: point) }
            active = true
            lastPoint = point
        }
        path.lineWidth = 1.6
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        color.setStroke()
        path.stroke()
        if let p = lastPoint, values.last??.isFinite == true {
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4)).fill()
        }
    }
}

/// 上下对称的速率小图：透明底，上方为写入 / 上传，下方为读取 / 下载。
final class MirrorSparkView: NSView {
    var upper: [Double?] = [] { didSet { needsDisplay = true } }
    var lower: [Double?] = [] { didSet { needsDisplay = true } }
    var capacity = 60
    private var size = NSSize(width: 118, height: 44)

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { size }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    convenience init(width: CGFloat, height: CGFloat = 44) {
        self.init(frame: .zero)
        size = NSSize(width: width, height: height)
    }

    override func draw(_ dirtyRect: NSRect) {
        let W = bounds.width, H = bounds.height, M = H / 2
        Theme.grid.setStroke()
        let mid = NSBezierPath()
        mid.move(to: NSPoint(x: 0, y: M)); mid.line(to: NSPoint(x: W, y: M))
        mid.stroke()
        var maximum = 10e3
        for v in upper + lower { if let v = v, v.isFinite, v > maximum { maximum = v } }
        func area(_ data: [Double?], direction: CGFloat, color: NSColor) {
            let n = data.count
            guard n >= 2 else { return }
            let path = NSBezierPath()
            var open = false, lastX: CGFloat = 0
            for (i, value) in data.enumerated() {
                let x = W - CGFloat(n - 1 - i) * (W / CGFloat(max(1, capacity - 1)))
                guard let v = value, v.isFinite else {
                    if open { path.line(to: NSPoint(x: lastX, y: M)); path.close() }
                    open = false
                    continue
                }
                let y = M - direction * CGFloat(min(1, v / maximum)) * (M - 3)
                if open { path.line(to: NSPoint(x: x, y: y)) } else { path.move(to: NSPoint(x: x, y: M)); path.line(to: NSPoint(x: x, y: y)) }
                open = true
                lastX = x
            }
            if open { path.line(to: NSPoint(x: lastX, y: M)); path.close() }
            color.withAlphaComponent(0.35).setFill()
            path.fill()
            color.setStroke()
            path.lineWidth = 1.2
            path.lineJoinStyle = .round
            path.stroke()
        }
        area(upper, direction: 1, color: Theme.rateB)
        area(lower, direction: -1, color: Theme.rateA)
    }
}

/// 环形图：若干分段依次排列（数值为 0–1 的比例），中心显示数值与说明。
final class RingView: NSView {
    var fractions: [Double] = [] { didSet { if fractions != oldValue { needsDisplay = true } } }
    var colors: [NSColor] = [Theme.accent] { didSet { needsDisplay = true } }
    var centerText = "—" { didSet { if centerText != oldValue { needsDisplay = true } } }
    var caption = "" { didSet { if caption != oldValue { needsDisplay = true } } }
    private var diameter: CGFloat = 72
    private var lineWidth: CGFloat = 7

    override var intrinsicContentSize: NSSize { NSSize(width: diameter, height: diameter) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    convenience init(diameter: CGFloat, lineWidth: CGFloat = 7, colors: [NSColor] = [Theme.accent]) {
        self.init(frame: .zero)
        self.diameter = diameter
        self.lineWidth = lineWidth
        self.colors = colors
    }

    convenience init(colors: [NSColor]) {
        self.init(frame: .zero)
        self.colors = colors
    }

    func set(_ fractions: [Double], text: String, caption: String = "", firstColor: NSColor? = nil) {
        if let first = firstColor, !colors.isEmpty { colors[0] = first }
        self.fractions = fractions
        centerText = text
        self.caption = caption
    }

    override func draw(_ dirtyRect: NSRect) {
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let radius = min(bounds.width, bounds.height) / 2 - lineWidth / 2 - 1
        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = lineWidth
        Theme.track.setStroke()
        track.stroke()
        var offset = 0.0
        for (i, fraction) in fractions.enumerated() {
            let f = max(0, min(1 - offset, fraction.isFinite ? fraction : 0))
            guard f > 0.004 else { continue }
            let arc = NSBezierPath()
            // 从 12 点方向顺时针
            arc.appendArc(withCenter: center, radius: radius, startAngle: 90 - CGFloat(offset) * 360,
                          endAngle: 90 - CGFloat(offset + f) * 360, clockwise: true)
            arc.lineWidth = lineWidth
            arc.lineCapStyle = fractions.count == 1 ? .round : .butt
            colors[min(i, colors.count - 1)].setStroke()
            arc.stroke()
            offset += f
        }
        guard diameter >= 56 else { return }
        let value = NSAttributedString(string: centerText, attributes: [.font: Theme.digits(diameter >= 70 ? 15 : 12, .semibold), .foregroundColor: Theme.ink])
        let valueSize = value.size()
        let captionText = NSAttributedString(string: caption, attributes: [.font: Theme.font(9.5), .foregroundColor: Theme.muted])
        let captionSize = caption.isEmpty ? .zero : captionText.size()
        let total = valueSize.height + captionSize.height
        value.draw(at: NSPoint(x: center.x - valueSize.width / 2, y: center.y - total / 2 + captionSize.height))
        if !caption.isEmpty { captionText.draw(at: NSPoint(x: center.x - captionSize.width / 2, y: center.y - total / 2)) }
    }
}

/// 竖条组：CPU 的每个核心、内存的各组成部分。
final class BarColumnsView: NSView {
    struct Bar: Equatable { var value: Double; var label: String; var color: NSColor; var tip: String }
    var bars: [Bar] = [] { didSet { if bars != oldValue { needsDisplay = true; updateTips() } } }
    var showsLabels = true
    private var barHeight: CGFloat = 56

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: barHeight + (showsLabels ? 16 : 0)) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    convenience init(height: CGFloat, labels: Bool = true) {
        self.init(frame: .zero)
        barHeight = height
        showsLabels = labels
    }

    private func frames() -> [NSRect] {
        guard !bars.isEmpty else { return [] }
        let gap: CGFloat = bars.count > 16 ? 2 : 4
        let width = max(2, (bounds.width - gap * CGFloat(bars.count - 1)) / CGFloat(bars.count))
        return bars.indices.map { NSRect(x: CGFloat($0) * (width + gap), y: 0, width: width, height: barHeight) }
    }

    private func updateTips() {
        removeAllToolTips()
        for (rect, bar) in zip(frames(), bars) where !bar.tip.isEmpty { addToolTip(rect, owner: bar.tip as NSString, userData: nil) }
    }

    override func layout() {
        super.layout()
        updateTips()
    }

    override func draw(_ dirtyRect: NSRect) {
        for (rect, bar) in zip(frames(), bars) {
            Theme.track.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
            let fraction = CGFloat(max(2, min(100, bar.value.isFinite ? bar.value : 0)) / 100)
            let filled = NSRect(x: rect.minX, y: rect.maxY - rect.height * fraction, width: rect.width, height: rect.height * fraction)
            bar.color.setFill()
            NSBezierPath(roundedRect: filled, xRadius: 3, yRadius: 3).fill()
            if showsLabels, rect.width >= 14 {
                drawText(bar.label, at: NSPoint(x: rect.midX, y: rect.maxY + 2), font: Theme.digits(9.5), anchor: .center)
            }
        }
    }
}

/// 水平进度条。
final class MeterView: NSView {
    var fraction: Double = 0 { didSet { if fraction != oldValue { needsDisplay = true } } }
    var color: NSColor = Theme.accent { didSet { needsDisplay = true } }
    /// 多段堆叠（存储分类等）；设置后忽略 fraction。
    var segments: [(fraction: Double, color: NSColor)] = [] { didSet { needsDisplay = true } }
    private var thickness: CGFloat = 8

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: thickness) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    convenience init(height: CGFloat, color: NSColor = Theme.accent) {
        self.init(frame: .zero)
        thickness = height
        self.color = color
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        let clip = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        (segments.isEmpty ? color.withAlphaComponent(0.22) : Theme.track).setFill()
        clip.fill()
        clip.addClip()
        if segments.isEmpty {
            color.setFill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: bounds.width * CGFloat(max(0, min(1, fraction))), height: bounds.height),
                         xRadius: radius, yRadius: radius).fill()
        } else {
            var x: CGFloat = 0
            for segment in segments {
                let w = bounds.width * CGFloat(max(0, min(1, segment.fraction)))
                segment.color.setFill()
                NSRect(x: x, y: 0, width: w, height: bounds.height).fill()
                x += w
            }
        }
    }
}

/// 一行键值统计（卡片底部的读数）。标签在上、数值在下，等宽分列。
final class StatRowView: NSView {
    private var cells: [(key: Label, value: Label, tip: InfoTip?)] = []
    private let row = HStack(spacing: 12, alignment: .top)
    private var signature = ""

    convenience init() {
        self.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        row.distribution = .fillEqually
        addSubview(row)
        row.pin(to: self)
    }

    /// 只更新数值；标签集合变化时才重建。
    func set(_ items: [(key: String, value: String, tip: String?)]) {
        let sig = items.map(\.key).joined(separator: "|")
        if sig != signature {
            signature = sig
            row.removeAll()
            cells = items.map { item in
                let key = Label(item.key, size: 11.5, color: Theme.muted), value = Label(item.value, size: 13, weight: .medium, digits: true)
                // 有说明的指标在名称后放一个 ⓘ，悬停立即显示含义
                let tip = item.tip.map { InfoTip($0) }
                let head = HStack(spacing: 3)
                head.add(key)
                if let tip = tip { head.add(tip) }
                let cell = VStack(spacing: 1)
                cell.add(head, fill: false).add(value, fill: false)
                row.add(cell)
                return (key, value, tip)
            }
        }
        for (cell, item) in zip(cells, items) {
            cell.value.set(item.value)
            if let tip = cell.tip, let text = item.tip, tip.toolTip != text { tip.toolTip = text }
        }
    }

    func set(_ items: [(String, String)]) { set(items.map { (key: $0.0, value: $0.1, tip: nil) }) }
}

/// 图例：色条 + 名称。
func legendView(_ items: [(String, NSColor)]) -> NSView {
    let row = HStack(spacing: 14)
    for (name, color) in items {
        let swatch = BoxView(fill: color, radius: 1.5).constrain(width: 14, height: 3)
        let item = HStack(spacing: 5)
        item.add(swatch).add(Label(name, size: 11.5, color: Theme.ink2))
        row.add(item)
    }
    row.addSpacer()
    return row
}
