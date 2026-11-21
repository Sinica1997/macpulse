// 通知类型的小窗口：只构建当前类型的监控规则与告警阈值。
// 取值范围与旧界面一致；改动后立即保存，内核随设置的变化自动采用新的阈值。

import AppKit

final class AlertSettingsTab: SettingsFormTab {
    var category: NotificationCategory = .recording
    /// 单位统一留出同样的宽度，各行的输入框才能对齐。
    private static let unitWidth: CGFloat = 34

    /// 一行数字设置：输入框 + 单位。`integer` 对应旧界面 step 为 1 的输入框。
    private func numberRow(_ title: String, _ detail: String? = nil, key: String, fallback: Double, range: ClosedRange<Double>,
                           integer: Bool = true, unit unitText: String) -> FormRow {
        let rule = SettingNumberRule(range.lowerBound, range.upperBound, integer: integer)
        return formRow(title, description: detail, controls: [numberField(key, fallback, rule, label: title),
                                                              unit(unitText, width: AlertSettingsTab.unitWidth)])
    }

    override func build() {
        typealias T = AlertSettingsText
        switch category {
        case .recording:
            stack.add(formSection(T.record, rows: [
                formRow(T.recordEvents, description: T.recordEventsDetail, controls: [toggle("alerts_enabled", true, label: T.recordEvents)]),
                numberRow(T.cooldown, T.cooldownDetail, key: "alert_cooldown_minutes", fallback: 30, range: 1...1440, unit: T.minutes),
            ]))
        case .applications:
            stack.add(formSection(T.applications, tip: T.applicationsTip, rows: [
                formRow(T.appMonitor, description: T.appMonitorDetail, controls: [toggle("app_alerts_enabled", true, label: T.appMonitor)]),
                numberRow(T.appCPU, T.appCPUDetail, key: "alert_app_cpu_percent", fallback: 80, range: 0...100, unit: T.percent),
                numberRow(T.appMemory, T.appMemoryDetail, key: "alert_app_memory_gb", fallback: 4, range: 0...10000, integer: false, unit: T.gigabytes),
                numberRow(T.appDisk, T.appDiskDetail, key: "alert_app_disk_mbps", fallback: 50, range: 0...100000, unit: T.megabytesPerSecond),
                numberRow(T.appNetwork, T.appNetworkDetail, key: "alert_app_network_mbps", fallback: 10, range: 0...100000, unit: T.megabytesPerSecond),
                numberRow(T.appSeconds, T.appSecondsDetail, key: "alert_app_seconds", fallback: 60, range: 1...3600, unit: T.seconds),
            ]))
        case .cpu:
            stack.add(formSection(T.cpu, rows: [
                numberRow(T.cpuPercent, T.cpuPercentDetail, key: "alert_cpu_percent", fallback: 90, range: 0...100, unit: T.percent),
                numberRow(T.cpuSeconds, key: "alert_cpu_seconds", fallback: 30, range: 1...3600, unit: T.seconds),
            ]))
        case .temperature:
            stack.add(formSection(T.temperature, rows: [
                numberRow(T.temperatureLimit, T.temperatureLimitDetail, key: "alert_temperature_c", fallback: 90, range: 0...150, unit: T.celsius),
                numberRow(T.temperatureSeconds, key: "alert_temperature_seconds", fallback: 30, range: 1...3600, unit: T.seconds),
            ]))
        case .memory:
            // 还没有新键时，下拉框显示由旧设置换算出的档位
            let level = choice("alert_memory_level", MemoryPressureTier.alertLevel(config),
                               SettingChoices(presets: T.memoryLevelOptions, custom: T.memoryLevelCustomOption), label: T.memoryLevel)
            stack.add(formSection(T.memory, tip: MemoryPressureTier.help + "\n\n" + MemoryPressureTier.tierHelp, rows: [
                formRow(T.memoryLevel, description: T.memoryLevelDetail, controls: [level]),
                numberRow(T.memorySeconds, key: "alert_memory_seconds", fallback: 30, range: 1...3600, unit: T.seconds),
            ]))
        case .swap:
            stack.add(formSection(T.swap, tip: SwapTier.help + "\n\n" + SwapTier.tierHelp, rows: [
                numberRow(T.swapRate, T.swapRateDetail, key: "alert_swap_mbps", fallback: 10, range: 0...100000, integer: false, unit: T.megabytesPerSecond),
                numberRow(T.swapUsed, T.swapUsedDetail, key: "alert_swap_gb", fallback: 0, range: 0...10000, integer: false, unit: T.gigabytes),
                numberRow(T.swapSeconds, T.swapSecondsDetail, key: "alert_swap_seconds", fallback: 60, range: 1...3600, unit: T.seconds),
            ]))
        case .storage:
            let storage = formSection(T.storage, tip: T.storageTip, rows: [
                numberRow(T.freeSpace, T.freeSpaceDetail, key: "alert_free_gb", fallback: 20, range: 0...2000, unit: T.gigabytes),
                numberRow(T.growth, T.growthDetail, key: "alert_growth_gb", fallback: 2, range: 0...2000, integer: false, unit: T.gigabytes),
            ])
            stack.add(storage)
        }
        addStatus(after: stack.arrangedSubviews.last!)
    }
}
