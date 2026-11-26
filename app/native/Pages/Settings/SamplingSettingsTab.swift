import AppKit

/// 在小窗口里调整频率，主设置页只保留摘要。
final class SamplingSettingsTab: SettingsFormTab {
    private var pressureRow: FormRow!
    private var resetButton: ActionButton!

    override func build() {
        resetButton = ActionButton("恢复推荐频率") { [weak self] in self?.restoreRecommended() }
        pressureRow = formRow("监控压力（估算）", controls: [resetButton])
        stack.add(formSection(rows: [pressureRow], footer: "间隔越短，采集越频繁。以下估算仅比较采集工作量，实际占用还取决于进程数量、硬件与界面绘制。"))
        for foreground in [false, true] {
            let rows = SamplingSettings.fields.filter { $0.foreground == foreground }.map { field in
                formRow(field.title, description: "\(field.detail) · 推荐 \(Int(field.recommended)) 秒", controls: [
                    numberField(field.key, field.recommended, SettingNumberRule(1, field.maximum, integer: true), label: field.title), unit("秒"),
                ])
            }
            let section = formSection(foreground ? "打开面板或实时页面时" : "仅后台运行时", rows: rows,
                                      footer: foreground ? "后台应用网络间隔会按进程统计周期向上对齐；实时网络统计最短 3 秒，也按进程周期执行。" : "调长间隔可以减少唤醒与统计次数，也会延迟异常发现；持续时间短于采样间隔的变化可能被遗漏。")
            stack.add(section)
        }
        addStatus(after: stack.arrangedSubviews.last!)
        refreshPressure()
    }

    private func restoreRecommended() {
        stack.window?.makeFirstResponder(nil)
        resetButton.isEnabled = false
        let token = status.begin()
        Backend.shared.saveConfig(SamplingSettings.recommendedChanges) { [self] ok, message, _ in
            if ok { AppCore.shared.reloadConfig(); syncControls(); refreshPressure() }
            resetButton.isEnabled = true
            status.finish(token, ok: ok, message: message)
        }
    }

    private func refreshPressure() {
        let pressures = SamplingSummary.pressures(config)
        pressureRow.setDescription("后台：\(pressures.background.title) · 查看进程：\(pressures.live.title)")
    }

    override func configChanged() { super.configChanged(); refreshPressure() }
}

enum SamplingSummary {
    static func pressures(_ config: [String: Any]) -> (background: SamplingPressure, live: SamplingPressure) {
        var recommended = config
        for field in SamplingSettings.fields { recommended[field.key] = field.recommended }
        let current = MonitorPreferences(config), baseline = MonitorPreferences(recommended)
        func pressure(live: Bool) -> SamplingPressure {
            SamplingPressure(demand: current.samplingDemand(liveMetrics: live, processLists: live, networkProcesses: live, gpuProcesses: live,
                                                           cpuFrequency: live),
                             recommended: baseline.samplingDemand(liveMetrics: live, processLists: live, networkProcesses: live, gpuProcesses: live,
                                                                  cpuFrequency: live))
        }
        return (pressure(live: false), pressure(live: true))
    }
}
