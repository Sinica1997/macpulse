// 性能历史存储：10 秒与 1 分钟两级汇总、采集间断、应用历史、事件与保留期。
// 用例里的时间都取“现在”附近：落盘时的维护按真实时间清理过期数据，过旧的模拟时间会被当场删掉。

import Foundation

private func sample(_ t: Double, cpu: Double? = nil, memory: Double? = nil, diskFree: Double? = nil,
                    apps: [(key: String, cpu: Double, memory: Double)]? = nil) -> Sample {
    var out = Sample(t: t)
    if let cpu = cpu { out.cpu = CPUSample(total: cpu, user: cpu * 0.7, system: cpu * 0.3) }
    if let memory = memory {
        var m = MemorySample()
        m.total = 16e9; m.used = memory; m.pressure = 1
        out.memory = m
    }
    if let diskFree = diskFree {
        var d = DiskSample()
        d.total = 500e9; d.free = diskFree
        out.disk = d
    }
    if let apps = apps {
        let rows = apps.enumerated().map { index, app in
            ProcessRow(pid: pid_t(100 + index), start: "1:0", name: app.key, appPath: "/Applications/\(app.key).app", appName: app.key,
                       cpu: app.cpu, memory: app.memory)
        }
        out.processes = ProcessSnapshot(sampledAt: t, rows: rows, diskSupported: false, netSupported: false, gpuSupported: false, netReason: "")
        out.processesFresh = true
    }
    return out
}

/// 一个整分钟的起点，距现在约 20 分钟。
private func recentMinute() -> Double { floor(Date().timeIntervalSince1970 / 60) * 60 - 1200 }

