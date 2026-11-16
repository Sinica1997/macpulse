// 采样数据类型：采样器、历史存储、告警和界面共用同一组值类型，
// 不经过 JSON 或字典，进程列表每次刷新只构建一次。

import Foundation

struct CPUSample {
    var total = 0.0, user = 0.0, system = 0.0      // 全部核心占满为 100%
    var cores: [Float] = []
    var load: [Double] = [0, 0, 0]
}

struct MemorySample {
    var total = 0.0, used = 0.0, app = 0.0, wired = 0.0, compressed = 0.0, cached = 0.0, free = 0.0
    var pressure = 0
    var swapUsed = 0.0, swapTotal = 0.0
    var usedPercent: Double { total > 0 ? used / total * 100 : 0 }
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
    var percentage: Double?, health: Double?, temperature: Double?
    var cycles: Int?
    var charging = false
    var powerSource = "", condition = ""
    var reason: String?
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

/// 当前会话十分钟的进程内存窗口。淘汰只移动头指针，复用过期槽位。
struct ProcessMemoryWindow {
    private var samples: [(t: Double, memory: Double)] = []
    private var head = 0
    private(set) var count = 0

    mutating func append(time: Double, memory: Double) {
        while count > 0, samples[head].t < time - 600 {
            head = (head + 1) % samples.count
            count -= 1
        }
        if count == samples.count {
            if head != 0 {
                samples = (0..<count).map { samples[(head + $0) % samples.count] }
                head = 0
            }
            samples.append((time, memory))
        } else {
            samples[(head + count) % samples.count] = (time, memory)
        }
        count += 1
    }

    var growth: Double? {
        guard count >= 2 else { return nil }
        let first = samples[head], last = samples[(head + count - 1) % samples.count]
        return last.t - first.t >= 3 ? last.memory - first.memory : nil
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
    var selfUsage: SelfUsage?
    /// 最近一次进程遍历；`processesFresh` 表示它是本次采样刚得到的。
    var processes: ProcessSnapshot?
    var processesFresh = false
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
        case .battery: return "电池健康"
        }
    }
    var panelTitle: String { self == .battery ? "电池" : title }
}
