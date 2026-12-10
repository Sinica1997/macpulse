// 设置：读取 config.json（与命令行、扫描端共用同一份文件），并在文件变化时通知。

import Foundation

/// 整机功耗复用电池监控的 SMC 采集，在菜单栏中独立排列。
let menuBarItems = Metric.allCases.map(\.rawValue) + ["power"]

func menuBarMetric(_ key: String) -> Metric? {
    key == "power" ? .battery : Metric(rawValue: key)
}

func readConfig() -> [String: Any] {
    guard let data = try? Data(contentsOf: configURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
    return obj
}

/// 按设置中的顺序列出开启的项目（缺少的项目按默认顺序补在末尾）
func enabledItems(_ orderKey: String, _ offKey: String, in cfg: [String: Any]) -> [String] {
    let all = orderKey == "menubar_order" ? menuBarItems : Metric.allCases.map(\.rawValue)
    var order: [String] = []
    for id in ((cfg[orderKey] as? [String]) ?? []) + all where all.contains(id) && !order.contains(id) {
        order.append(id)
    }
    let off = Set((cfg[offKey] as? [String]) ?? [])
    return order.filter { !off.contains($0) }
}

func orderedItems(_ orderKey: String, in cfg: [String: Any]) -> [String] {
    let all = orderKey == "menubar_order" ? menuBarItems : Metric.allCases.map(\.rawValue)
    var order: [String] = []
    for id in ((cfg[orderKey] as? [String]) ?? []) + all where all.contains(id) && !order.contains(id) { order.append(id) }
    return order
}

private func number(_ cfg: [String: Any], _ key: String, _ fallback: Double) -> Double {
    guard let value = cfg[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else { return fallback }
    return value.doubleValue
}

/// 监控开关控制采集；菜单栏位置与总显示开关只控制显示。
struct MonitorPreferences {
    let monitored: [String]
    let menubar: [String]
    let cycling: [String]
    let cycleEnabled: Bool
    let cycleSeconds: TimeInterval
    let menubarVisible: Bool
    /// 菜单栏面板背景透明度（0 为完整系统材质，100 为完全透明）。
    let panelTransparency: Double
    let lightweightMode: Bool
    /// 在程序坞中显示图标（关闭后只在菜单栏中显示，打开主窗口时也不显示）。
    let dockIcon: Bool
    let recordProcesses: Bool
    let monitorApplications: Bool
    /// 应用网络流量的异常规则是否开启（阈值大于 0）。后台只有它需要按进程的网络流量。
    let applicationNetworkAlert: Bool
    let sampling: SamplingSettings
    var backgroundInterval: TimeInterval { sampling["menubar_refresh_seconds"] }

    init(_ cfg: [String: Any]) {
        monitored = enabledItems("perf_order", "perf_off", in: cfg)
        let enabled = Set(monitored)
        let visible = enabledItems("menubar_order", "menubar_off", in: cfg).filter {
            menuBarMetric($0).map { enabled.contains($0.rawValue) } ?? false
        }
        let cycleItems = Set(cfg["menubar_cycle_items"] as? [String] ?? [])
        menubar = visible.filter { !cycleItems.contains($0) }
        cycling = visible.filter { cycleItems.contains($0) }
        cycleEnabled = cfg["menubar_cycle"] as? Bool ?? false
        let seconds = cfg["menubar_cycle_seconds"] as? Double ?? 5
        cycleSeconds = seconds.isFinite ? min(120, max(1, seconds)) : 5
        menubarVisible = cfg["menubar_visible"] as? Bool ?? true
        panelTransparency = min(100, max(0, number(cfg, "menubar_panel_transparency", 20)))
        // 隐藏菜单栏时保留程序坞入口，包括手动编辑旧设置文件的情况。
        lightweightMode = menubarVisible && (cfg["lightweight_mode"] as? Bool ?? false)
        // 菜单栏也隐藏时始终显示程序坞图标，保证能找到 MacPulse
        dockIcon = !menubarVisible || (cfg["dock_icon"] as? Bool ?? true)
        recordProcesses = cfg["alerts_enabled"] as? Bool ?? true
        monitorApplications = cfg["app_alerts_enabled"] as? Bool ?? true
        applicationNetworkAlert = number(cfg, "alert_app_network_mbps", 10) > 0
        sampling = SamplingSettings(cfg)
    }

    var menubarGroups: [[String]] {
        (cycleEnabled ? [menubar, cycling] : [menubar]).filter { !$0.isEmpty }
    }

    var monitoredMetrics: Set<Metric> { Set(monitored.compactMap(Metric.init(rawValue:))) }

    /// 没人在看进程的网络流量时，只有“应用网络收发超过阈值”这条规则需要它（要为此定期运行 nettop）。
    private var backgroundNetworkProcesses: Bool { monitorApplications && recordProcesses && applicationNetworkAlert }

    /// 把“谁在看”换算成采样需求。
    /// 页面、菜单栏和后台分别采用自定义频率；推荐值为实时 1 秒、进程列表 3 秒，
    /// 后台其他指标 / 进程 10 秒、应用网络 30 秒。
    func samplingDemand(liveMetrics: Bool, processLists: Bool, networkProcesses: Bool, gpuProcesses: Bool,
                        cpuFrequency: Bool = false) -> SamplingDemand {
        var demand = SamplingDemand()
        demand.enabled = monitoredMetrics
        demand.cpuFrequency = cpuFrequency && demand.enabled.contains(.cpu)
        guard !demand.enabled.isEmpty else {
            demand.processInterval = nil
            return demand
        }
        if liveMetrics {
            demand.live = true
            demand.fast = demand.enabled
            demand.interval = sampling["live_sample_seconds"]
            demand.hardwareInterval = sampling["live_hardware_seconds"]
        } else {
            // 菜单栏的磁盘速率复用同一次采样，按用户设置的刷新间隔更新。
            let shown = menubarVisible ? Set(menubarGroups.flatMap { $0 }.compactMap(menuBarMetric)) : []
            demand.fast = shown.intersection(demand.enabled)
            demand.slowInterval = sampling["background_sample_seconds"]
            // 菜单栏上没有需要刷新的项目（隐藏了菜单栏，或没有放任何指标）时，不必按刷新间隔空转
            demand.interval = demand.fast.isEmpty ? demand.slowInterval : backgroundInterval
            demand.hardwareInterval = sampling["background_hardware_seconds"]
        }
        let processMetrics: Set<Metric> = [.cpu, .mem, .disk, .net, .gpu]
        let hasProcessMetric = !demand.enabled.isDisjoint(with: processMetrics)
        if processLists && hasProcessMetric {
            demand.processInterval = sampling["live_process_seconds"]
            demand.processNetworkInterval = networkProcesses ? max(SamplingDemand.liveNetworkMinimum, sampling["live_process_seconds"]) : (backgroundNetworkProcesses ? max(sampling["live_process_seconds"], sampling["background_network_seconds"]) : nil)
            demand.processGPU = gpuProcesses
            demand.liveProcesses = true
        } else if hasProcessMetric && (monitorApplications || recordProcesses) {
            // 告警需要进程快照：应用异常监控要按应用汇总；整机异常要附上当时活跃的进程。
            demand.processInterval = sampling["background_process_seconds"]
            demand.processNetworkInterval = backgroundNetworkProcesses ? max(sampling["background_process_seconds"], sampling["background_network_seconds"]) : nil
        } else {
            demand.processInterval = nil
        }
        return demand
    }
}

/// 告警阈值（键名与取值范围与命令行的 config 一致）。
struct AlertConfig: Equatable {
    var enabled = true, applicationsEnabled = true
    var cpuPercent = 90.0, cpuSeconds = 30.0
    var temperatureC = 80.0, temperatureSeconds = 30.0
    /// 内存压力档位阈值（MemoryPressureTier 的编号；0 关闭）。
    var memoryLevel = 4.0, memorySeconds = 30.0
    /// 交换内存：读写速率（MB/s）与用量（GB）阈值，0 关闭；共用持续时间。
    var swapMbps = 10.0, swapGB = 0.0, swapSeconds = 60.0
    var freeGB = 20.0
    var cooldownMinutes = 30.0
    var appCPUPercent = 80.0, appMemoryGB = 4.0, appDiskMbps = 50.0, appNetworkMbps = 10.0, appSeconds = 60.0
    var disabledCards: Set<String> = []

    init() {}

    init(_ cfg: [String: Any]) {
        enabled = cfg["alerts_enabled"] as? Bool ?? true
        applicationsEnabled = cfg["app_alerts_enabled"] as? Bool ?? true
        cpuPercent = number(cfg, "alert_cpu_percent", 90); cpuSeconds = number(cfg, "alert_cpu_seconds", 30)
        temperatureC = number(cfg, "alert_temperature_c", 80); temperatureSeconds = number(cfg, "alert_temperature_seconds", 30)
        memoryLevel = MemoryPressureTier.alertLevel(cfg); memorySeconds = number(cfg, "alert_memory_seconds", 30)
        swapMbps = number(cfg, "alert_swap_mbps", 10); swapGB = number(cfg, "alert_swap_gb", 0); swapSeconds = number(cfg, "alert_swap_seconds", 60)
        freeGB = number(cfg, "alert_free_gb", 20)
        cooldownMinutes = number(cfg, "alert_cooldown_minutes", 30)
        appCPUPercent = number(cfg, "alert_app_cpu_percent", 80); appMemoryGB = number(cfg, "alert_app_memory_gb", 4)
        appDiskMbps = number(cfg, "alert_app_disk_mbps", 50); appNetworkMbps = number(cfg, "alert_app_network_mbps", 10)
        appSeconds = number(cfg, "alert_app_seconds", 60)
        disabledCards = Set(cfg["perf_off"] as? [String] ?? [])
    }
}

struct HistoryConfig: Equatable {
    var days = 1
    var maxGB = 1.0

    init(_ cfg: [String: Any]) {
        days = Int(min(7, max(1, number(cfg, "performance_history_days", 1))))
        maxGB = min(100, max(0.01, number(cfg, "performance_history_max_gb", 1)))
    }
}

/// 监视数据目录：设置文件通过原子替换保存，所以监视目录而不是文件本身。没有轮询。
final class DirectoryWatcher {
    private var source: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?
    private let queue = DispatchQueue(label: "local.macpulse.watch", qos: .utility)

    init?(url: URL, debounce: TimeInterval = 0.25, onChange: @escaping () -> Void) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: queue)
        source.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.pending?.cancel()
            let work = DispatchWorkItem(block: onChange)
            self.pending = work
            self.queue.asyncAfter(deadline: .now() + debounce, execute: work)
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
    }

    deinit { source?.cancel() }
}
