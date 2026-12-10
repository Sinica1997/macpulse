// 应用内核的装配：采样、记录、告警与设置在这里接到一起，并把结果分发给界面。
// 界面不可见时，样本只在采样队列上被记录和判断，不会唤醒主线程（菜单栏内容变化时除外）。

import Foundation

/// 主线程上的简单订阅表。
final class Observers<Value> {
    private var handlers: [Int: (Value) -> Void] = [:]
    private var next = 0
    var isEmpty: Bool { handlers.isEmpty }

    func add(_ handler: @escaping (Value) -> Void) -> Subscription {
        next += 1
        let token = next
        handlers[token] = handler
        return Subscription { [weak self] in self?.handlers.removeValue(forKey: token) }
    }

    func notify(_ value: Value) {
        for handler in handlers.values { handler(value) }
    }
}

/// 释放即取消订阅。
final class Subscription {
    private var cancel: (() -> Void)?
    init(_ cancel: @escaping () -> Void) { self.cancel = cancel }
    func invalidate() { cancel?(); cancel = nil }
    deinit { cancel?() }
}

/// 主线程来不及消费时合并实时读数，保留期间发生的刷新标记和全部告警。
struct SamplePublication {
    private(set) var sample: Sample?
    private(set) var statusChanged = false
    private(set) var events: [PerfEvent] = []

    mutating func merge(_ latest: Sample, statusChanged: Bool, events: [PerfEvent]) {
        var merged = latest
        if let previous = sample {
            if let oldMetrics = previous.freshMetrics, let newMetrics = latest.freshMetrics {
                merged.freshMetrics = oldMetrics.union(newMetrics)
            } else {
                merged.freshMetrics = nil
            }
            if previous.processesFresh, previous.processes?.sampledAt == latest.processes?.sampledAt {
                merged.processesFresh = latest.processes != nil
            }
            merged.selfUsageFresh = latest.selfUsageFresh || previous.selfUsageFresh
        }
        sample = merged
        self.statusChanged = self.statusChanged || statusChanged
        self.events.append(contentsOf: events)
    }
}

/// 界面当前在看什么；据此决定采样频率。
struct Attention: Equatable {
    var panelOpen = false
    /// 面板里展开的模块（"cpu"、"mem"、"disk"、"net"、"gpu"…）。进程列表只在展开的模块里显示。
    var panelModules: Set<String> = []
    /// 概览或性能监控页可见（需要每秒读数）。
    var livePage = false
    /// 历史页面消费后台样本，用于刷新事件与时间范围，不提高采集频率。
    var historyPage = false
    /// 进程列表可见（性能监控的监控 / 应用分栏）。
    var processLists = false
    /// 按进程的网络流量列表展开。
    var networkProcesses = false
    /// GPU 应用排行可见。
    var gpuProcesses = false
    /// 性能监控页的 CPU 卡片可见（显示核心频率）。
    var cpuFrequency = false
    /// 窗口可见，但用户正在用别的程序（本程序不在前台、鼠标也不在窗口上）：页面照常显示，采样按后台节奏，
    /// 进程列表按后台进程间隔刷新。回到窗口立即恢复实时（见 MainWindowController.interactionChanged）。
    var passive = false
}

extension MonitorPreferences {
    /// 界面在看什么 → 需要采什么。
    /// 面板打开时采用实时采样间隔；只有展开进程模块才采用实时进程间隔。
    /// 没有展开网络模块时，只为后台异常规则按需读取进程网络流量。
    func samplingDemand(for attention: Attention) -> SamplingDemand {
        let panel = attention.panelOpen ? attention.panelModules : []
        let panelLists = !panel.isDisjoint(with: ["cpu", "mem", "disk", "net", "gpu"])
        // 面板只在用户点开时显示，始终按实时节奏；旁观中的窗口页面按后台节奏
        let live = !attention.passive || attention.panelOpen
        var demand = samplingDemand(liveMetrics: attention.panelOpen || (attention.livePage && live),
                                    processLists: panelLists || (attention.processLists && live),
                                    networkProcesses: panel.contains("net") || (attention.networkProcesses && live),
                                    gpuProcesses: panel.contains("gpu") || (attention.gpuProcesses && live),
                                    cpuFrequency: attention.cpuFrequency)
        // 旁观时页面上的进程列表仍要更新：没有后台进程统计（告警、应用监控都关闭）时按后台间隔补上
        if !live, attention.processLists, demand.processInterval == nil,
           !demand.enabled.isDisjoint(with: [.cpu, .mem, .disk, .net, .gpu]) {
            demand.processInterval = sampling["background_process_seconds"]
        }
        return demand
    }
}

