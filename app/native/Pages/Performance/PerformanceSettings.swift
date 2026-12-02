// 监控项与菜单栏的设置：卡片顺序、监控开关、菜单栏位置与轮播。
// 保存交给 Python 端的 config 命令统一校验；连续操作串行保存，避免互相覆盖。

import AppKit

final class PerfPreferences {
    static let shared = PerfPreferences()
    private(set) var order: [String] = []
    private(set) var off: Set<String> = []
    private(set) var barOrder: [String] = []
    private(set) var barOff: Set<String> = []
    private(set) var cycleItems: Set<String> = []
    private(set) var cycleEnabled = false
    private(set) var cycleSeconds = 5.0
    private var saving = false
    private var pending = false
    var onError: ((String) -> Void)?

    enum Zone: String { case main, cycle, hidden }

    init() { reload() }

    func reload() {
        guard !saving else { return }
        let config = AppCore.shared.config
        let valid = Set(Metric.allCases.map(\.rawValue))
        let barValid = Set(menuBarItems)
        order = orderedItems("perf_order", in: config)
        off = Set(config["perf_off"] as? [String] ?? []).intersection(valid)
        barOrder = orderedItems("menubar_order", in: config)
        barOff = Set(config["menubar_off"] as? [String] ?? []).intersection(barValid)
        cycleItems = Set(config["menubar_cycle_items"] as? [String] ?? []).intersection(barValid)
        cycleEnabled = config["menubar_cycle"] as? Bool ?? false
        let seconds = config["menubar_cycle_seconds"] as? Double ?? 5
        cycleSeconds = seconds.isFinite ? min(120, max(1, seconds)) : 5
    }

    func isOn(_ key: String) -> Bool { !off.contains(menuBarMetric(key)?.rawValue ?? key) }

    func setMonitored(_ key: String, _ on: Bool) {
        let key = menuBarMetric(key)?.rawValue ?? key
        if on { off.remove(key) } else { off.insert(key) }
        save()
    }

    func move(_ key: String, by delta: Int) {
        guard let i = order.firstIndex(of: key), order.indices.contains(i + delta) else { return }
        order.swapAt(i, i + delta)
        save()
    }

    func zone(_ key: String) -> Zone { barOff.contains(key) ? .hidden : cycleItems.contains(key) ? .cycle : .main }

    /// 拖拽只改变菜单栏位置，勾选框只改变监控状态。
    func place(_ key: String, in zone: Zone) {
        if zone == .hidden { barOff.insert(key) } else { barOff.remove(key) }
        if zone == .cycle { cycleItems.insert(key) } else { cycleItems.remove(key) }
        var rest = barOrder.filter { $0 != key }
        let last = rest.indices.last { self.zone(rest[$0]) == zone }
        rest.insert(key, at: last.map { $0 + 1 } ?? rest.count)
        barOrder = rest
        save()
    }

    func moveInBar(_ key: String, by delta: Int) {
        let zone = self.zone(key)
        var group = barOrder.filter { self.zone($0) == zone }
        guard let i = group.firstIndex(of: key), group.indices.contains(i + delta) else { return }
        group.swapAt(i, i + delta)
        var n = 0
        barOrder = barOrder.map { self.zone($0) == zone ? { n += 1; return group[n - 1] }() : $0 }
        save()
    }

    /// 拖放：把 `key` 放进 `zone`，排在 `before` 前面（nil 表示排到该区末尾）。只改变菜单栏位置。
    func drop(_ key: String, in zone: Zone, before: String?) {
        let zones = Dictionary(barOrder.map { ($0, self.zone($0)) }, uniquingKeysWith: { first, _ in first })
        barOrder = PerfPreferences.arranged(barOrder, zones: zones, moving: key, to: zone, before: before)
        if zone == .hidden { barOff.insert(key) } else { barOff.remove(key) }
        if zone == .cycle { cycleItems.insert(key) } else { cycleItems.remove(key) }
        save()
    }

