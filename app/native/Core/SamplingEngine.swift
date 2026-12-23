// 采样调度：系统读数与进程遍历各用一条串行队列，按“谁在看”决定采多快、采哪些。
// 没有界面可见时只保留菜单栏和告警需要的最低频率；循环体在自动释放池内执行。

import Darwin
import Foundation

struct SamplingDemand: Equatable {
    /// 开启的监控项（由设置决定，与是否显示无关）。
    var enabled: Set<Metric> = Set(Metric.allCases)
    /// 每次定时都要采的项目（菜单栏正在显示的，或界面可见时的全部）。
    var fast: Set<Metric> = []
    /// 定时间隔（秒）。界面可见时 1 秒，后台按设置。
    var interval = 2.0
    /// 不在 fast 里的项目多久采一次。
    var slowInterval = 10.0
    /// 进程遍历间隔；nil 表示不遍历。
    var processInterval: Double?
    /// 按进程的网络流量（需要启动 nettop）多久取一次；nil 表示不取。
    var processNetworkInterval: Double?
    /// 是否统计按进程的 GPU 时间（只有进程列表可见时需要）。
    var processGPU = false
    /// 进程列表正在显示：读不到的系统进程更频繁地刷新真实内存。
    var liveProcesses = false
    /// 传感器与电池的读取间隔。
    var hardwareInterval = 10.0
    /// 概览或性能监控页可见：读取 CPU 核心频率等只给界面用的读数。
    var live = false
    /// 性能监控页的 CPU 卡片可见：只有它显示核心频率（每次读取约 3 毫秒，是普通 CPU 读数的十倍）。
    var cpuFrequency = false

    func interval(for metric: Metric) -> Double {
        if metric == .sensors || metric == .battery { return aligned(hardwareInterval) }
        return fast.contains(metric) ? interval : aligned(slowInterval)
    }

    /// 慢速项目对齐到定时间隔的整数倍，与快速项目在同一次唤醒里采集、一起送到界面
    /// （例如 3 秒节拍下 10 秒的传感器按 9 秒），不再单独唤醒、单独刷新一次界面。
    func aligned(_ value: Double) -> Double {
        guard !fast.isEmpty, interval > 0, value > interval else { return value }
        return max(interval, (value / interval).rounded() * interval)
    }

    /// 整机功耗（一次 SMC 调用）：电池卡片或菜单栏可见时跟随刷新间隔，否则与电池读数同频，供写入历史。
    var powerInterval: Double { fast.contains(.battery) ? min(interval, hardwareInterval) : aligned(hardwareInterval) }

    /// 进程遍历（或只统计自身占用）的间隔，同样对齐到定时间隔。
    var walkInterval: Double { aligned(processInterval ?? slowInterval) }

    /// 系统进程（ps）读取的最短间隔，见 ProcessWalkOptions.privilegedInterval。
    static let privilegedInterval = 12.0
    /// 实时列表下按进程网络统计（nettop，每次约 20–50 毫秒 CPU）的最短间隔；读数是这段时间内的平均速率。
    static let liveNetworkMinimum = 15.0

    /// 网络统计在进程遍历时执行，向上对齐到完整的遍历周期。
    var effectiveNetworkInterval: Double? {
        guard let process = processInterval, let network = processNetworkInterval else { return nil }
        return ceil(network / process) * process
    }
}

/// 应用名称表：同一份历史里的快照共用一张表。表本身不可变，出现新名称时生成新表，已发出的快照仍可安全读取旧表。
final class ApplicationMetricKeys {
    fileprivate let names: [String]
    fileprivate let ids: [String: Int]

    init(names: [String] = [], ids: [String: Int] = [:]) {
        self.names = names
        self.ids = ids
    }

    var count: Int { names.count }
    func id(of name: String) -> Int? { ids[name] }
}

/// AI 的应用走势只保存合计值，不保留进程身份、名称或完整进程快照。
/// 数值按应用编号放在并排的 Float 数组里（内存以字节计，NaN 表示没有读数），名称只在共享表里存一次。
/// 之前每个时刻是一份字符串字典，50 份约占 3 MB；紧凑存放后不到 0.5 MB。
struct ApplicationMetricSnapshot {
    struct Values {
        let cpu: Double?
        let memory: Double?
        let processes: Int
    }
    let sampledAt: Double
    fileprivate let keys: ApplicationMetricKeys
    /// 以下数组按应用编号升序一一对应。
    fileprivate let ids: [Int32]
    private let cpu: [Float]
    private let memory: [Float]
    private let processes: [Int32]

