import Foundation

enum NotificationCategory: String, CaseIterable {
    case cpu, temperature, memory, storage, applications, recording

    var title: String {
        switch self {
        case .cpu: return "CPU 高占用"
        case .temperature: return "温度异常"
        case .memory: return "内存压力"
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
        case "memory": return .memory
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
            enabled = value("alert_temperature_c", 90) > 0
            rule = "≥ \(text("alert_temperature_c", 90))°C · 持续 \(text("alert_temperature_seconds", 30)) 秒"
        case .memory:
            let pressure = value("alert_memory_pressure", 2)
            enabled = pressure > 0
            rule = "\(pressure >= 4 ? "严重压力" : "警告压力") · 持续 \(text("alert_memory_seconds", 30)) 秒"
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
