// 告警状态机：整机 CPU / 温度 / 内存压力 / 可用空间的阈值、持续时间、峰值与冷却期，以及单个应用的持续高占用。
// 场景移植自旧的 Python 记录器的测试（test_performance_history.py、test_application_history.py）：
// 用手工构造的样本序列驱动 evaluate(_:)，存储是临时目录里的 PerfStore。
// 模拟时间从“现在”之前三小时开始：事件按真实时间的保留期查询和清理，过旧的时间会被当场删掉。

import Foundation

/// 一行进程读数。默认值与旧测试里的 “Test Helper” 相同：单个进程不越过 applicationRules() 的任何一条阈值，两个合计才越过。
private func process(_ pid: pid_t = 100, name: String = "Test Helper", app: String? = "/Applications/Test.app", appName: String? = "Test",
                     cpu: Double? = 40, memory: Double = 600e6, diskRead: Double? = 2e6, diskWrite: Double? = 1e6,
                     netIn: Double? = 600_000, netOut: Double? = 500_000) -> ProcessRow {
    ProcessRow(pid: pid, start: "123:0", name: name, appPath: app, appName: appName, cpu: cpu, memory: memory,
               diskRead: diskRead, diskWrite: diskWrite, netIn: netIn, netOut: netOut)
}

/// 没有所属应用、占用很低的进程：只充当整机异常发生时“同时活跃的进程”。
private func bystander(_ pid: pid_t = 123, _ name: String = "Test App", cpu: Double? = 5, memory: Double = 1234) -> ProcessRow {
    ProcessRow(pid: pid, start: "123:0", name: name, appPath: nil, appName: nil, cpu: cpu, memory: memory)
}

/// 整机规则（与旧测试相同）：CPU 80% 持续 4 秒，温度 90°C 持续 4 秒，内存压力持续 4 秒，冷却 1 分钟，不看可用空间。
private func systemRules() -> AlertConfig {
    var config = AlertConfig()
    config.cpuPercent = 80; config.cpuSeconds = 4
    config.temperatureC = 90; config.temperatureSeconds = 4
    config.memoryPressure = 2; config.memorySeconds = 4
    config.cooldownMinutes = 1
    config.freeGB = 0
    config.applicationsEnabled = false      // 这一组只看整机规则
    return config
}

/// 应用规则（与旧测试相同）：整机规则全部关闭；应用 CPU 60%、内存 1 GB、磁盘 5 MB/s、网络 2 MB/s，持续 6 秒，冷却 1 分钟。
private func applicationRules() -> AlertConfig {
    var config = AlertConfig()
    config.cpuPercent = 0; config.memoryPressure = 0; config.temperatureC = 0; config.freeGB = 0
    config.appCPUPercent = 60; config.appMemoryGB = 1; config.appDiskMbps = 5; config.appNetworkMbps = 2
    config.appSeconds = 6
    config.cooldownMinutes = 1
    return config
}

private let testApp = "/Applications/Test.app"

/// 一个告警引擎和它的存储，加上一只可以随意拨动的钟。
private final class Harness {
    let directory: URL
    private(set) var store: PerfStore
    private(set) var engine: AlertEngine
    var now: Double
    var config: AlertConfig { didSet { engine.config = config } }
    /// 与应用内核一样先把样本写进历史，再交给告警。
    var recordsHistory = false

    init(_ directory: URL, _ config: AlertConfig) throws {
        self.directory = directory
        self.config = config
        now = floor(Date().timeIntervalSince1970 / 60) * 60 - 3 * 3600
        store = try PerfStore(directory: directory)
        engine = AlertEngine(store: store)
        engine.config = config
    }

    /// 相当于退出后重新启动：内存里的状态全部丢失，只剩数据库里的事件与告警状态。
    func restart() throws {
        store.close()
        store = try PerfStore(directory: directory)
        engine = AlertEngine(store: store)
        engine.config = config
    }

    /// 把钟拨动 offset 秒后送入一份样本。默认是一切正常的读数；rows 为 nil 表示这份样本不带进程快照。
    @discardableResult
    func feed(_ offset: Double = 0, cpu: Double? = 10, pressure: Int? = 1, temperature: Double? = 40, freeGB: Double? = nil,
              rows: [ProcessRow]? = nil, fresh: Bool = true, sampledAt: Double? = nil) -> [PerfEvent] {
        now += offset
        var sample = Sample(t: now)
        if let cpu = cpu { sample.cpu = CPUSample(total: cpu, user: cpu * 0.7, system: cpu * 0.3) }
        if let pressure = pressure {
            var memory = MemorySample()
            memory.total = 16e9; memory.used = 8e9; memory.pressure = pressure
            sample.memory = memory
        }
        if let temperature = temperature {
            var sensors = SensorSample()
            sensors.cpu = temperature
            sensors.temperatures = [TemperatureReading(name: "CPU", group: "cpu", celsius: temperature)]
            sample.sensors = sensors
        }
        if let freeGB = freeGB {
            var disk = DiskSample()
            disk.total = 500e9; disk.free = freeGB * 1e9
            sample.disk = disk
        }
        if let rows = rows {
            sample.processes = ProcessSnapshot(sampledAt: sampledAt ?? now, rows: rows, diskSupported: true, netSupported: true,
                                               gpuSupported: false, netReason: "")
            sample.processesFresh = fresh
        }
        if recordsHistory { store.ingest(sample) }
        return engine.evaluate(sample)
    }

