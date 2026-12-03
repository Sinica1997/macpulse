// 菜单栏常驻项：小标题在上、数值在下；网络为上传 / 下载两行。
//
// 每一项按最大可能宽度固定占位，轮播各组共用最大组宽，读数和分组变化都不移动弹出面板的锚点。
// 内容用文字图层呈现：读数变化时只更新对应的那一段文字，不重画整个菜单栏项
// （实测比每次替换整张图片省约五分之四的 CPU）。

import AppKit

/// 菜单栏项的内容视图。
final class StatusBarView: NSView {
    private struct StatLayers { let caption: CATextLayer; let value: CATextLayer }
    private struct RateLayers { let upDot: CALayer; let downDot: CALayer; let up: CATextLayer; let down: CATextLayer }
    private enum Group { case stat(StatLayers), rates(RateLayers) }

    private var groups: [Group] = []
    /// 每个分组的图层与自然位置（见 `justify`）。
    private var groupLayers: [(layers: [CALayer], x: [CGFloat])] = []
    private var justifiedWidth: CGFloat = 0
    private var structure = ""
    private var shown: [String] = []
    private var dark = false
    private(set) var contentWidth: CGFloat = 0

    static let height: CGFloat = 22
    private static let captionFont = NSFont.systemFont(ofSize: 7, weight: .regular)
    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    private static let rateFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular)
    private static let upColor = NSColor(srgbRed: 0.92, green: 0.41, blue: 0.20, alpha: 1)    // 与界面中“上传”同色
    private static let downColor = NSColor(srgbRed: 0.16, green: 0.47, blue: 0.84, alpha: 1)  // 与界面中“下载”同色
    private static func width(_ text: String, _ font: NSFont) -> CGFloat { ceil((text as NSString).size(withAttributes: [.font: font]).width) }
    // 按两位数读数留宽（“99%”）；满 100 时显示“100”（不带 %，宽度相同），读数变化不会移动菜单栏和弹出面板。
    // 之前按“100%”留宽，平时每组左边都空着一个数字的宽度，看起来间隔很大。
    private static let percentWidth = max(width("99%", valueFont), width("100", valueFont))
    /// 数值指标共用等宽列，温度和功耗的较长读数缩小字号以保持列间距一致。
    private static let compactStatWidth = max(percentWidth, width("POWER", captionFont))
    private static let rateWidth = width("999 MB/s", rateFont)
    private static let diskRateWidth = width("999.9 GB/s", rateFont)
    private static let dot: CGFloat = 4, dotGap: CGFloat = 2, gap: CGFloat = 2.5
    /// 菜单栏项左右各留的空白（尽量紧凑，给其他菜单栏图标留空间）。
    static let edge: CGFloat = 1

    private static func statWidth(_ caption: String) -> CGFloat {
        caption == "SSD" ? diskRateWidth : compactStatWidth
    }

    /// 计算所有分组的稳定占位，使用与绘制完全相同的字体、速率宽度和间距。
    static func requiredWidth(_ model: StatusModel) -> CGFloat {
        let widths = model.segments.map { segment -> CGFloat in
            switch segment {
            case let .stat(caption, _, _): return statWidth(caption)
            case .rates: return dot + dotGap + rateWidth
            }
        }
        return widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * gap
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // 点击交给菜单栏按钮

    private func textLayer(_ font: NSFont, _ alignment: CATextLayerAlignmentMode = .left) -> CATextLayer {
        let layer = CATextLayer()
        layer.font = font
        layer.fontSize = font.pointSize
        layer.alignmentMode = alignment
        layer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        layer.actions = ["contents": NSNull(), "string": NSNull(), "foregroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
        return layer
    }

    private func dotLayer() -> CALayer {
        let layer = CALayer()
        layer.cornerRadius = StatusBarView.dot / 2
        layer.actions = ["backgroundColor": NSNull(), "position": NSNull(), "bounds": NSNull()]
        return layer
    }

    /// 更新内容。返回值为需要的宽度是否发生了变化。
    @discardableResult func apply(_ model: StatusModel, dark: Bool) -> Bool {
        let signature = model.segments.map { segment -> String in
            switch segment {
            case let .stat(caption, _, _): return "s:\(caption)"
            case .rates: return "r"
            }
        }.joined(separator: "|")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let rebuilt = signature != structure || dark != self.dark
        if rebuilt {
            structure = signature
            self.dark = dark
            rebuild(model)
        }
        let ink: NSColor = dark ? .white : .black
        var texts: [String] = []
        for (index, segment) in model.segments.enumerated() where index < groups.count {
            switch (segment, groups[index]) {
            case let (.stat(caption, value, severity), .stat(layers)):
                let key = "\(value)|\(severity.rawValue)"
                texts.append(key)
                if rebuilt || shown.count <= texts.count - 1 || shown[texts.count - 1] != key {
                    layers.value.string = value
                    var font = caption == "SSD" ? StatusBarView.rateFont : StatusBarView.valueFont
                    while StatusBarView.width(value, font) > layers.value.bounds.width && font.pointSize > 6 {
                        font = NSFont.monospacedDigitSystemFont(ofSize: font.pointSize - 0.5, weight: .regular)
                    }
                    layers.value.font = font
                    layers.value.fontSize = font.pointSize
                    let color = severity == .normal ? ink : Theme.textColor(for: severity)
                    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
                    appearance.performAsCurrentDrawingAppearance {
                        layers.value.foregroundColor = color.cgColor
                    }
                }
            case let (.rates(up, down, upActive, downActive), .rates(layers)):
                let key = "\(up)|\(down)|\(upActive)|\(downActive)"
                texts.append(key)
                if rebuilt || shown.count <= texts.count - 1 || shown[texts.count - 1] != key {
                    layers.up.string = up
                    layers.down.string = down
                    layers.upDot.backgroundColor = (upActive ? StatusBarView.upColor : ink.withAlphaComponent(0.35)).cgColor
                    layers.downDot.backgroundColor = (downActive ? StatusBarView.downColor : ink.withAlphaComponent(0.35)).cgColor
                }
            default: break
            }
        }
        shown = texts
        return rebuilt
    }

    private func rebuild(_ model: StatusModel) {
        layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
        groups = []
        groupLayers = []
        justifiedWidth = 0
        shown = []
        let ink: NSColor = dark ? .white : .black
        var x: CGFloat = 0
        for segment in model.segments {
            switch segment {
            case let .stat(caption, _, _):
                let width = StatusBarView.statWidth(caption)
                // 左对齐：小标题（RAM/CPU/TEMP）与下面的读数左边缘对齐
                let valueFont = caption == "SSD" ? StatusBarView.rateFont : StatusBarView.valueFont
                let captionLayer = textLayer(StatusBarView.captionFont, .left), valueLayer = textLayer(valueFont, .left)
                // 小标题与上行速率、数值与下行速率分别对齐到同一行
                captionLayer.frame = NSRect(x: x, y: 12.5, width: width, height: 9)
                valueLayer.frame = caption == "SSD"
                    ? NSRect(x: x, y: 0.5, width: width, height: 12)
                    : NSRect(x: x, y: 0, width: width, height: 15)
                captionLayer.string = caption
                captionLayer.foregroundColor = ink.cgColor
                valueLayer.foregroundColor = ink.cgColor
                layer?.addSublayer(captionLayer)
                layer?.addSublayer(valueLayer)
                groups.append(.stat(StatLayers(caption: captionLayer, value: valueLayer)))
                groupLayers.append(([captionLayer, valueLayer], [x, x]))
                x += width + StatusBarView.gap
            case .rates:
                let width = StatusBarView.dot + StatusBarView.dotGap + StatusBarView.rateWidth
                let upDot = dotLayer(), downDot = dotLayer()
                upDot.frame = NSRect(x: x, y: 13.2, width: StatusBarView.dot, height: StatusBarView.dot)
                downDot.frame = NSRect(x: x, y: 4.2, width: StatusBarView.dot, height: StatusBarView.dot)
                let up = textLayer(StatusBarView.rateFont, .left), down = textLayer(StatusBarView.rateFont, .left)
                up.frame = NSRect(x: x + StatusBarView.dot + StatusBarView.dotGap, y: 9.5, width: StatusBarView.rateWidth, height: 12)
                down.frame = NSRect(x: x + StatusBarView.dot + StatusBarView.dotGap, y: 0.5, width: StatusBarView.rateWidth, height: 12)
                up.foregroundColor = ink.cgColor
                down.foregroundColor = ink.cgColor
                for sub in [upDot, downDot, up, down] as [CALayer] { layer?.addSublayer(sub) }
                groups.append(.rates(RateLayers(upDot: upDot, downDot: downDot, up: up, down: down)))
                groupLayers.append(([upDot, downDot, up, down], [upDot.frame.minX, downDot.frame.minX, up.frame.minX, down.frame.minX]))
                x += width + StatusBarView.gap
            }
        }
        contentWidth = max(0, x - StatusBarView.gap)
    }

    /// 在 `width` 内排列分组：各组从左边按固定间距排起，轮播到较窄的一组时多出的空间留在最右边，
    /// 不再分摊到分组之间（那样间隔会忽大忽小），轮播时前面几组的位置也保持不动。只有一组时居中。
    func justify(to width: CGFloat) {
        guard abs(width - justifiedWidth) > 0.25 else { return }
        justifiedWidth = width
        let extra = max(0, width - contentWidth)
        let shift = groupLayers.count == 1 ? extra / 2 : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for group in groupLayers {
            for (layer, x) in zip(group.layers, group.x) { layer.frame.origin.x = x + shift }
        }
        CATransaction.commit()
    }
}

final class StatusItemController: NSObject {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var onPrimaryClick: (() -> Void)?
    var onSecondaryClick: (() -> Void)?
    private var preferences: MonitorPreferences
    private var phase = 0
    private var reservedWidth: CGFloat = 0
    private var cycleTimer: Timer?
    private var latest: Sample?
    private var alertFree = 20e9
    private let content = StatusBarView(frame: .zero)
    private var showingPulse = false
    private var appearanceObservation: NSKeyValueObservation?

    init(preferences: MonitorPreferences) {
        self.preferences = preferences
        super.init()
        guard let button = item.button else { return }
        button.imagePosition = .imageOnly
        button.target = self
        button.action = #selector(clicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.toolTip = "MacPulse · 点击打开监控面板，右键打开菜单\nTEMP / POWER 颜色跟随 macOS 系统热压力等级\nCPU 负载阈值 50 / 75 / 90%，SSD 读写合计阈值 100 / 500 / 1000 MB/s"
        button.setAccessibilityLabel("MacPulse 监控面板")
        button.addSubview(content)
        // 菜单栏深浅色变化时（换壁纸、切换外观）重新取色
        appearanceObservation = button.observe(\.effectiveAppearance) { [weak self] _, _ in self?.redraw() }
        apply(preferences, alertFree: alertFree)
    }

    var button: NSStatusBarButton? { item.button }

    /// 交出菜单栏上的位置（进程交接、退出之前调用）。
    func remove() {
        cycleTimer?.invalidate()
        cycleTimer = nil
        NSStatusBar.system.removeStatusItem(item)
    }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true { onSecondaryClick?() }
        else { onPrimaryClick?() }
    }

    func apply(_ preferences: MonitorPreferences, alertFree: Double) {
        self.preferences = preferences
        self.alertFree = alertFree
        item.isVisible = preferences.menubarVisible
        cycleTimer?.invalidate()
        cycleTimer = nil
        phase = 0
        reservedWidth = preferences.menubarGroups.map {
            StatusBarView.requiredWidth(StatusModel(sample: nil, cards: $0, alertFree: alertFree))
        }.max() ?? 0
        if preferences.menubarVisible, preferences.menubarGroups.count > 1 {
            let timer = Timer(timeInterval: preferences.cycleSeconds, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                self.phase = (self.phase + 1) % max(1, self.preferences.menubarGroups.count)
                self.redraw()
            }
            timer.tolerance = max(0.1, preferences.cycleSeconds * 0.1)
            RunLoop.main.add(timer, forMode: .common)
            cycleTimer = timer
        }
        redraw()
    }

    private var cards: [String] {
        let groups = preferences.menubarGroups
        return groups.isEmpty ? [] : groups[phase % groups.count]
    }

    func update(_ sample: Sample?) {
        latest = sample
        redraw()
    }

    private func redraw() {
        guard let button = item.button, item.isVisible else { return }
        let model = StatusModel(sample: latest, cards: cards, alertFree: alertFree)
        if model.segments.isEmpty {
            if !showingPulse {
                showingPulse = true
                content.isHidden = true
                button.image = StatusItemController.pulseImage()
                item.length = NSStatusItem.variableLength
            }
            return
        }
        if showingPulse {
            showingPulse = false
            button.image = nil
            content.isHidden = false
        }
        let dark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let rebuilt = content.apply(model, dark: dark)
        let length = max(reservedWidth, content.contentWidth) + StatusBarView.edge * 2
        if rebuilt || item.length != length {
            if item.length != length { item.length = length }
            // 内容铺满除两侧留白外的全部宽度：轮播到较窄的一组时，两侧不再出现大片空白
            let inner = length - StatusBarView.edge * 2
            content.frame = NSRect(x: StatusBarView.edge, y: (button.bounds.height - StatusBarView.height) / 2,
                                   width: inner, height: StatusBarView.height)
            content.justify(to: inner)
        }
    }

    /// 单色脉搏标志，表示系统监控，与存储设备图标区分。
    private static func pulseImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 18), flipped: false) { _ in
            NSColor.black.setStroke()
            let pulse = NSBezierPath()
            pulse.lineWidth = 1.8
            pulse.lineCapStyle = .round
            pulse.lineJoinStyle = .round
            pulse.move(to: NSPoint(x: 1, y: 9))
            for point in [NSPoint(x: 5, y: 9), NSPoint(x: 8, y: 15), NSPoint(x: 11, y: 3),
                          NSPoint(x: 14, y: 9), NSPoint(x: 19, y: 9)] { pulse.line(to: point) }
            pulse.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "MacPulse 系统监控"
        return image
    }
}
