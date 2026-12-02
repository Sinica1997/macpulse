// 性能监控 · 内存卡片里的“内存压力”“交换内存”分档展示：档位刻度条、当前档位与读数、含义说明。

import AppKit

extension Theme {
    /// 偏紧、中度等介于正常与警告之间的档位色。
    static let caution = NSColor.dynamic(0xc9a400, 0xe8c33a)
    static let cautionText = NSColor.dynamic(0x8a7000, 0xe8c33a)
    static let calm = NSColor.dynamic(0x1b9e95, 0x3fcfbf)

    static func color(for tier: MemoryPressureTier) -> NSColor {
        switch tier {
        case .relaxed: return calm
        case .normal: return good
        case .tight: return caution
        case .warning: return warning
        case .critical: return critical
        }
    }

    static func color(for tier: SwapTier) -> NSColor {
        switch tier {
        case .idle: return calm
        case .light: return good
        case .moderate: return warning
        case .heavy: return critical
        }
    }

    /// 档位色用作文字时：黄色、橙色在浅色底上对比度不足，换成加深的版本。
    static func textColor(_ color: NSColor) -> NSColor {
        color == caution ? cautionText : color == warning ? warningText : color
    }

    static func memoryPressureTextColor(_ tier: MemoryPressureTier?) -> NSColor {
        guard let tier = tier, tier.rawValue >= MemoryPressureTier.tight.rawValue else { return ink }
        return textColor(color(for: tier))
    }
}

/// 分档刻度条：每档一段，当前档位及以下按各自颜色填充，上方档位留空；下面标出档位名称。
final class TierGaugeView: NSView {
    var tiers: [(title: String, color: NSColor)] = [] { didSet { needsDisplay = true; updateTips() } }
    var tips: [String] = [] { didSet { updateTips() } }
    var current: Int? { didSet { if current != oldValue { needsDisplay = true } } }
    /// 缩略版不显示档位名称，只画一条细刻度。
    var showsLabels = true { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    var barHeight: CGFloat = 8 { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: barHeight + (showsLabels ? 17 : 0)) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func frames() -> [NSRect] {
        guard !tiers.isEmpty else { return [] }
        let gap: CGFloat = 3
        let width = max(4, (bounds.width - gap * CGFloat(tiers.count - 1)) / CGFloat(tiers.count))
        return tiers.indices.map { NSRect(x: CGFloat($0) * (width + gap), y: 0, width: width, height: barHeight) }
    }

    private func updateTips() {
        removeAllToolTips()
        for (index, rect) in frames().enumerated() where index < tips.count {
            addToolTip(NSRect(x: rect.minX, y: 0, width: rect.width, height: bounds.height), owner: tips[index] as NSString, userData: nil)
        }
    }

    override func layout() {
        super.layout()
        updateTips()
    }

    override func draw(_ dirtyRect: NSRect) {
        for (index, rect) in frames().enumerated() {
            let tier = tiers[index]
            let reached = current.map { index <= $0 } ?? false
            let isCurrent = index == current
            (reached ? tier.color.withAlphaComponent(isCurrent ? 1 : 0.45) : Theme.track).setFill()
            NSBezierPath(roundedRect: rect, xRadius: barHeight / 2, yRadius: barHeight / 2).fill()
            guard showsLabels else { continue }
            let font = isCurrent ? Theme.font(10.5, .semibold) : Theme.font(10.5)
            let color = isCurrent ? Theme.textColor(tier.color) : Theme.muted
            let text = NSAttributedString(string: tier.title, attributes: [.font: font, .foregroundColor: color])
            let size = text.size()
            text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.maxY + 3))
        }
    }
}

/// 一个分档指标：标题与说明图标、当前档位标签和读数、刻度条、当前档位的含义，以及可选的附加内容。
final class TierSectionView: NSView {
    private let pill = Pill("")
    private let value = Label("—", size: 12.5, weight: .semibold, digits: true)
    private let gauge = TierGaugeView()
    private let caption = Label("", size: 11.5, color: Theme.ink2, lines: 0)
    let infoTip: InfoTip
    /// 刻度条下方的附加内容（读数、图表）。
    let extra = VStack(spacing: 6)

    init(title: String, help: String, tiers: [(title: String, color: NSColor)], tips: [String]) {
        infoTip = InfoTip(help)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let head = HStack(spacing: 6)
        head.add(Label(title, size: 13, weight: .semibold)).add(infoTip).addSpacer().add(value).add(pill)
        gauge.tiers = tiers
        gauge.tips = tips
        let stack = VStack(spacing: 6)
        stack.add(Divider()).add(head).add(gauge).add(caption).add(extra)
        addSubview(stack)
        stack.pin(to: self)
        pill.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// `tier` 是 tiers 中的下标；nil 表示暂无读数。
    func update(tier: Int?, title: String?, color: NSColor, value text: String, caption note: String) {
        gauge.current = tier
        if let title = title {
            pill.isHidden = false
            pill.set(title, color: Theme.textColor(color), background: Theme.alpha(color, 0.16))
        } else {
            pill.isHidden = true
        }
        value.set(text)
        caption.set(note)
    }
}

/// 缩略卡片：标题、当前档位、主要读数和一条细刻度。放在内存卡片里，不展开也能一眼看懂。
final class TierSummaryTile: BoxView {
    private let pill = Pill("")
    private let value = Label("—", size: 15, weight: .semibold, digits: true)
    private let detail = Label("", size: 11.5, color: Theme.ink2, digits: true)
    private let gauge = TierGaugeView()