final class AppCore {
    static let shared = AppCore()

    let engine = SamplingEngine()
    private(set) var store: PerfStore?
    private var alerts: AlertEngine?
    private let widgetPublisher = WidgetPublisher()
    private(set) var config: [String: Any] = readConfig()
    private(set) var preferences: MonitorPreferences
    private var watcher: DirectoryWatcher?
    private var configSignature = ""
    private var statusSignature = ""          // 仅采样队列访问
    private let publicationLock = NSLock()
    private var publication = SamplePublication()
    private var publicationScheduled = false
    private var shuttingDown = false

    /// 采样队列需要读取的主线程状态：用锁保护的一份拷贝。
    private struct Shared {
        var statusCards: [String] = []
        var alertFree = 20e9
        var uiActive = false
    }
    private var shared = Shared()
    private let sharedLock = NSLock()
    private func withShared<T>(_ body: (inout Shared) -> T) -> T {
        sharedLock.lock(); defer { sharedLock.unlock() }
        return body(&shared)
    }

    // 以下均在主线程访问
    let samples = Observers<Sample>()
    let events = Observers<PerfEvent>()
    let configChanged = Observers<[String: Any]>()
    /// 菜单栏需要重绘（内容变化）。
    var onStatusChange: ((Sample) -> Void)?
    var attention = Attention() { didSet { if attention != oldValue { updateDemand() } } }

    private init() {
        preferences = MonitorPreferences(config)
    }

    var alertFreeBytes: Double { (config["alert_free_gb"] as? Double ?? 20) * 1e9 }
    var historyConfig: HistoryConfig { HistoryConfig(config) }

    func start() {
        do {
            let store = try PerfStore(directory: dataDir)
            let history = historyConfig
            store.configure(retentionDays: history.days, maxGB: history.maxGB)
            store.setApplicationMetrics(cpu: preferences.monitoredMetrics.contains(.cpu), memory: preferences.monitoredMetrics.contains(.mem))
            self.store = store
            let alerts = AlertEngine(store: store)
            alerts.config = AlertConfig(config)
            self.alerts = alerts
        } catch {
            NSLog("MacPulse: 无法打开性能历史数据库：\(error)")
        }
        engine.onSample = { [weak self] sample, demand in self?.consume(sample, demand) }
        configSignature = AppCore.signature(of: config)
        watcher = DirectoryWatcher(url: dataDir) { [weak self] in
            DispatchQueue.main.async { self?.reloadConfigIfChanged() }
        }
        publishShared()
        engine.start(currentDemand())
        if let store = store {
            // 旧版数据库的迁移放到后台，不拖慢启动，也不占用采样队列
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { PerfMigration.runIfNeeded(store: store) }
        }
    }

    private func publishShared() {
        let cards = preferences.menubarVisible ? preferences.menubarGroups.flatMap { $0 } : []
        let free = alertFreeBytes
        let active = attention.panelOpen || attention.livePage || attention.historyPage || attention.processLists
        withShared { $0.statusCards = cards; $0.alertFree = free; $0.uiActive = active }
    }

