import AppKit

/// 操作对象仅从分析时的本地快照按完整名称解析，保留 PID 与启动时间供结束前复核。
enum PerformanceAIProcesses {
    static func match(_ name: String, in snapshot: ProcessSnapshot?) -> [ProcessRow] {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty, let snapshot = snapshot else { return [] }
        let groups = snapshot.groups.values.filter { $0.name.lowercased() == name }
        if groups.count == 1 { return groups[0].rows.sorted { $0.memory > $1.memory } }
        guard groups.isEmpty else { return [] }
        return snapshot.rows.filter { $0.name.lowercased() == name }.sorted { $0.memory > $1.memory }
    }

    static func canEnd(_ row: ProcessRow) -> Bool {
        row.pid > 1 && row.pid != ProcessInfo.processInfo.processIdentifier && !row.system
            && !row.start.isEmpty && !ProcessTerminator.critical.contains(row.name)
    }
}

/// 复用采样器的近期读数：数值最多每三秒更新一次，小图与监控卡片相同按 ChartCadence 重画，无额外采集或网络请求。
final class PerformanceAIReadingsView: NSView {
    private let cpu = ReadingTile("CPU", color: Theme.color(for: .cpu), percent: true)
    private let memory = ReadingTile("内存压力", color: Theme.color(for: .mem), percent: true)
    private let power = ReadingTile("整机功耗", color: SystemPowerSection.color, percent: false)
    private var updatedAt = -Double.infinity

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        let grid = AdaptiveGrid(minimumColumnWidth: 200, maximumColumns: 3)
        grid.spacing = 10
        grid.setItems([cpu, memory, power])
        let stack = VStack(spacing: 6)
        stack.add(grid)
        addSubview(stack)
        stack.pin(to: self)
        memory.toolTip = PerformanceMonitorView.memoryHelp
        power.toolTip = BatteryText.systemPowerHelp + "\n随电池监控采集，硬件未提供读数时显示“—”。"
    }

    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ sample: Sample, history: [PerfPoint], recent: @autoclosure () -> [Sample], range: Double, force: Bool = false) {
        guard force || (isVisibleForUpdates && sample.t - updatedAt >= 3) else { return }
        updatedAt = sample.t
        let end = Date().timeIntervalSince1970
        let chartDue = force || cpu.chartDue(end)
        let window = chartDue ? recent().filter { $0.t >= end - range && $0.t <= end } : []
        func points(_ metric: PerfMetric, live: (Sample) -> Double?) -> [ChartPoint] {
            let stored = history.filter { $0.t > end - range }.map {
                ChartPoint(t: $0.t, value: $0.value(metric), peak: $0.peakValue(metric), gap: $0.gap)
            }
            let last = history.last?.t ?? 0
            var previous = last
            let fresh = window.filter { $0.t > last }.map { point -> ChartPoint in
                defer { previous = point.t }
                return ChartPoint(t: point.t, value: live(point), peak: nil, gap: previous > 0 && point.t - previous > 20)
            }
            return stored + fresh
        }
        cpu.update(formatPercent(sample.cpu?.total), detail: "整机全部核心合计 100%", range: range, end: end,
                   points: chartDue ? points(.cpuTotal) { $0.cpu?.total } : nil)
        let tier = sample.memory?.pressureTier
        let detail = sample.memory.map { "已用 \(formatBytes($0.used)) / \(formatBytes($0.total))" } ?? "暂无内存读数"
        let pressure = formatPercent(sample.memory?.pressurePercent)
        memory.update(pressure + (tier.map { " · \($0.title)" } ?? ""), detail: detail, range: range, end: end,
                      points: chartDue ? points(.memPressurePercent) { $0.memory?.pressurePercent } : nil,
                      color: tier.map { Theme.textColor(Theme.color(for: $0)) })
        power.update(formatWatts(sample.systemPower, digits: 1),
                     detail: sample.systemPower == nil ? "暂无读数，请检查电池监控与硬件支持" : "SMC 系统总功率",
                     range: range, end: end, points: chartDue ? points(.systemPower) { $0.systemPower } : nil)
    }

    static func reading(for resource: String, sample: Sample) -> String? {
        switch resource {
        case "CPU": return formatPercent(sample.cpu?.total)
        case "内存", "内存压力":
            guard let m = sample.memory else { return "—" }
            return "压力 \(formatPercent(m.pressurePercent)) · 已用 \(formatBytes(m.used))"
        case "交换": return sample.memory.map { formatBytes($0.swapUsed) }
        case "磁盘": return sample.disk.map { "读 \(formatRate($0.read)) · 写 \(formatRate($0.write))" }
        case "网络": return sample.network.map { "↓ \(formatRate($0.rx)) · ↑ \(formatRate($0.tx))" }
        case "GPU": return formatPercent(sample.gpu?.utilization)
        case "温度": return sample.sensors?.hottest.map { String(format: "%.0f°C", $0) }
        case "功耗", "整机功耗": return formatWatts(sample.systemPower, digits: 1)
        default: return nil
        }
    }

    private final class ReadingTile: BoxView {
        private let value = Label("—", size: 20, weight: .semibold, digits: true)
        private let detail = Label("等待采样…", size: 11, color: Theme.muted)
        private let chart = TimeChartView(height: 66)
        private let name: String
        private let color: NSColor

        init(_ name: String, color: NSColor, percent: Bool) {
            self.name = name
            self.color = color
            super.init(frame: .zero)
            stroke = Theme.border
            radius = 9
            chart.percent = percent
            chart.floorTop = percent ? 100 : 10
            chart.leftMargin = 32
            chart.format = percent ? { String(format: "%.0f%%", $0) } : { String(format: "%.0f W", $0) }
            chart.emptyText = "暂无读数"
            let stack = VStack(spacing: 4)
            stack.add(Label(name, size: 12, weight: .medium, color: Theme.ink2)).add(value).add(detail).add(chart)
            addSubview(stack)
            stack.pin(to: self, insets: NSEdgeInsets(top: 10, left: 12, bottom: 8, right: 12))
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func chartDue(_ now: Double) -> Bool { chart.advanceDue(now: now) }

        /// `points` 为 nil 时只更新数值，小图保持上一次的样子。
        func update(_ text: String, detail: String, range: Double, end: Double, points: [ChartPoint]?, color: NSColor? = nil) {
            value.set(text, color: color ?? Theme.ink)
            self.detail.set(detail)
            guard let points else { return }
            chart.markAdvanced(end)
            chart.range = range
            chart.end = end
            chart.series = [ChartSeries(name: name, color: color ?? self.color, points: points)]
        }
    }
}
