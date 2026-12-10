// 采样数据类型：采样器、历史存储、告警和界面共用同一组值类型，
// 不经过 JSON 或字典，进程列表每次刷新只构建一次。

import Foundation

struct CPUSample {
    var total = 0.0, user = 0.0, system = 0.0      // 全部核心占满为 100%
    var cores: [Float] = []
    var load: [Double] = [0, 0, 0]
    /// 能效核心 / 性能核心（Apple 芯片）；频率只在界面可见时读取。
    var efficiency = CoreClusterReading(), performance = CoreClusterReading()
    /// 全部核心按核心数加权的平均工作频率（MHz）。
    var averageFrequency: Double? {
        let parts = [efficiency, performance].compactMap { c in c.frequency.map { ($0, Double(c.count)) } }
        let count = parts.reduce(0) { $0 + $1.1 }
        return count > 0 ? parts.reduce(0) { $0 + $1.0 * $1.1 } / count : nil
    }
}

struct MemorySample {
    var total = 0.0, used = 0.0, app = 0.0, wired = 0.0, compressed = 0.0, cached = 0.0, free = 0.0
    var pressure = 0
    /// 内存压力百分比：100 − 系统可用内存百分比（kern.memorystatus_level）。
    var pressurePercent: Double?
    var swapUsed = 0.0, swapTotal = 0.0
    /// 换入、换出速率（字节/秒）；第一次采样没有速率。
    var swapInRate: Double?, swapOutRate: Double?
    var usedPercent: Double { total > 0 ? used / total * 100 : 0 }
    var swapRate: Double? { swapInRate.flatMap { i in swapOutRate.map { i + $0 } } }
    var pressureTier: MemoryPressureTier? { MemoryPressureTier.of(level: pressure, percent: pressurePercent) }
    var swapTier: SwapTier { SwapTier.of(used: swapUsed, physical: total, rate: swapRate) }
}

struct NetworkSample {
    var interface = "", ip = ""
    var rx = 0.0, tx = 0.0                           // 字节/秒
    var rxTotal = 0.0, txTotal = 0.0
}

struct DiskSample {
    var volume = ""
    var total: Double?, free: Double?
    var read: Double?, write: Double?                // 字节/秒；所属物理磁盘
    var readTotal: Double?, writeTotal: Double?
    var ioAvailable = false
    var physicalStores: [String] = []
    var sharedWith: [String] = []
    var totalRate: Double? { read.flatMap { r in write.map { r + $0 } } }
    var usedPercent: Double? {
        guard let total = total, let free = free, total > 0 else { return nil }
        return (total - free) / total * 100
    }
}

struct VolumeSample {
    var name = "", mount = ""
    var isInternal = false
    var total: Double?, free: Double?
    var read: Double?, write: Double?
    var sharedWith: [String] = []
}

struct GPUSample {
    var name = "GPU"
    var cores: Int?
    var utilization: Double?, renderer: Double?, tiler: Double?, memory: Double?
}

struct TemperatureReading { var name: String; var group: String; var celsius: Double }
struct FanReading { var name: String; var rpm: Double; var minRpm: Double?; var maxRpm: Double? }

struct SensorSample {
    var temperatures: [TemperatureReading] = []
    var fans: [FanReading] = []
    var cpu: Double?, gpu: Double?, ssd: Double?, battery: Double?
    var reason: String?

    static let groups: [(key: String, name: String)] = [("cpu", "CPU"), ("gpu", "GPU"), ("ssd", "SSD"), ("battery", "电池")]

    /// 某一组的温度：优先用该组的均值，缺失时取组内最高读数。
    func value(_ key: String) -> Double? {
        let direct: Double?
        switch key {
        case "cpu": direct = cpu
        case "gpu": direct = gpu
        case "ssd": direct = ssd
        case "battery": direct = battery
        default: direct = nil
        }
        if let direct = direct, direct.isFinite { return direct }
        return temperatures.filter { $0.group == key && $0.celsius.isFinite }.map(\.celsius).max()
    }

    var hottest: Double? {
        let values = SensorSample.groups.compactMap { value($0.key) } + temperatures.map(\.celsius).filter(\.isFinite)
        return values.max()
    }
}