    fileprivate init(sampledAt: Double, keys: ApplicationMetricKeys, entries: [(id: Int32, cpu: Float, memory: Float, processes: Int32)]) {
        let ordered = entries.sorted { $0.id < $1.id }
        self.sampledAt = sampledAt
        self.keys = keys
        ids = ordered.map(\.id)
        cpu = ordered.map(\.cpu)
        memory = ordered.map(\.memory)
        processes = ordered.map(\.processes)
    }

    var groupCount: Int { ids.count }

    /// 某个应用在这份快照中的合计值；没有出现时为 nil。
    func value(for name: String) -> Values? {
        guard let key = keys.id(of: name), let index = index(of: Int32(key)) else { return nil }
        return Values(cpu: cpu[index].isNaN ? nil : Double(cpu[index]),
                      memory: memory[index].isNaN ? nil : Double(memory[index]),
                      processes: Int(processes[index]))
    }

    private func index(of id: Int32) -> Int? {
        var low = 0, high = ids.count - 1
        while low <= high {
            let middle = (low + high) / 2
            if ids[middle] == id { return middle }
            if ids[middle] < id { low = middle + 1 } else { high = middle - 1 }
        }
        return nil
    }

    /// 用新的名称表重写编号（名称表过大时整理用）。
    fileprivate func remapped(to fresh: ApplicationMetricKeys) -> ApplicationMetricSnapshot {
        let entries = ids.indices.compactMap { index -> (id: Int32, cpu: Float, memory: Float, processes: Int32)? in
            let name = keys.names[Int(ids[index])]
            guard let id = fresh.id(of: name) else { return nil }
            return (Int32(id), cpu[index], memory[index], processes[index])
        }
        return ApplicationMetricSnapshot(sampledAt: sampledAt, keys: fresh, entries: entries)
    }

    /// 把一次进程快照压成合计值，并登记新出现的应用名称（可能生成新的名称表）。
    static func make(_ snapshot: ProcessSnapshot, keys: inout ApplicationMetricKeys) -> ApplicationMetricSnapshot {
        // 常见机器远低于此上限。大量独立命令行进程出现时优先保留有应用归属及占用较高的组。
        let values = Array(snapshot.groups.values)
        let retained = values.count <= ApplicationMetricHistory.groupLimit ? values : Array(values.sorted {
                let leftApp = $0.appPath != nil, rightApp = $1.appPath != nil
                if leftApp != rightApp { return leftApp }
                if $0.memory != $1.memory { return ($0.memory ?? -1) > ($1.memory ?? -1) }
                return $0.key < $1.key
            }.prefix(ApplicationMetricHistory.groupLimit))
        var names = keys.names, ids = keys.ids
        var entries: [(id: Int32, cpu: Float, memory: Float, processes: Int32)] = []
        entries.reserveCapacity(retained.count)
        for group in retained {
            let id: Int
            if let existing = ids[group.key] {
                id = existing
            } else {
                id = names.count
                names.append(group.key)
                ids[group.key] = id
            }
            entries.append((Int32(id), Float(group.cpu ?? .nan), Float(group.memory ?? .nan), Int32(group.rows.count)))
        }
        if names.count != keys.names.count { keys = ApplicationMetricKeys(names: names, ids: ids) }
        return ApplicationMetricSnapshot(sampledAt: snapshot.sampledAt, keys: keys, entries: entries)
    }
}

/// 最近五分钟，每五秒至多一份应用合计；最多 61 × 512 个小记录。
struct ApplicationMetricHistory {
    static let pointLimit = 61, groupLimit = 512
    private(set) var points: [ApplicationMetricSnapshot] = []
    private var keys = ApplicationMetricKeys()

    mutating func append(_ snapshot: ProcessSnapshot) {
        let stamp = snapshot.sampledAt
        guard stamp.isFinite, points.last?.sampledAt != stamp else { return }
        if let previous = points.last, previous.sampledAt > stamp { points.removeAll(keepingCapacity: true) }
        points.removeAll { $0.sampledAt < stamp - 300 }
        let point = ApplicationMetricSnapshot.make(snapshot, keys: &keys)
        if let last = points.last, floor(last.sampledAt / 5) == floor(stamp / 5) {
            points[points.count - 1] = point
        } else {
            points.append(point)
        }
        if points.count > Self.pointLimit { points.removeFirst(points.count - Self.pointLimit) }
        if keys.count > 4096 { compactKeys() }
    }

