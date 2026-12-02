// 功耗与电池的界面部件：电池图形、分节标题、电池详情（电池 / 电源适配器）、整机功耗曲线。
// 性能监控页和菜单栏面板共用，读数全部来自 BatterySample / CPUSample.systemPower。

import AppKit

// MARK: 文字

func formatWatts(_ watts: Double?, digits: Int = 2) -> String {
    guard let w = watts, w.isFinite else { return "—" }
    return String(format: "%.\(digits)f W", w)
}

/// “1 小时 25 分钟”“40 分钟”。
func formatDuration(_ seconds: Double) -> String {
    let minutes = max(1, Int((seconds / 60).rounded()))
    if minutes < 60 { return "\(minutes) 分钟" }
    let rest = minutes % 60
    return "\(minutes / 60) 小时" + (rest > 0 ? " \(rest) 分钟" : "")
}

enum BatteryText {
    static let pausedHelp = "已接通电源，但电池暂时不充电。通常是 macOS 的“优化电池充电”或充电上限在保护电池，也可能是温度过高；需要时系统会自动恢复充电。"
    static let healthHelp = "当前满充容量 ÷ 设计容量，由电池芯片实测。会随温度和最近的充放电情况上下波动，长期很少充满时偏低。"
    static let officialHelp = "与「系统设置 › 电池 › 电池健康」显示的最大容量一致。Apple 对实测值做了平滑处理，所以通常比实测健康度高几个百分点；系统提示“建议维修”和售后判断都以它为准。"
    static let powerHelp = "电池端功率 = 电压 × 电流。正数表示正在充入电池，负数表示电池正在放电供电。"
    static let adapterHelp = "电源适配器当前实际输入的功率 / 适配器的额定功率。输入功率同时供给整机运行和电池充电。"
    static let systemPowerHelp = "整台 Mac 当前的耗电功率（屏幕、CPU、GPU、内存、硬盘等全部部件），由 SMC 实时测量；接电源时来自适配器，使用电池时来自电池。曲线中实线为平均值，虚线为峰值。"

    static func status(_ b: BatterySample) -> (text: String, color: NSColor) {
        switch b.state {
        case .charging: return ("充电中", Theme.good)
        case .paused: return ("暂停充电", Theme.ink2)
        case .full: return ("已充满", Theme.good)
        case .onAC: return ("接通电源", Theme.ink2)
        case .battery:
            let level = b.percentage ?? 100
            return ("使用电池", level < 10 ? Theme.critical : level < 20 ? Theme.warningText : Theme.ink2)
        case .none: return ("没有电池", Theme.muted)
        }
    }

    /// 时间行：标题与数值（充满所需 / 剩余可用）。
    static func time(_ b: BatterySample) -> (title: String, value: String) {
        switch b.state {
        case .charging: return ("充满所需时间", b.timeRemaining.map(formatDuration) ?? "正在计算…")
        case .paused: return ("充满所需时间", "已暂停")
        case .full: return ("充满所需时间", "已充满")
        case .onAC: return ("充满所需时间", "—")
        case .battery: return ("剩余使用时间", b.timeRemaining.map(formatDuration) ?? "正在计算…")
        case .none: return ("剩余使用时间", "—")
        }
    }

    /// 一句话说明，例如“充满还需 1 小时 5 分钟”。
    static func summary(_ b: BatterySample) -> String {
        switch b.state {
        case .charging: return b.timeRemaining.map { "充满还需 " + formatDuration($0) } ?? "正在计算充满时间…"
        case .paused: return "已接通电源，暂停充电"
        case .full: return "已接通电源，电池已充满"
        case .onAC: return "已接通电源"
        case .battery: return b.timeRemaining.map { "预计还能使用 " + formatDuration($0) } ?? "正在估算剩余时间…"
        case .none: return b.reason ?? "此设备没有电池"
        }
    }

    static func color(level: Double?) -> NSColor {
        guard let level = level else { return Theme.muted }
        return level < 10 ? Theme.critical : level < 20 ? Theme.warning : Theme.good
    }
}

