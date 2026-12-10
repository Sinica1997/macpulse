// 性能监控页：监控 / 应用 / 异常事件三个分栏共用同一份时间范围与历史数据。
// 只有页面可见时才订阅样本和读取历史；隐藏后不做任何周期性工作。

import AppKit

/// 各分栏共享的页面状态。
final class PerformanceContext {
    let core = AppCore.shared
    weak var page: PerformancePage?
    var range: Double = 3600
    var history: [PerfPoint] = []
    /// 温度图上显示哪些设备的曲线（CPU、GPU、SSD、电池）；默认 CPU，可叠加其他设备。
    var temperatureKeys = TemperatureSelection.initial
    var latest: Sample?
    /// 最近一次读取的历史是否需要立即重画图表（切换时间范围、打开页面）；定期补读为 false。
    var historyForced = true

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

/// 温度图的曲线选择：点击卡片叠加或隐藏对应设备，至少保留一条曲线。
enum TemperatureSelection {
    static let defaultsKey = "mp-temperature-keys"
    static var all: Set<String> { Set(SensorSample.groups.map(\.key)) }
    static let initial: Set<String> = ["cpu"]

    static func toggle(_ shown: Set<String>, key: String) -> Set<String> {
        guard all.contains(key) else { return shown }
        var next = shown
        if next.contains(key) {
            if next.count > 1 { next.remove(key) }
        } else {
            next.insert(key)
        }
        return next
    }

    /// 保存的是逗号分隔的设备名；没有保存过或内容无效时显示 CPU。
    static func decode(_ saved: String?) -> Set<String> {
        let keys = Set((saved ?? "").split(separator: ",").map(String.init)).intersection(all)
        return keys.isEmpty ? initial : keys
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
    func viewportChanged()
    func eventsChanged()
}

extension PerformanceTab {
    func viewportChanged() {}
    func eventsChanged() {}
}

final class PerformancePage: PageViewController, PerformanceNavigating {
    private let scroll = PageScrollView()
    private let context = PerformanceContext()
    // 图表与大表格可在隐藏后回收，分析卡片由页面保留，接收进行中的结果。
    lazy var resourceAnalysis = PerformanceAICard(context: context)
    lazy var applicationAnalysis = ApplicationAICard(context: context)
    lazy var selfAnalysis = SelfPerformanceAnalysis(context: context)
    private var tabs: SegmentedTabs!
    private var rangeSelect: TimeRangeSelect!
    private let host = VStack(spacing: 14)
    private var tabViews: [String: PerformanceTab] = [:]
    private var tab = "monitor"
    private var subscriptions: [Subscription] = []
    private var historyLoadedAt = 0.0
    private var loadingHistory = false
    private var historyForcePending = false
    private var pendingMetric: String?
    private var pendingApplication: String?
    private var viewportObserver: NSObjectProtocol?
    private var viewportPending = false
    /// 页面与嵌套列表共用滚动状态，异步查询结果也在滚动结束后提交。
    private var scrollingViews: Set<ObjectIdentifier> = []
    private var liveScrolling: Bool { !scrollingViews.isEmpty }
    private var deferredUpdates: [String: () -> Void] = [:]
    private var deferredSample: Sample?
    private var deferredHistory = false
    private var liveScrollObservers: [NSObjectProtocol] = []
    private var hiddenCleanup: DispatchWorkItem?

    deinit {
        hiddenCleanup?.cancel()
        if let viewportObserver { NotificationCenter.default.removeObserver(viewportObserver) }
        liveScrollObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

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
        scroll.contentView.postsBoundsChangedNotifications = true
        viewportObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
            object: scroll.contentView, queue: .main) { [weak self] _ in self?.scheduleViewportUpdate() }
        liveScrollObservers = [
            NotificationCenter.default.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: nil, queue: .main) { [weak self] notification in
                guard let self, self.isCurrent, let source = notification.object as? NSScrollView,
                      source.isDescendant(of: self.view) else { return }
                self.scrollingViews.insert(ObjectIdentifier(source))
            },
            NotificationCenter.default.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: nil, queue: .main) { [weak self] notification in
                guard let self, let source = notification.object as? NSScrollView,
                      self.scrollingViews.remove(ObjectIdentifier(source)) != nil else { return }
                if !self.liveScrolling { self.liveScrollEnded() }
            },
        ]
        let header = PageHeader("性能监控")
        tabs = SegmentedTabs([("monitor", "监控"), ("apps", "应用"), ("events", "异常事件")], selected: tab) { [weak self] key in self?.select(key) }
        rangeSelect = TimeRangeSelect(label: "时间范围", value: context.range, maximumSeconds: context.retentionSeconds) { [weak self] seconds in
            guard let self = self else { return }
            self.context.range = seconds
            UserDefaults.standard.set(seconds, forKey: "mp-performance-range")
            self.resourceAnalysis.rangeChanged()
            self.applicationAnalysis.rangeChanged()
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
        scrollingViews.removeAll()
        deferredUpdates.removeAll()
        deferredSample = nil
        deferredHistory = false
        tab = key
        tabs.selectedKey = key
        UserDefaults.standard.set(key, forKey: "mp-perf-tab")
        host.removeAll()
        let view = tabViews[key] ?? makeTab(key)
        tabViews[key] = view
        host.add(view)
        if isCurrent {
            view.activate()
            view.historyChanged()
            if let latest = core.engine.latest { context.latest = latest; view.update(latest) }
            reloadHistory(force: true)
            scheduleViewportUpdate()
        }
        windowController?.syncAttention()
    }

