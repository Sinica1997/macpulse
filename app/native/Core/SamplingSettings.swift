// 采样频率的推荐值、有效范围和压力估算；界面与采样器共用同一组取值。
import Foundation

struct SamplingSetting {
    let key: String
    let title: String
    let detail: String
    let recommended: Double
    let maximum: Double
    let foreground: Bool
}

struct SamplingSettings {
    static let fields: [SamplingSetting] = [
        .init(key: "menubar_refresh_seconds", title: "菜单栏读数", detail: "只显示菜单栏时", recommended: 2, maximum: 60, foreground: false),
        .init(key: "background_sample_seconds", title: "后台其他指标", detail: "已开启、未放在菜单栏的指标", recommended: 10, maximum: 300, foreground: false),
        .init(key: "background_process_seconds", title: "后台进程统计", detail: "异常记录或应用监控开启时", recommended: 10, maximum: 300, foreground: false),
        .init(key: "background_network_seconds", title: "后台应用网络", detail: "应用网络异常规则开启时；不快于进程统计", recommended: 30, maximum: 300, foreground: false),
        .init(key: "background_hardware_seconds", title: "后台传感器与电池", detail: "温度、风扇和电池读数", recommended: 10, maximum: 300, foreground: false),
        .init(key: "live_sample_seconds", title: "实时指标", detail: "菜单栏面板、概览或性能监控可见时", recommended: 1, maximum: 60, foreground: true),
        .init(key: "live_process_seconds", title: "实时进程列表", detail: "进程列表展开时；按进程网络统计至少隔 15 秒", recommended: 3, maximum: 60, foreground: true),
        .init(key: "live_hardware_seconds", title: "实时传感器与电池", detail: "菜单栏面板或实时页面可见时", recommended: 5, maximum: 60, foreground: true),
    ]

    private let values: [String: Double]

    init(_ config: [String: Any]) {
        values = Dictionary(uniqueKeysWithValues: Self.fields.map { field in
            let raw = config[field.key] as? NSNumber
            let value = raw.flatMap { CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.isFinite ? $0.doubleValue : nil }
            return (field.key, min(field.maximum, max(1, value ?? field.recommended)))
        })
    }

    subscript(_ key: String) -> Double { values[key]! }

}

enum SamplingPreset: CaseIterable {
    case ultraLow, low, medium, high

    var title: String {
        switch self {
        case .ultraLow: return "超低"
        case .low: return "低"
        case .medium: return "中"
        case .high: return "高"
        }
    }

    /// 按 fields 的顺序设置全部频率，避免选择档位后仍遗留上次的自定义间隔。
    /// 「超低」把实时读数降到 5 秒、进程列表 15 秒、传感器与电池 30 秒，后台各项也拉长；
    /// 实测 MacPulse 自身 CPU 约再降四成，代价是数字和列表刷新变慢。
    private var intervals: [Double] {
        switch self {
        case .ultraLow: return [10, 60, 60, 300, 60, 5, 15, 30]
        case .low: return [5, 30, 30, 60, 30, 3, 6, 10]
        case .medium: return SamplingSettings.fields.map(\.recommended)
        case .high: return [1, 5, 5, 15, 5, 1, 1, 3]
        }
    }

    var changes: [String] {
        zip(SamplingSettings.fields, intervals).map { field, interval in "\(field.key)=\(Int(interval))" }
    }

    static func selected(in config: [String: Any]) -> SamplingPreset? {
        let values = SamplingSettings(config)
        return allCases.first { preset in
            zip(SamplingSettings.fields, preset.intervals).allSatisfy { field, interval in values[field.key] == interval }
        }
    }
}

/// 相同监控项、相同界面状态下，与推荐间隔比较采集工作量。不是 CPU / 内存使用率。
struct SamplingPressure {
    let ratio: Double
    let processPerMinute: Double
    let networkPerMinute: Double

    init(demand: SamplingDemand, recommended: SamplingDemand) {
        func cost(_ d: SamplingDemand) -> Double {
            let regular = d.enabled.subtracting([.sensors, .battery])
            let metrics = regular.reduce(0.0) { $0 + 1 / (d.fast.contains($1) ? d.interval : d.slowInterval) }
            let hardware = Double(d.enabled.intersection([.sensors, .battery]).count) * 2 / d.hardwareInterval
            // 进程遍历和 nettop 比单项系统计数器重；权重只用于相对等级。
            let processes = d.processInterval.map { (d.processGPU && d.enabled.contains(.gpu) ? 20.0 : 12.0) / $0 } ?? 0
            let network = d.enabled.contains(.net) ? (d.effectiveNetworkInterval.map { 40 / $0 } ?? 0) : 0
            return metrics + hardware + processes + network
        }
        let baseline = cost(recommended)
        ratio = baseline > 0 ? cost(demand) / baseline : 0
        processPerMinute = demand.processInterval.map { 60 / $0 } ?? 0
        networkPerMinute = demand.enabled.contains(.net) ? (demand.effectiveNetworkInterval.map { 60 / $0 } ?? 0) : 0
    }

    var title: String {
        if ratio == 0 { return "已暂停" }
        if ratio < 0.8 { return "较低" }
        if ratio <= 1.2 { return "常规" }
        return ratio <= 2 ? "偏高" : "高"
    }

    var detail: String {
        guard ratio > 0 else { return "未开启监控项" }
        return String(format: "约 %.1f× 推荐采集量 · 进程 %.1f 次/分钟 · 应用网络 %.1f 次/分钟", ratio, processPerMinute, networkPerMinute)
    }
}