// MARK: 电池图形

/// 画出来的电池：外框 + 正极触点 + 按电量填充，中间是闪电（充电）或插头（接电源）。
final class BatteryGlyphView: NSView {
    var level: Double? { didSet { if level != oldValue { needsDisplay = true } } }
    var state: BatterySample.State = .none { didSet { if state != oldValue { needsDisplay = true } } }
    private var size = NSSize(width: 64, height: 30)

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { size }

    convenience init(width: CGFloat, height: CGFloat) {
        self.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        size = NSSize(width: width, height: height)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
    }

    override func draw(_ dirtyRect: NSRect) {
        let h = bounds.height, w = bounds.width
        let line = max(1.5, h / 16)
        let nubWidth = max(3, w * 0.05)
        let body = NSRect(x: line / 2, y: line / 2, width: w - nubWidth - line * 1.5, height: h - line)
        let radius = h * 0.24
        Theme.muted.withAlphaComponent(0.75).setStroke()
        let frame = NSBezierPath(roundedRect: body, xRadius: radius, yRadius: radius)
        frame.lineWidth = line
        frame.stroke()
        Theme.muted.withAlphaComponent(0.75).setFill()
        let nub = NSRect(x: body.maxX + line * 0.9, y: h * 0.32, width: nubWidth, height: h * 0.36)
        NSBezierPath(roundedRect: nub, xRadius: nubWidth / 2, yRadius: nubWidth / 2).fill()

        let inset = line * 1.6
        let inner = body.insetBy(dx: inset, dy: inset)
        let fraction = CGFloat(max(0, min(100, level ?? 0)) / 100)
        if fraction > 0 {
            let fillColor = state == .charging || state == .full || state == .paused || state == .onAC ? Theme.good : BatteryText.color(level: level)
            fillColor.setFill()
            let innerRadius = max(1, radius - inset)
            NSBezierPath(roundedRect: NSRect(x: inner.minX, y: inner.minY, width: max(innerRadius * 2, inner.width * fraction), height: inner.height),
                         xRadius: innerRadius, yRadius: innerRadius).fill()
        }
        let symbol: String? = state == .charging ? "bolt.fill" : (state == .paused || state == .full || state == .onAC) ? "powerplug.fill" : nil
        guard let name = symbol, let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil) else { return }
        // 填充超过一半时符号压在绿色上，用白色；否则用正文色
        let color: NSColor = fraction > 0.55 ? .white : Theme.ink
        let config = NSImage.SymbolConfiguration(pointSize: inner.height * 0.62, weight: .bold).applying(.init(paletteColors: [color]))
        guard let tinted = image.withSymbolConfiguration(config) else { return }
        let s = tinted.size
        tinted.draw(in: NSRect(x: inner.midX - s.width / 2, y: inner.midY - s.height / 2, width: s.width, height: s.height),
                    from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

// MARK: 分节标题

/// 两侧带细线的居中小标题：——— 电池 ———
final class TitledDivider: NSView {
    convenience init(_ title: String) {
        self.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let label = Label(title, size: 11, weight: .medium, color: Theme.muted)
        let left = Divider(), right = Divider()
        let row = HStack(spacing: 8)
        row.add(left).add(label).add(right)
        left.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .horizontal)
        addSubview(row)
        row.pin(to: self)
    }
}

// MARK: 电池详情

/// 详细信息、电池、电源适配器三节。`columns` 为真时左右两栏（性能监控页、菜单栏面板），否则一栏。
final class BatteryDetailsView: NSView {
    private let info = KeyValueList([("source", "电源", nil), ("time", "充满所需时间", nil), ("condition", "电池状态", nil)])
    private let timeTitle: Label
    private let maxValue = Label("—", size: 12.5, weight: .medium, digits: true)
    private let designValue = Label("—", size: 12.5, weight: .medium, digits: true)
    private let capacity = MeterView(height: 7, color: Theme.color(for: .battery))
    private let battery = KeyValueList([("charge", "当前电量", nil), ("power", "功率", nil), ("current", "电流", nil), ("voltage", "电压", nil),
                                        ("health", "健康度（实测）", nil), ("official", "官方最大容量", nil), ("cycles", "循环次数", nil),
                                        ("temperature", "温度", nil)])
    private let adapter = KeyValueList([("power", "功率", nil), ("current", "电流", nil), ("voltage", "电压", nil)])
    private let chargingPill = Pill.status("否", Theme.ink2)
    private let adapterBody = VStack(spacing: 6)
    private let noAdapter = Label("未连接电源适配器", size: 12, color: Theme.muted)

