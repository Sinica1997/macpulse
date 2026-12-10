import Foundation

enum NotificationCategory: String, CaseIterable {
    case cpu, temperature, memory, swap, storage, applications, recording

    var title: String {
        switch self {
        case .cpu: return "CPU 高占用"
        case .temperature: return "温度异常"
        case .memory: return "内存压力"
        case .swap: return "交换内存"
        case .storage: return "存储空间与目录增长"
        case .applications: return "应用持续高占用"
        case .recording: return "异常记录与提醒间隔"
        }
    }

    var notificationKey: String? {
        switch self {
        case .applications: return "notify_app_alerts"
        case .recording: return nil
        default: return "notify_\(rawValue)"
        }
    }

    static func forEvent(_ kind: String) -> NotificationCategory? {
        if kind.hasPrefix("application_") { return .applications }
        switch kind {
        case "cpu": return .cpu
        case "temperature": return .temperature
        case "memory", "memory_level": return .memory
        case "swap_rate", "swap_used": return .swap
        case "disk_free", "directory_growth": return .storage
        default: return nil
        }
    }

    func summary(_ config: [String: Any]) -> String {
        func value(_ key: String, _ fallback: Double) -> Double { (config[key] as? NSNumber)?.doubleValue ?? fallback }
        func text(_ key: String, _ fallback: Double) -> String { formatSettingNumber(value(key, fallback)) }
        let recorded = config["alerts_enabled"] as? Bool != false
        if self == .recording { return "\(recorded ? "记录已开启" : "记录已关闭") · 再次提醒间隔 \(text("alert_cooldown_minutes", 30)) 分钟" }
        let notified = config["notify"] as? Bool != false && notificationKey.map { config[$0] as? Bool != false } == true
        let rule: String
        let enabled: Bool
        switch self {
        case .cpu:
            enabled = value("alert_cpu_percent", 90) > 0
            rule = "≥ \(text("alert_cpu_percent", 90))% · 持续 \(text("alert_cpu_seconds", 30)) 秒"
        case .temperature:
            enabled = value("alert_temperature_c", 80) > 0
            rule = "≥ \(text("alert_temperature_c", 80))°C · 持续 \(text("alert_temperature_seconds", 30)) 秒"
        case .memory:
            let level = MemoryPressureTier.alertLevel(config)
            enabled = level > 0
            let tier = MemoryPressureTier(rawValue: Int(level))
            rule = "达到「\(tier?.title ?? formatSettingNumber(level))」"
                + (tier.map { "（≥ \(formatSettingNumber($0.minimumPercent))%）" } ?? "")
                + " · 持续 \(text("alert_memory_seconds", 30)) 秒"
        case .swap:
            let rate = value("alert_swap_mbps", 10), used = value("alert_swap_gb", 0)
            enabled = rate > 0 || used > 0
            let parts = [rate > 0 ? "读写 ≥ \(text("alert_swap_mbps", 10)) MB/s" : "", used > 0 ? "用量 ≥ \(text("alert_swap_gb", 0)) GB" : ""]
            rule = parts.filter { !$0.isEmpty }.joined(separator: " 或 ") + " · 持续 \(text("alert_swap_seconds", 60)) 秒"
        case .storage:
            enabled = value("alert_free_gb", 20) > 0 || value("alert_growth_gb", 2) > 0
            rule = "可用空间与 24 小时目录增长"
        case .applications:
            enabled = config["app_alerts_enabled"] as? Bool != false && ["alert_app_cpu_percent", "alert_app_memory_gb", "alert_app_disk_mbps", "alert_app_network_mbps"].enumerated().contains { value($0.element, [80, 4, 50, 10][$0.offset]) > 0 }
            rule = "CPU、内存、磁盘、网络 · 持续 \(text("alert_app_seconds", 60)) 秒"
        case .recording: return ""
        }
        if !recorded { return "异常记录已关闭" }
        if !enabled { return "规则已关闭" }
        return "\(notified ? "通知已开启" : "仅记录") · \(rule)"
    }
}
