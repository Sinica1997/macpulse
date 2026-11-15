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
        order = orderedItems("perf_order", in: config)
        off = Set(config["perf_off"] as? [String] ?? []).intersection(valid)
        barOrder = orderedItems("menubar_order", in: config)
        barOff = Set(config["menubar_off"] as? [String] ?? []).intersection(valid)
        cycleItems = Set(config["menubar_cycle_items"] as? [String] ?? []).intersection(valid)
        cycleEnabled = config["menubar_cycle"] as? Bool ?? false
        let seconds = config["menubar_cycle_seconds"] as? Double ?? 5
        cycleSeconds = seconds.isFinite ? min(120, max(1, seconds)) : 5
    }

    func isOn(_ key: String) -> Bool { !off.contains(key) }

    func setMonitored(_ key: String, _ on: Bool) {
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

    func setCycle(enabled: Bool) { cycleEnabled = enabled; save() }
    func setCycle(seconds: Double) { cycleSeconds = min(120, max(1, seconds)); save() }

    private func save() {
        if saving { pending = true; return }
        saving = true
        let list: (Set<String>) -> String = { $0.isEmpty ? "none" : Metric.allCases.map(\.rawValue).filter($0.contains).joined(separator: ",") }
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

/// 菜单栏显示设置：每个指标的监控开关、所在区域（显示 / 轮播 / 不显示）与顺序。
final class MenuBarSettingsView: CardView {
    private let preferences = PerfPreferences.shared
    private let rows = VStack(spacing: 6)
    private let body = VStack(spacing: 10)
    private var disclosure: ActionButton!
    private var expanded = UserDefaults.standard.bool(forKey: "mp-bar-settings-open")
    var onChange: (() -> Void)?

    convenience init() {
        self.init(padding: NSEdgeInsets(top: 12, left: 18, bottom: 12, right: 18))
        let header = HStack(spacing: 8)
        disclosure = ActionButton("", symbol: "chevron.right", style: .icon, tip: "展开或收起菜单栏设置") { [weak self] in self?.toggle() }
        header.add(disclosure).add(Label("菜单栏", size: 15, weight: .semibold))
        header.add(InfoTip("勾选开启监控；用右侧的选择框切换区域，箭头调整同一区域内的顺序。动态展示按「显示区 → 轮播区」整组循环；空组自动跳过，隐藏不会关闭监控。"))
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
        rows.add(controls).add(Divider())
        let zones: [(value: String, title: String)] = [("main", "显示区"), ("cycle", preferences.cycleEnabled ? "轮播区" : "轮播区（动态展示关闭时隐藏）"), ("hidden", "不显示")]
        for key in preferences.barOrder {
            guard let metric = Metric(rawValue: key) else { continue }
            let check = NSButton(checkboxWithTitle: metric.title, target: self, action: #selector(monitorToggled(_:)))
            check.state = preferences.isOn(key) ? .on : .off
            check.identifier = NSUserInterfaceItemIdentifier(key)
            check.font = Theme.font(12.5)
            check.toolTip = "勾选开启监控；取消勾选关闭监控"
            let zone = PopupSelect(zones, selected: preferences.zone(key).rawValue) { [weak self] value in
                guard let zone = PerfPreferences.Zone(rawValue: value) else { return }
                self?.preferences.place(key, in: zone)
                self?.changed()
            }
            let up = ActionButton("", symbol: "arrow.up", style: .icon, tip: "在所在区域内上移") { [weak self] in self?.preferences.moveInBar(key, by: -1); self?.changed() }
            let down = ActionButton("", symbol: "arrow.down", style: .icon, tip: "在所在区域内下移") { [weak self] in self?.preferences.moveInBar(key, by: 1); self?.changed() }
            let row = HStack(spacing: 8)
            row.add(check).addSpacer().add(zone).add(up).add(down)
            rows.add(row)
        }
        if AppCore.shared.preferences.menubarVisible == false {
            rows.add(Label("菜单栏已隐藏，可在「设置 → 系统设置」中开启。", size: 12, color: Theme.muted))
        }
    }

    private func changed() {
        rebuild()
        onChange?()
    }

    @objc private func monitorToggled(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        preferences.setMonitored(key, sender.state == .on)
        changed()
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