struct BatterySample {
    var present = false
    /// `health`：按毫安时算的实测健康度（当前满充容量 ÷ 设计容量）。
    var percentage: Double?, health: Double?, temperature: Double?
    var cycles: Int?
    var charging = false
    var powerSource = "", condition = ""
    var reason: String?
    /// 「系统设置」里的最大容量：Apple 自己的算法（经过平滑），由 system_profiler 提供。
    var officialHealth: Double?
    var fullyCharged = false
    /// 接着电源、没充满却不充电：优化电池充电、充电上限或温度保护。
    var chargePaused = false
    var externalConnected: Bool?
    /// 充满还需 / 剩余可用（秒）。
    var timeRemaining: Double?
    /// 毫安时：当前电量、满充容量、设计容量。
    var currentCapacity: Double?, maxCapacity: Double?, designCapacity: Double?
    /// 电池端电压（V）与电流（mA，充电为正、放电为负）。
    var voltage: Double?, amperage: Double?
    /// 电源适配器：额定功率（W）与实际输入的功率 / 电压 / 电流（W / V / A）。
    var adapterWatts: Double?
    var adapterPower: Double?, adapterVoltage: Double?, adapterCurrent: Double?

    /// 主读数用的健康度：优先与系统设置一致的官方值。
    var displayHealth: Double? { officialHealth ?? health }
    /// 电池功率（W）：充电为正、放电为负。
    var power: Double? { voltage.flatMap { v in amperage.map { v * $0 / 1000 } } }
    var onAC: Bool { externalConnected ?? (powerSource == "ac") }

    enum State { case charging, paused, full, onAC, battery, none }
    var state: State {
        guard present else { return .none }
        if charging { return .charging }
        if onAC { return fullyCharged || (percentage ?? 0) >= 99.5 ? .full : chargePaused ? .paused : .onAC }
        return .battery
    }
}

/// 一个进程在一次遍历中的读数。CPU 以整机全部核心为 100%。
struct ProcessRow {
    var pid: pid_t
    var start: String                // "秒:微秒"，区分 PID 复用
    var name: String
    var appPath: String?
    var appName: String?
    var cpu: Double?
    var memory: Double
    var diskRead: Double?, diskWrite: Double?
    var netIn: Double?, netOut: Double?
    var gpuMs: Double?
    /// 其他用户（root）的系统进程：读数来自 ps / top，没有磁盘读写统计，普通权限也无法结束。
    var system = false
    /// 进程启动以来累计从磁盘读取 / 写入的字节（与活动监视器“磁盘”中的读取、写入字节一致）；系统进程读不到时为 nil。
    var diskReadBytes: Double?, diskWriteBytes: Double?

    var key: String { "\(pid):\(start)" }
    var appKey: String { appPath ?? "process:" + name }
    var displayName: String { appName ?? name }
    var diskTotal: Double? { diskRead.flatMap { r in diskWrite.map { r + $0 } } }
    var netTotal: Double? { netIn.flatMap { i in netOut.map { i + $0 } } }
}

/// 同一 App 及其辅助进程的合计。
struct AppGroup {
    var key: String
    var name: String
    var appPath: String?
    var cpu: Double?, memory: Double?, disk: Double?, network: Double?
    var rows: [ProcessRow]

    mutating func include(_ row: ProcessRow) {
        rows.append(row)
        if let v = row.cpu, v >= 0 { cpu = (cpu ?? 0) + v }
        if row.memory >= 0 { memory = (memory ?? 0) + row.memory }
        if let v = row.diskTotal, v >= 0 { disk = (disk ?? 0) + v }
        if let v = row.netTotal, v >= 0 { network = (network ?? 0) + v }
    }
}

/// 一次完整的进程遍历。引用类型：最近一次快照被多个样本共享，不重复拷贝。
final class ProcessSnapshot {
    let sampledAt: Double
    let rows: [ProcessRow]
    let diskSupported: Bool
    let netSupported: Bool
    let gpuSupported: Bool
    let netReason: String
    var networkSampled = true

    init(sampledAt: Double, rows: [ProcessRow], diskSupported: Bool, netSupported: Bool, gpuSupported: Bool, netReason: String) {
        self.sampledAt = sampledAt; self.rows = rows
        self.diskSupported = diskSupported; self.netSupported = netSupported
        self.gpuSupported = gpuSupported; self.netReason = netReason
    }

    func top(_ value: (ProcessRow) -> Double?, limit: Int) -> [ProcessRow] {
        guard limit > 0 else { return [] }
        var ranked = RankedSelection<(Double, ProcessRow)>(limit: limit) {
            $0.0 == $1.0 ? $0.1.pid < $1.1.pid : $0.0 > $1.0
        }
        for row in rows { if let v = value(row), v.isFinite { ranked.include((v, row)) } }
        return ranked.items.map(\.1)
    }