    /// 数据库里的事件，新的在前。
    func events() -> [PerfEvent] { store.events(seconds: 86_400, now: now + 60) }

    /// 某一项异常是否仍在进行中；从未记录过时为 nil。
    func isActive(_ key: String) -> Bool? { store.alertState(key)?.active }
}

private func pids(_ event: PerfEvent) -> [Int] { event.processes.compactMap { $0["pid"] as? Int } }

func runAlertEngineTests() {
    // MARK: 整机

    test("AlertEngine：CPU 持续超过阈值才记录一次，重启后不重复，冷却期过后可再次记录") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, systemRules())
            let rows = [bystander()]
            expect(h.feed(cpu: 90, rows: rows).isEmpty)
            expect(h.feed(2, cpu: 95, rows: rows).isEmpty, "只持续了 2 秒")
            let fired = h.feed(2, cpu: 99, rows: rows)
            expectEqual(fired.count, 1)
            let event = try require(fired.first)
            expectEqual(event.kind, "cpu")
            expectEqual(event.title, "CPU 持续高负载")
            expectEqual(event.value, 99)
            expectEqual(event.threshold, 80)
            expectEqual(event.ts, h.now)
            for fragment in ["峰值 99.0%", "阈值 80%", "持续至少 4 秒"] { expect(event.message.contains(fragment), event.message) }
            expectEqual(event.processes.compactMap { $0["name"] as? String }, ["Test App"])
            expect(event.appKey == nil && event.path == nil)
            expect(event.note.contains("不能"), "整机事件要说明：同时活跃不等于是原因")
            expectEqual(h.isActive("cpu"), true)

            expect(h.feed(10, cpu: 99, rows: rows).isEmpty, "异常持续期间不重复记录")
            try h.restart()
            expect(h.feed(2, cpu: 99, rows: rows).isEmpty, "重启后从数据库得知这次异常已经记录过")
            expect(h.feed(4, cpu: 99, rows: rows).isEmpty)
            expectEqual(h.events().count, 1)

            // 恢复之后再次异常：还在 1 分钟的冷却期内
            h.feed(2, cpu: 10, rows: rows)
            expectEqual(h.isActive("cpu"), false)
            h.feed(2, cpu: 99, rows: rows)
            expect(h.feed(4, cpu: 99, rows: rows).isEmpty, "冷却期内不重复提醒")
            // 冷却期过后的下一次异常照常记录
            h.feed(60, cpu: 10, rows: rows)
            h.feed(2, cpu: 99, rows: rows)
            let again = h.feed(4, cpu: 99, rows: rows)
            expectEqual(again.count, 1)
            expect((again.first?.id ?? 0) > event.id)
            expectEqual(h.events().count, 2)
        }
    }

    test("AlertEngine：采集间断与重启都重新计时，不算作持续高负载") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, systemRules())
            h.feed(cpu: 95)
            expect(h.feed(60, cpu: 95).isEmpty, "中间睡眠了一分钟：睡眠的时间不能算进持续时间")
            expect(h.feed(2, cpu: 95).isEmpty)
            try h.restart()
            expect(h.feed(1, cpu: 95).isEmpty, "重启后重新计时")
            expect(h.feed(2, cpu: 95).isEmpty)
            expectEqual(h.feed(2, cpu: 95).count, 1)
        }
    }

    test("AlertEngine：未知读数和间断会中断持续计时，但不算恢复") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, systemRules())
            h.feed(cpu: 95)
            h.feed(2, cpu: nil)                          // 这一次没有读到 CPU
            expect(h.feed(2, cpu: 95).isEmpty, "从未知之后重新计时")
            expect(h.feed(2, cpu: 95).isEmpty)
            expectEqual(h.feed(2, cpu: 95).count, 1)

            // 异常进行中读不到数：既不结束这次异常，也不另记一次
            h.feed(2, cpu: nil)
            expectEqual(h.isActive("cpu"), true)
            expect(h.feed(2, cpu: 96).isEmpty)
            h.feed(2, cpu: .nan)                         // 不是有限数的读数同样按未知处理
            expectEqual(h.isActive("cpu"), true)
            expect(h.feed(2, cpu: 96).isEmpty)
            // 间断同理
            expect(h.feed(120, cpu: 97).isEmpty)
            expectEqual(h.isActive("cpu"), true)
            expect(h.feed(4, cpu: 97).isEmpty)
            expectEqual(h.events().count, 1)
            expectEqual(h.events().first?.value, 97, "仍是同一次异常，峰值继续更新")
            // 读到正常值才算恢复
            h.feed(2, cpu: 20)
            expectEqual(h.isActive("cpu"), false)
        }
    }

    test("AlertEngine：读数等于阈值算作超过；持续时间为 0 时立即记录") {
        try withTemporaryDirectory { directory in
            var rules = systemRules()
            rules.cpuSeconds = 0
            let h = try Harness(directory, rules)
            expect(h.feed(cpu: 79.9).isEmpty)
            let fired = h.feed(2, cpu: 80)
            expectEqual(fired.map(\.kind), ["cpu"])
            expect(fired.first?.message.contains("持续至少 0 秒") == true, fired.first?.message ?? "没有事件")
        }
    }

    test("AlertEngine：时间被调回时重新计时") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, systemRules())
            h.feed(cpu: 95)
            h.feed(2, cpu: 95)
            // 时钟被往回拨了 100 秒：之前累计的 2 秒作废，从新的时间起满 4 秒才记录
            expect(h.feed(-100, cpu: 95).isEmpty)
            expect(h.feed(2, cpu: 95).isEmpty)
            let fired = h.feed(2, cpu: 95)
            expectEqual(fired.count, 1)
            expectEqual(fired.first?.ts, h.now - 4)
        }
    }

    test("AlertEngine：事件附带峰值那一刻的进程，重新打开数据库后身份信息完整") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, systemRules())
            let renderer = ProcessRow(pid: 321, start: "123:456", name: "Example Helper (Renderer)", appPath: "/Applications/Example.app",
                                      appName: "Example", cpu: 25.5, memory: 456_789)
            // 峰值出现在满足持续时间之前；到真正记录时，活跃的进程已经换了
            h.feed(cpu: 99, rows: [renderer])
            let event = try require(h.feed(4, cpu: 85, rows: [bystander()]).first)
            func check(_ processes: [[String: Any]], _ label: String) {
                expectEqual(processes.count, 1, label)
                guard let item = processes.first else { return }
                expectEqual(item["pid"] as? Int, 321, label)
                expectEqual(item["name"] as? String, "Example Helper (Renderer)", label)
                expectEqual(item["app_name"] as? String, "Example", label)
                expectEqual(item["app_path"] as? String, "/Applications/Example.app", label)
                expectEqual(item["start"] as? String, "123:456", label)       // 结束进程时靠它确认还是同一个进程
                expectEqual(item["cpu"] as? Double, 25.5, label)
                expectEqual(item["mem"] as? Double, 456_789, label)
            }
            check(event.processes, "刚记录的事件")
            try h.restart()
            let persisted = h.events()
            expectEqual(persisted.count, 1)
            check(persisted.first?.processes ?? [], "重新打开后的事件")
        }
    }

    test("AlertEngine：温度、内存压力与可用空间各自判断，可用空间不需要持续时间") {
        try withTemporaryDirectory { directory in
            var rules = systemRules()
            rules.freeGB = 20
            let h = try Harness(directory, rules)
            let first = h.feed(cpu: 10, pressure: 2, temperature: 95, freeGB: 10)
            expectEqual(first.map(\.kind), ["disk_free"], "空间不足立即记录；温度和内存压力要先持续 4 秒")
            expectEqual(first.first?.value, 10)
            expectEqual(first.first?.threshold, 20)
            expectEqual(first.first?.title, "磁盘空间不足")

            let second = h.feed(4, cpu: 10, pressure: 4, temperature: 95, freeGB: 10)
            expectEqual(Set(second.map(\.kind)), ["temperature", "memory"])
            let memory = second.first { $0.kind == "memory" }
            expectEqual(memory?.value, 4, "内存压力取这段时间里的最高等级")
            expectEqual(memory?.ts, h.now)
            expectEqual(memory?.title, "内存压力持续异常")
            let temperature = second.first { $0.kind == "temperature" }
            expectEqual(temperature?.value, 95)
            expectEqual(temperature?.ts, h.now - 4)
            expect(temperature?.message.contains("峰值 95.0°C，阈值 90°C") == true, temperature?.message ?? "没有事件")

            expect(h.feed(4, cpu: 10, pressure: 4, temperature: 99, freeGB: 10).isEmpty, "更高的读数只更新已有的事件")
            let stored = h.events()
            expectEqual(stored.count, 3)
            expectEqual(stored.first { $0.kind == "temperature" }?.value, 99)
            // 扫描端用同一个键记录空间不足：异常进行中时不会再多出一条
            let duplicate = h.store.recordEvent(key: "disk_free", ts: h.now, now: h.now, cooldown: 60, kind: "disk_free", title: "磁盘空间不足",
                                                message: "扫描时发现空间不足", value: 10, threshold: 20, processes: [], path: nil, appKey: nil,
                                                active: false)
            expect(duplicate == nil)
        }
    }

    test("AlertEngine：可用空间低于阈值即记录，继续减少时更新最低值，恢复后结束") {
        try withTemporaryDirectory { directory in
            var rules = systemRules()
            rules.freeGB = 20
            let h = try Harness(directory, rules)
            expect(h.feed(freeGB: 20).isEmpty, "正好等于阈值不算不足")
            let fired = h.feed(2, freeGB: 15)
            expectEqual(fired.map(\.kind), ["disk_free"])
            expectEqual(fired.first?.value, 15)
            expect(h.feed(2, freeGB: 12).isEmpty)
            expectEqual(h.events().first?.value, 12, "对可用空间来说，“峰值”是最低值")
            expectEqual(h.events().first?.ts, h.now)
            h.feed(2, freeGB: 14)
            expectEqual(h.events().first?.value, 12)
            // 读不到容量不算恢复
            h.feed(2, freeGB: nil)
            expectEqual(h.isActive("disk_free"), true)
            h.feed(2, freeGB: 25)
            expectEqual(h.isActive("disk_free"), false)
            expectEqual(h.events().count, 1)
        }
    }

    test("AlertEngine：总开关关闭后不记录；单项阈值为 0 时关闭该项") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, systemRules())
            h.feed(cpu: 95)
            h.config.enabled = false
            expect(h.feed(4, cpu: 95).isEmpty)
            expect(h.feed(4, cpu: 95, pressure: 4, temperature: 120).isEmpty)
            h.config.enabled = true
            h.config.cpuPercent = 0; h.config.temperatureC = 0; h.config.memoryPressure = 0
            for _ in 0..<3 { expect(h.feed(4, cpu: 100, pressure: 4, temperature: 120).isEmpty) }
            expect(h.events().isEmpty)
            // 重新给出阈值后恢复判断，并从这时起重新计时
            h.config.cpuPercent = 80
            expect(h.feed(4, cpu: 100).isEmpty)
            expectEqual(h.feed(4, cpu: 100).count, 1)
        }
    }

    test("AlertEngine：关闭总开关或把阈值改为 0 会结束进行中的异常，已记录的事件保留") {
        try withTemporaryDirectory { directory in
            var rules = systemRules()
            rules.cooldownMinutes = 0
            let h = try Harness(directory, rules)
            h.feed(cpu: 95)
            expectEqual(h.feed(4, cpu: 95).count, 1)
            expectEqual(h.isActive("cpu"), true)
            h.config.cpuPercent = 0
            h.feed(2, cpu: 95)
            expectEqual(h.isActive("cpu"), false, "这一项关闭后不应再显示为进行中")
            // 重新开启后算新的一次异常（这里冷却期为 0）
            h.config.cpuPercent = 80
            h.feed(2, cpu: 95)
            expectEqual(h.feed(4, cpu: 95).count, 1)
            expectEqual(h.isActive("cpu"), true)
            h.config.enabled = false
            h.feed(2, cpu: 95)
            expectEqual(h.isActive("cpu"), false)
            expectEqual(h.events().count, 2)
        }
    }

    test("AlertEngine：冷却期为 0 时，恢复后的下一次异常照常记录") {
        try withTemporaryDirectory { directory in
            var rules = systemRules()
            rules.cooldownMinutes = 0
            let h = try Harness(directory, rules)
            h.feed(cpu: 95)
            expectEqual(h.feed(4, cpu: 95).count, 1)
            h.feed(2, cpu: 10)
            h.feed(2, cpu: 95)
            expectEqual(h.feed(4, cpu: 95).count, 1)
            expectEqual(h.events().count, 2)
        }
    }

    test("AlertEngine：冷却期内开始的异常不记录；一直持续到冷却期过后，最迟一分钟内补记") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, systemRules())
            h.feed(cpu: 95)
            let first = try require(h.feed(4, cpu: 95).first)             // 冷却期从这里算起，共 60 秒
            let cooledDown = h.now + 60
            h.feed(2, cpu: 10)
            h.feed(2, cpu: 96)
            let resumed = h.now
            var second: PerfEvent?
            while second == nil && h.now < cooledDown + 60 {
                let fired = h.feed(4, cpu: 96)
                if h.now < cooledDown { expect(fired.isEmpty, "冷却期内不应记录（第 \(h.now - first.ts) 秒）") }
                second = fired.first
            }
            // 冷却期内被拒绝之后，引擎隔一段时间才重试，所以不要求恰好在冷却期结束的那一刻
            let event = try require(second, "冷却期过后一分钟内应补记这次仍在持续的异常")
            expect(event.id > first.id)
            expectEqual(event.ts, resumed, "事件的时间仍是这次异常里峰值出现的时间")
            expectEqual(h.events().count, 2)
        }
    }

    test("AlertEngine：持续时间限制在 0–3600 秒之内") {
        try withTemporaryDirectory { directory in
            // 设置文件可以手工编辑：负数按 0 处理，立即记录
            var negative = systemRules()
            negative.cpuSeconds = -30
            let immediate = try Harness(directory.appendingPathComponent("negative"), negative)
            expectEqual(immediate.feed(cpu: 95).count, 1)
            // 过大的值按一小时处理，而不是永远等不到
            var huge = systemRules()
            huge.cpuSeconds = 1e9
            let patient = try Harness(directory.appendingPathComponent("huge"), huge)
            patient.feed(cpu: 95)
            var early = 0
            for _ in 0..<359 { early += patient.feed(10, cpu: 95).count }        // 到第 3590 秒为止
            expectEqual(early, 0)
            let fired = patient.feed(10, cpu: 95)
            expectEqual(fired.count, 1, "持续满 3600 秒时应记录")
            expect(fired.first?.message.contains("持续至少 3600 秒") == true, fired.first?.message ?? "没有事件")
        }
    }

    test("AlertEngine：更高的读数刷新同一事件的时间、数值与进程，不新增事件") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, systemRules())
            h.feed(cpu: 85, rows: [bystander()])
            expectEqual(h.feed(4, cpu: 90, rows: [bystander()]).count, 1)
            let helper = ProcessRow(pid: 321, start: "123:1", name: "Peak Helper", appPath: "/Applications/Peak.app", appName: "Peak App",
                                    cpu: 80, memory: 999)
            expect(h.feed(2, cpu: 99, rows: [helper]).isEmpty)
            let peakTime = h.now
            h.feed(2, cpu: 92, rows: [bystander()])       // 回落的读数不改写已经记下的峰值
            let stored = h.events()
            expectEqual(stored.count, 1)
            let event = try require(stored.first)
            expectEqual(event.ts, peakTime)
            expectEqual(event.value, 99)
            expectEqual(event.processes.first?["app_name"] as? String, "Peak App")
            expect(event.message.contains("峰值 99.0%"), event.message)
        }
    }

    test("AlertEngine：满足持续时间之前出现的峰值也算在这次异常里") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, systemRules())
            let start = h.now
            h.feed(cpu: 99)
            h.feed(2, cpu: 90)
            let event = try require(h.feed(2, cpu: 85).first)
            expectEqual(event.value, 99)
            expectEqual(event.ts, start, "事件的时间是峰值出现的时间，不是满足持续时间的那一刻")
            h.feed(2, cpu: 100)
            expectEqual(h.events().first?.value, 100)
            expectEqual(h.events().count, 1)
        }
    }

    test("AlertEngine：整机事件附带的进程先按相关指标排，再补另一项排行，最多 10 个") {
        try withTemporaryDirectory { directory in
            var rules = systemRules()
            rules.cpuSeconds = 0; rules.memorySeconds = 0
            let h = try Harness(directory, rules)
            // 12 个进程：PID 越大 CPU 越高，内存正好相反
            let rows = (1...12).map { bystander(pid_t($0), "p\($0)", cpu: Double($0), memory: Double(13 - $0) * 1e6) }
            let fired = h.feed(cpu: 95, pressure: 4, rows: rows)
            let cpu = try require(fired.first { $0.kind == "cpu" })
            let memory = try require(fired.first { $0.kind == "memory" })
            expectEqual(pids(cpu), [12, 11, 10, 9, 8, 7, 1, 2, 3, 4])
            expectEqual(pids(memory), [1, 2, 3, 4, 5, 6, 12, 11, 10, 9])
        }
    }

    test("AlertEngine：定期重新读取告警状态，跟上扫描端对空间告警的改动") {
        try withTemporaryDirectory { directory in
            var rules = systemRules()
            rules.freeGB = 20; rules.cooldownMinutes = 0
            let h = try Harness(directory, rules)
            expectEqual(h.feed(freeGB: 10).count, 1)
            // 扫描端（另一个进程）把这次空间告警标成了已结束
            h.store.deactivateAlert("disk_free")
            var later: [PerfEvent] = []
            for _ in 0..<60 where later.isEmpty { later = h.feed(10, freeGB: 10) }       // 最多模拟 10 分钟
            expectEqual(later.map(\.kind), ["disk_free"], "空间仍然不足：得知状态被改之后应重新记录")
            expectEqual(h.events().count, 2)
        }
    }

    test("AlertEngine：读数正常时不产生事件，也不留下告警状态") {
        try withTemporaryDirectory { directory in
            var rules = applicationRules()
            rules.cpuPercent = 90; rules.temperatureC = 90; rules.memoryPressure = 2; rules.freeGB = 20
            let h = try Harness(directory, rules)
            for step in 0..<120 {
                let fired = h.feed(step == 0 ? 0 : 5, cpu: 30, pressure: 1, temperature: 55, freeGB: 200,
                                   rows: step % 2 == 0 ? [process(), bystander()] : nil)
                expect(fired.isEmpty)
            }
            expect(h.events().isEmpty)
            expect(h.store.alertStates(prefix: "").isEmpty, "正常状态下不应往数据库写任何告警状态")
        }
    }

    test("AlertEngine：进程信息只包含有读数的字段，过长的名称截断") {
        let full = ProcessRow(pid: 42, start: "9:8", name: "worker", appPath: "/Applications/A.app", appName: "A", cpu: 12.5, memory: 3e6,
                              diskRead: 100, diskWrite: 200, netIn: 300, netOut: 400, gpuMs: 7)
        let payload = AlertEngine.processPayload(full)
        expectEqual(Set(payload.keys), ["pid", "name", "start", "mem", "app_name", "app_path", "cpu", "disk_read", "disk_write", "net_in", "net_out"])
        expectEqual(payload["pid"] as? Int, 42)
        expectEqual(payload["name"] as? String, "worker")
        expectEqual(payload["start"] as? String, "9:8")
        expectEqual(payload["mem"] as? Double, 3e6)
        expectEqual(payload["cpu"] as? Double, 12.5)
        expectEqual(payload["disk_read"] as? Double, 100)
        expectEqual(payload["disk_write"] as? Double, 200)
        expectEqual(payload["net_in"] as? Double, 300)
        expectEqual(payload["net_out"] as? Double, 400)

        // 没有读数的字段不出现（不是写成 0）：界面据此显示“—”
        let bare = ProcessRow(pid: 7, start: "1:2", name: String(repeating: "长", count: 300), appPath: nil, appName: nil, cpu: nil, memory: 0)
        let minimal = AlertEngine.processPayload(bare)
        expectEqual(Set(minimal.keys), ["pid", "name", "start", "mem"])
        expectEqual((minimal["name"] as? String)?.count, 256)
        // 事件里的进程以 JSON 存进数据库
        expect(JSONSerialization.isValidJSONObject([payload, minimal]))
    }

    // MARK: 应用

    test("AlertEngine：同一应用的多个进程合并判断，四项各记录一次，重启后不重复") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, applicationRules())
            let rows = [process(), process(101)]
            expect(h.feed(rows: rows).isEmpty)
            expect(h.feed(3, rows: rows).isEmpty, "只持续了 3 秒")
            let fired = h.feed(3, rows: rows)
            expectEqual(fired.count, 4)
            expectEqual(Set(fired.map(\.kind)), ["application_cpu", "application_memory", "application_disk", "application_network"])
            for event in fired {
                expectEqual(event.appKey, testApp, event.kind)
                expectEqual(event.path, testApp, event.kind)
                expectEqual(pids(event), [100, 101], event.kind)
                expectEqual(event.note, PerfEvent.applicationNote, event.kind)
            }
            let byKind = Dictionary(fired.map { ($0.kind, $0) }, uniquingKeysWith: { first, _ in first })
            // 两个进程各占 40%、600 MB、3 MB/s、1.1 MB/s：单看都不超，合计都超
            expectClose(byKind["application_cpu"]?.value, 80)
            expectClose(byKind["application_memory"]?.value, 1.2)
            expectClose(byKind["application_disk"]?.value, 6)
            expectClose(byKind["application_network"]?.value, 2.2)
            expectEqual(byKind["application_cpu"]?.threshold, 60)
            expectEqual(byKind["application_cpu"]?.title, "Test CPU持续占用过高")
            expectEqual(byKind["application_memory"]?.message, "Test 内存持续占用过高：峰值 1.2 GB，阈值 1 GB，持续至少 6 秒。")
            expectEqual(byKind["application_disk"]?.title, "Test 磁盘读写持续占用过高")
            expectEqual(byKind["application_network"]?.title, "Test 网络收发持续占用过高")
            expectEqual(h.isActive("application_cpu:" + testApp), true)

            expect(h.feed(3, rows: rows).isEmpty)
            try h.restart()
            expect(h.feed(3, rows: rows).isEmpty, "重启后从数据库得知这些异常已经记录过")
            expectEqual(h.events().count, 4)
        }
    }

    test("AlertEngine：不同应用分别计算，不会合在一起") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, applicationRules())
            let rows = [process(), process(101, app: "/Applications/Other.app", appName: "Other")]
            h.feed(rows: rows)
            expect(h.feed(6, rows: rows).isEmpty)
            expect(h.feed(6, rows: rows).isEmpty)
            expect(h.events().isEmpty)
        }
    }

    test("AlertEngine：应用消失或读数未知会重新计时") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, applicationRules())
            let busy = [process(cpu: 90)]
            h.feed(rows: busy)
            h.feed(3, rows: [])                              // 应用退出了
            expect(h.feed(3, rows: busy).isEmpty, "重新出现后从头计时")
            h.feed(3, rows: [process(cpu: nil)])             // 这一次没有 CPU 读数
            expect(h.feed(3, rows: busy).isEmpty)
            let fired = h.feed(6, rows: busy)
            expectEqual(fired.map(\.kind), ["application_cpu"])
        }
    }

    test("AlertEngine：重复的进程快照不延长持续时间") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, applicationRules())
            let busy = [process(cpu: 90)]
            h.feed(rows: busy)
            let taken = h.now
            // 两次遍历之间的样本带的是同一份快照：无论是否标成新的，都不能再算一次
            expect(h.feed(3, rows: busy, fresh: false, sampledAt: taken).isEmpty)
            expect(h.feed(3, rows: busy, fresh: true, sampledAt: taken).isEmpty)
            expect(h.events().isEmpty)
            expectEqual(h.feed(1, rows: busy).count, 1, "新的快照到来时，已经持续了 7 秒")
        }
    }

    test("AlertEngine：睡眠的时间不算作应用的持续占用") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, applicationRules())
            let busy = [process(cpu: 90)]
            h.feed(rows: busy)
            expect(h.feed(60, rows: busy).isEmpty)
            expect(h.feed(3, rows: busy).isEmpty)
            expectEqual(h.feed(3, rows: busy).count, 1)
        }
    }

    test("AlertEngine：两份进程快照相隔超过遍历间隔的 2.5 倍（至少 15 秒）才算间断") {
        try withTemporaryDirectory { directory in
            let busy = [process(cpu: 90)]
            // 后台每 10 秒遍历一次进程：相隔 20 秒的两份快照仍然连续
            let background = try Harness(directory.appendingPathComponent("background"), applicationRules())
            background.engine.processInterval = 10
            background.feed(rows: busy)
            background.feed(10)                              // 中间的样本没有新的进程快照
            expectEqual(background.feed(10, rows: busy).count, 1)
            // 进程列表可见时每 3 秒遍历一次：20 秒没有快照说明中间断过
            let visible = try Harness(directory.appendingPathComponent("visible"), applicationRules())
            visible.engine.processInterval = 3
            visible.feed(rows: busy)
            visible.feed(10)
            expect(visible.feed(10, rows: busy).isEmpty)
            expectEqual(visible.feed(6, rows: busy).count, 1)
        }
    }

    test("AlertEngine：应用事件记录的是峰值出现的时间，以及那一刻该应用的进程") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, applicationRules())
            let start = h.now
            h.feed(rows: [process(cpu: 95)])
            h.feed(3, rows: [process(cpu: 70)])
            // 满足持续时间时，应用已经多了一个辅助进程，占用也回落了
            let fired = h.feed(3, rows: [process(cpu: 65), process(101, cpu: 3)])
            let event = try require(fired.first)
            expectEqual(fired.count, 1)
            expectEqual(event.value, 95)
            expectEqual(event.ts, start)
            expectEqual(pids(event), [100])
            expectEqual(event.processes.first?["cpu"] as? Double, 95)
            expectEqual(event.message, "Test CPU持续占用过高：峰值 95.0%，阈值 60%，持续至少 6 秒。")
        }
    }

    test("AlertEngine：峰值只更新该应用的事件，冷却期按应用分别计算") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, applicationRules())
            h.feed(rows: [process(cpu: 80)])
            let first = try require(h.feed(6, rows: [process(cpu: 80)]).first)
            h.feed(3, rows: [process(cpu: 95)])
            let updated = try require(h.events().first)
            expectEqual(updated.id, first.id)
            expectEqual(updated.value, 95)
            expectEqual(updated.ts, h.now)
            expectEqual(updated.message, "Test CPU持续占用过高：峰值 95.0%，阈值 60%。")

            h.feed(3, rows: [])                              // 应用退出：这次异常结束
            expectEqual(h.isActive("application_cpu:" + testApp), false)
            h.feed(3, rows: [process(cpu: 90)])
            expect(h.feed(6, rows: [process(cpu: 90)]).isEmpty, "同一个应用还在冷却期内")
            // 另一个应用不受它的冷却期影响
            let other = [process(app: "/Applications/Other.app", appName: "Other", cpu: 90)]
            h.feed(3, rows: other)
            let fired = h.feed(6, rows: other)
            expectEqual(fired.map(\.appKey), ["/Applications/Other.app"])
            expectEqual(h.events().count, 2)
        }
    }

    test("AlertEngine：关闭应用异常监控后不记录，也不影响应用历史；重新开启后重新计时") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, applicationRules())
            h.recordsHistory = true
            let busy = [process(cpu: 90)]
            h.feed(rows: busy)
            h.config.applicationsEnabled = false
            expect(h.feed(6, rows: busy).isEmpty)
            expect(!h.store.applicationHistory(appKey: testApp, seconds: 3600, now: h.now + 60).isEmpty, "应用历史照常记录")
            h.config.applicationsEnabled = true
            expect(h.feed(3, rows: busy).isEmpty, "关闭期间不计入持续时间")
            expectEqual(h.feed(6, rows: busy).count, 1)
        }
    }

    test("AlertEngine：关闭应用异常监控会结束进行中的应用异常，整机异常不受影响") {
        try withTemporaryDirectory { directory in
            var rules = applicationRules()
            rules.cpuPercent = 80; rules.cpuSeconds = 6
            let h = try Harness(directory, rules)
            let busy = [process(cpu: 90)]
            h.feed(cpu: 95, rows: busy)
            let fired = h.feed(6, cpu: 95, rows: busy)
            expectEqual(fired.map(\.kind), ["cpu", "application_cpu"])
            h.config.applicationsEnabled = false
            h.feed(3, cpu: 95, rows: busy)
            expectEqual(h.isActive("application_cpu:" + testApp), false)
            expectEqual(h.isActive("cpu"), true)
        }
    }

    test("AlertEngine：总开关关闭时应用异常同样不记录") {
        try withTemporaryDirectory { directory in
            var rules = applicationRules()
            rules.enabled = false
            let h = try Harness(directory, rules)
            let busy = [process(cpu: 90)]
            h.feed(rows: busy)
            expect(h.feed(6, rows: busy).isEmpty)
            expect(h.feed(6, rows: busy).isEmpty)
            h.config.enabled = true
            expect(h.feed(3, rows: busy).isEmpty, "开启后重新计时")
            expectEqual(h.feed(6, rows: busy).count, 1)
        }
    }

    test("AlertEngine：已关闭的监控项不参与应用异常的判断") {
        try withTemporaryDirectory { directory in
            var rules = applicationRules()
            rules.disabledCards = ["cpu", "disk"]
            let h = try Harness(directory, rules)
            let rows = [process(cpu: 90), process(101, cpu: 90)]
            h.feed(rows: rows)
            let fired = h.feed(6, rows: rows)
            expectEqual(Set(fired.map(\.kind)), ["application_memory", "application_network"])
        }
    }

    test("AlertEngine：关闭监控项会结束它进行中的应用异常，重新开启后重新计时") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, applicationRules())
            let busy = [process(cpu: 90)]
            h.feed(rows: busy)
            expectEqual(h.feed(6, rows: busy).count, 1)
            h.config.disabledCards = ["cpu", "mem", "disk", "net"]
            h.feed(20, rows: busy)
            expectEqual(h.isActive("application_cpu:" + testApp), false)
            h.config.disabledCards = []
            expect(h.feed(60, rows: busy).isEmpty)
            expectEqual(h.feed(6, rows: busy).count, 1)
            expectEqual(h.events().count, 2)
        }
    }

    test("AlertEngine：应用阈值为 0 时关闭该项") {
        try withTemporaryDirectory { directory in
            var rules = applicationRules()
            rules.appCPUPercent = 0; rules.appDiskMbps = 0
            let h = try Harness(directory, rules)
            let rows = [process(cpu: 90), process(101, cpu: 90)]
            h.feed(rows: rows)
            expectEqual(Set(h.feed(6, rows: rows).map(\.kind)), ["application_memory", "application_network"])
        }
    }

    test("AlertEngine：没有应用包的进程按名称归组，事件最多附带 10 个进程") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, applicationRules())
            // 12 个同名的命令行进程，各占 6% CPU：合计 72%，越过 60%
            let rows = (1...12).map { ProcessRow(pid: pid_t(200 + $0), start: "5:\($0)", name: "python3", appPath: nil, appName: nil, cpu: 6, memory: 10e6) }
            h.feed(rows: rows)
            let fired = h.feed(6, rows: rows)
            expectEqual(fired.count, 1)
            let event = try require(fired.first)
            expectEqual(event.kind, "application_cpu")
            expectEqual(event.appKey, "process:python3")
            expect(event.path == nil, "没有应用包就没有可以在访达里显示的位置")
            expectEqual(event.title, "python3 CPU持续占用过高")
            expectClose(event.value, 72)
            expectEqual(pids(event), Array(201...210))
            expectEqual(h.isActive("application_cpu:process:python3"), true)
        }
    }

    test("AlertEngine：同一份样本里整机与应用的异常各自记录") {
        try withTemporaryDirectory { directory in
            var rules = systemRules()
            rules.applicationsEnabled = true
            rules.appCPUPercent = 60; rules.appSeconds = 4
            let h = try Harness(directory, rules)
            let rows = [process(cpu: 70), bystander()]
            h.feed(cpu: 95, rows: rows)
            let fired = h.feed(4, cpu: 95, rows: rows)
            expectEqual(fired.map(\.kind), ["cpu", "application_cpu"])
            guard fired.count == 2 else { return }
            // 整机事件附带当时活跃的全部进程；应用事件只附带这个应用自己的进程
            expectEqual(pids(fired[0]), [100, 123])
            expectEqual(pids(fired[1]), [100])
            expectEqual(fired[0].note, PerfEvent.processNote)
            expectEqual(fired[1].note, PerfEvent.applicationNote)
        }
    }

    test("AlertEngine：时间被大幅调回后，应用异常按新的时间继续判断") {
        try withTemporaryDirectory { directory in
            let h = try Harness(directory, applicationRules())
            h.feed(rows: [process(cpu: 10)])
            h.feed(3, rows: [process(cpu: 10)])
            // 时钟被手动往回拨了一小时。整机规则把它当作一次间断、按新的时间重新计时（见“时间被调回时重新计时”），
            // 性能历史也是如此；应用规则同样应当继续工作，否则在时钟追上之前的一小时里应用异常监控形同关闭。
            let busy = [process(cpu: 90)]
            h.feed(-3600, rows: busy)
            h.feed(3, rows: busy)
            // 曾经的缺陷：调回之后的每一份进程快照都被当成重复快照丢弃，直到时钟追上调回前的时间为止，
            // 应用异常都不再被判断。时间倒退不是重复快照，应按新的时间继续。
            expectEqual(h.feed(3, rows: busy).count, 1)
        }
    }
}
