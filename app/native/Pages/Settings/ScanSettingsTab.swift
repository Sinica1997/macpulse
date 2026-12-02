// 设置 · 采样与扫描：监控频率、预估压力与扫描计划。
// 与系统设置一样：改动后立即存储，不需要“保存”按钮。

import AppKit

final class ScanSettingsTab: SettingsFormTab {
    private var section: FormSection!
    private var fullScanRow: FormRow!
    private var incrementalRow: FormRow!
    private var intervalRow: FormRow!
    private var workersRow: FormRow!
    private var intervalShown = true
    private var samplingRow: FormRow!
    private var samplingPresets: SamplingPresetControl!
    private var backgroundPressureRow: FormRow!
    private var livePressureRow: FormRow!
    private let backgroundBadge = Pill.status("常规", Theme.good)
    private let liveBadge = Pill.status("常规", Theme.good)
    private var detailWindow: SettingsDetailWindow?

    override func build() {
        typealias T = ScanSettingsText
        let adjust = ActionButton("调整频率…") { [weak self] in self?.openSampling() }
        samplingPresets = SamplingPresetControl { [weak self] preset in self?.applySamplingPreset(preset) }
        samplingRow = formRow("监控频率", controls: [samplingPresets, adjust])
        backgroundPressureRow = formRow("后台监控压力", controls: [backgroundBadge])
        livePressureRow = formRow("查看进程时的压力", controls: [liveBadge])
        stack.add(formSection("监控频率", rows: [samplingRow, backgroundPressureRow, livePressureRow],
                              footer: "压力按当前监控项与采样频率估算，比较同样状态下的推荐配置，不代表实际 CPU 或内存占用。"))
        let fullScan = choice("scan_interval_hours", 6, SettingChoices(presets: T.fullScanOptions, custom: T.fullScanCustomOption), label: T.fullScan)
        fullScanRow = formRow(T.fullScan, description: T.fullScanDetail, controls: [fullScan])
        incrementalRow = formRow(T.incremental, description: T.incrementalDetail, controls: [toggle("incremental_scan", true, label: T.incremental)])
        // 旧配置里可能有短于 1 小时的间隔：后端按 1 小时执行，这里也按 1 小时显示
        let interval = choice("incremental_interval_seconds", 3600,
                              SettingChoices(presets: T.incrementalIntervalOptions, custom: T.incrementalIntervalCustomOption),
                              label: T.incrementalInterval, normalize: { max(3600, $0) })
        intervalRow = formRow(T.incrementalInterval, description: T.incrementalIntervalDetail, tip: T.incrementalIntervalTip, controls: [interval])
        let workers = choice("scan_workers", 3, SettingChoices(presets: T.workerOptions, custom: T.workersCustomOption), label: T.workers,
                             normalize: { min(4, max(1, ($0 == 0 ? 3 : $0).rounded(.towardZero))) })
        workersRow = formRow(T.workers, description: T.workersDetail, controls: [workers])
        intervalShown = flag("incremental_scan", true)
        section = formSection(T.section, rows: visibleRows(), footer: nextScanText())
        stack.add(section)

        // 这个阈值决定扫描数据里“增长排行”的内容：保存时重新生成数据文件，随后重新载入
        let minGrowth = numberField("min_growth_mb", 50, SettingNumberRule(1, 100000), label: T.minGrowth, regenerate: true) { [weak self] in
            self?.page?.report?.reloadIfChanged()
        }
        let growth = formSection(T.growth, rows: [formRow(T.minGrowth, description: T.minGrowthDetail, controls: [minGrowth, unit(T.megabytes)])])
        stack.add(growth)
        addStatus(after: growth)
        refreshDerived()
    }

    /// 关闭增量更新时不显示“更新间隔”一行。
    private func visibleRows() -> [NSView] {
        [fullScanRow, incrementalRow] + (intervalShown ? [intervalRow] : []) + [workersRow]
    }

    private func nextScanText() -> String {
        let data = report
        let loading = data == nil && page?.report?.loading == true
        return ScanSettingsText.nextScan(scanCount: data?.scanCount ?? (loading ? nil : 0), fullTs: data?.latest.fullTs ?? 0,
                                         latestTs: data?.latest.ts ?? 0, hours: number("scan_interval_hours", 6))
    }

    /// 随设置或扫描数据变化的部分：“更新间隔”一行是否显示、分组脚注里的扫描时间。
    private func refreshDerived() {
        samplingPresets.update(config: config)
        let incremental = flag("incremental_scan", true)
        if incremental != intervalShown {
            intervalShown = incremental
            section.setRows(visibleRows())
        }
        section.setFooter(nextScanText())
        let frequencies = SamplingSettings(config)
        samplingRow.setDescription("菜单栏 \(formatSettingNumber(frequencies["menubar_refresh_seconds"])) 秒 · 后台 \(formatSettingNumber(frequencies["background_sample_seconds"])) 秒 · 实时 \(formatSettingNumber(frequencies["live_sample_seconds"])) 秒")
        let pressure = SamplingSummary.pressures(config)
        for (row, badge, value) in [(backgroundPressureRow!, backgroundBadge, pressure.background), (livePressureRow!, liveBadge, pressure.live)] {
            row.setDescription(value.detail)
            let color = value.ratio > 2 ? Theme.critical : value.ratio > 1.2 ? Theme.warningText : Theme.good
            badge.set(value.title, color: color, background: Theme.alpha(color, 0.12))
        }
    }

    private func openSampling() {
        guard let page = page, let window = window else { return }
        detailWindow?.close()
        let detail = SettingsDetailWindow(title: "监控采样频率", tab: SamplingSettingsTab(), page: page) { [weak self] in self?.detailWindow = nil }
        detailWindow = detail
        detail.present(in: window)
    }

    private func applySamplingPreset(_ preset: SamplingPreset) {
        stack.window?.makeFirstResponder(nil)
        samplingPresets.isEnabled = false
        let token = status.begin()
        Backend.shared.saveConfig(preset.changes) { [self] ok, message, _ in
            if ok { AppCore.shared.reloadConfig() }
            samplingPresets.isEnabled = true
            refreshDerived()
            status.finish(token, ok: ok, message: message)
        }
    }

    override func configChanged() {
        super.configChanged()
        refreshDerived()
    }

    override func reportDidChange() { refreshDerived() }
    override func tabDidShow() { refreshDerived() }
}