    private static func signature(of config: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    private func currentDemand() -> SamplingDemand { preferences.samplingDemand(for: attention) }

    private func updateDemand() {
        let demand = currentDemand()
        publishShared()
        let interval = demand.processInterval ?? 10
        engine.queue.async { [weak self] in self?.alerts?.processInterval = interval }
        engine.update(demand)
    }

    /// 采样队列：记录、告警；只有界面需要时才回到主线程。
    private func consume(_ sample: Sample, _ demand: SamplingDemand) {
        widgetPublisher.publish(sample, enabled: demand.enabled)
        SelfDiagnostics.shared.measure("性能历史记录与告警判断") {
            store?.ingest(sample)
            alerts?.processInterval = demand.processInterval ?? demand.slowInterval
            alerts?.networkInterval = demand.effectiveNetworkInterval ?? demand.slowInterval
            alerts?.metricIntervals = Dictionary(uniqueKeysWithValues: Metric.allCases.map { ($0, demand.interval(for: $0)) })
            let fired = alerts?.evaluate(sample) ?? []
            let state = withShared { $0 }
            let status = StatusModel(sample: sample, cards: state.statusCards, alertFree: state.alertFree).signature
            let statusChanged = status != statusSignature
            statusSignature = status
            guard statusChanged || !fired.isEmpty || state.uiActive else { return }
            publicationLock.lock()
            guard !shuttingDown else { publicationLock.unlock(); return }
            publication.merge(sample, statusChanged: statusChanged, events: fired)
            let schedule = !publicationScheduled
            publicationScheduled = true
            publicationLock.unlock()
            if schedule { DispatchQueue.main.async { [weak self] in self?.deliverPublication() } }
        }
    }

    private func deliverPublication() {
        SelfDiagnostics.shared.measure("界面样本分发") {
            publicationLock.lock()
            let pending = publication
            publication = SamplePublication()
            publicationScheduled = false
            let stopped = shuttingDown
            publicationLock.unlock()
            guard !stopped else { return }
            if let sample = pending.sample {
                if pending.statusChanged { onStatusChange?(sample) }
                if !samples.isEmpty { samples.notify(sample) }
            }
            for event in pending.events { events.notify(event) }
        }
    }

    func reloadConfigIfChanged() {
        let fresh = readConfig()
        let signature = AppCore.signature(of: fresh)
        guard signature != configSignature else { return }
        configSignature = signature
        apply(fresh)
    }

    /// 设置保存后立即生效，不等文件监视的回调。
    func reloadConfig() {
        let fresh = readConfig()
        configSignature = AppCore.signature(of: fresh)
        apply(fresh)
    }

    private func apply(_ fresh: [String: Any]) {
        config = fresh
        preferences = MonitorPreferences(fresh)
        let history = HistoryConfig(fresh), alertConfig = AlertConfig(fresh)
        store?.configure(retentionDays: history.days, maxGB: history.maxGB)
        store?.setApplicationMetrics(cpu: preferences.monitoredMetrics.contains(.cpu), memory: preferences.monitoredMetrics.contains(.mem))
        engine.queue.async { [weak self] in
            self?.alerts?.config = alertConfig
            self?.statusSignature = ""
            if let self, let sample = self.engine.latest {
                self.widgetPublisher.publish(sample, enabled: MonitorPreferences(fresh).monitoredMetrics, force: true)
            }
        }
        updateDemand()
        configChanged.notify(fresh)
    }

    /// 退出或睡眠前把内存中的历史落盘。
    func flush() { store?.flush(includingCurrent: true) }

    /// 清除性能历史（“清除所有历史数据”）：数据库里的记录、内存里尚未落盘的部分、应用编号缓存、
    /// 告警状态和实时小图的近期样本一起清掉。要等写入锁并压缩数据库，所以在后台执行；完成后回到主线程，
    /// 参数是失败原因（成功时为 nil）。
    func clearPerformanceHistory(keepingDays: Int, completion: @escaping (String?) -> Void) {
        guard let store = store else {
            completion(nil)          // 没能打开性能数据库时没有在记录，也就没有要清的
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var problem: String?
            do { try store.clear(keepingDays: keepingDays, includingEvents: true) } catch { problem = "\(error)" }
            self?.engine.queue.async { self?.alerts?.reset() }
            if keepingDays <= 0 { self?.engine.clearRecent() }
            DispatchQueue.main.async { completion(problem) }
        }
    }

    func shutdown() {
        engine.stop()
        engine.queue.sync { widgetPublisher.stop() }
        deliverPublication()
        publicationLock.lock()
        shuttingDown = true
        publication = SamplePublication()
        publicationLock.unlock()
        store?.close()
    }
}

/// 菜单栏要显示的内容。只在内容变化时重绘状态栏。
struct StatusModel {
    enum Severity: String { case normal, caution, warning, critical }