    /// 拖放后的菜单栏顺序：按「显示区 → 轮播区 → 不显示区」分组排列，`key` 插到目标区里 `before` 的前面。
    static func arranged(_ order: [String], zones: [String: Zone], moving key: String, to zone: Zone, before: String?) -> [String] {
        var groups: [Zone: [String]] = [:]
        for item in order where item != key { groups[zones[item] ?? .main, default: []].append(item) }
        var target = groups[zone] ?? []
        if let before = before, before != key, let index = target.firstIndex(of: before) {
            target.insert(key, at: index)
        } else {
            target.append(key)
        }
        groups[zone] = target
        return [Zone.main, .cycle, .hidden].flatMap { groups[$0] ?? [] }
    }

    func setCycle(enabled: Bool) { cycleEnabled = enabled; save() }
    func setCycle(seconds: Double) { cycleSeconds = min(120, max(1, seconds)); save() }

    private func save() {
        if saving { pending = true; return }
        saving = true
        let list: (Set<String>) -> String = { $0.isEmpty ? "none" : menuBarItems.filter($0.contains).joined(separator: ",") }
        let items = ["perf_order=" + order.joined(separator: ","), "perf_off=" + list(off),
                     "menubar_order=" + barOrder.joined(separator: ","), "menubar_off=" + list(barOff),
                     "menubar_cycle=" + (cycleEnabled ? "on" : "off"), "menubar_cycle_items=" + list(cycleItems),
                     "menubar_cycle_seconds=" + String(format: "%g", cycleSeconds)]
        Backend.shared.saveConfig(items) { [weak self] ok, message, _ in
            guard let self = self else { return }
            self.saving = false
            if self.pending { self.pending = false; self.save(); return }
            if ok { AppCore.shared.reloadConfig() } else {
                self.onError?("保存失败：" + message)
                self.reload()
            }
        }
    }
}

/// 菜单栏显示设置：三个区（显示 / 轮播 / 不显示）并排，指标卡片可以拖进任意一区并调整顺序。
/// 勾选框只改变监控状态；卡片右侧的箭头把它移到下一区；右键可前移、后移或直接放进某一区。
final class MenuBarSettingsView: CardView {
    private let preferences = PerfPreferences.shared
    private let rows = VStack(spacing: 10)
    private let body = VStack(spacing: 10)
    private var disclosure: ActionButton!
    private var expanded = UserDefaults.standard.bool(forKey: "mp-bar-settings-open")
    /// 正在拖动的指标；计算插入位置时跳过它自己。
    fileprivate var draggingKey: String?
    var onChange: (() -> Void)?

    fileprivate static let zoneTitles: [PerfPreferences.Zone: String] = [.main: "显示区", .cycle: "轮播区", .hidden: "不显示区"]

    convenience init() {
        self.init(padding: NSEdgeInsets(top: 12, left: 18, bottom: 12, right: 18))
        let header = HStack(spacing: 8)
        disclosure = ActionButton("", symbol: "chevron.right", style: .icon, tip: "展开或收起菜单栏设置") { [weak self] in self?.toggle() }
        header.add(disclosure).add(Label("菜单栏", size: 15, weight: .semibold))
        header.add(InfoTip("拖动卡片切换区域或调整顺序，也可以点箭头移到下一区，或右键选择位置。动态展示按「显示区 → 轮播区」整组循环；空组自动跳过，隐藏不会关闭监控。"
                           + "\n是否采集在下方各监控卡片右上角的开关中设置；未监控的指标标为「未监控」。功耗与电池共用采集开关。"
                           + "\n温度与功耗的颜色采用 macOS 系统热压力等级：nominal 为默认色，fair 为黄色，serious 为橙色，critical 为红色。功耗数值显示实测瓦数。"
                           + "\nCPU 与 SSD 使用自定义负载阈值，达到以下数值时依次显示黄、橙、红色：CPU 50 / 75 / 90%，SSD 读写合计 100 / 500 / 1000 MB/s。"))
        header.addSpacer()
        content.add(header).add(body)
        body.add(rows)
        rebuild()
        setExpanded(expanded)
    }

