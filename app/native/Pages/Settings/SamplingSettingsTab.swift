import AppKit

/// 主设置页和详细频率窗口共用的三档选择，按实际间隔识别自定义配置。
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
        setAccessibilityLabel("监控频率，低、中、高")
        toolTip = "低档减少采集次数，中档采用推荐间隔，高档更快更新。"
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
        stack.add(formSection(rows: [formRow("监控频率", description: "中档为推荐频率，可继续单独调整下方间隔", controls: [presets]), pressureRow],
                              footer: "间隔越短，采集越频繁。以下估算仅比较采集工作量，实际占用还取决于进程数量、硬件与界面绘制。"))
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