    enum Segment: Equatable {
        case stat(caption: String, value: String, severity: Severity)
        case rates(up: String, down: String, upActive: Bool, downActive: Bool)
    }
    var segments: [Segment] = []

    private static func severity(_ value: Double?, caution: Double, warning: Double, critical: Double) -> Severity {
        guard let value = value, value.isFinite, value >= 0 else { return .normal }
        if value >= critical { return .critical }
        if value >= warning { return .warning }
        if value >= caution { return .caution }
        return .normal
    }

    static func cpuSeverity(_ value: Double?) -> Severity {
        severity(value, caution: 50, warning: 75, critical: 90)
    }

    static func temperatureSeverity(_ value: Double?) -> Severity {
        severity(value, caution: 70, warning: 80, critical: 90)
    }

    static func memorySeverity(_ memory: MemorySample?) -> Severity {
        switch memory?.pressureTier {
        case .tight: return .caution
        case .warning: return .warning
        case .critical: return .critical
        default: return .normal
        }
    }

    static func thermalSeverity(_ state: ProcessInfo.ThermalState?) -> Severity {
        switch state {
        case .fair: return .caution
        case .serious: return .warning
        case .critical: return .critical
        default: return .normal
        }
    }

    /// `cards` 按显示顺序给出。
    init(sample: Sample?, cards: [String], alertFree: Double) {
        // 满 100 显示“100”（不带 %），与“99%”同宽，菜单栏项不必为它多留一位
        func percent(_ v: Double?) -> String {
            v.map { min(100, max(0, $0)).rounded() >= 100 ? "100" : String(format: "%.0f%%", min(100, max(0, $0))) } ?? "--"
        }
        for id in cards {
            switch id {
            case "cpu":
                let cpu = sample?.cpu?.total
                segments.append(.stat(caption: "CPU", value: percent(cpu),
                                      severity: Self.cpuSeverity(cpu)))
            case "mem":
                let memory = sample?.memory
                segments.append(.stat(caption: "RAM", value: percent(memory?.pressurePercent), severity: Self.memorySeverity(memory)))
            case "disk":
                let disk = sample?.disk
                segments.append(.stat(caption: "SSD", value: disk?.totalRate.map(barRate) ?? "--",
                                      severity: disk?.free.map { $0 < alertFree } == true ? .critical :
                                        Self.severity(disk?.totalRate, caution: 100e6, warning: 500e6, critical: 1e9)))
            case "net":
                let tx = sample?.network?.tx, rx = sample?.network?.rx
                segments.append(.rates(up: tx.map(barRate) ?? "--", down: rx.map(barRate) ?? "--",
                                       upActive: (tx ?? 0) >= 1000, downActive: (rx ?? 0) >= 1000))
            case "gpu": segments.append(.stat(caption: "GPU", value: percent(sample?.gpu?.utilization), severity: .normal))
            case "sensors":
                let hottest = sample?.sensors?.hottest
                let severity = Self.temperatureSeverity(hottest)
                segments.append(.stat(caption: "TEMP", value: hottest.map { String(format: "%.0f°", $0) } ?? "--", severity: severity))
            case "battery": segments.append(.stat(caption: "BAT", value: percent(sample?.battery?.percentage), severity: .normal))
            case "power":
                let watts = sample?.systemPower.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
                segments.append(.stat(caption: "POWER", value: watts.map { String(format: "%.0fW", $0) } ?? "--",
                                      severity: watts == nil ? .normal : Self.thermalSeverity(sample?.thermalState)))
            default: break
            }
        }
    }

    var signature: String {
        segments.map { segment -> String in
            switch segment {
            case let .stat(caption, value, severity): return "\(caption)=\(value)|\(severity.rawValue)"
            case let .rates(up, down, a, b): return "\(up)|\(down)|\(a)|\(b)"
            }
        }.joined(separator: ";")
    }
}
