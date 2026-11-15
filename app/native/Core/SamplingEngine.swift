// 采样调度：一个定时器、一条串行队列，按“谁在看”决定采多快、采哪些。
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
    /// 传感器与电池的读取间隔。
    var hardwareInterval = 10.0
}

final class SamplingEngine {
    let queue = DispatchQueue(label: "local.macpulse.sampler", qos: .utility)
    let system = SystemProbe()
    private let hardware = HardwareProbe()
    private let processes = ProcessProbe()
    private var timer: DispatchSourceTimer?
    private var demand = SamplingDemand()
    private var lastSampled: [Metric: Double] = [:]
    private var lastProcessWalk = 0.0, lastProcessNetwork = 0.0, lastSelfUsage = 0.0
    private var lastSnapshot: ProcessSnapshot?
    private var lastSelf: SelfUsage?
    private var carried = Sample(t: 0)          // 慢速项目两次读取之间沿用上一次的值
    private var ring: [Sample] = []
    private let ringLock = NSLock()
    private var latestSample: Sample?
    static let ringCapacity = 240

    /// 在采样队列上调用；记录器和告警在这里消费样本。
    var onSample: ((Sample, SamplingDemand) -> Void)?

    var machine: MachineInfo { system.machine }

    func start(_ demand: SamplingDemand) {
        queue.async { [self] in
            self.demand = demand
            reschedule(immediately: true)
        }
    }

    func update(_ demand: SamplingDemand) {
        queue.async { [self] in
            guard demand != self.demand else { return }
            let faster = demand.interval < self.demand.interval || demand.fast != self.demand.fast
                || (demand.processInterval ?? .infinity) < (self.demand.processInterval ?? .infinity)
            self.demand = demand
            // 界面刚打开时立即采一次，不等到下一个周期
            reschedule(immediately: faster)
        }
    }

    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
    }

    /// 请求尽快重新遍历进程（例如结束进程之后）。
    func refreshProcessesSoon() {
        queue.async { [self] in
            lastProcessWalk = 0
            tick()
        }
    }

    var latest: Sample? {
        ringLock.lock(); defer { ringLock.unlock() }
        return latestSample
    }

    /// 最近的样本（不含进程列表），用于面板和页面的小图。
    func recent(_ count: Int = SamplingEngine.ringCapacity) -> [Sample] {
        ringLock.lock(); defer { ringLock.unlock() }
        return Array(ring.suffix(count))
    }

    private func reschedule(immediately: Bool) {
        timer?.cancel()
        guard !demand.enabled.isEmpty || demand.processInterval != nil else { timer = nil; return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        let interval = max(0.5, demand.interval)
        t.schedule(deadline: .now() + (immediately ? 0.05 : interval), repeating: interval,
                   leeway: .milliseconds(Int(interval * 100)))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func due(_ metric: Metric, _ now: Double) -> Bool {
        guard demand.enabled.contains(metric) else { return false }
        if demand.fast.contains(metric) { return true }
        return now - (lastSampled[metric] ?? 0) >= demand.slowInterval - 0.25
    }

    private func tick() {
        autoreleasepool {
            let date = Date(), now = date.timeIntervalSince1970
            var sample = Sample(t: now)
            let enabled = demand.enabled

            if due(.cpu, now) { carried.cpu = system.cpu(); lastSampled[.cpu] = now }
            if due(.mem, now) { carried.memory = system.memory(); lastSampled[.mem] = now }
            if due(.net, now) { carried.network = system.network(at: now); lastSampled[.net] = now }
            if due(.disk, now) {
                let (disk, volumes) = system.disk(at: now, withIO: true)
                carried.disk = disk; carried.volumes = volumes
                lastSampled[.disk] = now
            }
            if due(.gpu, now) { carried.gpu = system.gpu(); lastSampled[.gpu] = now }
            // 硬件读数变化慢：界面可见时也不必每秒读取
            if enabled.contains(.sensors), now - (lastSampled[.sensors] ?? 0) >= demand.hardwareInterval - 0.25 {
                carried.sensors = hardware.sensors(at: date); lastSampled[.sensors] = now
            }
            if enabled.contains(.battery), now - (lastSampled[.battery] ?? 0) >= demand.hardwareInterval - 0.25 {
                carried.battery = hardware.battery(at: date); lastSampled[.battery] = now
            }
            sample.cpu = enabled.contains(.cpu) ? carried.cpu : nil
            sample.memory = enabled.contains(.mem) ? carried.memory : nil
            sample.network = enabled.contains(.net) ? carried.network : nil
            sample.disk = enabled.contains(.disk) ? carried.disk : nil
            sample.volumes = enabled.contains(.disk) ? carried.volumes : []
            sample.gpu = enabled.contains(.gpu) ? carried.gpu : nil
            sample.sensors = enabled.contains(.sensors) ? carried.sensors : nil
            sample.battery = enabled.contains(.battery) ? carried.battery : nil

            if let every = demand.processInterval, now - lastProcessWalk >= every - 0.25 {
                var options = ProcessWalkOptions()
                options.disk = enabled.contains(.disk)
                options.gpu = demand.processGPU && enabled.contains(.gpu)
                if let networkEvery = demand.processNetworkInterval, enabled.contains(.net),
                   now - lastProcessNetwork >= networkEvery - 0.25 {
                    options.network = true
                    lastProcessNetwork = now
                }
                let (snapshot, usage) = processes.walk(now: now, options: options)
                lastSnapshot = snapshot
                lastSelf = usage
                lastProcessWalk = now
                lastSelfUsage = now
                sample.processesFresh = true
            } else if demand.processInterval == nil, now - lastSelfUsage >= 10 - 0.25 {
                lastSelf = processes.selfUsage()
                lastSelfUsage = now
                lastSnapshot = nil
            }
            sample.processes = lastSnapshot
            sample.selfUsage = lastSelf

            var compact = sample
            compact.processes = nil
            ringLock.lock()
            ring.append(compact)
            if ring.count > SamplingEngine.ringCapacity { ring.removeFirst(ring.count - SamplingEngine.ringCapacity) }
            latestSample = sample
            ringLock.unlock()
            onSample?(sample, demand)
        }
    }
}
