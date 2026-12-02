// MacPulse 自身各任务（主程序、后台扫描、Python 后端…）的占用：一条按内存比例分段的条形图，
// 下面每个任务一行：色块、名称、CPU 与内存（各带一条占比细条）。

import AppKit

final class SelfTasksView: NSView {
    private let stacked = MeterView(height: 8)
    private let rows = VStack(spacing: 7)
    private var rowViews: [(swatch: BoxView, name: Label, cpu: Label, cpuBar: MeterView, memory: Label, memoryBar: MeterView, line: NSView)] = []
    /// 同一个任务始终用同一种颜色（按首次出现的顺序分配）。
    private var colors: [String: NSColor] = [:]
    private static let palette: [NSColor] = [Theme.s1, Theme.s4, Theme.s3, Theme.s5, Theme.s2, Theme.s7]

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = VStack(spacing: 8)
        stack.add(TitledDivider("各任务占用"))
        let header = HStack(spacing: 8)
        let cpuTitle = Label("CPU", size: 10.5, color: Theme.muted), memoryTitle = Label("内存", size: 10.5, color: Theme.muted)
        cpuTitle.alignment = .right
        memoryTitle.alignment = .right
        header.add(Label("任务", size: 10.5, color: Theme.muted)).addSpacer()
            .add(cpuTitle.constrain(width: 92))
            .add(memoryTitle.constrain(width: 110))
        stack.add(stacked).add(header, spacingAfter: 4).add(rows)
        stacked.toolTip = "按内存占用的比例分段"
        addSubview(stack)
        stack.pin(to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func color(_ task: String) -> NSColor {
        if let color = colors[task] { return color }
        let color = SelfTasksView.palette[colors.count % SelfTasksView.palette.count]
        colors[task] = color
        return color
    }

    func update(_ usage: SelfUsage) {
        // 固定任务始终列出（没在运行时为 nil），其他出现的任务追加在后面
        var byName: [String: (cpu: Double, memory: Double)] = [:]
        for part in usage.parts { byName[part.name] = (part.cpu, part.memory) }
        let names = SelfUsage.fixedTasks + usage.parts.map(\.name).filter { !SelfUsage.fixedTasks.contains($0) }
        let entries = names.map { (name: $0, value: byName[$0]) }
        let parts = usage.parts
        let totalMemory = max(1, parts.reduce(0) { $0 + $1.memory })
        let totalCPU = parts.reduce(0) { $0 + $1.cpu }
        for name in names { _ = color(name) }
        stacked.segments = parts.map { ($0.memory / totalMemory, color($0.name)) }
        while rowViews.count < entries.count {
            let swatch = BoxView(fill: Theme.s1, radius: 2.5)
            swatch.constrain(width: 10, height: 10)
            let name = Label("", size: 12, color: Theme.ink)
            let cpu = Label("", size: 11.5, weight: .medium, digits: true), memory = Label("", size: 11.5, weight: .medium, digits: true)
            cpu.alignment = .right
            memory.alignment = .right
            let cpuBar = MeterView(height: 4), memoryBar = MeterView(height: 4)
            func cell(_ value: Label, _ bar: MeterView, width: CGFloat) -> NSView {
                let column = VStack(spacing: 3)
                column.add(value).add(bar)
                column.constrain(width: width)
                return column
            }
            let line = HStack(spacing: 8)
            line.add(swatch).add(name).addSpacer(minimum: 6).add(cell(cpu, cpuBar, width: 92)).add(cell(memory, memoryBar, width: 110))
            rows.add(line)
            rowViews.append((swatch, name, cpu, cpuBar, memory, memoryBar, line))
        }
        for (index, row) in rowViews.enumerated() {
            row.line.isHidden = index >= entries.count
            guard index < entries.count else { continue }
            let entry = entries[index], tint = color(entry.name)
            row.name.set(entry.name, color: entry.value == nil ? Theme.muted : Theme.ink)
            row.cpuBar.color = Theme.color(for: .cpu)
            row.memoryBar.color = Theme.color(for: .mem)
            guard let value = entry.value else {
                // 没在运行：色块变淡，读数显示“未运行”，细条清空
                row.swatch.fill = tint.withAlphaComponent(0.3)
                row.cpu.set("未运行", color: Theme.muted)
                row.memory.set("—", color: Theme.muted)
                row.cpuBar.fraction = 0
                row.memoryBar.fraction = 0
                continue
            }
            row.swatch.fill = tint
            row.cpu.set(String(format: value.cpu < 10 ? "%.1f%%" : "%.0f%%", value.cpu), color: Theme.ink)
            row.memory.set(formatBytes(value.memory), color: Theme.ink)
            // 细条表示该任务占 MacPulse 合计的比例
            row.cpuBar.fraction = totalCPU > 0 ? value.cpu / totalCPU : 0
            row.memoryBar.fraction = value.memory / totalMemory
        }
        stacked.isHidden = parts.isEmpty
    }
}
