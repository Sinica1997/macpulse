// 采样调度：采样需求的比较、最近样本的环形缓冲，以及对真实定时采样的一次简短冒烟测试。
// 冒烟测试只开启 CPU 与内存（读取系统统计信息，不启动任何子进程、不遍历进程），整个文件约两秒。

import Foundation

/// 回调发生在采样队列上，断言在主线程上：中间用锁隔开。
private final class SampleLog {
    private var samples: [Sample] = []
    private var demands: [SamplingDemand] = []
    private let lock = NSLock()
    private let arrived = DispatchSemaphore(value: 0)

    func append(_ sample: Sample, _ demand: SamplingDemand) {
        lock.lock()
        samples.append(sample)
        demands.append(demand)
        lock.unlock()
        arrived.signal()
    }

    var all: [Sample] { lock.lock(); defer { lock.unlock() }; return samples }
    var count: Int { all.count }
    var lastDemand: SamplingDemand? { lock.lock(); defer { lock.unlock() }; return demands.last }

    /// 等到至少有 count 份样本；超时返回 false。
    func wait(for count: Int, timeout: Double) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while self.count < count {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return false }
            _ = arrived.wait(timeout: .now() + remaining)
        }
        return true
    }
}

func runSamplingEngineTests() {
    test("SamplingDemand：默认值，以及任何一项不同都算变化") {
        let demand = SamplingDemand()
        expectEqual(demand.enabled, Set(Metric.allCases))
        expect(demand.fast.isEmpty)
        expectEqual(demand.interval, 2)
        expectEqual(demand.slowInterval, 10)
        expectEqual(demand.hardwareInterval, 10)
        expect(demand.processInterval == nil && demand.processNetworkInterval == nil && !demand.processGPU)
        expectEqual(demand, SamplingDemand())

        // 采样引擎靠相等性判断要不要重新安排定时器：漏比任何一项，对应的设置变化就不会生效
        let changes: [(String, (inout SamplingDemand) -> Void)] = [
            ("enabled", { $0.enabled = [.cpu] }), ("fast", { $0.fast = [.cpu] }), ("interval", { $0.interval = 1 }),
            ("slowInterval", { $0.slowInterval = 30 }), ("processInterval", { $0.processInterval = 10 }),
            ("processNetworkInterval", { $0.processNetworkInterval = 30 }), ("processGPU", { $0.processGPU = true }),
            ("hardwareInterval", { $0.hardwareInterval = 5 }),
        ]
        for (label, change) in changes {
            var other = SamplingDemand()
            change(&other)
            expect(other != demand, label)
        }
        // 集合的相等与加入的顺序无关
        var first = SamplingDemand(), second = SamplingDemand()
        first.fast = [.cpu, .mem, .net]
        second.fast = [.net, .cpu]
        second.fast.insert(.mem)
        expectEqual(first, second)
    }

    test("SamplingEngine：启动之前没有样本，停止可以随时调用") {
        let engine = SamplingEngine()
        expect(engine.latest == nil)
        expect(engine.recent().isEmpty)
        expectEqual(SamplingEngine.ringCapacity, 240)
        engine.stop()
        engine.stop()
        expect(engine.latest == nil)
    }

    test("SamplingEngine：最近的样本保存在固定长度的环形缓冲里，不带进程列表") {
        let engine = SamplingEngine()
        let log = SampleLog()
        engine.onSample = { sample, demand in log.append(sample, demand) }
        var demand = SamplingDemand()
        demand.enabled = [.mem]
        demand.fast = [.mem]
        demand.interval = 0.5
        engine.start(demand)
        defer { engine.stop() }
        expect(log.wait(for: 1, timeout: 5), "启动后应很快收到第一份样本")
        // 请求刷新进程时会立刻再采一次：用它把缓冲填满，不必真的等上几分钟
        let extra = SamplingEngine.ringCapacity + 20
        for _ in 0..<extra { engine.refreshProcessesSoon() }
        engine.stop()                                         // 排在所有刷新请求之后；此后不再有新的样本
        let delivered = log.all
        expect(delivered.count > extra, "每次请求都应产生一份样本，共 \(delivered.count) 份")

        let recent = engine.recent()
        expectEqual(recent.count, SamplingEngine.ringCapacity, "只保留最近的 240 份")
        expectEqual(recent.map(\.t), delivered.suffix(SamplingEngine.ringCapacity).map(\.t), "保留的是最后那些，顺序不变")
        expectEqual(engine.recent(10).map(\.t), recent.suffix(10).map(\.t))
        expectEqual(engine.recent(100_000).count, SamplingEngine.ringCapacity)
        expectEqual(engine.latest?.t, delivered.last?.t)
        expect(recent.allSatisfy { $0.processes == nil }, "小图用的样本不带进程列表")
        expect(recent.allSatisfy { ($0.memory?.total ?? 0) > 0 && $0.cpu == nil && $0.disk == nil && $0.network == nil },
               "只有开启的项目有读数")
    }

    test("SamplingEngine：启动后按需求送出样本，需求变快时立即补采，停止或不再需要时不再回调") {
        let engine = SamplingEngine()
        let switched = SamplingEngine()                       // 运行中被关掉全部监控项的引擎
        let idle = SamplingEngine()                           // 从一开始就什么都不监控的引擎：全程不应有任何样本
        let log = SampleLog(), switchedLog = SampleLog(), idleLog = SampleLog()
        engine.onSample = { sample, demand in log.append(sample, demand) }
        switched.onSample = { sample, demand in switchedLog.append(sample, demand) }
        idle.onSample = { sample, demand in idleLog.append(sample, demand) }

        var slow = SamplingDemand()
        slow.enabled = [.cpu, .mem]
        slow.fast = [.mem]
        slow.interval = 5
        var fast = slow
        fast.fast = [.cpu, .mem]
        fast.interval = 0.5
        var nothing = SamplingDemand()
        nothing.enabled = []

        let started = Date().timeIntervalSince1970
        engine.start(slow)
        switched.start(fast)
        idle.start(nothing)
        defer { engine.stop(); switched.stop(); idle.stop() }
        expect(log.wait(for: 1, timeout: 5), "启动后应立即采样一次")
        expectEqual(log.lastDemand, slow)

        // 界面打开：间隔从 5 秒变成 0.5 秒。下一份样本应马上到，而不是等原来的 5 秒周期走完
        let updated = Date()
        engine.update(fast)
        let prompt = log.wait(for: 2, timeout: 3)
        expect(prompt, "需求变快后 \(String(format: "%.2f", Date().timeIntervalSince(updated))) 秒仍没有新的样本")
        expect(log.wait(for: 3, timeout: 3), "之后应按 0.5 秒的间隔继续采样")
        engine.stop()
        let samples = log.all
        expectEqual(log.lastDemand, fast, "回调里带的是当前生效的需求")
        // 设置里关掉了全部监控项：定时器随之取消
        expect(switchedLog.wait(for: 1, timeout: 3))
        switched.update(nothing)
        switched.queue.sync {}                                // 等这次更新在采样队列上生效
        let switchedCount = switchedLog.count

        if let first = samples.first {
            expect(first.t >= started - 0.01 && first.t <= started + 6, "样本的时间应是采样时刻")
            expect((first.memory?.total ?? 0) > 0 && (first.memory?.used ?? 0) > 0)
            expect(first.cpu == nil, "CPU 占用是两次读数之差：第一份样本只建立基线")
            expect(first.network == nil && first.disk == nil && first.gpu == nil && first.sensors == nil && first.battery == nil,
                   "没有开启的项目不采")
            expect(first.volumes.isEmpty)
            expect(first.processes == nil && !first.processesFresh, "需求里没有进程遍历")
            expect((first.selfUsage?.memory ?? 0) > 0, "不遍历进程时仍给出本程序自己的占用")
        }
        if samples.count >= 2 {
            expect(samples[1].t > samples[0].t)
            let total = samples[1].cpu?.total ?? -1
            expect(total >= 0 && total <= 100, "第二份样本应有 CPU 读数，得到 \(total)")
        }
        expectEqual(engine.latest?.t, samples.last?.t)
        expectEqual(engine.recent().map(\.t), samples.map(\.t))

        Thread.sleep(forTimeInterval: 0.7)                    // 超过一个采样间隔
        expectEqual(log.count, samples.count, "停止后不应再有回调")
        expectEqual(switchedLog.count, switchedCount, "没有任何监控项之后不应再采样")
        expectEqual(idleLog.count, 0, "没有开启任何监控项、也不遍历进程时不采样")
        expect(idle.latest == nil)
    }
}