    private func toggle() {
        expanded.toggle()
        UserDefaults.standard.set(expanded, forKey: "mp-bar-settings-open")
        setExpanded(expanded)
    }

    private func setExpanded(_ on: Bool) {
        body.isHidden = !on
        disclosure.image = .symbol(on ? "chevron.down" : "chevron.right", size: 11, weight: .semibold)
    }

    func rebuild() {
        preferences.reload()
        rows.removeAll()
        let cycle = ToggleSwitch(preferences.cycleEnabled, label: "菜单栏动态展示") { [weak self] on in
            self?.preferences.setCycle(enabled: on)
            self?.changed()
        }
        let seconds = NSTextField(string: String(format: "%g", preferences.cycleSeconds))
        seconds.alignment = .right
        seconds.controlSize = .small
        seconds.font = Theme.digits(11.5)
        seconds.constrain(width: 44)
        seconds.isEnabled = preferences.cycleEnabled
        seconds.target = self
        seconds.action = #selector(secondsChanged(_:))
        seconds.toolTip = "每组指标展示 1–120 秒，默认 5 秒"
        let controls = HStack(spacing: 8)
        controls.add(Label("动态展示", size: 12.5, color: Theme.ink2)).add(cycle)
        controls.add(Label("每", size: 12.5, color: Theme.ink2)).add(seconds).add(Label("秒切换", size: 12.5, color: Theme.ink2)).addSpacer()
        rows.add(controls)

        let empty: [PerfPreferences.Zone: String] = [.main: "拖到这里作为第一组显示", .cycle: "拖到这里作为下一组显示", .hidden: "隐藏指标，监控继续运行"]
        let zoneRow = HStack(spacing: 12, alignment: .top)
        zoneRow.distribution = .fillEqually
        for zone in [PerfPreferences.Zone.main, .cycle, .hidden] {
            var title = MenuBarSettingsView.zoneTitles[zone] ?? ""
            if zone == .cycle && !preferences.cycleEnabled { title += " · 动态展示关闭时隐藏" }
            let box = BarZoneView(zone: zone, title: title, empty: empty[zone] ?? "", owner: self)
            for key in preferences.barOrder where preferences.zone(key) == zone {
                guard let metric = menuBarMetric(key) else { continue }
                let title = key == "power" ? "整机功耗" : metric.title
                box.flow.add(BarChipView(key: key, title: title, monitored: preferences.isOn(key), zone: zone, owner: self))
            }
            box.refreshEmpty()
            zoneRow.add(box)
        }
        rows.add(zoneRow)
        if AppCore.shared.preferences.menubarVisible == false {
            rows.add(Label("菜单栏已隐藏，可在「设置 → 系统设置」中开启。", size: 12, color: Theme.muted))
        }
    }

    private func changed() {
        rebuild()
        onChange?()
    }

    // MARK: 卡片与区域调用的操作

    fileprivate func setMonitored(_ key: String, _ on: Bool) {
        preferences.setMonitored(key, on)
        changed()
    }

    fileprivate func place(_ key: String, in zone: PerfPreferences.Zone) {
        preferences.place(key, in: zone)
        changed()
    }

    fileprivate func move(_ key: String, by delta: Int) {
        preferences.moveInBar(key, by: delta)
        changed()
    }

    fileprivate func drop(_ key: String, in zone: PerfPreferences.Zone, before: String?) {
        draggingKey = nil
        // 放下的回调还在目标区域里执行：等这一轮事件结束再重建，避免在区域自己的回调中把它移出窗口
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.preferences.drop(key, in: zone, before: before)
            self.changed()
        }
    }

    fileprivate func zoneKeys(_ zone: PerfPreferences.Zone) -> [String] {
        preferences.barOrder.filter { preferences.zone($0) == zone }
    }

    @objc private func secondsChanged(_ sender: NSTextField) {
        guard let value = Double(sender.stringValue), value >= 1, value <= 120 else {
            sender.stringValue = String(format: "%g", preferences.cycleSeconds)
            NSSound.beep()
            return
        }
        preferences.setCycle(seconds: value)
    }
}