    /// 名称表随出现过的应用增多而增长；超过上限时只保留当前快照还在用到的名称（很少发生）。
    private mutating func compactKeys() {
        var names: [String] = [], ids: [String: Int] = [:]
        for point in points {
            for id in point.ids {
                let name = point.keys.names[Int(id)]
                if ids[name] == nil { ids[name] = names.count; names.append(name) }
            }
        }
        let fresh = ApplicationMetricKeys(names: names, ids: ids)
        points = points.map { $0.remapped(to: fresh) }
        keys = fresh
    }

    mutating func clear() {
        points.removeAll(keepingCapacity: true)
        keys = ApplicationMetricKeys()
    }
}

final class SamplingEngine {
    let queue = DispatchQueue(label: "local.macpulse.sampler", qos: .utility)
    private let processQueue = DispatchQueue(label: "local.macpulse.processes", qos: .utility)
    private let queueKey = DispatchSpecificKey<Bool>()
    let system = SystemProbe()
    private let hardware = HardwareProbe()
    private let processes = ProcessProbe()
    private var timer: DispatchSourceTimer?
    private var demand = SamplingDemand()
    private var running = false
    private var processRunning = false
    private var processGeneration = 0
    private var lastSampled: [Metric: Double] = [:]
    // 以下“上次”都是单调时钟读数（开机后的秒数）；初值取很早以前，保证第一次一定执行
    private var lastProcessWalk = -1e9, lastProcessNetwork = -1e9, lastSelfUsage = -1e9, lastPower = -1e9
    private var lastSnapshot: ProcessSnapshot?
    private var lastSelf: SelfUsage?
    private var carried = Sample(t: 0)          // 慢速项目两次读取之间沿用上一次的值
    private var ring: [Sample] = []
    private var ringStart = 0
    private var applications = ApplicationMetricHistory()
    private let ringLock = NSLock()
    private var latestSample: Sample?
    private var recentRevision = 0
    static let ringCapacity = 240

    /// 在采样队列上调用；记录器和告警在这里消费样本。
    var onSample: ((Sample, SamplingDemand) -> Void)?

    var machine: MachineInfo { system.machine }

    init() { queue.setSpecific(key: queueKey, value: true) }

    func start(_ demand: SamplingDemand) {
        queue.async { [self] in
            running = true
            processGeneration += 1
            self.demand = demand
            reschedule(immediately: true)
        }
    }

    func update(_ demand: SamplingDemand) {
        queue.async { [self] in
            guard demand != self.demand else { return }
            if demand.enabled != self.demand.enabled || demand.processInterval != self.demand.processInterval ||
                demand.processNetworkInterval != self.demand.processNetworkInterval || demand.processGPU != self.demand.processGPU ||
                demand.liveProcesses != self.demand.liveProcesses {
                processGeneration += 1
                lastProcessWalk = -1e9
                lastProcessNetwork = -1e9
                lastSelfUsage = -1e9
                if demand.processInterval == nil { lastSnapshot = nil }
            }
            self.demand = demand
            // 配置变化后马上重新核对各项截止时间。
            reschedule(immediately: true)
        }
    }

    func stop() {
        if DispatchQueue.getSpecific(key: queueKey) == true { stopSampling() }
        else { queue.sync { stopSampling() } }
    }

    private func stopSampling() {
        running = false
        processGeneration += 1
        timer?.cancel()
        timer = nil
    }

    /// 下次进程遍历时立即用 top 刷新系统进程的真实内存（例如开始 AI 分析前）。
    func requestSystemProcessMemory() { processes.privileged.requestFootprints() }

    /// 请求尽快重新遍历进程（例如结束进程之后）。
    func refreshProcessesSoon() {
        queue.async { [self] in
            guard running else { return }
            lastProcessWalk = -1e9
            tick()
        }
    }

    var latest: Sample? {
        ringLock.lock(); defer { ringLock.unlock() }
        return latestSample
    }