    /// 窄栏（菜单栏面板）：当前电量只显示 mAh，百分比在面板上方已有。
    private let compact: Bool

    init(columns: Bool, compact: Bool = false) {
        self.compact = compact
        timeTitle = Label("充满所需时间", size: 12, color: Theme.ink2)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        // 容量条：最大容量（左）对设计容量（右）
        let captions = HStack(spacing: 6)
        captions.add(Label("最大容量", size: 10.5, color: Theme.muted)).addSpacer().add(Label("设计容量", size: 10.5, color: Theme.muted))
        let values = HStack(spacing: 6)
        values.add(maxValue).addSpacer().add(designValue)
        let capacityBlock = VStack(spacing: 2)
        capacityBlock.add(captions).add(values).add(capacity, spacingAfter: 4)
        capacityBlock.toolTip = "最大容量：电池现在充满能装多少电（毫安时）；设计容量：出厂时的标称容量。两者之比就是实测健康度。"

        let chargingRow = HStack(spacing: 6)
        chargingRow.add(Label("充电中", size: 12, color: Theme.ink2)).addSpacer().add(chargingPill)
        adapterBody.add(chargingRow).add(adapter)

        let infoSection = VStack(spacing: 8)
        infoSection.add(TitledDivider("详细信息")).add(info)
        let batterySection = VStack(spacing: 8)
        batterySection.add(TitledDivider("电池")).add(capacityBlock).add(battery)
        let adapterSection = VStack(spacing: 8)
        adapterSection.add(TitledDivider("电源适配器")).add(adapterBody).add(noAdapter)
        noAdapter.isHidden = true

        let root: NSView
        if columns {
            // 左栏电池，右栏详细信息 + 电源适配器（两栏高度相近，比上下排三节矮一半左右）
            let left = VStack(spacing: 14), right = VStack(spacing: 14)
            left.add(batterySection)
            right.add(infoSection).add(adapterSection)
            let row = HStack(spacing: compact ? 14 : 22, alignment: .top)
            row.distribution = .fillEqually
            row.add(left).add(right)
            root = row
        } else {
            let stack = VStack(spacing: 12)
            stack.add(infoSection).add(batterySection).add(adapterSection)
            root = stack
        }
        addSubview(root)
        root.pin(to: self)
        battery.set("health", "—", tip: BatteryText.healthHelp)
        battery.set("official", "—", tip: BatteryText.officialHelp)
        battery.set("power", "—", tip: BatteryText.powerHelp)
        adapter.set("power", "—", tip: BatteryText.adapterHelp)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ b: BatterySample) {
        let mAh: (Double?) -> String = { $0.map { String(format: "%.0f mAh", $0) } ?? "—" }
        info.set("source", b.present ? (b.onAC ? "电源适配器" : "电池") : "—")
        let time = BatteryText.time(b)
        info.setTitle("time", time.title)
        info.set("time", time.value, tip: b.state == .paused ? BatteryText.pausedHelp : nil)
        let condition = PanelViewController.conditionText(b.condition)
        info.set("condition", condition.isEmpty ? (b.present ? "—" : "未检测到电池") : condition,
                 color: b.condition == "Good" || b.condition.isEmpty ? Theme.ink : Theme.warningText)

        maxValue.set(mAh(b.maxCapacity))
        designValue.set(mAh(b.designCapacity))
        capacity.fraction = b.maxCapacity.flatMap { m in b.designCapacity.map { $0 > 0 ? m / $0 : 0 } } ?? 0
        battery.set("charge", b.currentCapacity.map { String(format: "%.0f mAh", $0) + (compact ? "" : b.percentage.map { "（\(formatPercent($0))）" } ?? "") } ?? formatPercent(b.percentage))
        let power = b.power
        battery.set("power", power.map { formatWatts(abs($0) < 0.005 ? 0 : $0) } ?? "—",
                    color: (power ?? 0) > 0.05 ? Theme.textColor(Theme.good) : Theme.ink)
        battery.set("current", b.amperage.map { String(format: "%.0f mA", $0) } ?? "—")
        battery.set("voltage", b.voltage.map { String(format: "%.2f V", $0) } ?? "—")
        battery.set("health", formatPercent(b.health))
        battery.set("official", b.officialHealth.map { formatPercent($0) } ?? (b.present ? "正在读取…" : "—"))
        battery.set("cycles", b.cycles.map(String.init) ?? "—")
        battery.set("temperature", b.temperature.map { String(format: "%.1f°C", $0) } ?? "—")

        let connected = b.present && b.onAC
        adapterBody.isHidden = !connected
        noAdapter.isHidden = connected
        noAdapter.set(b.present ? "未连接电源适配器" : "—")
        chargingPill.set(b.charging ? "是" : "否", color: b.charging ? Theme.textColor(Theme.good) : Theme.ink2,
                         background: b.charging ? Theme.alpha(Theme.good, 0.16) : Theme.track)
        chargingPill.toolTip = b.state == .paused ? BatteryText.pausedHelp : nil
        let rated = b.adapterWatts.map { String(format: " / %.0f W", $0) } ?? ""
        adapter.set("power", formatWatts(b.adapterPower) + rated)
        adapter.set("current", b.adapterCurrent.map { String(format: "%.0f mA", $0 * 1000) } ?? "—")
        adapter.set("voltage", b.adapterVoltage.map { String(format: "%.2f V", $0) } ?? "—")
    }
}

// MARK: 整机功耗

/// CPU 卡片里的整机功耗：标题 + 当前瓦数 + 所选时段的平均 / 峰值 + 曲线。
final class SystemPowerSection: NSView {
    static let color = Theme.s4
    let chart = TimeChartView(height: 96)
    private let value = Label("—", size: 15, weight: .semibold, digits: true)
    private let stats = Label("", size: 11, color: Theme.muted, digits: true)

