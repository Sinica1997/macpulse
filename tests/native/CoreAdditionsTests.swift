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

    test("PerfStore：超过容量上限时先回收空间，仍超限则从最旧的记录删起") {
        try withTemporaryDirectory { directory in
            let store = try PerfStore(directory: directory)
            store.configure(retentionDays: 7, maxGB: 0.000_001)         // 低于下限的写法按 10 MB 处理
            let now = floor(Date().timeIntervalSince1970)
            // 每条事件约 14 KB，1400 条约 20 MB：清理到上限以内后剩下的不到 1000 条，一次查询就能看全
            let filler = (0..<10).map { index -> [String: Any] in ["pid": index, "name": String(repeating: "进程名称", count: 120) + "\(index)"] }
            let total = 1400
            for index in 0..<total {
                _ = store.recordEvent(key: "fixture:\(index)", ts: now - Double(total - index), now: now, cooldown: 0, kind: "cpu",
                                      title: "事件 \(index)", message: "m", value: 1, threshold: 1, processes: filler, path: nil, appKey: nil,
                                      active: false)
            }
            let before = store.storageInfo()
            expectEqual(before.limitBytes, 10_000_000)
            expect(before.bytes > before.limitBytes, "夹具应超过上限，实际 \(before.bytes) 字节")
            store.maintain(now: now)
            let after = store.storageInfo()
            expect(after.bytes <= after.limitBytes, "清理后仍占 \(after.bytes) 字节")
            let kept = store.events(seconds: 86_400, limit: 1000, now: now)
            expect(!kept.isEmpty && kept.count < 1000, "应删除了一部分记录，剩余 \(kept.count) 条")
            expectEqual(kept.first?.title, "事件 \(total - 1)", "最新的记录保留")
            expectEqual(kept.last?.title, "事件 \(total - kept.count)", "删除的是最旧的一段，留下的记录连续")
            // 清理之后继续记录不受影响
            let next = store.recordEvent(key: "fixture:next", ts: now, now: now, cooldown: 0, kind: "cpu", title: "之后", message: "m", value: 1,
                                         threshold: 1, processes: [], path: nil, appKey: nil, active: false)
            expect(next != nil)
            expectEqual(store.events(seconds: 86_400, limit: 1, now: now).first?.title, "之后")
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

    test("MonitorPreferences：面板打开时每秒刷新读数，进程只为展开的模块遍历") {
        let preferences = MonitorPreferences([:])
        func demand(_ modules: Set<String>, open: Bool = true) -> SamplingDemand {
            preferences.samplingDemand(for: Attention(panelOpen: open, panelModules: modules))
        }
        let background = demand([], open: false)
        // 没有展开任何模块：读数每秒刷新，进程仍按后台的节奏（告警需要），不为面板加快
        let collapsed = demand([])
        expectEqual(collapsed.interval, 1)
        expectEqual(collapsed.fast, collapsed.enabled)
        expectEqual(collapsed.processInterval, background.processInterval)
        expectEqual(collapsed.processNetworkInterval, background.processNetworkInterval)
        expect(!collapsed.processGPU)
        // 只展开“自身占用”或温度、电池：它们不显示进程列表
        for module in ["self", "sensors", "battery"] {
            expectEqual(demand([module]).processInterval, background.processInterval, module)
        }
        // 展开带进程列表的模块：每 3 秒遍历；网络流量与 GPU 时间只在对应模块展开时读取
        for module in ["cpu", "mem", "disk"] {
            let lists = demand([module])
            expectEqual(lists.processInterval, 3, module)
            expectEqual(lists.processNetworkInterval, background.processNetworkInterval, module)
            expect(!lists.processGPU, module)
        }
        expectEqual(demand(["net"]).processInterval, 3)
        expectEqual(demand(["net"]).processNetworkInterval, 3)
        expectEqual(demand(["gpu"]).processInterval, 3)
        expect(demand(["gpu"]).processGPU)
        // 面板关着时，记住的展开状态不起作用
        expectEqual(demand(["cpu", "net", "gpu"], open: false), background)
        // 主窗口的进程列表与面板互不影响
        let page = preferences.samplingDemand(for: Attention(panelOpen: true, panelModules: [], livePage: true, processLists: true, networkProcesses: true))
        expectEqual(page.processInterval, 3)
        expectEqual(page.processNetworkInterval, 3)
        // 关闭了所有告警、面板里也没有展开模块：完全不遍历进程
        let quiet = MonitorPreferences(["alerts_enabled": false, "app_alerts_enabled": false])
        expect(quiet.samplingDemand(for: Attention(panelOpen: true)).processInterval == nil)
        expectEqual(quiet.samplingDemand(for: Attention(panelOpen: true, panelModules: ["mem"])).processInterval, 3)
    }

    test("Handover：只有轻量模式、用过主窗口且窗口已关闭时才把工作交给新进程") {
        var ready = Handover.State(bundled: true, enabled: true, lightweight: true, windowUsed: true)
        expectEqual(Handover.decide(ready), .go)
        // 不需要或不应该交接
        for change: (inout Handover.State) -> Void in [{ $0.bundled = false }, { $0.enabled = false }, { $0.lightweight = false },
                                                        { $0.windowUsed = false }, { $0.windowOpen = true }] {
            var state = ready
            change(&state)
            expectEqual(Handover.decide(state), .no)
        }
        // 暂时不行：面板开着，或有扫描、维护、AI 分析在进行
        ready.panelOpen = true
        expectEqual(Handover.decide(ready), .wait)
        ready.panelOpen = false
        ready.busy = true
        expectEqual(Handover.decide(ready), .wait)
        // 窗口又打开了：即使同时在忙，也不是“稍后再试”，而是等下一次关闭
        ready.windowOpen = true
        expectEqual(Handover.decide(ready), .no)
        expectEqual(Handover.decide(Handover.State()), .no, "默认状态不交接")

        // 只用过菜单栏面板：多出的内存超过门槛才交接
        var panel = Handover.State(bundled: true, enabled: true, lightweight: true, windowUsed: false)
        panel.excessMB = Handover.panelExcessMB - 1
        expectEqual(Handover.decide(panel), .no, "面板用后多出的内存不多：不值得重启进程")
        panel.excessMB = Handover.panelExcessMB + 5
        expectEqual(Handover.decide(panel), .go)
        panel.panelOpen = true
        expectEqual(Handover.decide(panel), .wait, "面板还开着")
        panel.panelOpen = false
        panel.lightweight = false
        expectEqual(Handover.decide(panel), .no, "非轻量模式不交接")
        expect(Handover.footprintMB() > 1, "能读到本进程的内存占用")
    }

    test("Handover：接手参数的写法与读取") {
        let arguments = Handover.arguments(token: "ABC-123", pid: 4321)
        expectEqual(arguments, ["--background", "--takeover", "ABC-123", "4321"])
        expectEqual(Handover.takeover(from: ["/path/MacPulse"] + arguments), Handover.Takeover(token: "ABC-123", pid: 4321))
        expect(Handover.takeover(from: ["/path/MacPulse", "--background"]) == nil, "普通启动")
        expect(Handover.takeover(from: ["/path/MacPulse", "--takeover", "ABC"]) == nil, "缺少进程号")
        expect(Handover.takeover(from: ["/path/MacPulse", "--takeover", "ABC", "x"]) == nil, "进程号不是数字")
        expect(Handover.takeover(from: ["/path/MacPulse", "--takeover", "", "12"]) == nil, "标识为空")
        expect(Handover.takeover(from: ["/path/MacPulse", "--takeover", "ABC", "1"]) == nil, "1 号进程不可能是上一个 MacPulse")
        expectEqual(Handover.inheritedEnvironment(["MACPULSE_DIR": "/d", "MACPULSE_CACHE_DIR": "/c", "MACPULSE_LOG_DIR": "/l", "HOME": "/h", "PATH": "/bin"]),
                    ["MACPULSE_DIR": "/d", "MACPULSE_CACHE_DIR": "/c", "MACPULSE_LOG_DIR": "/l"])
        expect(Handover.isRunning(getpid()))
        expect(!Handover.isRunning(pid_t(Int32.max - 7)), "不存在的进程")
    }

    test("EventNotification：关闭通知或关闭应用提醒时不弹横幅") {
        func event(_ kind: String) -> PerfEvent {
            PerfEvent(id: 42, ts: 0, kind: kind, title: "Fixture CPU", message: "CPU 95% 持续 60 秒", processes: [],
                      appKey: kind.hasPrefix("application_") ? "/Applications/Fixture.app" : nil)
        }
        expect(EventNotification.wanted(event("cpu"), config: [:]), "默认开启")
        expect(EventNotification.wanted(event("application_cpu"), config: [:]))
        expect(!EventNotification.wanted(event("cpu"), config: ["notify": false]))
        expect(!EventNotification.wanted(event("application_cpu"), config: ["notify": false, "notify_app_alerts": true]), "总开关关闭时应用提醒也不发")
        expect(!EventNotification.wanted(event("application_memory"), config: ["notify": true, "notify_app_alerts": false]))
        expect(EventNotification.wanted(event("cpu"), config: ["notify": true, "notify_app_alerts": false]), "系统级事件不受应用提醒开关影响")
        expect(EventNotification.wanted(event("disk_space"), config: ["notify": "off"]), "不是布尔值的写法按默认处理")
    }

    test("EventNotification：通知的标识、内容与点击后的去向") {
        let event = PerfEvent(id: 42, ts: 0, kind: "application_cpu", title: "Fixture CPU", message: "CPU 95% 持续 60 秒", processes: [],
                              appKey: "/Applications/Fixture.app")
        let notice = EventNotification.content(for: event)
        expectEqual(notice.identifier, "performance-42")
        expectEqual(notice.title, "Fixture CPU")
        expectEqual(notice.body, "CPU 95% 持续 60 秒")
        expectEqual(notice.userInfo["app_key"] as? String, "/Applications/Fixture.app")
        expectEqual(notice.userInfo["page"] as? String, "perf")
        expectEqual(notice.userInfo["event"] as? Int64, 42)
        expectEqual(EventNotification.appKey(from: notice.userInfo), "/Applications/Fixture.app")
        // 系统级事件没有对应的应用：点击后只打开性能监控页
        let system = EventNotification.content(for: PerfEvent(id: 7, ts: 0, kind: "cpu", title: "", message: "", processes: []))
        expectEqual(system.title, "MacPulse 异常提醒")
        expectEqual(system.body, "打开性能监控查看事件与关联进程。")
        expectEqual(EventNotification.appKey(from: system.userInfo), "")
        expectEqual(EventNotification.appKey(from: [:]), "")
    }

    test("EventNotification：未询问过授权时先询问，已拒绝时不发") {
        expectEqual(EventNotification.action(for: .allowed), .deliver)
        expectEqual(EventNotification.action(for: .notDetermined), .askThenDeliver)
        expectEqual(EventNotification.action(for: .denied), .drop)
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