    /// 丢掉内存里的近期样本（清除历史后，实时小图也从当前时间重新开始）。
    func clearRecent() {
        ringLock.lock(); defer { ringLock.unlock() }
        ring.removeAll(keepingCapacity: true)
        ringStart = 0
        applications.clear()
        recentRevision += 1
    }

    var historyRevision: Int {
        ringLock.lock(); defer { ringLock.unlock() }
        return recentRevision
    }

    /// 最近的样本（不含进程列表），用于面板和页面的小图。
    func recent(_ count: Int = SamplingEngine.ringCapacity) -> [Sample] {
        ringLock.lock(); defer { ringLock.unlock() }
        let shown = min(max(0, count), ring.count)
        guard shown > 0 else { return [] }
        let start = (ringStart + ring.count - shown) % ring.count
        let end = start + shown
        if end <= ring.count { return Array(ring[start..<end]) }
        return Array(ring[start...]) + Array(ring[..<(end - ring.count)])
    }

    func recentApplications() -> [ApplicationMetricSnapshot] {
        ringLock.lock(); defer { ringLock.unlock() }
        return applications.points
    }

    /// 实际采样与回归检查共用的保存路径：普通曲线不持有进程列表，应用走势保存有界合计。
    func recordRecentSample(_ sample: Sample) {
        var compact = sample
        compact.processes = nil
        ringLock.lock(); defer { ringLock.unlock() }
        if sample.processesFresh, let snapshot = sample.processes { applications.append(snapshot) }
        latestSample = sample
        // 独立进程结果只刷新最新快照和应用走势，自身读数由下一次系统样本带入普通曲线。
        guard sample.freshMetrics?.isEmpty != true else { return }
        if ring.count < SamplingEngine.ringCapacity {
            ring.append(compact)
        } else {
            ring[ringStart] = compact
            ringStart = (ringStart + 1) % SamplingEngine.ringCapacity
        }
    }

