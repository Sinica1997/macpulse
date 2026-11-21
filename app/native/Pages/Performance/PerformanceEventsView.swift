// 性能监控 · 异常事件分栏：所选时段的峰值汇总，以及按类别分组的异常事件。

import AppKit

/// 一条事件：标题行可展开，详情（说明、路径、当时活跃的进程）在展开时才创建。
final class EventRowView: BoxView {
    private let event: PerfEvent
    private let details = VStack(spacing: 8)
    private let chevron = NSImageView(image: .symbol("chevron.right", size: 10, weight: .semibold))
    private var built = false
    private(set) var isOpen = false
    var onShowApplication: ((String) -> Void)?
    var onToggle: ((Int64, Bool) -> Void)?

    static func valueText(_ event: PerfEvent) -> String {
        guard let value = event.value, value.isFinite else { return "" }
        switch event.kind {
        case "cpu", "application_cpu": return String(format: "%.1f%%", value)
        case "temperature": return String(format: "%.0f°C", value)
        case "application_memory": return String(format: "%.1f GB", value)
        case "application_disk", "application_network": return String(format: "%.1f MB/s", value)
        case "memory": return [1: "正常", 2: "警告", 4: "严重"][Int(value)] ?? String(Int(value))
        case "memory_level": return MemoryPressureTier(rawValue: Int(value))?.title ?? String(Int(value))
        case "swap_rate": return String(format: "%.1f MB/s", value)
        default: return String(format: "%.1f GB", value)
        }
    }

    init(_ event: PerfEvent, open: Bool) {
        self.event = event
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        fill = Theme.hover; radius = 8
        chevron.contentTintColor = Theme.muted
        chevron.constrain(width: 10)
        let stamp = DateFormatter()
        stamp.dateFormat = "M月d日 HH:mm:ss"
        let header = HStack(spacing: 10)
        header.add(Label(event.title, size: 13, weight: .medium))
        header.add(Label(EventRowView.valueText(event), size: 13, weight: .semibold, color: Theme.critical, digits: true))
        header.addSpacer()
        header.add(Label(stamp.string(from: Date(timeIntervalSince1970: event.ts)), size: 11.5, color: Theme.muted, digits: true)).add(chevron)
        let headerBox = NSView()
        headerBox.translatesAutoresizingMaskIntoConstraints = false
        headerBox.addSubview(header)
        header.pin(to: headerBox, insets: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12))
        headerBox.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(toggle)))
        details.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 12, right: 12)
        details.isHidden = true
        let stack = VStack(spacing: 0)
        stack.add(headerBox).add(details)
        addSubview(stack)
        stack.pin(to: self)
        if open { setOpen(true) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func toggle() {
        setOpen(!isOpen)
        onToggle?(event.id, isOpen)
    }

    private func setOpen(_ open: Bool) {
        isOpen = open
        chevron.image = .symbol(open ? "chevron.down" : "chevron.right", size: 10, weight: .semibold)
        if open, !built { build() }
        details.isHidden = !open
    }

    private func build() {
        built = true
        details.add(Label.selectable(event.message, size: 12.5, color: Theme.ink))
        if let path = event.path, !path.isEmpty {
            let label = Label.selectable(displayPath(path), size: 12, color: Theme.ink2)
            label.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
            details.add(label)
        }
        if let appKey = event.appKey, !appKey.isEmpty {
            let row = HStack()
            row.add(ActionButton("查看应用 CPU / 内存历史") { [weak self] in self?.onShowApplication?(appKey) }).addSpacer()
            details.add(row)
        }
        if event.processes.isEmpty {
            details.add(Label("此事件未采集到关联进程。", size: 12, color: Theme.muted))
        } else {
            let head = HStack(spacing: 8)
            head.add(Label("峰值时活跃的应用 / 进程", size: 11.5, color: Theme.muted)).addSpacer()
            head.add(Label("CPU", size: 11.5, color: Theme.muted).constrain(width: 64)).add(Label("内存", size: 11.5, color: Theme.muted).constrain(width: 80))
            details.add(head)
            for process in event.processes.prefix(10) {
                let name = process["app_name"] as? String ?? process["name"] as? String ?? "进程"
                var path = process["app_path"] as? String
                // 旧版异常快照只有进程名；用名称解析应用，不能用可能已复用的历史 PID。
                if path == nil, let raw = process["name"] as? String { path = ProcessApplicationIndex.shared.applicationPath(for: raw) }
                let icon = NSImageView(image: AppIconCache.shared.icon(forApp: path))
                icon.constrain(width: 18, height: 18)
                let cpu = (process["cpu"] as? NSNumber)?.doubleValue, memory = (process["mem"] as? NSNumber)?.doubleValue
                let cpuLabel = Label(cpu.map { String(format: "%.1f%%", $0) } ?? "—", size: 12, digits: true).constrain(width: 64)
                let memoryLabel = Label(memory.map(formatBytes) ?? "—", size: 12, digits: true).constrain(width: 80)
                let row = HStack(spacing: 8)
                row.add(icon).add(Label(name, size: 12.5))
                if let pid = (process["pid"] as? NSNumber)?.intValue { row.add(Label("PID \(pid)", size: 10.5, color: Theme.muted, digits: true)) }
                row.addSpacer().add(cpuLabel).add(memoryLabel)
                details.add(row)
            }
        }
        details.add(Label(event.note, size: 11.5, color: Theme.muted, lines: 0))
    }
}