    init(title: String, help: String, tiers: [(title: String, color: NSColor)], tips: [String]) {
        super.init(frame: .zero)
        fill = Theme.hover
        radius = 9
        let head = HStack(spacing: 5)
        head.add(Label(title, size: 12, weight: .medium, color: Theme.ink2)).add(InfoTip(help)).addSpacer().add(pill)
        let reading = HStack(spacing: 6, alignment: .lastBaseline)
        reading.add(value).add(detail).addSpacer()
        gauge.tiers = tiers
        gauge.tips = tips
        gauge.showsLabels = false
        gauge.barHeight = 5
        let stack = VStack(spacing: 4)
        stack.add(head).add(reading).add(gauge)
        addSubview(stack)
        stack.pin(to: self, insets: NSEdgeInsets(top: 7, left: 11, bottom: 8, right: 11))
        pill.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(tier: Int?, title: String?, color: NSColor, value text: String, detail note: String) {
        gauge.current = tier
        if let title = title {
            pill.isHidden = false
            pill.set(title, color: Theme.textColor(color), background: Theme.alpha(color, 0.18))
        } else {
            pill.isHidden = true
        }
        value.set(text)
        detail.set(note)
    }
}

/// 可折叠的一段内容：默认只显示标题，点击展开。
final class CollapsibleSection: NSView {
    private var button: ActionButton!
    private let hint = Label("", size: 11.5, color: Theme.muted)
    let body = VStack(spacing: 10)
    private(set) var isOpen = false
    var onToggle: ((Bool) -> Void)?

    init(title: String, hint text: String = "", open: Bool = false, divider: Bool = true) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        button = ActionButton(title, symbol: "chevron.right", style: .link) { [weak self] in self?.setOpen(!(self?.isOpen ?? false)) }
        hint.set(text)
        let head = HStack(spacing: 8)
        head.add(button).add(hint).addSpacer()
        let stack = VStack(spacing: 8)
        if divider { stack.add(Divider()) }
        stack.add(head).add(body)
        addSubview(stack)
        stack.pin(to: self)
        body.isHidden = true
        setOpen(open, notify: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setOpen(_ open: Bool, notify: Bool = true) {
        isOpen = open
        button.image = .symbol(open ? "chevron.down" : "chevron.right", size: 11)
        body.isHidden = !open
        if notify { onToggle?(open) }
    }

    func setHint(_ text: String) { hint.set(text) }
    func setHintColor(_ color: NSColor) { hint.textColor = color }
}

/// CPU 卡片的核心簇小卡片（能效核心 / 性能核心）：与内存卡片的压力、交换小卡片同样的结构和尺寸，两张卡片并排时上下对齐。
final class CoreClusterTile: BoxView {
    private let pill = Pill("")
    private let value = Label("—", size: 15, weight: .semibold, digits: true)
    private let detail = Label("", size: 11.5, color: Theme.ink2, digits: true)
    private let meter = MeterView(height: 5)

    init(title: String, help: String, color: NSColor) {
        super.init(frame: .zero)
        fill = Theme.hover
        radius = 9
        meter.color = color
        let head = HStack(spacing: 5)
        head.add(Label(title, size: 12, weight: .medium, color: Theme.ink2)).add(InfoTip(help)).addSpacer().add(pill)
        let reading = HStack(spacing: 6, alignment: .lastBaseline)
        reading.add(value).add(detail).addSpacer()
        let stack = VStack(spacing: 4)
        stack.add(head).add(reading).add(meter)
        addSubview(stack)
        stack.pin(to: self, insets: NSEdgeInsets(top: 7, left: 11, bottom: 8, right: 11))
        pill.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ cluster: CoreClusterReading) {
        pill.isHidden = cluster.count == 0
        pill.set("\(cluster.count) 核", color: Theme.ink2, background: Theme.track)
        value.set(cluster.usage.map { formatPercent($0) } ?? "—")
        if let frequency = cluster.frequency {
            detail.set(String(format: "%.0f MHz", frequency))
        } else {
            detail.set(cluster.maxFrequency.map { String(format: "最高 %.0f MHz", $0) } ?? "")
        }
        meter.fraction = (cluster.usage ?? 0) / 100
    }
}
