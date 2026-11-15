// 设置 · 扫描：完整扫描校准、文件变化增量更新、并发数，以及增长排行的显示阈值。
// 与系统设置一样：改动后立即存储，不需要“保存”按钮。

import AppKit

final class ScanSettingsTab: SettingsFormTab {
    private var section: FormSection!
    private var fullScanRow: FormRow!
    private var incrementalRow: FormRow!
    private var intervalRow: FormRow!
    private var workersRow: FormRow!
    private var intervalShown = true

    override func build() {
        typealias T = ScanSettingsText
        let fullScan = choice("scan_interval_hours", 6, SettingChoices(presets: T.fullScanOptions, custom: T.fullScanCustomOption), label: T.fullScan)
        fullScanRow = formRow(T.fullScan, description: T.fullScanDetail, controls: [fullScan])
        incrementalRow = formRow(T.incremental, description: T.incrementalDetail, controls: [toggle("incremental_scan", true, label: T.incremental)])
        // 旧配置里可能有短于 1 小时的间隔：后端按 1 小时执行，这里也按 1 小时显示
        let interval = choice("incremental_interval_seconds", 3600,
                              SettingChoices(presets: T.incrementalIntervalOptions, custom: T.incrementalIntervalCustomOption),
                              label: T.incrementalInterval, normalize: { max(3600, $0) })
        intervalRow = formRow(T.incrementalInterval, description: T.incrementalIntervalDetail, controls: [interval])
        intervalRow.attachTitleTip(T.incrementalIntervalTip)
        let workers = choice("scan_workers", 3, SettingChoices(presets: T.workerOptions, custom: T.workersCustomOption), label: T.workers,
                             normalize: { $0 == 0 ? 3 : $0 })
        workersRow = formRow(T.workers, description: T.workersDetail, controls: [workers])
        intervalShown = flag("incremental_scan", true)
        section = formSection(T.section, rows: visibleRows(), footer: nextScanText())
        stack.add(section)

        // 这个阈值决定扫描数据里“增长排行”的内容：保存时重新生成数据文件，随后重新载入
        let minGrowth = numberField("min_growth_mb", 50, SettingNumberRule(1, 100000), label: T.minGrowth, regenerate: true) { [weak self] in
            self?.page?.report?.reloadIfChanged()
        }
        let growth = formSection(T.growth, rows: [formRow(T.minGrowth, controls: [minGrowth, unit(T.megabytes)])])
        stack.add(growth)
        addStatus(after: growth)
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
        let incremental = flag("incremental_scan", true)
        if incremental != intervalShown {
            intervalShown = incremental
            section.setRows(visibleRows())
        }
        section.setFooter(nextScanText())
    }

    override func configChanged() {
        super.configChanged()
        refreshDerived()
    }

    override func reportDidChange() { refreshDerived() }
    override func tabDidShow() { refreshDerived() }
}