    convenience init() {
        self.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let icon = NSImageView(image: .symbol("bolt.fill", size: 12, weight: .semibold))
        icon.contentTintColor = SystemPowerSection.color
        let head = HStack(spacing: 6)
        head.add(icon).add(Label("整机功耗", size: 12.5, weight: .medium)).add(InfoTip(BatteryText.systemPowerHelp)).addSpacer().add(stats).add(value)
        chart.format = { String(format: $0 < 10 ? "%.1f W" : "%.0f W", $0) }
        chart.floorTop = 10
        chart.emptyText = "暂无整机功耗记录"
        let stack = VStack(spacing: 6)
        stack.add(head).add(chart)
        addSubview(stack)
        stack.pin(to: self)
    }

    func update(watts: Double?) { value.set(formatWatts(watts, digits: 1)) }

    /// 画好曲线后，汇总所选时段的平均与峰值。
    func summarize(range: Double) {
        let points = chart.series.first?.points.filter { $0.t >= chart.end - range } ?? []
        let values = points.compactMap(\.value).filter(\.isFinite)
        guard !values.isEmpty else { stats.set(""); return }
        let peak = points.compactMap { $0.peak ?? $0.value }.filter(\.isFinite).max() ?? values.max()!
        stats.set(String(format: "平均 %.1f W · 峰值 %.1f W", values.reduce(0, +) / Double(values.count), peak))
    }
}
