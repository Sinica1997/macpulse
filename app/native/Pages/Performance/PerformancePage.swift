// 性能监控页：监控 / 应用 / 异常事件三个分栏共用同一份时间范围与历史数据。
// 只有页面可见时才订阅样本和读取历史；隐藏后不做任何周期性工作。

import AppKit

/// 各分栏共享的页面状态。
final class PerformanceContext {
    let core = AppCore.shared
    weak var page: PerformancePage?
    var range: Double = 3600
    var history: [PerfPoint] = []
    /// 温度图上显示哪些设备的曲线（CPU、GPU、SSD、电池）；默认全部。
    var temperatureKeys = TemperatureSelection.all
    var latest: Sample?

    var retentionSeconds: Double { Double(core.historyConfig.days) * 86_400 }

    /// 历史点转成图表点；`scale` 用于换算单位（例如字节 → 百分比）。
    func points(_ metric: PerfMetric, scale: (Double) -> Double = { $0 }) -> [ChartPoint] {
        history.map { ChartPoint(t: $0.t, value: $0.value(metric).map(scale), peak: $0.peakValue(metric).map(scale), gap: $0.gap) }
    }

    /// 历史之后的实时样本（让短时间范围的曲线跟到当前这一秒）。
    func live(_ value: (Sample) -> Double?) -> [ChartPoint] {
        let lastT = history.last?.t ?? 0
        var previous = lastT
        var out: [ChartPoint] = []
        for sample in core.engine.recent(30) where sample.t > lastT {
            out.append(ChartPoint(t: sample.t, value: value(sample), peak: nil, gap: previous > 0 && sample.t - previous > 15))
            previous = sample.t
        }
        return out
    }

    func series(_ name: String, _ color: NSColor, _ metric: PerfMetric, scale: @escaping (Double) -> Double = { $0 },
                live liveValue: @escaping (Sample) -> Double?) -> ChartSeries {
        ChartSeries(name: name, color: color, points: points(metric, scale: scale) + (range <= PerfStore.fineRange ? live(liveValue) : []))
    }

    func kill(_ row: ProcessRow) {
        guard let page = page else { return }
        page.appDelegate?.requestKill(row, in: page.view.window) { [weak page] name, ok, message in
            page?.toast(ok ? "已结束「\(name)」" : (message.isEmpty ? "未能结束「\(name)」" : message), seconds: 2.4)
        }
    }
}

/// 温度图的曲线选择：点击卡片显示或隐藏这一项；按住 ⌥ 点击只看这一项；只剩一项时再点它恢复全部。
enum TemperatureSelection {
    static let defaultsKey = "mp-temperature-keys"
    static var all: Set<String> { Set(SensorSample.groups.map(\.key)) }

    static func toggle(_ shown: Set<String>, key: String, solo: Bool) -> Set<String> {
        guard all.contains(key) else { return shown }
        if solo { return shown == [key] ? all : [key] }
        if shown == [key] { return all }
        var next = shown
        if next.contains(key) { next.remove(key) } else { next.insert(key) }
        return next.isEmpty ? all : next
    }

    /// 保存的是逗号分隔的设备名；没有保存过或内容无效时显示全部。
    static func decode(_ saved: String?) -> Set<String> {
        let keys = Set((saved ?? "").split(separator: ",").map(String.init)).intersection(all)
        return keys.isEmpty ? all : keys
    }

    static func encode(_ keys: Set<String>) -> String {
        SensorSample.groups.map(\.key).filter(keys.contains).joined(separator: ",")
    }
}

protocol PerformanceTab: NSView {
    func activate()
    func update(_ sample: Sample)
    func historyChanged()
    func configChanged()
    var attention: Attention { get }
}

final class PerformancePage: PageViewController, PerformanceNavigating {
    private let scroll = PageScrollView()
    private let context = PerformanceContext()
    private var tabs: SegmentedTabs!
    private var rangeSelect: TimeRangeSelect!
    private let host = VStack(spacing: 14)
    private var tabViews: [String: PerformanceTab] = [:]
    private var tab = "monitor"
    private var subscriptions: [Subscription] = []
    private var historyLoadedAt = 0.0
    private var loadingHistory = false
    private var pendingMetric: String?
    private var pendingApplication: String?