final class PerformanceEventsView: NSView, PerformanceTab {
    private static let groups: [(kind: String, title: String)] = [
        ("application_cpu", "应用 CPU"), ("application_memory", "应用内存"), ("application_disk", "应用磁盘读写"),
        ("application_network", "应用网络"), ("cpu", "系统 CPU"), ("memory_level", "内存压力"), ("memory", "内存压力（旧记录）"),
        ("swap_rate", "交换读写"), ("swap_used", "交换用量"), ("temperature", "温度"),
        ("disk_free", "磁盘空间"), ("directory_growth", "目录增长"),
    ]

    private let context: PerformanceContext
    private let peaks = StatRowView()
    private let list = VStack(spacing: 14)
    private var events: [PerfEvent] = []
    private var open: Set<Int64> = []
    private var loaded = false
    private var loading = false

    init(_ context: PerformanceContext) {
        self.context = context
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let card = CardView()
        card.addHeader("峰值与异常事件", tip: "按所选时间查看峰值和异常。事件时间对应本次异常的最高读数（磁盘空间为最低值）；展开可查看当时活跃的应用。",
                       trailing: [ActionButton("刷新") { [weak self] in self?.reload() }])
        card.content.add(peaks).add(Divider()).add(list)
        addSubview(card)
        card.pin(to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var attention: Attention { Attention() }

    func activate() { reload() }
    func update(_ sample: Sample) {}
    func configChanged() {}

    func historyChanged() {
        let history = context.history
        func peak(_ metric: PerfMetric) -> Double? { history.compactMap { $0.peakValue(metric) }.max() }
        let total = context.latest?.memory?.total ?? Double(ProcessInfo.processInfo.physicalMemory)
        peaks.set([
            ("CPU 峰值", formatPercent(peak(.cpuTotal))),
            ("内存峰值", formatPercent(peak(.memUsed).map { $0 / max(1, total) * 100 })),
            ("GPU 峰值", formatPercent(peak(.gpuUtil))),
            ("最高温度", peak(.tempMax).map { String(format: "%.0f°C", $0) } ?? "—"),
        ])
        reload()
    }

    private func reload() {
        guard let store = context.core.store, !loading else { return }
        loading = true
        let range = context.range
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let rows = store.events(seconds: range, limit: 1000)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.loading = false
                self.loaded = true
                self.events = rows
                self.draw()
            }
        }
    }

    private func draw() {
        list.removeAll()
        guard !events.isEmpty else {
            list.add(Label(loaded ? "此时段暂无异常事件" : "正在读取事件…", size: 12.5, color: Theme.muted))
            return
        }
        let known = Set(PerformanceEventsView.groups.map(\.kind))
        for (kind, title) in PerformanceEventsView.groups + [("other", "其他异常")] {
            let rows = events.filter { kind == "other" ? !known.contains($0.kind) : $0.kind == kind }
            guard !rows.isEmpty else { continue }
            let section = VStack(spacing: 6)
            section.add(Label("\(title)（\(rows.count) 条）", size: 13, weight: .semibold, color: Theme.ink2), fill: false)
            for event in rows {
                let row = EventRowView(event, open: open.contains(event.id))
                row.onToggle = { [weak self] id, isOpen in
                    if isOpen { self?.open.insert(id) } else { self?.open.remove(id) }
                }
                row.onShowApplication = { [weak self] appKey in self?.context.page?.showApplication(appKey) }
                section.add(row)
            }
            list.add(section)
        }
    }
}
