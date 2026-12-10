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
        if metric == .sensors || metric == .battery { return hardwareInterval }
        return fast.contains(metric) ? interval : slowInterval
    }

    /// 整机功耗（一次 SMC 调用）：电池卡片或菜单栏可见时跟随刷新间隔，否则与电池读数同频，供写入历史。
    var powerInterval: Double { fast.contains(.battery) ? min(interval, hardwareInterval) : hardwareInterval }

    /// 网络统计在进程遍历时执行，向上对齐到完整的遍历周期。
    var effectiveNetworkInterval: Double? {
        guard let process = processInterval, let network = processNetworkInterval else { return nil }
        return ceil(network / process) * process
    }
}

/// AI 的应用走势只保存合计值，不保留进程身份、名称或完整进程快照。
struct ApplicationMetricSnapshot {
    struct Values {
        let cpu: Double?
        let memory: Double?
        let processes: Int
    }
    let sampledAt: Double
    let groups: [String: Values]

    init(_ snapshot: ProcessSnapshot) {
        sampledAt = snapshot.sampledAt
        // 常见机器远低于此上限。大量独立命令行进程出现时优先保留有应用归属及占用较高的组。
        let values = Array(snapshot.groups.values)
        let retained = values.count <= ApplicationMetricHistory.groupLimit ? values : Array(values.sorted {
                let leftApp = $0.appPath != nil, rightApp = $1.appPath != nil
                if leftApp != rightApp { return leftApp }
                if $0.memory != $1.memory { return ($0.memory ?? -1) > ($1.memory ?? -1) }
                return $0.key < $1.key
            }.prefix(ApplicationMetricHistory.groupLimit))
        groups = Dictionary(uniqueKeysWithValues: retained.map {
            ($0.key, Values(cpu: $0.cpu, memory: $0.memory, processes: $0.rows.count))
        })
    }
}

/// 最近五分钟，每五秒至多一份应用合计；最多 61 × 512 个小记录。
struct ApplicationMetricHistory {
    static let pointLimit = 61, groupLimit = 512
    private(set) var points: [ApplicationMetricSnapshot] = []

    mutating func append(_ snapshot: ProcessSnapshot) {
        let stamp = snapshot.sampledAt
        guard stamp.isFinite, points.last?.sampledAt != stamp else { return }
        if let previous = points.last, previous.sampledAt > stamp { points.removeAll(keepingCapacity: true) }
        points.removeAll { $0.sampledAt < stamp - 300 }
        let point = ApplicationMetricSnapshot(snapshot)
        if let last = points.last, floor(last.sampledAt / 5) == floor(stamp / 5) {
            points[points.count - 1] = point
        } else {
            points.append(point)
        }
        if points.count > Self.pointLimit { points.removeFirst(points.count - Self.pointLimit) }
    }

    mutating func clear() { points.removeAll(keepingCapacity: true) }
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

    private func due(_ metric: Metric, _ now: Double) -> Bool {
        guard demand.enabled.contains(metric) else { return false }
        return now - (lastSampled[metric] ?? -1e9) >= demand.interval(for: metric) - 0.02
    }

    /// 单次定时器总是对准下一项到期的采集，7 秒、11 秒等自定义值也不会被菜单栏周期取整。
    private func nextDelay(at now: Double) -> Double {
        var deadlines = demand.enabled.map { (lastSampled[$0] ?? -1e9) + demand.interval(for: $0) }
        if demand.enabled.contains(.battery) { deadlines.append(lastPower + demand.powerInterval) }
        if !processRunning {
            if let interval = demand.processInterval { deadlines.append(lastProcessWalk + interval) }
            else { deadlines.append(lastSelfUsage + demand.slowInterval) }
        }
        return max(0.05, (deadlines.min() ?? now + demand.interval) - now)
    }

    /// ProcessProbe 的缓存和速率基线始终只由进程队列访问，完成后回采样队列合并结果。
    private func sampleProcessesIfDue(at now: Double, stamp: Double) {
        guard !processRunning else { return }
        let fullWalk = demand.processInterval != nil
        let last = fullWalk ? lastProcessWalk : lastSelfUsage
        let interval = demand.processInterval ?? demand.slowInterval
        guard now - last >= interval - 0.02 else { return }
        var options = ProcessWalkOptions()
        options.disk = demand.enabled.contains(.disk)
        options.gpu = demand.processGPU && demand.enabled.contains(.gpu)
        // top 每次约 1 秒 CPU：进程列表可见时至少隔 1 分钟、内存没有明显变化时 2 分钟刷新一次系统进程的真实内存；
        // 后台只在 ps 的常驻内存或整机压缩 / 交换内存（系统直接给出的读数）明显变化时运行，兜底 30 分钟（见 FootprintSchedule）。
        options.footprintInterval = demand.liveProcesses ? 60 : 120
        options.footprintMaxInterval = demand.liveProcesses ? 120 : 1800
        options.memoryBacklog = carried.memory.map { $0.compressed + $0.swapUsed }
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
                    self.reschedule(immediately: true)
                    return
                }
                self.lastSnapshot = result.0
                self.lastSelf = result.1
                var sample = self.currentSample(at: Date().timeIntervalSince1970)
                sample.freshMetrics = []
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

            if due(.cpu, now) {
                carried.cpu = SelfDiagnostics.shared.measure(demand.cpuFrequency ? "CPU 与核心频率采集" : "CPU 指标采集") {
                    system.cpu(frequency: demand.cpuFrequency)
                }
                lastSampled[.cpu] = now
            }
            if due(.mem, now) {
                carried.memory = SelfDiagnostics.shared.measure("内存指标采集") { system.memory(at: now) }
                lastSampled[.mem] = now
            }
            if due(.net, now) {
                carried.network = SelfDiagnostics.shared.measure("网络指标采集") { system.network(at: now) }
                lastSampled[.net] = now
            }
            if due(.disk, now) {
                let (disk, volumes) = SelfDiagnostics.shared.measure("磁盘指标采集") { system.disk(at: now, withIO: true) }
                carried.disk = disk; carried.volumes = volumes
                lastSampled[.disk] = now
            }
            if due(.gpu, now) {
                carried.gpu = SelfDiagnostics.shared.measure("GPU 指标采集") { system.gpu() }
                lastSampled[.gpu] = now
            }
            if due(.sensors, now) {
                carried.sensors = SelfDiagnostics.shared.measure("温度与风扇采集") { hardware.sensors(at: date) }
                lastSampled[.sensors] = now
            }
            if due(.battery, now) {
                carried.battery = SelfDiagnostics.shared.measure("电池指标采集") { hardware.battery(at: date) }
                lastSampled[.battery] = now
            }
            if enabled.contains(.battery), now - lastPower >= demand.powerInterval - 0.02 {
                carried.systemPower = SelfDiagnostics.shared.measure("整机功耗采集") { hardware.systemPower() }
                lastPower = now
                powerFresh = true
            }
            var fresh = Set(lastSampled.filter { $0.value == now }.map(\.key))
            if powerFresh { fresh.insert(.battery) }
            if !fresh.isEmpty {
                var sample = currentSample(at: stamp)
                sample.freshMetrics = fresh
                publish(sample)
            }
            sampleProcessesIfDue(at: now, stamp: stamp)
            let delay = nextDelay(at: ProcessInfo.processInfo.systemUptime)
            timer?.schedule(deadline: .now() + delay, leeway: .milliseconds(10))
        }
    }
}