private extension NSPasteboard.PasteboardType {
    /// 只在本 App 内部拖动菜单栏指标时使用，不接受外部拖进来的文字。
    static let menuBarMetric = NSPasteboard.PasteboardType("local.macpulse.menubar-metric")
}

/// 一个区：虚线框、标题和自动换行排列的卡片；接受卡片拖入，并在松手处插入。
private final class BarZoneView: NSView {
    let zone: PerfPreferences.Zone
    let flow = ChipFlowView()
    private let placeholder: Label
    private weak var owner: MenuBarSettingsView?
    private var active = false { didSet { if active != oldValue { needsDisplay = true } } }

    init(zone: PerfPreferences.Zone, title: String, empty: String, owner: MenuBarSettingsView) {
        self.zone = zone
        self.owner = owner
        placeholder = Label(empty, size: 12, color: Theme.muted, lines: 2)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = VStack(spacing: 8)
        stack.add(Label(title, size: 12, color: Theme.ink2, lines: 2)).add(flow).add(placeholder)
        addSubview(stack)
        // 内容靠上排列；区域比内容高时（同一行里别的区更高），多出的空间留在下方
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -10),
        ])
        heightAnchor.constraint(greaterThanOrEqualToConstant: 92).isActive = true
        registerForDraggedTypes([.menuBarMetric])
        setAccessibilityRole(.list)
        setAccessibilityLabel(MenuBarSettingsView.zoneTitles[zone])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refreshEmpty() {
        placeholder.isHidden = !flow.chips.isEmpty
        flow.isHidden = flow.chips.isEmpty
    }

    /// 区域底色半透明，透出卡片下面的颜色；拖到这里时换成高亮色。
    private static let zoneFill = Theme.alpha(Theme.page, 0.55)

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        (active ? Theme.highlight : BarZoneView.zoneFill).setFill()
        shape.fill()
        shape.lineWidth = 1
        if !active { shape.setLineDash([4, 3], count: 2, phase: 0) }
        (active ? Theme.accent : Theme.axis).setStroke()
        shape.stroke()
    }

    private func key(from info: NSDraggingInfo) -> String? {
        guard info.draggingSource is BarChipView,
              let key = info.draggingPasteboard.string(forType: .menuBarMetric), Metric(rawValue: key) != nil else { return nil }
        return key
    }

    private func track(_ info: NSDraggingInfo) -> NSDragOperation {
        guard key(from: info) != nil else { return [] }
        active = true
        flow.showInsertion(at: flow.convert(info.draggingLocation, from: nil), skipping: owner?.draggingKey)
        return .move
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { track(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { track(sender) }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        active = false
        flow.hideInsertion()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let key = key(from: sender) else { return false }
        let before = flow.key(before: flow.convert(sender.draggingLocation, from: nil), skipping: key)
        owner?.drop(key, in: zone, before: before)
        return true
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        active = false
        flow.hideInsertion()
    }
}

/// 自动换行排列卡片的容器，高度随内容变化；也负责画拖动时的插入位置。
private final class ChipFlowView: NSView {
    private(set) var chips: [BarChipView] = []
    private let spacing: CGFloat = 8
    private var contentHeight: CGFloat = 0
    private var insertion: NSRect? { didSet { if insertion != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: max(contentHeight, 1)) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func add(_ chip: BarChipView) {
        chips.append(chip)
        addSubview(chip)
        chip.translatesAutoresizingMaskIntoConstraints = true
        needsLayout = true
    }

    override func layout() {
        super.layout()
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for chip in chips {
            var size = chip.fittingSize
            size.width = min(size.width, max(40, bounds.width))
            if x > 0 && x + size.width > bounds.width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            chip.frame = NSRect(x: x, y: y, width: size.width, height: size.height)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        let height = chips.isEmpty ? 0 : y + rowHeight
        if abs(height - contentHeight) > 0.5 {
            contentHeight = height
            invalidateIntrinsicContentSize()
        }
    }

    /// 松手位置之后的第一张卡片（插到它前面）；在所有卡片之后时为 nil。
    func key(before point: NSPoint, skipping skipped: String?) -> String? {
        chip(before: point, skipping: skipped)?.key
    }

    private func chip(before point: NSPoint, skipping skipped: String?) -> BarChipView? {
        chips.first { chip in
            guard chip.key != skipped else { return false }
            let f = chip.frame
            return point.y < f.minY - spacing / 2 || (point.y <= f.maxY + spacing / 2 && point.x < f.midX)
        }
    }

    func showInsertion(at point: NSPoint, skipping skipped: String?) {
        guard let last = chips.last(where: { $0.key != skipped }) else { insertion = nil; return }
        if let next = chip(before: point, skipping: skipped) {
            insertion = NSRect(x: max(0, next.frame.minX - spacing / 2 - 1), y: next.frame.minY, width: 2, height: next.frame.height)
        } else {
            insertion = NSRect(x: min(bounds.width - 2, last.frame.maxX + spacing / 2 - 1), y: last.frame.minY, width: 2, height: last.frame.height)
        }
    }

    func hideInsertion() { insertion = nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let insertion = insertion else { return }
        Theme.accent.setFill()
        NSBezierPath(roundedRect: insertion, xRadius: 1, yRadius: 1).fill()
    }
}

/// 一枚指标卡片：左侧把手（整张卡片除勾选框和箭头外都能拖），勾选框控制监控，箭头移到下一区。
private final class BarChipView: BoxView, NSDraggingSource {
    let key: String
    private let zone: PerfPreferences.Zone
    private weak var owner: MenuBarSettingsView?
    private var pressedAt: NSPoint?

    private let title: String

    init(key: String, title: String, monitored: Bool, zone: PerfPreferences.Zone, owner: MenuBarSettingsView) {
        self.key = key
        self.zone = zone
        self.owner = owner
        self.title = title
        super.init(frame: .zero)
        let grip = PassThroughImageView(image: .symbol("line.3.horizontal", size: 11, weight: .medium))
        grip.contentTintColor = Theme.muted
        grip.setContentHuggingPriority(.required, for: .horizontal)
        // 只显示名称：是否采集在性能卡片的开关里设置，这里不再多一个勾选框
        let name = PassThroughLabel(title, size: 12.5, weight: .medium, color: monitored ? Theme.ink : Theme.muted)
        let next: PerfPreferences.Zone = zone == .main ? .cycle : zone == .cycle ? .hidden : .main
        let nextTitle = MenuBarSettingsView.zoneTitles[next] ?? ""
        let arrow = ActionButton("", symbol: next == .main ? "arrow.left" : "arrow.right", style: .icon, tip: "移到" + nextTitle) { [weak self] in
            guard let self = self else { return }
            self.owner?.place(self.key, in: next)
        }
        arrow.setAccessibilityLabel(title + "移到" + nextTitle)
        let row = HStack(spacing: 6)
        row.add(grip).add(name)
        if !monitored { row.add(Pill("未监控", color: Theme.muted, background: Theme.alpha(Theme.muted, 0.14))) }
        row.add(arrow)
        let insets = NSEdgeInsets(top: 5, left: 9, bottom: 5, right: 6)
        if #available(macOS 26.0, *) {
            // 玻璃卡片：透出区域的底色
            let glass = NSGlassEffectView()
            glass.cornerRadius = 11
            let holder = PassThroughContainer()
            holder.autoresizingMask = [.width, .height]
            holder.addSubview(row)
            row.pin(to: holder, insets: insets)
            glass.contentView = holder
            glass.translatesAutoresizingMaskIntoConstraints = false
            addSubview(glass)
            glass.pin(to: self)
        } else {
            fill = Theme.alpha(Theme.surface, 0.72); stroke = Theme.border; radius = 11
            addSubview(row)
            row.pin(to: self, insets: insets)
        }
        toolTip = (monitored ? "" : "未监控：在下方的监控卡片里打开开关后开始采集。\n") + "拖动调整位置；右键可前移、后移或放到其他区"
        setAccessibilityLabel(title + "，" + (MenuBarSettingsView.zoneTitles[zone] ?? ""))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    override func mouseDown(with event: NSEvent) { pressedAt = convert(event.locationInWindow, from: nil) }
    override func mouseUp(with event: NSEvent) { pressedAt = nil }

    override func mouseDragged(with event: NSEvent) {
        guard let start = pressedAt else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - start.x, point.y - start.y) > 3 else { return }
        pressedAt = nil
        let pasteboard = NSPasteboardItem()
        pasteboard.setString(key, forType: .menuBarMetric)
        let item = NSDraggingItem(pasteboardWriter: pasteboard)
        item.setDraggingFrame(bounds, contents: snapshot())
        owner?.draggingKey = key
        beginDraggingSession(with: [item], event: event, source: self)
        alphaValue = 0.4
    }

    /// 拖动时跟随指针的图像：自己画（玻璃效果离屏画不出来）。
    private func snapshot() -> NSImage {
        let size = bounds.size, title = self.title
        let appearance = effectiveAppearance
        return NSImage(size: size, flipped: false) { rect in
            appearance.performAsCurrentDrawingAppearance {
                let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 11, yRadius: 11)
                Theme.surface.setFill(); shape.fill()
                Theme.border.setStroke(); shape.stroke()
                let attributes: [NSAttributedString.Key: Any] = [.font: Theme.font(12.5, .medium), .foregroundColor: Theme.ink]
                let text = (title as NSString).size(withAttributes: attributes)
                (title as NSString).draw(at: NSPoint(x: 26, y: rect.midY - text.height / 2), withAttributes: attributes)
            }
            return true
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        alphaValue = 1
        if operation == [] { owner?.draggingKey = nil }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let owner = owner else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let keys = owner.zoneKeys(zone)
        let index = keys.firstIndex(of: key) ?? 0
        let key = self.key
        let earlier = SpaceMenuItem("前移") { [weak owner] in owner?.move(key, by: -1) }
        earlier.isEnabled = index > 0
        let later = SpaceMenuItem("后移") { [weak owner] in owner?.move(key, by: 1) }
        later.isEnabled = index < keys.count - 1
        menu.addItem(earlier)
        menu.addItem(later)
        menu.addItem(.separator())
        for target in [PerfPreferences.Zone.main, .cycle, .hidden] {
            let item = SpaceMenuItem("放到" + (MenuBarSettingsView.zoneTitles[target] ?? "")) { [weak owner] in owner?.place(key, in: target) }
            item.state = target == zone ? .on : .off
            item.isEnabled = target != zone
            menu.addItem(item)
        }
        return menu
    }
}

/// 不拦截鼠标的图标：按在把手上时由卡片自己处理拖动。
private final class PassThroughImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 不拦截鼠标的文字：按在名称上也能拖动卡片。
private final class PassThroughLabel: NSTextField {
    convenience init(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) {
        self.init(labelWithString: text)
        font = Theme.font(size, weight)
        textColor = color
        lineBreakMode = .byTruncatingTail
        translatesAutoresizingMaskIntoConstraints = false
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 玻璃卡片的内容容器：自身不拦截鼠标（拖动、右键交给卡片），里面的箭头按钮照常可点。
private final class PassThroughContainer: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}
