// 设置的解读：监控项与菜单栏的显示、采样需求、告警阈值与历史保留。
// 设置文件是 JSON，由命令行（Python）写入；这里的用例同样先经过 JSON 解析再交给被测代码，
// 这样数值的类型（NSNumber）与真实运行时一致。场景部分移植自旧的 test_menu_preferences.py。

import Foundation

private let allItems = ["cpu", "mem", "disk", "net", "gpu", "sensors", "battery"]

private func settings(_ json: String) throws -> [String: Any] {
    try require((try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any], "测试用的设置不是有效的 JSON：\(json)")
}

/// 界面在看什么。AppCore 把窗口与面板的状态换算成 samplingDemand 的四个参数，这里列出几种典型情况。
private enum Viewing: CaseIterable {
    case nothing            // 窗口和面板都没有打开：只剩菜单栏（或什么都不显示）
    case page               // 概览或性能监控页可见，没有进程列表
    case processLists       // 性能监控页的进程列表可见
    case panel              // 菜单栏面板打开：实时读数、进程列表、网络与 GPU 排行都要
}

private func demand(_ prefs: MonitorPreferences, _ viewing: Viewing) -> SamplingDemand {
    switch viewing {
    case .nothing: return prefs.samplingDemand(liveMetrics: false, processLists: false, networkProcesses: false, gpuProcesses: false)
    case .page: return prefs.samplingDemand(liveMetrics: true, processLists: false, networkProcesses: false, gpuProcesses: false)
    case .processLists: return prefs.samplingDemand(liveMetrics: true, processLists: true, networkProcesses: false, gpuProcesses: false)
    case .panel: return prefs.samplingDemand(liveMetrics: true, processLists: true, networkProcesses: true, gpuProcesses: true)
    }
}

