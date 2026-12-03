import Foundation

enum SamplingRegressionTests {
    static func run() {
        coalescedPublicationsKeepChangesAndEvents()
        independentProcessSamplesKeepOrdinaryRing()
        stoppedSamplerCanBeStoppedOnItsOwnQueue()
        independentProcessSamplesPreserveHistory()
        applicationCacheFollowsDatabaseAndLiveChanges()
    }

    private static func event(_ id: Int64) -> PerfEvent {
        PerfEvent(id: id, ts: Double(id), kind: "cpu", title: "fixture", message: "fixture",
                  value: 90, threshold: 80, processes: [], path: nil, appKey: nil)
    }

    private static func snapshot(at stamp: Double, cpu: Double, memory: Double = 50) -> ProcessSnapshot {
        let row = ProcessRow(pid: 123, start: "fixture", name: "fixture", appPath: nil, appName: nil,
                             cpu: cpu, memory: memory, diskRead: nil, diskWrite: nil, netIn: nil, netOut: nil, gpuMs: nil)
        return ProcessSnapshot(sampledAt: stamp, rows: [row], diskSupported: false, netSupported: false,
                               gpuSupported: false, netReason: "fixture")
    }

    private static func coalescedPublicationsKeepChangesAndEvents() {
        var pending = SamplePublication()
        var first = Sample(t: 1)
        first.freshMetrics = [.cpu]
        first.processes = snapshot(at: 1, cpu: 5)
        first.processesFresh = true
        first.selfUsageFresh = true
        pending.merge(first, statusChanged: true, events: [event(1)])
        var latest = Sample(t: 2)
        latest.freshMetrics = [.mem]
        latest.processes = first.processes
        pending.merge(latest, statusChanged: false, events: [event(2), event(3)])
        precondition(pending.sample?.t == 2)
        precondition(pending.sample?.freshMetrics == [.cpu, .mem])
        precondition(pending.sample?.processesFresh == true && pending.sample?.selfUsageFresh == true)
        precondition(pending.events.map(\.id) == [1, 2, 3] && pending.statusChanged)
        latest.t = 3
        latest.processes = nil
        pending.merge(latest, statusChanged: false, events: [])
        precondition(pending.sample?.processesFresh == false)
        latest.freshMetrics = nil
        pending.merge(latest, statusChanged: false, events: [])
        precondition(pending.sample?.freshMetrics == nil)
    }

    private static func stoppedSamplerCanBeStoppedOnItsOwnQueue() {
        let engine = SamplingEngine()
        let finished = DispatchSemaphore(value: 0)
        engine.queue.async {
            engine.stop()
            finished.signal()
        }
        precondition(finished.wait(timeout: .now() + 2) == .success)
    }

    private static func independentProcessSamplesKeepOrdinaryRing() {
        let engine = SamplingEngine()
        var system = Sample(t: 1)
        system.freshMetrics = [.cpu]
        engine.recordRecentSample(system)
        var processes = Sample(t: 2)
        processes.freshMetrics = []
        processes.processes = snapshot(at: 2, cpu: 5)
        processes.processesFresh = true
        processes.selfUsage = SelfUsage(cpu: 2, memory: 50)
        processes.selfUsageFresh = true
        engine.recordRecentSample(processes)
        precondition(engine.recent().map(\.t) == [1])
        precondition(engine.latest?.t == 2 && engine.latest?.processes?.sampledAt == 2)
        precondition(engine.latest?.selfUsage?.cpu == 2)
        precondition(engine.recentApplications().map(\.sampledAt) == [2])
        // 未标记 freshMetrics 的外部构造样本继续进入普通曲线。
        engine.recordRecentSample(Sample(t: 3))
        precondition(engine.recent().map(\.t) == [1, 3])
    }

    private static func withStore(_ body: (PerfStore) throws -> Void) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("macpulse-sampling-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let store = try PerfStore(directory: directory)
            try body(store)
        } catch { preconditionFailure("Sampling fixture failed: \(error)") }
    }

    private static func independentProcessSamplesPreserveHistory() {
        withStore { store in
            var first = Sample(t: 1_000_020)
            first.cpu = CPUSample(total: 10)
            first.freshMetrics = [.cpu]
            store.ingest(first)
            var processes = Sample(t: first.t + 4)
            processes.cpu = CPUSample(total: 99)
            processes.freshMetrics = []
            processes.processes = snapshot(at: first.t + 3, cpu: 5)
            processes.processesFresh = true
            processes.selfUsage = SelfUsage(cpu: 2, memory: 10)
            processes.selfUsageFresh = true
            store.ingest(processes)
            var second = Sample(t: first.t + 8)
            second.cpu = CPUSample(total: 90)
            second.selfUsage = SelfUsage(cpu: 99, memory: 99)
            second.freshMetrics = [.cpu]
            store.ingest(second)
            let points = store.history(seconds: 60, now: second.t + 1)
            let cpu = points.compactMap { $0.value(.cpuTotal) }
            precondition(cpu.count == 1 && abs(cpu[0] - 730.0 / 9) < 0.001)
            precondition(points.compactMap { $0.peakValue(.cpuTotal) }.max() == 90)
            precondition(points.compactMap { $0.value(.selfCPU) } == [2])
            let applications = store.applicationHistory(appKey: "process:fixture", seconds: 60, now: second.t + 1)
            precondition(applications.count == 1 && applications[0].cpu == 5)
        }
    }

    private static func applicationCacheFollowsDatabaseAndLiveChanges() {
        withStore { store in
            let database = try SQLiteDatabase(path: store.path)
            try database.exec("INSERT INTO app_names(id,key,name,seen) VALUES(1,'process:fixture','fixture',1)")
            store.reloadApplicationNames()
            let minute: Int64 = 1_000_020
            func write(cpu: Double) throws {
                let data = PerfStore.encodeAppMinute([.init(id: 1, cpu: cpu, cpuPeak: cpu, memory: 50, memoryPeak: 50)])!
                try database.prepare("INSERT OR REPLACE INTO app_1m(minute,data) VALUES(?,?)").bind(1, minute).bind(2, data).run()
            }
            try write(cpu: 5)
            let now = Double(minute + 60)
            precondition(store.applicationHistory(appKey: "process:fixture", seconds: 3600, now: now).first?.cpu == 5)
            precondition(store.applicationHistory(appKey: "process:fixture", seconds: 600, now: now).first?.cpu == 5)
            try write(cpu: 9)
            precondition(store.applicationHistory(appKey: "process:fixture", seconds: 600, now: now).first?.cpu == 9)
            var live = Sample(t: Double(minute + 10))
            live.freshMetrics = []
            live.processes = snapshot(at: live.t, cpu: 12)
            live.processesFresh = true
            store.ingest(live)
            precondition(store.applicationHistory(appKey: "process:fixture", seconds: 600, now: now).first?.cpu == 12)
            try database.exec("DELETE FROM app_1m")
            precondition(store.applicationHistory(appKey: "process:fixture", seconds: 600, now: now).first?.cpu == 12)
        }
    }
}