    override func loadView() {
        super.loadView()
        context.page = self
        let defaults = UserDefaults.standard
        let saved = defaults.string(forKey: "mp-perf-tab") ?? "monitor"
        tab = ["monitor", "apps", "events"].contains(saved) ? saved : "monitor"
        context.temperatureKeys = TemperatureSelection.decode(defaults.string(forKey: TemperatureSelection.defaultsKey))
        let savedRange = defaults.double(forKey: "mp-performance-range")
        context.range = TimeRangeSelect.clamp(savedRange > 0 ? savedRange : 3600, maximumSeconds: context.retentionSeconds)

        view.addSubview(scroll)
        scroll.pin(to: view)
        let header = PageHeader("性能监控")
        tabs = SegmentedTabs([("monitor", "监控"), ("apps", "应用"), ("events", "异常事件")], selected: tab) { [weak self] key in self?.select(key) }
        rangeSelect = TimeRangeSelect(label: "时间范围", value: context.range, maximumSeconds: context.retentionSeconds) { [weak self] seconds in
            guard let self = self else { return }
            self.context.range = seconds
            UserDefaults.standard.set(seconds, forKey: "mp-performance-range")
            self.reloadHistory(force: true)
        }
        let controls = HStack(spacing: 12)
        controls.add(tabs).addSpacer().add(rangeSelect)
        scroll.stack.add(header).add(controls).add(host)
        select(tab, initial: true)
    }

    // MARK: 分栏

    private func makeTab(_ key: String) -> PerformanceTab {
        switch key {
        case "apps": return PerformanceAppsView(context)
        case "events": return PerformanceEventsView(context)
        default: return PerformanceMonitorView(context)
        }
    }

    private func select(_ key: String, initial: Bool = false) {
        guard initial || key != tab else { return }
        tab = key
        tabs.selectedKey = key
        UserDefaults.standard.set(key, forKey: "mp-perf-tab")
        host.removeAll()
        let view = tabViews[key] ?? makeTab(key)
        tabViews[key] = view
        host.add(view)
        rangeSelect.isHidden = key == "apps"
        if isCurrent {
            view.activate()
            view.historyChanged()
            if let latest = core.engine.latest { context.latest = latest; view.update(latest) }
        }
        windowController?.syncAttention()
    }

    override var attention: Attention { tabViews[tab]?.attention ?? Attention() }

    func attentionChanged() { windowController?.syncAttention() }

    override func route(_ target: String) { select(target) }

    // MARK: 生命周期

    override func pageDidShow() {
        super.pageDidShow()
        subscriptions = [
            core.samples.add { [weak self] sample in self?.sampleArrived(sample) },
            core.events.add { [weak self] _ in self?.reloadHistory(force: true) },
            core.configChanged.add { [weak self] _ in self?.configChanged() },
        ]
        tabViews[tab]?.activate()
        reloadHistory(force: true)
        if let latest = core.engine.latest { sampleArrived(latest) }
        applyPendingNavigation()
    }

    override func pageDidHide() {
        super.pageDidHide()
        subscriptions.removeAll()
    }

    private func configChanged() {
        let clamped = TimeRangeSelect.clamp(context.range, maximumSeconds: context.retentionSeconds)
        rangeSelect.update(value: clamped, maximumSeconds: context.retentionSeconds)
        if clamped != context.range { context.range = clamped; reloadHistory(force: true) }
        for view in tabViews.values { view.configChanged() }
        windowController?.syncAttention()
    }

    private func sampleArrived(_ sample: Sample) {
        context.latest = sample
        // 短时间范围每 10 秒补一次历史，长范围每分钟一次：历史查询本身只读内存与几百行数据
        let interval: Double = context.range <= PerfStore.fineRange ? 10 : 60
        if sample.t - historyLoadedAt >= interval { reloadHistory(force: false) }
        tabViews[tab]?.update(sample)
    }

    func reloadHistory(force: Bool) {
        guard let store = core.store, !loadingHistory else { return }
        loadingHistory = true
        let range = context.range
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let points = store.history(seconds: range, maxPoints: 720)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.loadingHistory = false
                guard range == self.context.range else { self.reloadHistory(force: true); return }
                self.context.history = points
                self.historyLoadedAt = Date().timeIntervalSince1970
                self.tabViews[self.tab]?.historyChanged()
            }
        }
    }

    // MARK: 跳转

    func showMetric(_ key: String) {
        pendingMetric = key
        if isViewLoaded { applyPendingNavigation() }
    }

    func showApplication(_ appKey: String) {
        pendingApplication = appKey
        if isViewLoaded { applyPendingNavigation() }
    }

    private func applyPendingNavigation() {
        if let appKey = pendingApplication {
            pendingApplication = nil
            select("apps")
            (tabViews["apps"] as? PerformanceAppsView)?.showApplication(appKey)
        }
        if let metric = pendingMetric {
            pendingMetric = nil
            select("monitor")
            if let target = (tabViews["monitor"] as? PerformanceMonitorView)?.reveal(metric) {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.view.layoutSubtreeIfNeeded()
                    target.scrollToVisible(target.bounds.insetBy(dx: 0, dy: -12))
                }
            }
        }
    }

    func scrollTo(_ view: NSView) {
        DispatchQueue.main.async { view.scrollToVisible(view.bounds.insetBy(dx: 0, dy: -12)) }
    }
}
