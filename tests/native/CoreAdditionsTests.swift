// 内核后续修正的用例：关闭的监控项不进入应用历史与事件、后台不为已关闭的规则运行 nettop、清除历史后的状态重置。

import Foundation

private func row(_ name: String, cpu: Double?, memory: Double, pid: pid_t = 100) -> ProcessRow {
    ProcessRow(pid: pid, start: "1:0", name: name, appPath: "/Applications/\(name).app", appName: name, cpu: cpu, memory: memory,
               diskRead: 10, diskWrite: 20, netIn: 30, netOut: 40)
}

private func sample(_ t: Double, rows: [ProcessRow]) -> Sample {
    var out = Sample(t: t)
    out.cpu = CPUSample(total: 10, user: 7, system: 3)
    out.processes = ProcessSnapshot(sampledAt: t, rows: rows, diskSupported: true, netSupported: true, gpuSupported: false, netReason: "")
    out.processesFresh = true
    return out
}

func runCoreAdditionsTests() {
    test("PerfStore：关闭 CPU 或内存监控后，对应的应用读数不进入历史") {
        try withTemporaryDirectory { directory in
            let store = try PerfStore(directory: directory)
            let base = floor(Date().timeIntervalSince1970 / 60) * 60 - 1200
            store.setApplicationMetrics(cpu: false, memory: true)
            for step in 0..<20 { store.ingest(sample(base + Double(step * 3), rows: [row("Editor", cpu: 40, memory: 2e9)])) }
            store.setApplicationMetrics(cpu: true, memory: false)
            for step in 20..<40 { store.ingest(sample(base + Double(step * 3), rows: [row("Editor", cpu: 40, memory: 2e9)])) }
            store.flush(includingCurrent: true)
            let history = store.applicationHistory(appKey: "/Applications/Editor.app", seconds: 3600, now: base + 120)
            expectEqual(history.count, 2)
            expect(history[0].cpu == nil, "关闭 CPU 监控的那一分钟不应有 CPU 读数")
            expectClose(history[0].memory, 2e9, tolerance: 0.01)
            expectClose(history[1].cpu, 40, tolerance: 0.01)
            expect(history[1].memory == nil, "关闭内存监控的那一分钟不应有内存读数")
        }
    }

    test("AlertEngine：事件里的进程读数不含已关闭的监控项和非有限数") {
        let full = AlertEngine.processPayload(row("Editor", cpu: 12.5, memory: 3e9))
        expectEqual(full["cpu"] as? Double, 12.5)
        expectEqual(full["mem"] as? Double, 3e9)
        expectEqual(full["net_out"] as? Double, 40)
        let limited = AlertEngine.processPayload(row("Editor", cpu: 12.5, memory: 3e9), disabled: ["cpu", "net"])
        expect(limited["cpu"] == nil && limited["net_in"] == nil && limited["net_out"] == nil)
        expectEqual(limited["mem"] as? Double, 3e9)
        expectEqual(limited["disk_read"] as? Double, 10)
        expectEqual(limited["app_name"] as? String, "Editor")
        // NaN 进 JSON 编码会抛出无法捕获的异常，必须在这里滤掉
        let broken = AlertEngine.processPayload(row("Editor", cpu: .nan, memory: .infinity))
        expect(broken["cpu"] == nil && broken["mem"] == nil)
        expect(JSONSerialization.isValidJSONObject([broken]))
    }

    test("AlertEngine：清除历史后丢掉内存里的告警状态，同一异常可以重新记录") {
        try withTemporaryDirectory { directory in
            let store = try PerfStore(directory: directory)
            let engine = AlertEngine(store: store)
            var config = AlertConfig()
            config.cpuPercent = 50
            config.cpuSeconds = 4
            config.cooldownMinutes = 0
            engine.config = config
            let base = Date().timeIntervalSince1970 - 600
            func feed(_ offset: Double) -> [PerfEvent] {
                var s = Sample(t: base + offset)
                s.cpu = CPUSample(total: 95, user: 60, system: 35)
                return engine.evaluate(s)
            }
            var recorded = 0
            for step in 0..<6 { recorded += feed(Double(step * 2)).count }
            expectEqual(recorded, 1)
            expectEqual(store.alertState("cpu")?.active, true)
            for step in 6..<12 { recorded += feed(Double(step * 2)).count }
            expectEqual(recorded, 1, "持续的同一次异常不重复记录")
            try store.clear()
            engine.reset()
            expect(store.events(seconds: 3600).isEmpty)
            for step in 12..<18 { recorded += feed(Double(step * 2)).count }
            expectEqual(recorded, 2, "历史清除后，仍在持续的异常重新记录一次")
        }
    }

    test("MonitorPreferences：应用网络规则关闭时，后台不再为它定期读取进程网络流量") {
        func demand(_ config: [String: Any], lists: Bool = false, network: Bool = false) -> SamplingDemand {
            MonitorPreferences(config).samplingDemand(liveMetrics: lists, processLists: lists, networkProcesses: network, gpuProcesses: false)
        }
        expectEqual(demand([:]).processNetworkInterval, 30, "默认阈值 10 MB/s：规则开启")
        expect(demand(["alert_app_network_mbps": 0]).processNetworkInterval == nil)
        expectEqual(demand(["alert_app_network_mbps": 0]).processInterval, 10, "其他应用规则仍需要进程快照")
        expect(demand(["alert_app_network_mbps": 0], lists: true).processNetworkInterval == nil)
        expectEqual(demand(["alert_app_network_mbps": 0], lists: true, network: true).processNetworkInterval, 3, "用户展开了网络流量列表")
        expect(demand(["app_alerts_enabled": false]).processNetworkInterval == nil)
    }

    test("MonitorPreferences：菜单栏上没有要刷新的项目时，后台不按刷新间隔空转") {
        func interval(_ config: [String: Any]) -> Double {
            MonitorPreferences(config).samplingDemand(liveMetrics: false, processLists: false, networkProcesses: false, gpuProcesses: false).interval
        }
        expectEqual(interval([:]), 2)
        expectEqual(interval(["menubar_refresh_seconds": 5]), 5)
        expectEqual(interval(["menubar_visible": false]), 10)
        expectEqual(interval(["menubar_off": ["cpu", "mem", "net", "gpu", "sensors", "battery"]]), 10, "只剩磁盘：菜单栏上只显示用量，不需要快速刷新")
        expectEqual(interval(["menubar_off": Metric.allCases.map(\.rawValue)]), 10)
    }

    test("SamplingEngine：清除历史后近期样本一并丢弃") {
        let engine = SamplingEngine()
        var demand = SamplingDemand()
        demand.enabled = [.cpu]
        demand.fast = [.cpu]
        demand.interval = 0.5
        engine.start(demand)
        let deadline = Date().addingTimeInterval(3)
        while engine.recent().isEmpty && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        engine.stop()
        expect(!engine.recent().isEmpty, "应已采到样本")
        engine.clearRecent()
        expect(engine.recent().isEmpty)
    }
}