private final class CallCounter {
    private var count = 0
    private let lock = NSLock()
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

func runConfigTests() {
    test("Config：readConfig 读取数据目录下的 config.json，缺失或损坏时按空设置处理") {
        // 测试入口已经把数据目录指到临时位置。万一没有，宁可在这里失败，也不去碰正式的设置文件
        guard let isolated = ProcessInfo.processInfo.environment["MACPULSE_DIR"], isolated.contains("macpulse-native-test"),
              configURL.path.hasPrefix(storageURL(isolated).path + "/") else {
            expect(false, "数据目录没有指向测试用的临时位置：\(configURL.path)")
            return
        }
        let manager = FileManager.default
        try manager.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let previous = try? Data(contentsOf: configURL)      // 别的用例留下的设置：结束时原样放回
        defer {
            if let previous = previous { try? previous.write(to: configURL) } else { try? manager.removeItem(at: configURL) }
        }
        try? manager.removeItem(at: configURL)
        expect(readConfig().isEmpty, "没有设置文件时是空设置，各项取默认值")

        try Data(#"{"alert_cpu_percent": 75, "perf_off": ["gpu"], "menubar_visible": false}"#.utf8).write(to: configURL, options: .atomic)
        let cfg = readConfig()
        expectEqual(cfg.count, 3)
        expectEqual(AlertConfig(cfg).cpuPercent, 75)
        expectEqual(AlertConfig(cfg).disabledCards, ["gpu"])
        expectEqual(MonitorPreferences(cfg).monitored, ["cpu", "mem", "disk", "net", "sensors", "battery"])
        expect(!MonitorPreferences(cfg).menubarVisible)

        // 写到一半或被改坏的文件按空设置处理，不能让程序崩溃
        try Data("{\"alert_cpu_percent\": ".utf8).write(to: configURL)
        expect(readConfig().isEmpty)
        try Data("[1, 2, 3]".utf8).write(to: configURL)
        expect(readConfig().isEmpty, "顶层不是对象")
        try Data().write(to: configURL)
        expect(readConfig().isEmpty)
    }

    test("Config：enabledItems 按设置里的顺序排列，缺少的项目按默认顺序补在末尾") {
        expectEqual(enabledItems("perf_order", "perf_off", in: [:]), allItems)
        let cfg = try settings(#"{"perf_order": ["net", "invalid", "net", "cpu"], "perf_off": ["gpu", "invalid"]}"#)
        expectEqual(enabledItems("perf_order", "perf_off", in: cfg), ["net", "cpu", "mem", "disk", "sensors", "battery"])
        // 监控项与菜单栏各用各的键，互不影响
        expectEqual(enabledItems("menubar_order", "menubar_off", in: cfg), allItems)
        let none = try settings(#"{"perf_off": ["cpu", "mem", "disk", "net", "gpu", "sensors", "battery"]}"#)
        expectEqual(enabledItems("perf_order", "perf_off", in: none), [])
        // 手工改坏的设置（类型不对）按没有设置处理，而不是让全部项目消失
        let broken = try settings(#"{"perf_order": "cpu", "perf_off": {"cpu": true}}"#)
        expectEqual(enabledItems("perf_order", "perf_off", in: broken), allItems)
        let mixed = try settings(#"{"perf_order": ["net", 3], "perf_off": ["cpu", null]}"#)
        expectEqual(enabledItems("perf_order", "perf_off", in: mixed), allItems)
    }

    test("Config：orderedItems 给出完整的顺序，不受开关影响") {
        let cfg = try settings(#"{"perf_order": ["battery", "gpu", "battery"], "perf_off": ["battery", "cpu"]}"#)
        expectEqual(orderedItems("perf_order", in: cfg), ["battery", "gpu", "cpu", "mem", "disk", "net", "sensors"])
        expectEqual(orderedItems("perf_order", in: [:]), allItems)
        expectEqual(orderedItems("menubar_order", in: cfg), allItems)
    }

    test("MonitorPreferences：没有设置时的默认值") {
        let prefs = MonitorPreferences([:])
        expectEqual(prefs.monitored, allItems)
        expectEqual(prefs.menubar, allItems)
        expectEqual(prefs.cycling, [])
        expect(!prefs.cycleEnabled)
        expectEqual(prefs.cycleSeconds, 5)
        expect(prefs.menubarVisible)
        expect(!prefs.lightweightMode)
        expect(prefs.recordProcesses && prefs.monitorApplications)
        expectEqual(prefs.backgroundInterval, 2)
        expectEqual(prefs.menubarGroups, [allItems])
        expectEqual(prefs.monitoredMetrics, Set(Metric.allCases))
    }

    test("MonitorPreferences：菜单栏只显示仍在监控的项目，顺序按菜单栏自己的设置") {
        // 旧测试的初始设置：不监控 GPU，菜单栏隐藏 CPU 与网络，菜单栏顺序与默认相反
        let cfg = try settings(#"""
            {"perf_off": ["gpu"], "menubar_off": ["cpu", "net"],
             "menubar_order": ["battery", "sensors", "gpu", "net", "disk", "mem", "cpu"]}
            """#)
        let prefs = MonitorPreferences(cfg)
        expectEqual(prefs.monitored, ["cpu", "mem", "disk", "net", "sensors", "battery"], "菜单栏上隐藏的项目仍然在监控")
        expectEqual(prefs.menubar, ["battery", "sensors", "disk", "mem"])
        expectEqual(prefs.monitoredMetrics, [.cpu, .mem, .disk, .net, .sensors, .battery])

        // 旧版本留下的设置里可能有重复或已经不存在的项目
        let legacy = MonitorPreferences(try settings(#"{"menubar_order": ["net", "invalid", "net"], "perf_off": ["invalid"]}"#))
        expectEqual(legacy.menubar, ["net", "cpu", "mem", "disk", "gpu", "sensors", "battery"])
        expectEqual(legacy.monitored, allItems)
        expect(legacy.menubarVisible && !legacy.lightweightMode)
    }

    test("MonitorPreferences：菜单栏分成常显区与轮播区，关闭轮播时轮播区不显示") {
        var cfg = try settings(#"""
            {"menubar_order": ["cpu", "mem", "disk", "net", "gpu"], "menubar_off": ["gpu", "sensors", "battery"],
             "menubar_cycle": true, "menubar_cycle_items": ["disk", "net"], "menubar_cycle_seconds": 5}
            """#)
        let cycling = MonitorPreferences(cfg)
        expectEqual(cycling.menubar, ["cpu", "mem"])
        expectEqual(cycling.cycling, ["disk", "net"])
        expect(cycling.cycleEnabled)
        expectEqual(cycling.cycleSeconds, 5)
        expectEqual(cycling.menubarGroups, [["cpu", "mem"], ["disk", "net"]])

        // 某一区的项目全部停止监控后，这一区不再占用轮播的一拍
        cfg["perf_off"] = ["disk", "net"]
        expectEqual(MonitorPreferences(cfg).menubarGroups, [["cpu", "mem"]])
        cfg["perf_off"] = ["cpu", "mem"]
        expectEqual(MonitorPreferences(cfg).menubarGroups, [["disk", "net"]])
        cfg["menubar_cycle"] = false
        expectEqual(MonitorPreferences(cfg).menubarGroups, [])
        expectEqual(MonitorPreferences(cfg).cycling, ["disk", "net"], "关闭轮播不清除轮播区的选择")
        expectEqual(MonitorPreferences(cfg).monitored, ["disk", "net", "gpu", "sensors", "battery"])
        cfg["menubar_cycle"] = true
        cfg["menubar_off"] = allItems
        expectEqual(MonitorPreferences(cfg).menubarGroups, [])
    }

    test("MonitorPreferences：隐藏菜单栏时不能是轻量模式") {
        // 轻量模式下没有程序坞图标；菜单栏再隐藏的话就没有任何入口能把窗口重新打开
        for (visible, lightweight, expected) in [(true, true, true), (true, false, false), (false, true, false), (false, false, false)] {
            let prefs = MonitorPreferences(try settings("{\"menubar_visible\": \(visible), \"lightweight_mode\": \(lightweight)}"))
            expectEqual(prefs.menubarVisible, visible)
            expectEqual(prefs.lightweightMode, expected, "menubar_visible=\(visible) lightweight_mode=\(lightweight)")
        }
        let implicit = MonitorPreferences(try settings(#"{"lightweight_mode": true}"#))
        expect(implicit.menubarVisible && implicit.lightweightMode, "没有写 menubar_visible 时菜单栏是显示的")
    }

    test("MonitorPreferences：菜单栏刷新间隔限制在 1–10 秒，默认 2 秒") {
        func interval(_ json: String) throws -> Double { MonitorPreferences(try settings(json)).backgroundInterval }
        expectEqual(try interval("{}"), 2)
        expectEqual(try interval(#"{"menubar_refresh_seconds": 1}"#), 1)
        expectEqual(try interval(#"{"menubar_refresh_seconds": 2.5}"#), 2.5)
        expectEqual(try interval(#"{"menubar_refresh_seconds": 10}"#), 10)
        expectEqual(try interval(#"{"menubar_refresh_seconds": 0.2}"#), 1)
        expectEqual(try interval(#"{"menubar_refresh_seconds": 0}"#), 1)
        expectEqual(try interval(#"{"menubar_refresh_seconds": -3}"#), 1)
        expectEqual(try interval(#"{"menubar_refresh_seconds": 60}"#), 10)
        // 不是数值的写法一律用默认值
        expectEqual(try interval(#"{"menubar_refresh_seconds": "5"}"#), 2)
        expectEqual(try interval(#"{"menubar_refresh_seconds": true}"#), 2)
        expectEqual(try interval(#"{"menubar_refresh_seconds": null}"#), 2)
    }

    test("MonitorPreferences：轮播间隔限制在 1–120 秒，默认 5 秒") {
        func seconds(_ json: String) throws -> Double { MonitorPreferences(try settings(json)).cycleSeconds }
        expectEqual(try seconds("{}"), 5)
        expectEqual(try seconds(#"{"menubar_cycle_seconds": 30}"#), 30)
        expectEqual(try seconds(#"{"menubar_cycle_seconds": 0.2}"#), 1)
        expectEqual(try seconds(#"{"menubar_cycle_seconds": 500}"#), 120)
        expectEqual(try seconds(#"{"menubar_cycle_seconds": "10"}"#), 5)
    }

    test("MonitorPreferences：什么都不监控时不采样") {
        let prefs = MonitorPreferences(try settings(#"{"perf_off": ["cpu", "mem", "disk", "net", "gpu", "sensors", "battery"]}"#))
        expectEqual(prefs.monitored, [])
        for viewing in Viewing.allCases {
            let result = demand(prefs, viewing)
            // 采样引擎在“没有开启的项目、也不遍历进程”时不启动定时器
            expect(result.enabled.isEmpty && result.fast.isEmpty, "\(viewing)：\(result)")
            expect(result.processInterval == nil && result.processNetworkInterval == nil && !result.processGPU, "\(viewing)：\(result)")
        }
    }

    test("MonitorPreferences：只有菜单栏时按刷新间隔采菜单栏上的项目，其余 10 秒一次；磁盘读写不按菜单栏的频率读") {
        let prefs = MonitorPreferences(try settings(#"{"menubar_off": ["gpu", "sensors", "battery"], "menubar_refresh_seconds": 3}"#))
        let result = demand(prefs, .nothing)
        var expected = SamplingDemand()
        expected.enabled = Set(Metric.allCases)
        // 磁盘在菜单栏上，但那里只显示用量（一次 statvfs），读写统计 10 秒读一次就够
        expected.fast = [.cpu, .mem, .net]
        expected.interval = 3
        expected.slowInterval = 10
        expected.hardwareInterval = 10
        // 告警需要进程快照：10 秒遍历一次，按进程的网络流量 30 秒一次
        expected.processInterval = 10
        expected.processNetworkInterval = 30
        expected.processGPU = false
        expectEqual(result, expected)

        // 默认设置：七项都在菜单栏上，间隔 2 秒
        let defaults = demand(MonitorPreferences([:]), .nothing)
        expectEqual(defaults.fast, Set(Metric.allCases).subtracting([.disk]))
        expectEqual(defaults.interval, 2)
        expect(!defaults.fast.contains(.disk) && defaults.enabled.contains(.disk), "磁盘仍在监控，只是不按菜单栏的频率读")
    }

    test("MonitorPreferences：轮播区的项目只在开启轮播时才按菜单栏的频率采样") {
        var cfg = try settings(#"{"menubar_cycle": false, "menubar_cycle_items": ["net", "gpu"]}"#)
        expectEqual(demand(MonitorPreferences(cfg), .nothing).fast, [.cpu, .mem, .sensors, .battery])
        cfg["menubar_cycle"] = true
        expectEqual(demand(MonitorPreferences(cfg), .nothing).fast, [.cpu, .mem, .net, .gpu, .sensors, .battery])
    }

    test("MonitorPreferences：菜单栏隐藏或没有项目时，没有需要按刷新间隔采样的项目") {
        let hidden = demand(MonitorPreferences(try settings(#"{"menubar_visible": false}"#)), .nothing)
        expectEqual(hidden.fast, [])
        expectEqual(hidden.enabled, Set(Metric.allCases), "隐藏菜单栏只影响显示，监控与告警照常")
        expectEqual(hidden.slowInterval, 10)
        expectEqual(hidden.processInterval, 10)

        let empty = demand(MonitorPreferences(try settings(#"{"menubar_off": ["cpu", "mem", "disk", "net", "gpu", "sensors", "battery"]}"#)), .nothing)
        expectEqual(empty.fast, [])
        // 不再监控的项目即使排在菜单栏里也不采
        let partial = demand(MonitorPreferences(try settings(#"{"perf_off": ["cpu", "net"]}"#)), .nothing)
        expectEqual(partial.fast, [.mem, .gpu, .sensors, .battery])
        expectEqual(partial.enabled, [.mem, .disk, .gpu, .sensors, .battery])
    }

    test("MonitorPreferences：页面可见时每秒采样全部监控项") {
        let prefs = MonitorPreferences(try settings(#"""
            {"perf_off": ["gpu"], "menubar_off": ["cpu", "mem", "disk", "net", "gpu", "sensors", "battery"], "menubar_refresh_seconds": 8}
            """#))
        let result = demand(prefs, .page)
        var expected = SamplingDemand()
        expected.enabled = [.cpu, .mem, .disk, .net, .sensors, .battery]
        expected.fast = expected.enabled             // 页面上的图表每秒更新，与菜单栏显示什么无关
        expected.interval = 1
        expected.slowInterval = 10
        expected.hardwareInterval = 5                // 温度与电池变化慢，界面可见时也不必每秒读
        expected.processInterval = 10                // 没有进程列表：只为告警保留后台的频率
        expected.processNetworkInterval = 30
        expectEqual(result, expected)
    }

    test("MonitorPreferences：进程列表可见时每 3 秒遍历进程，网络与 GPU 排行按需采集") {
        let prefs = MonitorPreferences([:])
        let lists = demand(prefs, .processLists)
        expectEqual(lists.interval, 1)
        expectEqual(lists.fast, Set(Metric.allCases))
        expectEqual(lists.processInterval, 3)
        expectEqual(lists.processNetworkInterval, 30, "列表没有展开网络流量时，只保留告警需要的频率")
        expect(!lists.processGPU)

        let panel = demand(prefs, .panel)
        expectEqual(panel.processInterval, 3)
        expectEqual(panel.processNetworkInterval, 3)
        expect(panel.processGPU)

        // 两个告警开关都关闭后，只有展开网络流量列表时才启动 nettop
        let quiet = MonitorPreferences(try settings(#"{"alerts_enabled": false, "app_alerts_enabled": false}"#))
        expect(demand(quiet, .processLists).processNetworkInterval == nil)
        expectEqual(demand(quiet, .panel).processNetworkInterval, 3)
        expectEqual(demand(quiet, .processLists).processInterval, 3)
    }

    test("MonitorPreferences：后台是否遍历进程取决于两个告警开关") {
        for record in [false, true] {
            for applications in [false, true] {
                let prefs = MonitorPreferences(try settings("{\"alerts_enabled\": \(record), \"app_alerts_enabled\": \(applications)}"))
                let label = "alerts_enabled=\(record) app_alerts_enabled=\(applications)"
                expectEqual(prefs.recordProcesses, record, label)
                expectEqual(prefs.monitorApplications, applications, label)
                // 整机异常要附上当时活跃的进程，应用监控要按应用汇总：任一开启就需要进程快照
                let needsProcesses: Double? = (record || applications) ? 10 : nil
                // 按进程的网络流量只有应用的网络异常用得到，而总开关关闭时它不会触发
                let needsNetwork: Double? = (record && applications) ? 30 : nil
                for viewing in [Viewing.nothing, .page] {
                    let result = demand(prefs, viewing)
                    expectEqual(result.processInterval, needsProcesses, "\(label) \(viewing)")
                    expectEqual(result.processNetworkInterval, needsNetwork, "\(label) \(viewing)")
                    expect(!result.processGPU)
                }
                // 进程列表可见时不看开关，总是遍历
                expectEqual(demand(prefs, .processLists).processInterval, 3, label)
                expectEqual(demand(prefs, .panel).processInterval, 3, label)
            }
        }
    }

    test("MonitorPreferences：只监控温度或电池时不遍历进程") {
        // 进程列表里只有 CPU、内存、磁盘、网络与 GPU 的读数
        let prefs = MonitorPreferences(try settings(#"{"perf_off": ["cpu", "mem", "disk", "net", "gpu"]}"#))
        for viewing in Viewing.allCases {
            let result = demand(prefs, viewing)
            expectEqual(result.enabled, [.sensors, .battery], "\(viewing)")
            expect(result.processInterval == nil && result.processNetworkInterval == nil && !result.processGPU, "\(viewing)：\(result)")
        }
        // 只留下其中任何一项，后台就要为告警遍历进程
        for metric in ["cpu", "mem", "disk", "net", "gpu"] {
            let off = allItems.filter { $0 != metric }
            let single = MonitorPreferences(["perf_off": off])
            expectEqual(demand(single, .nothing).processInterval, 10, metric)
            expectEqual(demand(single, .panel).processInterval, 3, metric)
        }
    }

    test("MonitorPreferences：监控开关、菜单栏位置与可见性的各种组合") {
        let order = ["gpu", "net", "cpu", "mem", "disk", "sensors", "battery"]
        let processItems: Set<String> = ["cpu", "mem", "disk", "net", "gpu"]
        var problems: [String] = [], checked = 0
        func check(_ condition: Bool, _ what: @autoclosure () -> String) {
            if !condition && problems.count < 5 { problems.append(what()) }
        }
        func subset(_ mask: Int) -> [String] { allItems.enumerated().filter { mask & (1 << $0.offset) != 0 }.map(\.element) }
        for disabledMask in 0..<(1 << allItems.count) {
            let off = subset(disabledMask), monitored = allItems.filter { !off.contains($0) }
            let metrics = Set(monitored.compactMap(Metric.init(rawValue:)))
            // 监控开关的 128 种组合全部走到；菜单栏的隐藏组合每次取一部分（起点随监控组合变化，各个位都能轮到），
            // 128×128 种全部展开在未优化的构建里要跑一秒多
            for hiddenMask in stride(from: disabledMask % 9, to: 1 << allItems.count, by: 9) {
                let hidden = subset(hiddenMask)
                let shown = order.filter { !off.contains($0) && !hidden.contains($0) }
                for visible in [false, true] {
                    let prefs = MonitorPreferences(["perf_off": off, "menubar_off": hidden, "menubar_order": order,
                                                    "menubar_visible": visible, "lightweight_mode": true])
                    let label = "perf_off=\(off) menubar_off=\(hidden) menubar_visible=\(visible)"
                    checked += 1
                    check(prefs.monitored == monitored, "\(label)：monitored=\(prefs.monitored)")
                    check(prefs.menubar == shown, "\(label)：menubar=\(prefs.menubar)")
                    check(prefs.menubarVisible == visible && prefs.lightweightMode == visible, "\(label)：轻量模式")
                    for viewing in Viewing.allCases {
                        let result = demand(prefs, viewing)
                        let live = viewing != .nothing
                        check(result.enabled == metrics, "\(label) \(viewing)：enabled=\(result.enabled)")
                        if monitored.isEmpty {
                            check(result.processInterval == nil, "\(label) \(viewing)：什么都不监控时不应遍历进程")
                            continue
                        }
                        let fast: Set<Metric> = live ? metrics
                            : (visible ? Set(shown.compactMap(Metric.init(rawValue:))).subtracting([.disk]) : [])
                        check(result.fast == fast, "\(label) \(viewing)：fast=\(result.fast)")
                        // 没人在看、菜单栏上也没有要刷新的项目时，不按菜单栏刷新间隔空转，10 秒采一次即可
                        check(result.interval == (live ? 1 : (fast.isEmpty ? 10 : 2)), "\(label) \(viewing)：interval=\(result.interval)")
                        // 默认开启告警：只要监控着带进程读数的项目，后台也要有进程快照
                        let walks = !processItems.isDisjoint(with: monitored)
                        let lists = viewing == .processLists || viewing == .panel
                        let processInterval: Double? = walks ? (lists ? 3 : 10) : nil
                        check(result.processInterval == processInterval,
                              "\(label) \(viewing)：processInterval=\(String(describing: result.processInterval))")
                    }
                }
            }
        }
        expect(checked > 3000, "只检查了 \(checked) 种组合")
        expect(problems.isEmpty, problems.joined(separator: "；"))
    }

    test("AlertConfig：默认值与命令行的默认设置一致") {
        let config = AlertConfig()
        expect(config.enabled && config.applicationsEnabled)
        expectEqual(config.cpuPercent, 90)
        expectEqual(config.cpuSeconds, 30)
        expectEqual(config.temperatureC, 90)
        expectEqual(config.temperatureSeconds, 30)
        expectEqual(config.memoryPressure, 2)
        expectEqual(config.memorySeconds, 30)
        expectEqual(config.freeGB, 20)
        expectEqual(config.cooldownMinutes, 30)
        expectEqual(config.appCPUPercent, 80)
        expectEqual(config.appMemoryGB, 4)
        expectEqual(config.appDiskMbps, 50)
        expectEqual(config.appNetworkMbps, 10)
        expectEqual(config.appSeconds, 60)
        expectEqual(config.disabledCards, [])
        expectEqual(AlertConfig([:]), config, "没有设置文件时与默认值相同")
    }

    test("AlertConfig：从设置读取开关与阈值；不是数值的写法用默认值") {
        let config = AlertConfig(try settings(#"""
            {"alerts_enabled": false, "app_alerts_enabled": false,
             "alert_cpu_percent": 75, "alert_cpu_seconds": 12.5,
             "alert_temperature_c": 0, "alert_temperature_seconds": "45",
             "alert_memory_pressure": true, "alert_memory_seconds": null,
             "alert_free_gb": 50, "alert_cooldown_minutes": 5,
             "alert_app_cpu_percent": 45, "alert_app_memory_gb": 2.5, "alert_app_disk_mbps": 15,
             "alert_app_network_mbps": 3, "alert_app_seconds": 120,
             "perf_off": ["gpu", "net"]}
            """#))
        expect(!config.enabled && !config.applicationsEnabled)
        expectEqual(config.cpuPercent, 75)
        expectEqual(config.cpuSeconds, 12.5)
        expectEqual(config.temperatureC, 0, "0 表示关闭这一项，要原样保留而不是换成默认值")
        expectEqual(config.temperatureSeconds, 30, "字符串不是数值")
        expectEqual(config.memoryPressure, 2, "布尔值不是数值")
        expectEqual(config.memorySeconds, 30)
        expectEqual(config.freeGB, 50)
        expectEqual(config.cooldownMinutes, 5)
        expectEqual(config.appCPUPercent, 45)
        expectEqual(config.appMemoryGB, 2.5)
        expectEqual(config.appDiskMbps, 15)
        expectEqual(config.appNetworkMbps, 3)
        expectEqual(config.appSeconds, 120)
        // 关闭的监控项不参与应用异常的判断
        expectEqual(config.disabledCards, ["gpu", "net"])
    }

    test("AlertConfig：只有内容变化时才不相等") {
        // 告警引擎靠相等性判断设置是否变过，从而决定要不要重置进行中的状态
        let json = #"{"alert_cpu_percent": 75, "perf_off": ["gpu"], "menubar_refresh_seconds": 3}"#
        let first = AlertConfig(try settings(json))
        expectEqual(AlertConfig(try settings(json)), first)
        // 与告警无关的设置变化不算
        expectEqual(AlertConfig(try settings(#"{"alert_cpu_percent": 75, "perf_off": ["gpu"], "menubar_refresh_seconds": 9}"#)), first)
        let threshold = AlertConfig(try settings(#"{"alert_cpu_percent": 76, "perf_off": ["gpu"]}"#))
        let cards = AlertConfig(try settings(#"{"alert_cpu_percent": 75, "perf_off": ["gpu", "cpu"]}"#))
        let applications = AlertConfig(try settings(#"{"alert_cpu_percent": 75, "perf_off": ["gpu"], "app_alerts_enabled": false}"#))
        expect(threshold != first && cards != first && applications != first)
    }

    test("HistoryConfig：保留天数限制在 1–7 天，容量限制在 0.01–100 GB，默认各为 1") {
        func history(_ json: String) throws -> HistoryConfig { HistoryConfig(try settings(json)) }
        expectEqual(try history("{}").days, 1)
        expectEqual(try history("{}").maxGB, 1)
        let custom = try history(#"{"performance_history_days": 3, "performance_history_max_gb": 2.5}"#)
        expectEqual(custom.days, 3)
        expectEqual(custom.maxGB, 2.5)
        expectEqual(try history(#"{"performance_history_days": 0}"#).days, 1)
        expectEqual(try history(#"{"performance_history_days": 30}"#).days, 7)
        expectEqual(try history(#"{"performance_history_days": 2.9}"#).days, 2, "不足一天的部分舍去")
        expectEqual(try history(#"{"performance_history_days": "5"}"#).days, 1)
        expectEqual(try history(#"{"performance_history_days": true}"#).days, 1)
        expectEqual(try history(#"{"performance_history_max_gb": 0}"#).maxGB, 0.01)
        expectEqual(try history(#"{"performance_history_max_gb": 500}"#).maxGB, 100)
        expectEqual(try history(#"{"performance_history_max_gb": "2"}"#).maxGB, 1)
        expectEqual(try history(#"{"performance_history_days": 3, "performance_history_max_gb": 2.5}"#), custom)
        let longer = try history(#"{"performance_history_days": 4, "performance_history_max_gb": 2.5}"#)
        expect(longer != custom)
    }

    test("DirectoryWatcher：目录里的文件被原子替换后回调，连续的改动合并成一次") {
        try withTemporaryDirectory { directory in
            let calls = CallCounter()
            let fired = DispatchSemaphore(value: 0)
            let watcher = try require(DirectoryWatcher(url: directory, debounce: 0.1) {
                calls.increment()
                fired.signal()
            })
            // 设置文件就是这样保存的：先写临时文件再改名，所以监视的是目录而不是文件
            let file = directory.appendingPathComponent("config.json")
            for index in 0..<3 { try Data("{\"n\": \(index)}".utf8).write(to: file, options: .atomic) }
            expect(fired.wait(timeout: .now() + 3) == .success, "目录变化后应收到回调")
            Thread.sleep(forTimeInterval: 0.25)     // 等过防抖时间，确认三次改动没有各回调一次
            expectEqual(calls.value, 1)
            withExtendedLifetime(watcher) {}
        }
    }
}