    private func reschedule(immediately: Bool) {
        timer?.cancel()
        guard running, !demand.enabled.isEmpty || demand.processInterval != nil else { timer = nil; return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + (immediately ? 0.05 : nextDelay(at: ProcessInfo.processInfo.systemUptime)))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    /// 到期时间相差不到这么久的项目在同一次唤醒里一起采集，不因几十毫秒的误差拆成两次唤醒、两次界面刷新。
    private var coalesceWindow: Double { min(0.5, demand.interval / 4) }

    /// 按定时间隔采集的项目（节拍）。有节拍时，传感器、电池、慢速指标和进程遍历都只在节拍上检查，
    /// 它们的间隔已对齐为节拍的整数倍，最多晚一拍，此后与节拍同时采集、同时发布。
    private func onBeat(_ metric: Metric) -> Bool { demand.fast.contains(metric) && demand.interval(for: metric) == demand.interval }
    private var hasBeat: Bool { demand.enabled.contains { onBeat($0) } }

    /// `beat`：这次唤醒是否落在节拍上；`force`：遍历被重置后立即重来的那次唤醒，节拍项目一起重采，此后两者对齐。
    private func due(_ metric: Metric, _ now: Double, beat: Bool = true, force: Bool = false) -> Bool {
        guard demand.enabled.contains(metric) else { return false }
        let beatItem = onBeat(metric)
        if force && beatItem { return true }
        guard beatItem || beat else { return false }
        return now + coalesceWindow >= (lastSampled[metric] ?? -1e9) + demand.interval(for: metric)
    }

    /// 遍历被重置（启动、采集需求变化、结束进程后）时立即进行。
    private var walkReset: Bool { (demand.processInterval != nil ? lastProcessWalk : lastSelfUsage) < 0 }

    /// 单次定时器总是对准下一项到期的采集，7 秒、11 秒等自定义值也不会被菜单栏周期取整。
    private func nextDelay(at now: Double) -> Double {
        // 有节拍时只按节拍唤醒，其余项目在节拍上顺带采集；遍历重置后立即进行
        let beat = hasBeat
        var deadlines = demand.enabled.filter { !beat || onBeat($0) }.map { (lastSampled[$0] ?? -1e9) + demand.interval(for: $0) }
        if demand.enabled.contains(.battery), !beat { deadlines.append(lastPower + demand.powerInterval) }
        if !processRunning, !beat || walkReset {
            deadlines.append((demand.processInterval != nil ? lastProcessWalk : lastSelfUsage) + demand.walkInterval)
        }
        return max(0.05, (deadlines.min() ?? now + demand.interval) - now)
    }

    private func processWalkDue(at now: Double) -> Bool {
        guard !processRunning else { return false }
        let last = demand.processInterval != nil ? lastProcessWalk : lastSelfUsage
        return now + coalesceWindow >= last + demand.walkInterval
    }

    /// ProcessProbe 的缓存和速率基线始终只由进程队列访问，完成后回采样队列合并结果。
    /// `pending` 是同一次唤醒刚采到的指标样本：等遍历完成后补上进程结果，合成一个样本发布，界面只刷新一次。
    private func sampleProcessesIfDue(at now: Double, stamp: Double, pending: Sample? = nil) {
        guard processWalkDue(at: now) else { return }
        let fullWalk = demand.processInterval != nil
        var options = ProcessWalkOptions()
        options.disk = demand.enabled.contains(.disk)
        options.gpu = demand.processGPU && demand.enabled.contains(.gpu)
        // top 每次约 1 秒 CPU（相当于一个核心满载 1 秒，是 ps 的 50 倍）：只在 ps 的常驻内存或整机压缩 / 交换内存
        // （系统直接给出的读数）明显变化时运行，两次至少隔 2 分钟；没有变化时进程列表可见兜底 15 分钟、后台 30 分钟（见 FootprintSchedule）。
        // 之前列表可见时固定每 1–2 分钟运行一次，是性能页和展开的面板里最大的一项开销。
        options.footprintInterval = 120
        options.footprintMaxInterval = demand.liveProcesses ? 900 : 1800
        options.memoryBacklog = carried.memory.map { $0.compressed + $0.swapUsed }
        // ps 每次约 25–40 毫秒 CPU：实时列表下系统进程（WindowServer 等）至少隔 12 秒读一次，普通进程仍按遍历间隔刷新
        options.privilegedInterval = SamplingDemand.privilegedInterval
        if fullWalk, let networkEvery = demand.effectiveNetworkInterval, demand.enabled.contains(.net),
           now - lastProcessNetwork >= networkEvery - 0.02 {
            options.network = true
            lastProcessNetwork = now
        }
        if fullWalk { lastProcessWalk = now }
        lastSelfUsage = now
        processRunning = true
        let generation = processGeneration
        let walkOptions = options
        processQueue.async { [weak self] in
            guard let self else { return }
            let diagnosticTask = fullWalk ? (walkOptions.network ? "进程遍历与网络统计" : "进程遍历") : "自身进程统计"
            let result: (ProcessSnapshot?, SelfUsage) = SelfDiagnostics.shared.measure(diagnosticTask) {
                autoreleasepool {
                    if fullWalk {
                        let (snapshot, usage) = self.processes.walk(now: stamp, options: walkOptions, elapsed: now)
                        _ = snapshot.groups
                        if walkOptions.gpu { _ = snapshot.gpuApps }
                        return (snapshot, usage)
                    }
                    return (nil, self.processes.selfUsage())
                }
            }
            self.queue.async { [weak self] in
                guard let self else { return }
                self.processRunning = false
                guard self.running else { return }
                guard generation == self.processGeneration else {
                    // 采集需求变了，这次遍历作废；同一次唤醒的指标照常发布
                    if let pending { self.publish(pending) }
                    self.reschedule(immediately: true)
                    return
                }
                self.lastSnapshot = result.0
                self.lastSelf = result.1
                var sample: Sample
                if var merged = pending {
                    merged.processes = result.0
                    merged.selfUsage = result.1
                    sample = merged
                } else {
                    sample = self.currentSample(at: Date().timeIntervalSince1970)
                    sample.freshMetrics = []
                }
                sample.processesFresh = result.0 != nil
                sample.selfUsageFresh = true
                self.publish(sample)
                self.reschedule(immediately: false)
            }
        }
    }

    private func currentSample(at stamp: Double) -> Sample {
        let enabled = demand.enabled
        var sample = Sample(t: stamp)
        sample.cpu = enabled.contains(.cpu) ? carried.cpu : nil
        sample.memory = enabled.contains(.mem) ? carried.memory : nil
        sample.network = enabled.contains(.net) ? carried.network : nil
        sample.disk = enabled.contains(.disk) ? carried.disk : nil
        sample.volumes = enabled.contains(.disk) ? carried.volumes : []
        sample.gpu = enabled.contains(.gpu) ? carried.gpu : nil
        sample.sensors = enabled.contains(.sensors) ? carried.sensors : nil
        sample.battery = enabled.contains(.battery) ? carried.battery : nil
        sample.systemPower = enabled.contains(.battery) ? carried.systemPower : nil
        if enabled.contains(.battery) || enabled.contains(.sensors) { sample.thermalState = ProcessInfo.processInfo.thermalState }
        sample.processes = lastSnapshot
        sample.selfUsage = lastSelf
        return sample
    }

    private func publish(_ sample: Sample) {
        recordRecentSample(sample)
        onSample?(sample, demand)
    }

    private func tick() {
        guard running else { return }
        autoreleasepool {
            // 样本的时间戳用墙上时钟；“该不该采”和速率的时间差用单调时钟，系统时间被改动不影响节奏
            let date = Date(), stamp = date.timeIntervalSince1970
            let now = ProcessInfo.processInfo.systemUptime
            let enabled = demand.enabled
            var powerFresh = false
            // 有按定时间隔采集的项目时，只在它们到期的那次唤醒里遍历进程，两者合成一个样本、界面只刷新一次
            let reset = walkReset
            let beat = !hasBeat || reset || demand.enabled.contains { onBeat($0) && due($0, now) }
            let walking = beat && processWalkDue(at: now)
            let force = walking && reset

            if due(.cpu, now, beat: beat, force: force) {
                carried.cpu = SelfDiagnostics.shared.measure(demand.cpuFrequency ? "CPU 与核心频率采集" : "CPU 指标采集") {
                    system.cpu(frequency: demand.cpuFrequency)
                }
                lastSampled[.cpu] = now
            }
            if due(.mem, now, beat: beat, force: force) {
                carried.memory = SelfDiagnostics.shared.measure("内存指标采集") { system.memory(at: now) }
                lastSampled[.mem] = now
            }
            if due(.net, now, beat: beat, force: force) {
                carried.network = SelfDiagnostics.shared.measure("网络指标采集") { system.network(at: now) }
                lastSampled[.net] = now
            }
            if due(.disk, now, beat: beat, force: force) {
                let (disk, volumes) = SelfDiagnostics.shared.measure("磁盘指标采集") { system.disk(at: now, withIO: true) }
                carried.disk = disk; carried.volumes = volumes
                lastSampled[.disk] = now
            }
            if due(.gpu, now, beat: beat, force: force) {
                carried.gpu = SelfDiagnostics.shared.measure("GPU 指标采集") { system.gpu() }
                lastSampled[.gpu] = now
            }
            if due(.sensors, now, beat: beat, force: force) {
                carried.sensors = SelfDiagnostics.shared.measure("温度与风扇采集") { hardware.sensors(at: date) }
                lastSampled[.sensors] = now
            }
            if due(.battery, now, beat: beat, force: force) {
                carried.battery = SelfDiagnostics.shared.measure("电池指标采集") { hardware.battery(at: date) }
                lastSampled[.battery] = now
            }
            if enabled.contains(.battery), beat, now + coalesceWindow >= lastPower + demand.powerInterval || (force && demand.powerInterval == demand.interval) {
                carried.systemPower = SelfDiagnostics.shared.measure("整机功耗采集") { hardware.systemPower() }
                lastPower = now
                powerFresh = true
            }
            var fresh = Set(lastSampled.filter { $0.value == now }.map(\.key))
            if powerFresh { fresh.insert(.battery) }
            // 同一次唤醒要遍历进程时，指标等遍历完成后一起发布（通常晚几十毫秒），界面和历史只处理一次
            var metrics: Sample?
            if !fresh.isEmpty {
                var sample = currentSample(at: stamp)
                sample.freshMetrics = fresh
                metrics = sample
            }
            if walking {
                sampleProcessesIfDue(at: now, stamp: stamp, pending: metrics)
            } else if let metrics {
                publish(metrics)
            }
            let delay = nextDelay(at: ProcessInfo.processInfo.systemUptime)
            timer?.schedule(deadline: .now() + delay, leeway: .milliseconds(10))
        }
    }
}
