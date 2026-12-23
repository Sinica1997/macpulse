import AppKit

/// 主设置页和详细频率窗口共用的档位选择（超低、低、中、高），按实际间隔识别自定义配置。
final class SamplingPresetControl: NSSegmentedControl {
    private var onSelect: ((SamplingPreset) -> Void)?

    convenience init(_ onSelect: @escaping (SamplingPreset) -> Void) {
        self.init(labels: SamplingPreset.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
        self.onSelect = onSelect
        target = self
        action = #selector(selected)
        translatesAutoresizingMaskIntoConstraints = false
        segmentStyle = .rounded
        for index in SamplingPreset.allCases.indices { setWidth(44, forSegment: index) }
        setAccessibilityLabel("监控频率，超低、低、中、高")
        toolTip = "超低档把实时读数降到 5 秒、进程列表 15 秒、传感器 30 秒，最省电；低档减少采集次数，中档采用推荐间隔，高档更快更新。"
        setContentHuggingPriority(.required, for: .horizontal)
    }

    func update(config: [String: Any]) {
        selectedSegment = SamplingPreset.selected(in: config).flatMap { SamplingPreset.allCases.firstIndex(of: $0) } ?? -1
    }

    @objc private func selected() {
        guard SamplingPreset.allCases.indices.contains(selectedSegment) else { return }
        onSelect?(SamplingPreset.allCases[selectedSegment])
    }
}

/// 在小窗口里调整各项间隔，也可直接选择一档频率。
final class SamplingSettingsTab: SettingsFormTab {
    private var pressureRow: FormRow!
    private var presets: SamplingPresetControl!

    override func build() {
        presets = SamplingPresetControl { [weak self] preset in self?.applyPreset(preset) }
        pressureRow = formRow("监控压力（估算）")
        stack.add(formSection(rows: [formRow("监控频率", controls: [presets]), pressureRow]))
        for foreground in [false, true] {
            let rows = SamplingSettings.fields.filter { $0.foreground == foreground }.map { field in
                formRow(field.title, tip: "\(field.detail)\n推荐间隔 \(Int(field.recommended)) 秒", controls: [
                    numberField(field.key, field.recommended, SettingNumberRule(1, field.maximum, integer: true), label: field.title), unit("秒"),
                ])
            }
            let section = formSection(foreground ? "打开面板或实时页面时" : "仅后台运行时",
                                      tip: foreground ? "后台应用网络间隔会按进程统计周期向上对齐。实时的按进程网络统计至少隔 15 秒，也按进程周期执行。" : "调长间隔可以减少唤醒与统计次数，也会延迟异常发现。持续时间短于采样间隔的变化可能被遗漏。", rows: rows)
            stack.add(section)
        }
        addStatus(after: stack.arrangedSubviews.last!)
        refreshPressure()
    }

    private func applyPreset(_ preset: SamplingPreset) {
        stack.window?.makeFirstResponder(nil)
        presets.isEnabled = false
        let token = status.begin()
        Backend.shared.saveConfig(preset.changes) { [self] ok, message, _ in
            if ok { AppCore.shared.reloadConfig(); syncControls(); refreshPressure() }
            presets.isEnabled = true
            presets.update(config: config)
            status.finish(token, ok: ok, message: message)
        }
    }

    private func refreshPressure() {
        presets.update(config: config)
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
