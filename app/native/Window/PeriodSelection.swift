// 对比时段的选择：概览、增长排行、存储感知共用同一个选择，随主窗口存在。
// 预设时段的数据已经在扫描数据里；自定义天数向后端查询一次并缓存。

import AppKit

final class PeriodSelection {
    static let presets: [(key: String, label: String, seconds: Double)] = [
        ("1h", "1h", 3600), ("3h", "3h", 10_800), ("6h", "6h", 21_600), ("1d", "24h", 86_400),
        ("2d", "2 天", 2 * 86_400), ("3d", "3 天", 3 * 86_400), ("7d", "7 天", 7 * 86_400), ("30d", "30 天", 30 * 86_400),
    ]

    struct Custom {
        let seconds: Double
        let period: ReportPeriod?
        let delta: [String: Double]
        let culprits: [ReportCulprit]
    }

    /// 预设的键，或 "custom"。
    private(set) var key: String
    private(set) var customDays: Int
    private(set) var custom: Custom?
    private(set) var customPending = false
    private(set) var customError = ""
    let changed = Observers<Void>()
    private var request = 0
    /// 测试时替换：读取自定义时段。
    var fetch: (_ seconds: Double, _ completion: @escaping ([String: Any]) -> Void) -> Void = { seconds, completion in
        Backend.shared.call(["app", "period-get"], ["seconds": seconds], completion: completion)
    }

    private let defaults: UserDefaults
    private let defaultsKey: String
    private let daysKey: String
    private let loadsCustomHistory: Bool

    init(defaults: UserDefaults = .standard, defaultsKey: String = "MacPulsePeriod", defaultKey: String = "7d", loadsCustomHistory: Bool = true) {
        self.loadsCustomHistory = loadsCustomHistory
        self.defaults = defaults
        self.defaultsKey = defaultsKey
        daysKey = defaultsKey + "Days"
        let saved = defaults.string(forKey: defaultsKey) ?? defaultKey
        key = saved == "custom" || PeriodSelection.presets.contains { $0.key == saved } ? saved : defaultKey
        customDays = min(3650, max(1, defaults.integer(forKey: daysKey) == 0 ? 7 : defaults.integer(forKey: daysKey)))
    }

    var isCustom: Bool { key == "custom" }
    var seconds: Double { isCustom ? Double(customDays) * 86_400 : (PeriodSelection.presets.first { $0.key == key }?.seconds ?? 7 * 86_400) }
    var label: String { isCustom ? "\(customDays) 天" : (PeriodSelection.presets.first { $0.key == key }?.label ?? "7 天") }

    /// 选择预设时段。
    func select(_ newKey: String) {
        guard PeriodSelection.presets.contains(where: { $0.key == newKey }), newKey != key else { return }
        key = newKey
        customError = ""
        defaults.set(key, forKey: defaultsKey)
        changed.notify(())
    }

    /// 选择自定义天数（1–3650）。
    func selectCustom(days: Int) {
        let days = min(3650, max(1, days))
        key = "custom"
        customDays = days
        customError = ""
        defaults.set("custom", forKey: defaultsKey)
        defaults.set(days, forKey: daysKey)
        changed.notify(())
        loadCustomIfNeeded()
    }

    /// 扫描数据更新后，自定义时段需要重新读取。
    func invalidate() {
        custom = nil
        request += 1
        customPending = false
        loadCustomIfNeeded()
    }

    func loadCustomIfNeeded() {
        guard loadsCustomHistory else { return }
        guard isCustom, !customPending, customError.isEmpty, custom?.seconds != seconds else { return }
        customPending = true
        custom = nil
        request += 1
        let token = request, wanted = seconds
        fetch(wanted) { [weak self] result in
            guard let self = self, token == self.request else { return }
            self.customPending = false
            if result["ok"] as? Bool == true {
                self.custom = PeriodSelection.parse(result, seconds: wanted)
            } else {
                self.customError = result["error"] as? String ?? "无法读取自定义范围"
            }
            self.changed.notify(())
            if self.isCustom && self.seconds != wanted { self.loadCustomIfNeeded() }
        }
    }