    override var attention: Attention { tabViews[tab]?.attention ?? Attention() }

    func attentionChanged() { windowController?.syncAttention() }

    /// 同类结果只保留最新一份；页面隐藏或切换分栏时丢弃尚未提交的结果。
    func performWhenIdle(key: String, action: @escaping () -> Void) {
        guard isCurrent else { return }
        if liveScrolling { deferredUpdates[key] = action }
        else { action() }
    }

    func isShowing(_ content: NSView) -> Bool {
        guard isCurrent, let active = tabViews[tab] else { return false }
        return active === content || content.isDescendant(of: active)
    }

    private func liveScrollEnded() {
        guard isCurrent else { return }
        if deferredHistory { deferredHistory = false; tabViews[tab]?.historyChanged() }
        if let sample = deferredSample { deferredSample = nil; tabViews[tab]?.update(sample) }
        let updates = deferredUpdates
        deferredUpdates.removeAll()
        for update in updates.values { update() }
        scheduleViewportUpdate()
    }

    private func scheduleViewportUpdate() {
        guard isCurrent, !viewportPending, !liveScrolling else { return }
        viewportPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.viewportPending = false
            guard self.isCurrent, !self.liveScrolling else { return }
            self.tabViews[self.tab]?.viewportChanged()
            self.attentionChanged()
        }
    }

    override func route(_ target: String) { select(target) }

    // MARK: 生命周期

    override func pageDidShow() {
        super.pageDidShow()
        hiddenCleanup?.cancel()
        hiddenCleanup = nil
        if tabViews[tab] == nil {
            let content = makeTab(tab)
            tabViews[tab] = content
            host.add(content)
        }
        subscriptions = [
            core.samples.add { [weak self] sample in self?.sampleArrived(sample) },
            core.events.add { [weak self] _ in
                self?.performWhenIdle(key: "events") { [weak self] in
                    guard let self else { return }
                    self.tabViews[self.tab]?.eventsChanged()
                }
            },
            core.configChanged.add { [weak self] _ in self?.configChanged() },
        ]
        tabViews[tab]?.activate()
        reloadHistory(force: true)
        if let latest = core.engine.latest { sampleArrived(latest) }
        scheduleViewportUpdate()
        applyPendingNavigation()
    }

    override func pageDidHide() {
        super.pageDidHide()
        subscriptions.removeAll()
        scrollingViews.removeAll()
        deferredUpdates.removeAll()
        deferredSample = nil
        deferredHistory = false
        let cleanup = DispatchWorkItem { [weak self] in
            guard let self, !self.isCurrent else { return }
            self.host.removeAll()
            self.tabViews.removeAll()
            self.context.history = []
            self.context.latest = nil
        }
        hiddenCleanup?.cancel()
        hiddenCleanup = cleanup
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: cleanup)
    }

    private func configChanged() {
        let clamped = TimeRangeSelect.clamp(context.range, maximumSeconds: context.retentionSeconds)
        rangeSelect.update(value: clamped, maximumSeconds: context.retentionSeconds)
        if clamped != context.range { context.range = clamped; reloadHistory(force: true) }
        resourceAnalysis.rangeChanged()
        applicationAnalysis.rangeChanged()
        for view in tabViews.values { view.configChanged() }
        windowController?.syncAttention()
    }

    private func sampleArrived(_ sample: Sample) {
        context.latest = sample
        // 短时间范围每 10 秒补一次历史，长范围每分钟一次：历史查询本身只读内存与几百行数据
        let interval: Double = context.range <= PerfStore.fineRange ? 10 : 60
        if tab != "apps", sample.t - historyLoadedAt >= interval { reloadHistory(force: false) }
        if liveScrolling {
            var pending = sample
            if let previous = deferredSample {
                if let old = previous.freshMetrics, let new = pending.freshMetrics {
                    pending.freshMetrics = old.union(new)
                } else { pending.freshMetrics = nil }
                if previous.processesFresh, previous.processes?.sampledAt == pending.processes?.sampledAt {
                    pending.processesFresh = pending.processes != nil
                }
                pending.selfUsageFresh = pending.selfUsageFresh || previous.selfUsageFresh
            }
            deferredSample = pending
            return
        }
        tabViews[tab]?.update(sample)
    }

    func reloadHistory(force: Bool) {
        // 读取进行中又要求立即重画时记下来，由正在进行的这次读取完成后执行
        if force { historyForcePending = true }
        guard isCurrent, tab != "apps", let store = core.store, !loadingHistory else { return }
        loadingHistory = true
        let range = context.range
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let points = store.history(seconds: range, maxPoints: 720)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.loadingHistory = false
                guard self.isCurrent, self.tab != "apps" else { return }
                guard range == self.context.range else { self.reloadHistory(force: true); return }
                self.context.history = points
                self.context.historyForced = self.historyForcePending
                self.historyForcePending = false
                self.historyLoadedAt = Date().timeIntervalSince1970
                if self.liveScrolling { self.deferredHistory = true } else { self.tabViews[self.tab]?.historyChanged() }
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