    lazy var groups: [String: AppGroup] = {
        var out: [String: AppGroup] = [:]
        for row in rows {
            let key = row.appKey
            // 通过字典的可变下标原地追加，避免每加入一个辅助进程就复制整组 rows。
            out[key, default: AppGroup(key: key, name: row.displayName, appPath: row.appPath, rows: [])].include(row)
        }
        return out
    }()

    /// GPU 时间按 App 汇总（毫秒/秒）。
    lazy var gpuApps: [(group: AppGroup, gpuMs: Double, processes: Int)] = {
        var totals: [String: (AppGroup, Double, Int)] = [:]
        for row in rows {
            guard let ms = row.gpuMs, ms > 0 else { continue }
            let key = row.appPath ?? "pid:\(row.pid)"
            totals[key, default: (AppGroup(key: key, name: row.displayName, appPath: row.appPath, rows: []), 0, 0)].0.rows.append(row)
            totals[key]!.1 += ms
            totals[key]!.2 += 1
        }
        return totals.values.sorted { $0.1 > $1.1 }.map { (group: $0.0, gpuMs: $0.1, processes: $0.2) }
    }()
}

/// MacPulse 自身（含子进程和后台扫描实例）的占用。CPU 以整机全部核心为 100%。
struct SelfUsage {
    var cpu: Double?
    var memory: Double
    var parts: [(name: String, cpu: Double, memory: Double)] = []
    var sampledAt = 0.0
    var processes: [ProcessRow] = []

    static let mainTask = "主程序"
    /// launchd 定时启动的 MacPulse 实例（每小时记录空间、定期扫描、文件变更回放）及其子进程。
    static let scheduledScan = "定时任务"
    /// 从界面点“立即扫描”启动的扫描脚本。
    static let manualScan = "手动扫描"
    /// 其他 Python 脚本：读取报告、AI 分析、应用卸载等。
    static let pythonTask = "Python 后端"
    static let toolsTask = "系统工具"
    /// 界面上始终列出的任务（没在运行时显示“未运行”），其余任务出现时追加在后面。
    static let fixedTasks = [mainTask, scheduledScan, manualScan, pythonTask, toolsTask]

    /// 主程序启动的子进程按用途归类显示。
    static func taskName(_ process: String) -> String {
        let name = process.lowercased()
        if name.hasPrefix("python") { return pythonTask }
        if ["ps", "top", "nettop", "diskutil", "ioreg", "pmset", "system_profiler", "sysctl", "mdls", "du"].contains(name) { return toolsTask }
        if name == "mpmon" { return "性能采集组件" }
        if name == "mpwatch" { return "文件变更回放" }
        return process
    }
}

struct Sample {
    var t: Double
    var cpu: CPUSample?
    var memory: MemorySample?
    var network: NetworkSample?
    var disk: DiskSample?
    var volumes: [VolumeSample] = []
    var gpu: GPUSample?
    var sensors: SensorSample?
    var battery: BatterySample?
    /// 整机功耗（瓦）：SMC 的系统总功率，含屏幕、CPU、GPU 等全部部件；随“电池”监控项采集，读不到时为 nil。
    var systemPower: Double?
    /// macOS 对整机热压力的判断，用于功耗的颜色。
    var thermalState: ProcessInfo.ThermalState?
    var selfUsage: SelfUsage?
    /// 最近一次进程遍历；`processesFresh` 表示它是本次采样刚得到的。
    var processes: ProcessSnapshot?
    var processesFresh = false
    /// 自身占用由进程采集队列独立更新，普通指标样本沿用上一次读数。
    var selfUsageFresh = false
    /// nil 用于外部构造的完整样本；采样器明确标记本轮实际更新的指标。
    var freshMetrics: Set<Metric>?
}

struct MachineInfo {
    var cpuName = ""
    var performanceCores = 0, efficiencyCores = 0
}

/// 性能监控项（与配置文件、菜单栏项目同名）。
enum Metric: String, CaseIterable {
    case cpu, mem, disk, net, gpu, sensors, battery

    var title: String {
        switch self {
        case .cpu: return "CPU"
        case .mem: return "内存"
        case .disk: return "磁盘"
        case .net: return "网络"
        case .gpu: return "GPU"
        case .sensors: return "温度与风扇"
        case .battery: return "电池"
        }
    }
    var panelTitle: String { self == .mem ? "内存压力" : title }
}