    static func parse(_ result: [String: Any], seconds: Double) -> Custom {
        func double(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? 0 }
        var period: ReportPeriod?
        if let p = result["period"] as? [String: Any] {
            period = ReportPeriod(key: "custom", label: p["label"] as? String ?? "", baseTs: double(p["base_ts"]), span: double(p["span"]))
        }
        let delta = (result["delta"] as? [String: Any] ?? [:]).compactMapValues { ($0 as? NSNumber)?.doubleValue }
        let culprits: [ReportCulprit] = (result["culprits"] as? [[Any]] ?? []).compactMap { row in
            guard row.count >= 3, let path = row[0] as? String else { return nil }
            return ReportCulprit(path: path, kb: double(row[1]), delta: double(row[2]))
        }
        return Custom(seconds: seconds, period: period, delta: delta, culprits: culprits)
    }

    // MARK: 取数

    /// 所选时段的对比基准；没有可比的扫描时为 nil。
    func period(in data: ReportData) -> ReportPeriod? {
        isCustom ? custom?.period : data.periods[key]
    }

    /// 某个节点在所选时段内的变化（KB）。
    func delta(_ node: ReportNode, in data: ReportData) -> Double? {
        isCustom ? custom?.delta[node.path] : data.delta(node, period: key)
    }

    /// 增长的源头（已定位到实际增长的最深一层目录）。
    func culprits(in data: ReportData) -> [ReportCulprit]? {
        isCustom ? custom?.culprits : data.culprits[key]
    }

    /// 趋势图的起点：比所选时段略早，保证包含对比基准那次扫描。
    func start(reference: Double, in data: ReportData) -> Double {
        let t = reference - seconds - 1800
        if let period = period(in: data) { return min(period.baseTs, t) }
        return t
    }

    /// 某个路径在所选时段内的大小变化：[(时间, 字节)]。
    func series(_ path: String, in data: ReportData) -> [(t: Double, value: Double)] {
        data.sizeHistory(path, from: start(reference: data.latest.ts, in: data))
    }

    /// 时段起点处的磁盘用量记录（用于“这段时间增加了多少”）。
    func diskBaseline(in data: ReportData) -> (ts: Double, total: Double, free: Double)? {
        let points = data.disk
        guard points.count >= 2, let last = points.last else { return nil }
        let target = last.ts - seconds
        var best = points[0]
        for point in points.dropLast() where abs(point.ts - target) < abs(best.ts - target) { best = point }
        return best
    }
}

/// 时间范围选择：预设时段 + 自定义天数。
final class PeriodControl: NSView {
    private let selection: PeriodSelection
    private var popup: PopupSelect!
    private let days = FormField("7", width: 56, alignment: .right)
    private let customRow = HStack(spacing: 5)
    private var subscription: Subscription?

    init(_ selection: PeriodSelection, label: String = "时间范围") {
        self.selection = selection
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let items = PeriodSelection.presets.map { (value: $0.key, title: $0.label) } + [(value: "custom", title: "自定义天数…")]
        popup = PopupSelect(items, selected: selection.key) { [weak self] value in self?.picked(value) }
        popup.setAccessibilityLabel(label)
        days.field.setAccessibilityLabel("自定义天数")
        days.onCommit = { [weak self] _ in self?.apply() }
        customRow.add(days).add(Label("天", size: 12, color: Theme.ink2)).add(ActionButton("应用") { [weak self] in self?.apply() })
        let row = HStack(spacing: 6)
        row.add(Label(label, size: 12, color: Theme.muted)).add(popup).add(customRow)
        addSubview(row)
        row.pin(to: self)
        subscription = selection.changed.add { [weak self] in self?.sync() }
        sync()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func sync() {
        let items = PeriodSelection.presets.map { (value: $0.key, title: $0.label) } + [(value: "custom", title: "自定义天数…")]
        popup.setItems(items, selected: selection.key)
        customRow.isHidden = !selection.isCustom
        if selection.isCustom { days.text = String(selection.customDays) }
    }

    private func picked(_ value: String) {
        if value == "custom" {
            customRow.isHidden = false
            days.text = String(selection.customDays)
            window?.makeFirstResponder(days.field)
        } else {
            selection.select(value)
        }
    }

    private func apply() {
        guard let number = Int(days.text.trimmingCharacters(in: .whitespaces)), (1...3650).contains(number) else {
            days.invalid = true
            ToastView.show("请输入 1–3650 之间的整数天数", in: window?.contentView, seconds: 3)
            return
        }
        days.invalid = false
        selection.selectCustom(days: number)
    }
}