func runPerfStoreTests() {
    test("PerfStore：每秒样本汇总成 10 秒一格的均值与峰值") {
        try withTemporaryDirectory { directory in
            let store = try PerfStore(directory: directory)
            let base = recentMinute()
            for second in 0..<30 { store.ingest(sample(base + Double(second), cpu: second < 10 ? 20 : (second < 20 ? 60 : Double(second)))) }
            let points = store.history(seconds: 600, maxPoints: 720, now: base + 30)
            expectEqual(points.count, 3)
            expectClose(points[0].value(.cpuTotal), 20)
            expectClose(points[1].value(.cpuTotal), 60)
            expectClose(points[2].value(.cpuTotal), 24.5)            // 20…29 的均值
            expectClose(points[2].peakValue(.cpuTotal), 29)
            expectClose(points[0].value(.cpuUser), 14)
            expect(points[0].gap, "第一个点之前没有数据，应标为间断")
            expect(!points[1].gap && !points[2].gap)
            expectEqual(points[0].firstT, base)
            expectEqual(points[2].t, base + 30)
            expect(points[0].value(.memUsed) == nil, "没有读数的指标不应出现")
        }
    }

    test("PerfStore：落盘后重新打开仍能读到同样的历史") {
        try withTemporaryDirectory { directory in
            let base = recentMinute()
            do {
                let store = try PerfStore(directory: directory)
                for second in 0..<125 { store.ingest(sample(base + Double(second), cpu: 40, memory: 8e9)) }
                store.close()
            }
            let reopened = try PerfStore(directory: directory)
            let fine = reopened.history(seconds: 600, now: base + 125)
            expectEqual(fine.count, 13)                               // 0…120 秒，每 10 秒一格
            expectClose(fine.last?.value(.cpuTotal), 40)
            expectClose(fine.first?.value(.memUsed), 8e9)
            // 超过 3 小时的范围读 1 分钟一格的表
            let coarse = reopened.history(seconds: 6 * 3600, maxPoints: 5000, now: base + 125)
            expectEqual(coarse.count, 3)
            expectClose(coarse[1].value(.cpuTotal), 40)
        }
    }

    test("PerfStore：采集中断处标为间断，前后不连成一条线") {
        try withTemporaryDirectory { directory in
            let store = try PerfStore(directory: directory)
            let base = recentMinute()
            for second in 0..<20 { store.ingest(sample(base + Double(second), cpu: 10)) }
            for second in 100..<120 { store.ingest(sample(base + Double(second), cpu: 90)) }     // 睡眠了 80 秒
            let points = store.history(seconds: 600, now: base + 120)
            expectEqual(points.count, 4)
            expectEqual(points.map(\.gap), [true, false, true, false])
            expectClose(points[2].value(.cpuTotal), 90)
        }
    }

    test("PerfStore：校时造成的小幅时间倒退不改写已记下的时段") {
        try withTemporaryDirectory { directory in
            let store = try PerfStore(directory: directory)
            let base = recentMinute()
            for second in 0..<25 { store.ingest(sample(base + Double(second), cpu: 30)) }
            for second in 5..<12 { store.ingest(sample(base + Double(second), cpu: 99)) }      // 时钟被往回调了 20 秒
            for second in 26..<40 { store.ingest(sample(base + Double(second), cpu: 30)) }
            let points = store.history(seconds: 600, now: base + 40)
            expectEqual(points.count, 4)
            expectClose(points[0].value(.cpuTotal), 30)
            expectClose(points[1].value(.cpuTotal), 30)
            expectClose(points[0].peakValue(.cpuTotal), 30)
            store.flush(includingCurrent: true)
            expectClose(store.history(seconds: 6 * 3600, maxPoints: 5000, now: base + 40).first?.peakValue(.cpuTotal), 30)
        }
    }

    test("PerfStore：时间被大幅调回后按新的时间继续记录") {
        try withTemporaryDirectory { directory in
            let store = try PerfStore(directory: directory)
            let base = recentMinute()
            for second in 0..<20 { store.ingest(sample(base + 900 + Double(second), cpu: 30, apps: [("Editor", 3, 1e9)])) }
            for second in 0..<20 { store.ingest(sample(base + Double(second), cpu: 70, apps: [("Editor", 7, 1e9)])) }   // 调回 15 分钟
            let points = store.history(seconds: 3600, now: base + 920)
            expect(points.contains { abs(($0.value(.cpuTotal) ?? 0) - 70) < 0.5 }, "调回后的样本应被记录")
            expect(points.contains { abs(($0.value(.cpuTotal) ?? 0) - 30) < 0.5 }, "调回之前已完成的格子应保留")
            let apps = store.applicationHistory(appKey: "/Applications/Editor.app", seconds: 3600, now: base + 920)
            expect(apps.contains { abs(($0.cpu ?? 0) - 7) < 0.1 })
        }
    }

    test("PerfStore：点数上限把相邻的格子合并，峰值取最大") {
        try withTemporaryDirectory { directory in
            let store = try PerfStore(directory: directory)
            let base = recentMinute()
            for second in 0..<600 { store.ingest(sample(base + Double(second), cpu: second == 305 ? 100 : 10)) }
            let full = store.history(seconds: 600, maxPoints: 720, now: base + 600)
            expectEqual(full.count, 60)
            let merged = store.history(seconds: 600, maxPoints: 10, now: base + 600)
            expect(merged.count <= 11 && merged.count >= 10, "得到 \(merged.count) 个点")
            expectClose(merged.compactMap { $0.peakValue(.cpuTotal) }.max(), 100)
            let total = merged.reduce(0.0) { $0 + ($1.value(.cpuTotal) ?? 0) } / Double(merged.count)
            expectClose(total, 10.15, tolerance: 0.05)
        }
    }

    test("PerfStore：可用空间的“峰值”取最小值") {
        try withTemporaryDirectory { directory in
            let store = try PerfStore(directory: directory)
            let base = recentMinute()
            for (offset, free) in [300e9, 280e9, 290e9].enumerated() { store.ingest(sample(base + Double(offset), diskFree: free)) }
            let point = try require(store.history(seconds: 600, now: base + 5).first)
            expectClose(point.peakValue(.diskFree), 280e9)
            expectClose(point.value(.diskFree), 290e9)
        }
    }

    test("PerfStore：应用的 CPU 与内存按分钟汇总，落盘后可按应用查询") {
        try withTemporaryDirectory { directory in
            let base = recentMinute()
            do {
                let store = try PerfStore(directory: directory)
                for step in 0..<40 {                                  // 每 3 秒一次，覆盖两分钟
                    let t = base + Double(step * 3)
                    let heavy = step < 20 ? 10.0 : 50.0
                    store.ingest(sample(t, cpu: 20, apps: [("Editor", heavy, 1e9 + Double(step) * 1e6), ("Idle", 0.1, 5e7)]))
                }
                let live = store.applicationHistory(appKey: "/Applications/Editor.app", seconds: 3600, now: base + 120)
                expectEqual(live.count, 2, "尚未落盘的两分钟也应能查到")
                expectClose(live[0].cpu, 10)
                expectClose(live[1].cpu, 50)
                expectClose(live[1].cpuPeak, 50)
                expectClose(live[1].memoryPeak, 1e9 + 39e6)
                store.close()
            }
            let reopened = try PerfStore(directory: directory)
            let history = reopened.applicationHistory(appKey: "/Applications/Editor.app", seconds: 3600, now: base + 120)
            expectEqual(history.count, 2)
            expectClose(history[0].cpu, 10, tolerance: 0.01)
            expectClose(history[1].cpu, 50, tolerance: 0.01)
            expectClose(history[0].memory, 1e9 + 9.5e6, tolerance: 0.01)
            expect(reopened.applicationHistory(appKey: "/Applications/Missing.app", seconds: 3600, now: base + 120).isEmpty)
            let idle = reopened.applicationHistory(appKey: "/Applications/Idle.app", seconds: 3600, now: base + 120)
            expectClose(idle.first?.memory, 5e7, tolerance: 0.01)
        }
    }

    test("PerfStore：一分钟的应用数据压缩后远小于逐行存储") {
        var entries: [PerfStore.AppMinuteEntry] = []
        for id in 1...300 { entries.append(PerfStore.AppMinuteEntry(id: Int64(id), cpu: 0.1, cpuPeak: 0.4, memory: 5e7 + Double(id), memoryPeak: 6e7)) }
        let data = try require(PerfStore.encodeAppMinute(entries))
        expect(data.count < 300 * 16, "300 个应用占 \(data.count) 字节")
        expect(data.count < 4000, "300 个应用占 \(data.count) 字节")
    }

    test("PerfStore：事件按冷却期与活动状态去重") {
        try withTemporaryDirectory { directory in
            let store = try PerfStore(directory: directory)
            let now = Date().timeIntervalSince1970
            func record(_ at: Double, active: Bool) -> PerfEvent? {
                store.recordEvent(key: "cpu", ts: at, now: at, cooldown: 600, kind: "cpu", title: "CPU 持续偏高", message: "测试",
                                  value: 95, threshold: 90, processes: [["name": "busy", "pid": 7]], path: nil, appKey: nil, active: active)
            }
            let first = try require(record(now - 2000, active: true))
            expect(record(now - 1990, active: true) == nil, "活动中的异常不重复记录")
            store.deactivateAlert("cpu")
            expect(record(now - 1900, active: true) == nil, "冷却期内不重复记录")
            let second = try require(record(now - 1300, active: false), "冷却期过后应再次记录")
            expect(second.id > first.id)
            let events = store.events(seconds: 3600, now: now)
            expectEqual(events.map(\.id), [second.id, first.id])
            expectEqual(events[0].processes.first?["name"] as? String, "busy")
            expectEqual(store.alertState("cpu")?.active, false)
            store.updateEvent(id: second.id, ts: now - 1200, value: 99, message: "更高的峰值", processes: [])
            expectClose(store.events(seconds: 3600, now: now).first?.value, 99)
            expectEqual(store.latestEvent(kind: "cpu", appKey: nil)?.id, second.id)
        }
    }

    test("PerfStore：过期数据按保留期清理，10 秒精度只留 4 小时") {
        try withTemporaryDirectory { directory in
            let store = try PerfStore(directory: directory)
            store.configure(retentionDays: 1, maxGB: 1)
            let now = floor(Date().timeIntervalSince1970 / 60) * 60
            for (age, value) in [(30.0 * 3600, 11.0), (6 * 3600, 22), (600, 33)] {
                for second in 0..<70 { store.ingest(sample(now - age + Double(second), cpu: value)) }
            }
            store.flush(includingCurrent: true)
            store.maintain(now: now)
            let day = store.history(seconds: 86_400, maxPoints: 5000, now: now)
            expect(!day.contains { abs(($0.value(.cpuTotal) ?? 0) - 11) < 0.5 }, "30 小时前的数据应已清理")
            expect(day.contains { abs(($0.value(.cpuTotal) ?? 0) - 22) < 0.5 }, "6 小时前的分钟数据应保留")
            let fine = store.history(seconds: 3 * 3600, maxPoints: 5000, now: now)
            expect(fine.allSatisfy { abs(($0.value(.cpuTotal) ?? 0) - 33) < 0.5 }, "细粒度图表只应包含最近的数据")
            let info = store.storageInfo()
            expectEqual(info.retentionDays, 1)
            expect(info.bytes > 0 && info.bytes < 400_000, "数据库占 \(info.bytes) 字节")
        }
    }

    test("PerfStore：清除历史后内存中的状态一并重置") {
        try withTemporaryDirectory { directory in
            let store = try PerfStore(directory: directory)
            let base = recentMinute()
            for step in 0..<30 { store.ingest(sample(base + Double(step * 3), cpu: 50, apps: [("Editor", 5, 1e9)])) }
            _ = store.recordEvent(key: "cpu", ts: base, now: base, cooldown: 0, kind: "cpu", title: "t", message: "m", value: 1, threshold: 1,
                                  processes: [], path: nil, appKey: nil, active: false)
            try store.clear()
            expect(store.history(seconds: 3600, now: base + 100).isEmpty)
            expect(store.applicationHistory(appKey: "/Applications/Editor.app", seconds: 3600, now: base + 100).isEmpty)
            expect(store.events(seconds: 3600, now: base + 100).isEmpty)
            // 清除后继续记录不受影响，应用名称重新登记
            for step in 0..<25 { store.ingest(sample(base + 200 + Double(step * 3), cpu: 70, apps: [("Editor", 9, 2e9)])) }
            store.flush(includingCurrent: true)
            expectClose(store.history(seconds: 3600, now: base + 300).last?.value(.cpuTotal), 70)
            expectClose(store.applicationHistory(appKey: "/Applications/Editor.app", seconds: 3600, now: base + 300).last?.cpu, 9, tolerance: 0.01)
        }
    }

    test("PerfStore：一小时的记录只占几百 KB") {
        try withTemporaryDirectory { directory in
            let store = try PerfStore(directory: directory)
            let base = floor(Date().timeIntervalSince1970 / 60) * 60 - 3700
            var apps: [(key: String, cpu: Double, memory: Double)] = []
            for index in 0..<120 { apps.append(("App\(index)", Double(index % 7), 1e8 + Double(index) * 1e6)) }
            for second in stride(from: 0, to: 3600, by: 2) {
                var s = sample(base + Double(second), cpu: Double(second % 50), memory: 9e9, diskFree: 300e9,
                               apps: second % 6 == 0 ? apps : nil)
                s.network = NetworkSample(interface: "en0", ip: "", rx: 1000, tx: 500, rxTotal: 0, txTotal: 0)
                store.ingest(s)
            }
            store.close()
            let size = (try FileManager.default.attributesOfItem(atPath: store.path)[.size] as? NSNumber)?.intValue ?? 0
            let wal = (try? FileManager.default.attributesOfItem(atPath: store.path + "-wal")[.size] as? NSNumber)?.intValue ?? 0
            expect(size + wal < 1_500_000, "一小时写入 \(size + wal) 字节")
            expectEqual(store.history(seconds: 3600, maxPoints: 5000, now: base + 3600).count, 360)
        }
    }
}
