// 性能监控 · 监控分栏：各监控项的卡片（读数、历史曲线、组成、进程列表）与 MacPulse 自身占用。

import AppKit

/// 一张监控卡片的公共骨架。
final class MetricCardView: CardView {
    let metric: Metric
    let sub = Label("", size: 12, color: Theme.ink2)
    let ring = RingView(diameter: 44, lineWidth: 5)
    let number = Label("—", size: 22, weight: .semibold, digits: true)
    let note = Label("", size: 12, color: Theme.ink2)
    let headline = HStack(spacing: 10, alignment: .centerY)
    let chart = TimeChartView()
    let extra = VStack(spacing: 10)
    private(set) var isOn = true

    init(metric: Metric, on: Bool, tip: String? = nil, onToggle: @escaping (Bool) -> Void, onMove: @escaping (Int) -> Void) {
        self.metric = metric
        super.init(frame: .zero)
        setPadding(NSEdgeInsets(top: 14, left: 18, bottom: 16, right: 18))
        isOn = on
        let title = HStack(spacing: 8)
        title.add(Label(metric.title, size: 15, weight: .semibold))
        if let tip = tip { title.add(InfoTip(tip)) }
        title.add(sub).addSpacer()
        title.add(ActionButton("", symbol: "arrow.up", style: .icon, tip: "上移此卡片") { onMove(-1) })
        title.add(ActionButton("", symbol: "arrow.down", style: .icon, tip: "下移此卡片") { onMove(1) })
        title.add(ToggleSwitch(on, label: (on ? "关闭" : "开启") + metric.title + "监控", handler: onToggle))
        content.add(title)
        guard on else {
            sub.set("已关闭")
            alphaValue = 0.75
            return
        }
        ring.colors = [Theme.color(for: metric)]
        content.add(headline)
        content.add(extra)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 默认的读数区：环形 + 大数字 + 说明。
    func useRingHeadline(showRing: Bool = true) {
        let texts = VStack(spacing: 0)
        texts.add(number, fill: false).add(note, fill: false)
        if showRing { headline.add(ring) }
        headline.add(texts).addSpacer()
    }
}

/// 可展开的程序列表（磁盘、网络、GPU）。
final class ProcessDisclosure: NSView {
    private let button: ActionButton
    private let countLabel = Label("", size: 11.5, color: Theme.muted, digits: true)
    private let status = Label("", size: 11.5, color: Theme.muted, lines: 2)
    let table: ProcessTableView
    private(set) var isOpen = false
    var onToggle: ((Bool) -> Void)?

    init(table: ProcessTableView, title: String = "实时程序占用") {
        self.table = table
        var toggle: (() -> Void)?
        button = ActionButton(title, symbol: "chevron.right", style: .link) { toggle?() }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let head = HStack(spacing: 8)
        head.add(button).add(countLabel).addSpacer()
        let stack = VStack(spacing: 6)
        stack.add(Divider()).add(head).add(status).add(table)
        addSubview(stack)
        stack.pin(to: self)
        status.isHidden = true
        table.isHidden = true
        toggle = { [weak self] in self?.setOpen(!(self?.isOpen ?? false)) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setOpen(_ open: Bool) {
        guard open != isOpen else { return }
        isOpen = open
        button.image = .symbol(open ? "chevron.down" : "chevron.right", size: 11)
        table.isHidden = !open
        status.isHidden = !open
        onToggle?(open)
    }

    func update(count: Int, note: String, unit: String = "进程") {
        countLabel.set(count > 0 ? "全部 \(count) 个\(unit)" : "")
        status.set(note)
    }
}

final class PerformanceMonitorView: NSView, PerformanceTab {
    private let context: PerformanceContext
    private let preferences = PerfPreferences.shared
    private let stack = VStack(spacing: 14)
    private let grid = AdaptiveGrid(minimumColumnWidth: 380, maximumColumns: 2)
    private let barSettings = MenuBarSettingsView()
    private var cards: [Metric: MetricCardView] = [:]
    private var updaters: [(view: NSView, update: (Sample) -> Void)] = []
    private var processTables: [NSView] = []
    private var chartRefreshers: [(view: NSView, refresh: () -> Void)] = []
    private var volumeMounts: [String] = []
    private var openDisclosures: Set<String> = []
    private var lastChartDraw = 0.0
    private var visibleCharts: Set<ObjectIdentifier> = []
    private var usageCard: CardView!
    private var usageCPU = Label("—", size: 13, weight: .semibold, digits: true), usageMemory = Label("—", size: 13, weight: .semibold, digits: true)
    private let usageCPUChart = TimeChartView(height: 150), usageMemoryChart = TimeChartView(height: 150)
    private let usageStatus = Label("", size: 11.5, color: Theme.muted, lines: 2)
    private let usageDetails = Label("", size: 11.5, color: Theme.ink2, lines: 0)
    private let storageCard = SelfStorageCardView()

    init(_ context: PerformanceContext) {
        self.context = context
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        stack.pin(to: self)
        preferences.onError = { [weak self] message in self?.context.page?.toast(message) }
        barSettings.onChange = { [weak self] in self?.rebuild() }
        buildUsageCard()
        storageCard.onOpen = { [weak self] path in self?.context.page?.windowController?.showPage("browse", route: path) }
        stack.add(barSettings).add(grid).add(usageCard).add(storageCard)
        rebuild()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var attention: Attention {
        var value = Attention()
        value.livePage = true
        value.processLists = processTables.contains { !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty }
        value.networkProcesses = openDisclosures.contains("net") && preferences.isOn("net") && cards[.net]?.visibleRect.isEmpty == false
        value.gpuProcesses = openDisclosures.contains("gpu") && preferences.isOn("gpu") && cards[.gpu]?.visibleRect.isEmpty == false
        return value
    }

    func activate() { storageCard.refresh() }

    func viewportChanged() {
        if let sample = context.latest { update(sample) }
    }

    func configChanged() {
        preferences.reload()
        barSettings.rebuild()
        rebuild()
    }

    /// 滚动到某一项（从面板或工具栏跳转）；返回要滚动到的视图。
    func reveal(_ key: String) -> NSView? {
        if key == "usage" { return usageCard }
        guard let metric = Metric(rawValue: key), let card = cards[metric] else { return nil }
        if !card.isOn { context.page?.toast("该监控项已关闭，可在卡片中开启") }
        else if key == "disk" || key == "net" {
            openDisclosures.insert(key)
            rebuild()
        }
        return cards[metric]
    }

    // MARK: 构建

    private func rebuild() {
        cards.removeAll()
        updaters.removeAll()
        chartRefreshers.removeAll()
        processTables.removeAll()
        visibleCharts.removeAll()
        var views: [NSView] = []
        let volumes = context.latest?.volumes ?? []
        volumeMounts = volumes.map(\.mount)
        for key in preferences.order {
            guard let metric = Metric(rawValue: key) else { continue }
            let on = preferences.isOn(key)
            let tip = metric == .sensors ? "默认显示 CPU 温度曲线。点击其他设备卡片叠加对应曲线，再次点击已选卡片可隐藏它，至少保留一条曲线，并记住选择。缺失读数与采集间断会留空；风扇转速为只读监测。" : nil
            let card = MetricCardView(metric: metric, on: on, tip: tip, onToggle: { [weak self] value in
                self?.preferences.setMonitored(key, value)
                self?.barSettings.rebuild()
                self?.rebuild()
                self?.context.page?.attentionChanged()
            }, onMove: { [weak self] delta in
                self?.preferences.move(key, by: delta)
                self?.rebuild()
            })
            cards[metric] = card
            views.append(card)
            if on { configure(card) }
            // 其他磁盘（第二块内置磁盘、外接磁盘）：放在「磁盘」卡片后面，随它开关
            if metric == .disk, on {
                for (index, volume) in volumes.enumerated() { views.append(makeVolumeCard(volume, number: index + 2)) }
            }
        }
        grid.setItems(views)
        historyChanged()
        if let latest = context.latest { update(latest) }
    }

    private func stats(_ card: MetricCardView) -> StatRowView {
        let view = StatRowView()
        card.extra.add(view)
        return view
    }

    private func processTable(_ columns: [ProcessTableView.Column], nameTitle: String = "进程", kill: Bool = true) -> ProcessTableView {
        let table = ProcessTableView(nameTitle: nameTitle, columns: columns, showsKill: kill)
        table.onKill = { [weak self] row in self?.context.kill(row) }
        processTables.append(table)
        return table
    }

    private func addUpdater(_ view: NSView, _ update: @escaping (Sample) -> Void) {
        updaters.append((view, update))
    }

    private func addChart(_ card: MetricCardView, legend: [(String, NSColor)]? = nil, percent: Bool, floorTop: Double = 10e3,
                          format: ((Double) -> String)? = nil, series: @escaping () -> [ChartSeries]) {
        if let legend = legend { card.content.add(legendView(legend)) }
        card.chart.percent = percent
        card.chart.floorTop = floorTop
        card.chart.format = format
        card.content.add(card.chart)
        let chart = card.chart
        chartRefreshers.append((view: chart, refresh: { [weak self] in
            guard let self = self else { return }
            chart.range = self.context.range
            chart.end = Date().timeIntervalSince1970
            chart.series = series()
        }))
    }

    private func configure(_ card: MetricCardView) {
        let context = self.context
        let color = Theme.color(for: card.metric)
        // 布局顺序：标题 → 读数 → 图表 → 组成与进程
        card.content.removeArrangedSubview(card.extra)
        switch card.metric {
        case .cpu:
            card.useRingHeadline()
            addChart(card, percent: true) { [context.series("CPU", color, .cpuTotal) { $0.cpu?.total }] }
            let bars = BarColumnsView(height: 54)
            card.extra.add(bars)
            let statRow = stats(card)
            let status = Label("", size: 11.5, color: Theme.muted)
            let table = processTable([.init(title: "CPU", width: 70, text: { $0.cpu.map { String(format: "%.1f%%", $0) } ?? "—" })])
            card.extra.add(status).add(table)
            var processSampledAt = -Double.infinity
            let machine = context.core.engine.machine
            addUpdater(card) { sample in
                guard let cpu = sample.cpu else { return }
                card.sub.set([machine.cpuName, "\(cpu.cores.count) 核"].filter { !$0.isEmpty }.joined(separator: " · "))
                card.sub.toolTip = machine.performanceCores > 0 ? "\(machine.performanceCores) 个性能核心 · \(machine.efficiencyCores) 个能效核心" : nil
                card.ring.fractions = [cpu.total / 100]
                card.number.set(formatPercent(cpu.total))
                card.note.set("用户 \(formatPercent(cpu.user)) · 系统 \(formatPercent(cpu.system))")
                bars.bars = cpu.cores.enumerated().map { i, value in
                    BarColumnsView.Bar(value: Double(value), label: String(i + 1), color: Theme.color(for: .cpu), tip: "核心 \(i + 1)：\(Int(value))%")
                }
                statRow.set([("1 分钟负载", String(format: "%.2f", cpu.load[0])), ("5 分钟负载", String(format: "%.2f", cpu.load[1])),
                             ("15 分钟负载", String(format: "%.2f", cpu.load[2]))].map {
                    (key: $0.0, value: $0.1, tip: "最近\($0.0.replacingOccurrences(of: "负载", with: ""))内，正在运行或等待 CPU 的平均进程数。持续高于核心数说明 CPU 繁忙。")
                })
                if !table.visibleRect.isEmpty, let snapshot = sample.processes, snapshot.sampledAt != processSampledAt {
                    processSampledAt = snapshot.sampledAt
                    let rows = snapshot.rows.sorted { ($0.cpu ?? -1, $1.pid) > ($1.cpu ?? -1, $0.pid) }
                    table.setRows(rows)
                    status.set("\(rows.count) 个可读取的进程 · 按 CPU 排序")
                }
            }
        case .mem:
            card.useRingHeadline()
            addChart(card, percent: true) {
                let total = max(1, context.latest?.memory?.total ?? Double(ProcessInfo.processInfo.physicalMemory))
                return [context.series("内存", color, .memUsed, scale: { $0 / total * 100 }) { $0.memory?.usedPercent }]
            }
            let bars = BarColumnsView(height: 54)
            card.extra.add(bars)
            let statRow = stats(card)
            let status = Label("", size: 11.5, color: Theme.muted)
            let table = processTable([.init(title: "内存", width: 78, text: { formatBytes($0.memory) })])
            var processSampledAt = -Double.infinity
            card.extra.add(status).add(table)
            let help = ["App 内存": "App 及其进程正在使用的内存。", "联动内存": "必须常驻物理内存、不能被压缩或换出的内存，主要由系统内核和驱动使用。",
                        "被压缩": "为腾出空间被压缩的 App 内存。用到时再解压，比写入交换空间更快。",
                        "已缓存": "最近用过的文件留在内存中的缓存。其他 App 需要内存时会立即释放，不必担心占用。",
                        "可用": "完全没有使用的内存。macOS 会尽量把内存用作缓存，可用少不代表内存不足，请以内存压力为准。"]
            addUpdater(card) { sample in
                guard let m = sample.memory else { return }
                let pressure = m.pressure == 1 ? "正常" : m.pressure == 2 ? "警告" : m.pressure == 4 ? "严重" : "未知"
                card.sub.set("内存压力 \(pressure) · 交换 \(formatBytes(m.swapUsed))",
                             color: m.pressure == 4 ? Theme.critical : m.pressure == 2 ? Theme.warning : Theme.ink2)
                card.sub.toolTip = "交换空间 \(formatBytes(m.swapUsed)) / \(formatBytes(m.swapTotal))"
                card.ring.fractions = [m.usedPercent / 100]
                card.number.set(formatBytes(m.used))
                card.note.set("已用 \(formatPercent(m.usedPercent)) · 共 \(formatBytes(m.total))")
                let segments: [(String, Double, NSColor)] = [("App 内存", m.app, Theme.s1), ("联动内存", m.wired, Theme.s2), ("被压缩", m.compressed, Theme.s3),
                                                           ("已缓存", m.cached, Theme.s4), ("可用", m.free, Theme.muted)]
                bars.bars = segments.map { name, value, color in
                    let p = m.total > 0 ? value / m.total * 100 : 0
                    return BarColumnsView.Bar(value: p, label: formatPercent(p), color: color, tip: "\(name)：\(formatBytes(value))（\(formatPercent(p))）\n\(help[name] ?? "")")
                }
                statRow.set(segments.map { (key: $0.0, value: formatBytes($0.1), tip: help[$0.0]) })
                if !table.visibleRect.isEmpty, let snapshot = sample.processes, snapshot.sampledAt != processSampledAt {
                    processSampledAt = snapshot.sampledAt
                    let rows = snapshot.rows.sorted { ($0.memory, $1.pid) > ($1.memory, $0.pid) }
                    table.setRows(rows)
                    status.set("\(rows.count) 个可读取的进程 · 按内存排序")
                }
            }
        case .net:
            let down = MeterView(height: 6, color: Theme.rateA), up = MeterView(height: 6, color: Theme.rateB)
            let downValue = Label("—", size: 13, weight: .medium, digits: true), upValue = Label("—", size: 13, weight: .medium, digits: true)
            let rates = VStack(spacing: 6)
            for (symbol, meter, value) in [("↓", down, downValue), ("↑", up, upValue)] {
                let row = HStack(spacing: 8)
                value.alignment = .right
                value.constrain(width: 92)
                row.add(Label(symbol, size: 13, color: Theme.ink2).constrain(width: 12)).add(meter).add(value)
                rates.add(row)
            }
            card.headline.add(rates)
            addChart(card, legend: [("下载", Theme.rateA), ("上传", Theme.rateB)], percent: false) {
                [context.series("下载", Theme.rateA, .netRx) { $0.network?.rx }, context.series("上传", Theme.rateB, .netTx) { $0.network?.tx }]
            }
            let statRow = stats(card)
            let table = processTable([.init(title: "下载", width: 84, text: { formatRate($0.netIn) }), .init(title: "上传", width: 84, text: { formatRate($0.netOut) })])
            let disclosure = makeDisclosure("net", table, card)
            let chart = card.chart
            addUpdater(card) { [weak self] sample in
                guard let n = sample.network else { return }
                card.sub.set(n.interface.isEmpty ? "未连接网络" : n.interface + (n.ip.isEmpty ? "" : " · " + n.ip))
                // 速率条的长度相对图表纵轴的上限，与下方图表同一刻度
                let top = chart.series.reduce(10e3) { top, series in
                    series.points.reduce(top) { max($0, $1.peak ?? $1.value ?? 0) }
                }
                let scale = niceTicks(0, top, 3).ticks.last ?? top
                down.fraction = n.rx / scale; up.fraction = n.tx / scale
                downValue.set(formatRate(n.rx)); upValue.set(formatRate(n.tx))
                statRow.set([(key: "开机以来下载", value: formatBytes(n.rxTotal), tip: "当前网络接口自开机以来接收的数据总量。"),
                             (key: "开机以来上传", value: formatBytes(n.txTotal), tip: "当前网络接口自开机以来发送的数据总量。")])
                self?.updateIO(disclosure, sample, kind: "net")
            }
        case .gpu:
            card.useRingHeadline()
            addChart(card, percent: true) { [context.series("GPU", color, .gpuUtil) { $0.gpu?.utilization }] }
            let statRow = stats(card)
            let table = processTable([.init(title: "GPU 时间", width: 96, text: { $0.gpuMs.map { String(format: "%.1f ms/s", $0) } ?? "—" })], nameTitle: "应用", kill: false)
            table.displayName = { $0.displayName }
            table.subtitle = { _ in "" }
            table.toolTip = "按采样期间的 GPU 执行时间排行，单位为毫秒／秒。并行队列的时间可能重叠，不能与整块 GPU 利用率直接相加或比较。"
            let disclosure = makeDisclosure("gpu", table, card, title: "全部程序")
            addUpdater(card) { sample in
                let g = sample.gpu ?? GPUSample()
                card.sub.set(sample.gpu == nil ? "未检测到 GPU" : [g.name, g.cores.map { "\($0) 核" } ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                card.ring.fractions = [(g.utilization ?? 0) / 100]
                card.number.set(formatPercent(g.utilization))
                card.note.set("利用率")
                var items: [(key: String, value: String, tip: String?)] = []
                if let v = g.renderer { items.append(("渲染器", formatPercent(v), "GPU 渲染单元（着色与像素处理）的使用率。")) }
                if let v = g.tiler { items.append(("拼贴器", formatPercent(v), "GPU 几何处理单元的使用率。")) }
                if let v = g.memory { items.append(("显存占用", formatBytes(v), "GPU 当前占用的内存。Apple 芯片的 GPU 与系统共享内存。")) }
                statRow.set(items)
                guard disclosure.isOpen else { return }
                guard sample.processesFresh || table.count == 0 else { return }
                let apps = sample.processes?.gpuApps ?? []
                // 每个应用用其中占用最高的进程代表，数值为该应用的合计
                table.setRows(apps.compactMap { app in
                    guard var row = app.group.rows.first else { return nil }
                    row.gpuMs = app.gpuMs
                    return row
                })
                table.isHidden = apps.isEmpty
                disclosure.update(count: apps.count, note: sample.processes == nil ? "正在统计 GPU 应用…" : apps.isEmpty
                    ? (sample.processes!.gpuSupported ? "当前采样内没有活跃的 GPU 应用" : "此系统暂不提供应用的 GPU 时间") : "\(apps.count) 个应用 · 按 GPU 时间排序", unit: "应用")
            }
        case .sensors:
            card.useRingHeadline(showRing: false)
            // 每个设备固定一种颜色，卡片上的色条就是图例
            let palette = [Theme.series[1], Theme.series[0], Theme.series[2], Theme.series[6]]
            var colors: [String: NSColor] = [:]
            for (index, group) in SensorSample.groups.enumerated() { colors[group.key] = palette[index % palette.count] }
            addChart(card, percent: false, floorTop: 100, format: { String(format: "%.0f°C", $0) }) {
                SensorSample.groups.compactMap { group -> ChartSeries? in
                    guard context.temperatureKeys.contains(group.key), let metric = PerfMetric.temperature(group.key) else { return nil }
                    return context.series(group.name, colors[group.key] ?? color, metric) { $0.sensors?.value(group.key) }
                }
            }
            let tiles = SensorTilesView(selected: context.temperatureKeys, colors: colors) { [weak self] key, _ in
                guard let self = self else { return }
                self.context.temperatureKeys = TemperatureSelection.toggle(self.context.temperatureKeys, key: key)
                UserDefaults.standard.set(TemperatureSelection.encode(self.context.temperatureKeys), forKey: TemperatureSelection.defaultsKey)
                if let latest = self.context.latest { self.update(latest) }
                self.refreshCharts(force: true)
            }
            let readouts = VStack(spacing: 8)
            card.extra.add(tiles).add(readouts)
            var signature = "", fanValues: [(Label, MeterView)] = []
            addUpdater(card) { sample in
                let sensor = sample.sensors ?? SensorSample()
                let shown = SensorSample.groups.filter { context.temperatureKeys.contains($0.key) }
                let names = shown.count == SensorSample.groups.count ? "全部设备" : shown.map(\.name).joined(separator: "、")
                // 读数显示所选设备里最热的一个
                let hottest = shown.compactMap { group in sensor.value(group.key).map { (group.name, $0) } }.max { $0.1 < $1.1 }
                card.sub.set("\(names)温度曲线 · \(sensor.fans.count) 个风扇")
                card.sub.toolTip = hottest == nil ? (sensor.reason ?? "当前未提供所选设备的温度读数。") : nil
                card.number.set(hottest.map { String(format: "%.0f°C", $0.1) } ?? "—")
                card.note.set(hottest.map { shown.count == 1 ? "\($0.0) 当前温度" : "当前最高 · \($0.0)" } ?? "暂无温度读数")
                card.chart.emptyText = "暂无\(names)温度数据"
                tiles.update(sensor, selected: context.temperatureKeys)
                let structure = "\(sensor.temperatures.isEmpty)#" + sensor.fans.map(\.name).joined(separator: "|")
                if structure != signature {
                    signature = structure
                    readouts.removeAll()
                    fanValues = []
                    if sensor.temperatures.isEmpty { readouts.add(Label(sensor.reason ?? "当前设备未提供可读取的温度。", size: 12, color: Theme.muted, lines: 2)) }
                    if sensor.fans.isEmpty { readouts.add(Label("未检测到可读取的风扇；设备可能采用无风扇设计。", size: 12, color: Theme.muted, lines: 2)) }
                    for fan in sensor.fans {
                        let value = Label("", size: 12.5, weight: .semibold, digits: true), meter = MeterView(height: 5)
                        let line = HStack()
                        line.add(Label(fan.name, size: 12.5)).addSpacer().add(value)
                        readouts.add(line, spacingAfter: 4).add(meter)
                        fanValues.append((value, meter))
                    }
                }
                for (fan, views) in zip(sensor.fans, fanValues) {
                    views.0.set("\(Int(fan.rpm.rounded()).formatted()) RPM")
                    views.1.fraction = min(1, max(0, fan.rpm) / (fan.maxRpm ?? 7000))
                }
            }
        case .battery:
            card.useRingHeadline()
            addChart(card, percent: true) { [context.series("电量", color, .batteryPercent) { $0.battery?.present == true ? $0.battery?.percentage : nil }] }
            let statRow = stats(card)
            addUpdater(card) { sample in
                guard let b = sample.battery else { return }
                let condition = PanelViewController.conditionText(b.condition)
                card.sub.set(!b.present ? "此设备没有电池" : condition.isEmpty ? "电池状态" : condition)
                card.ring.fractions = [(b.health ?? 0) / 100]
                card.number.set(b.present ? formatPercent(b.health) : "—")
                card.note.set("最大容量 / 设计容量")
                card.note.toolTip = b.present ? "健康度反映当前最大充电容量相对设计容量的比例，具体状态以 macOS 为准。" : "台式 Mac 或未连接电池的设备不会产生电池读数。"
                let power = PanelViewController.powerText(b.powerSource)
                statRow.set([("电量", formatPercent(b.percentage)), ("循环次数", b.cycles.map(String.init) ?? "—"), ("电源", power.isEmpty ? "—" : power),
                             ("温度", b.temperature.map { String(format: "%.1f°C", $0) } ?? "—")])
            }
        case .disk:
            card.useRingHeadline()
            addChart(card, legend: [("读取", Theme.rateA), ("写入", Theme.rateB)], percent: false) {
                [context.series("读取", Theme.rateA, .diskRead) { $0.disk?.read }, context.series("写入", Theme.rateB, .diskWrite) { $0.disk?.write }]
            }
            let statRow = stats(card)
            let table = processTable([.init(title: "读取", width: 84, text: { formatRate($0.diskRead) }), .init(title: "写入", width: 84, text: { formatRate($0.diskWrite) })])
            let disclosure = makeDisclosure("disk", table, card)
            addUpdater(card) { [weak self] sample in
                guard let d = sample.disk else { return }
                let low = d.free.map { $0 < context.core.alertFreeBytes } ?? false
                card.sub.set((d.volume.isEmpty ? "数据卷" : d.volume) + (low ? " · 空间不足" : ""), color: low ? Theme.critical : Theme.ink2)
                var tip = "容量：启动数据卷；读写：所属物理磁盘（包括同盘其他卷）"
                if !d.physicalStores.isEmpty { tip += "\n设备：" + d.physicalStores.joined(separator: "、") }
                if !d.ioAvailable { tip += "\n当前无法取得物理磁盘读写统计" }
                if !d.sharedWith.isEmpty { tip += "\n与 \(d.sharedWith.joined(separator: "、")) 共享物理磁盘，读写不能按卷相加" }
                card.sub.toolTip = tip
                card.ring.fractions = [(d.usedPercent ?? 0) / 100]
                card.ring.colors = [low ? Theme.critical : Theme.color(for: .disk)]
                // 与内存卡片一致：主数值为已用量，第二行为已用比例与可用空间
                card.number.set(d.total.flatMap { total in d.free.map { formatBytes(total - $0) } } ?? "—")
                card.note.set(d.free.map { "已用 \(formatPercent(d.usedPercent)) · 可用 \(formatBytes($0))" } ?? "")
                card.note.toolTip = d.total.map { "共 \(formatBytes($0))" }
                statRow.set([(key: "读取", value: formatRate(d.read), tip: "每秒从磁盘读取的数据量。"), (key: "写入", value: formatRate(d.write), tip: "每秒写入磁盘的数据量。"),
                             (key: "开机以来读取", value: d.readTotal.map(formatBytes) ?? "—", tip: "自开机以来从此卷所属物理磁盘读取的数据总量，包括同一物理磁盘上的其他卷。"),
                             (key: "开机以来写入", value: d.writeTotal.map(formatBytes) ?? "—", tip: "自开机以来写入此卷所属物理磁盘的数据总量，包括同一物理磁盘上的其他卷。")])
                self?.updateIO(disclosure, sample, kind: "disk")
            }
        }
        card.content.add(card.extra)
    }

    private func makeDisclosure(_ key: String, _ table: ProcessTableView, _ card: MetricCardView, title: String = "实时程序占用") -> ProcessDisclosure {
        let disclosure = ProcessDisclosure(table: table, title: title)
        card.extra.add(disclosure)
        disclosure.setOpen(openDisclosures.contains(key))
        disclosure.onToggle = { [weak self] open in
            guard let self = self else { return }
            if open { self.openDisclosures.insert(key) } else { self.openDisclosures.remove(key) }
            self.context.page?.attentionChanged()
            if let latest = self.context.latest { self.update(latest) }
        }
        return disclosure
    }

    /// 磁盘、网络的进程列表：按读写（收发）合计排序；未展开时只更新数量。
    private func updateIO(_ disclosure: ProcessDisclosure, _ sample: Sample, kind: String) {
        guard let snapshot = sample.processes else { disclosure.update(count: 0, note: "正在统计程序占用…"); return }
        let total: (ProcessRow) -> Double? = kind == "disk" ? { $0.diskTotal } : { $0.netTotal }
        let supported = kind == "disk" ? snapshot.diskSupported : snapshot.netSupported
        let measured = snapshot.rows.filter { total($0) != nil }.count
        let note = !supported ? (kind == "disk" ? "当前权限无法读取进程磁盘统计" : (snapshot.netReason.isEmpty ? "当前无法读取程序网络占用" : snapshot.netReason))
            : "\(snapshot.rows.count) 个进程 · \(measured) 个提供\(kind == "disk" ? "读写" : "网络")读数 · 按合计速率排序"
        disclosure.update(count: snapshot.rows.count, note: note)
        guard disclosure.isOpen, sample.processesFresh || disclosure.table.count == 0 else { return }
        disclosure.table.setRows(snapshot.rows.sorted { (total($0) ?? -1, $1.pid) > (total($1) ?? -1, $0.pid) })
    }

    private func makeVolumeCard(_ volume: VolumeSample, number: Int) -> NSView {
        let card = CardView(padding: NSEdgeInsets(top: 14, left: 18, bottom: 16, right: 18))
        let sub = Label("\(volume.name) · \(volume.isInternal ? "内置" : "外接")", size: 12, color: Theme.ink2)
        sub.toolTip = volume.mount
        let title = HStack(spacing: 8)
        title.add(Label("磁盘 \(number)", size: 15, weight: .semibold)).add(sub).addSpacer()
        let ring = RingView(diameter: 44, lineWidth: 5, colors: [Theme.color(for: .disk)])
        let numberLabel = Label("—", size: 22, weight: .semibold, digits: true), note = Label("", size: 12, color: Theme.ink2)
        let texts = VStack(spacing: 0)
        texts.add(numberLabel, fill: false).add(note, fill: false)
        let headline = HStack(spacing: 10)
        headline.add(ring).add(texts).addSpacer()
        let chart = TimeChartView()
        chart.emptyText = "其他磁盘的读写只显示当前会话"
        let statRow = StatRowView()
        card.content.add(title).add(headline).add(legendView([("读取", Theme.rateA), ("写入", Theme.rateB)])).add(chart).add(statRow)
        let mount = volume.mount
        chartRefreshers.append((view: chart, refresh: { [weak self] in
            guard let self = self else { return }
            let recent = self.context.core.engine.recent()
            func points(_ value: (VolumeSample) -> Double?) -> [ChartPoint] {
                recent.map { sample in ChartPoint(t: sample.t, value: sample.volumes.first { $0.mount == mount }.flatMap(value), peak: nil, gap: false) }
            }
            chart.range = min(self.context.range, 600)
            chart.end = Date().timeIntervalSince1970
            chart.series = [ChartSeries(name: "读取", color: Theme.rateA, points: points { $0.read }),
                            ChartSeries(name: "写入", color: Theme.rateB, points: points { $0.write })]
        }))
        addUpdater(card) { sample in
            guard let v = sample.volumes.first(where: { $0.mount == mount }), let total = v.total, let free = v.free, total > 0 else { return }
            let used = (total - free) / total * 100
            ring.fractions = [used / 100]
            numberLabel.set(formatBytes(total - free))
            note.set("已用 \(formatPercent(used)) · 可用 \(formatBytes(free))")
            statRow.set([("读取", formatRate(v.read)), ("写入", formatRate(v.write)), ("总容量", formatBytes(total)), ("可用", formatBytes(free))])
        }
        return card
    }

    // MARK: MacPulse 自身占用

    private func buildUsageCard() {
        usageCard = CardView()
        usageCard.addHeader("MacPulse 程序占用", tip: "包含主程序和后台扫描。CPU 按整机全部核心归一化，100% 表示全部核心占满；内存为实际占用。")
        usageCPUChart.percent = false
        usageCPUChart.format = { String(format: $0 < 10 ? "%.1f%%" : "%.0f%%", $0) }
        usageCPUChart.floorTop = 1
        usageMemoryChart.format = { formatBytes($0) }
        usageMemoryChart.floorTop = 1e6
        let columns = HStack(spacing: 18, alignment: .top)
        columns.distribution = .fillEqually
        for (title, value, chart) in [("CPU", usageCPU, usageCPUChart), ("内存", usageMemory, usageMemoryChart)] {
            let head = HStack(spacing: 8)
            head.add(Label(title, size: 12.5, color: Theme.ink2)).add(value).addSpacer()
            let column = VStack(spacing: 6)
            column.add(head).add(chart)
            columns.add(column)
        }
        usageCard.content.add(columns).add(usageDetails).add(usageStatus)
    }

    // MARK: 刷新

    func historyChanged() { refreshCharts(force: true) }

    private func refreshCharts(force: Bool) {
        let now = Date().timeIntervalSince1970
        // 重绘间隔约等于图上一个像素对应的时间：长时间范围不必每秒重画
        let interval = max(1, context.range / 720)
        let due = force || now - lastChartDraw >= interval
        if due { lastChartDraw = now }
        var shown = Set<ObjectIdentifier>()
        // 历史变化也只更新可见图表；刚滚入屏幕的图表立即补齐最新数据。
        for entry in chartRefreshers where !entry.view.visibleRect.isEmpty {
            let id = ObjectIdentifier(entry.view)
            shown.insert(id)
            if due || !visibleCharts.contains(id) { entry.refresh() }
        }
        let color = Theme.color(for: .cpu), memoryColor = Theme.color(for: .mem)
        for (chart, metric, name, color) in [(usageCPUChart, PerfMetric.selfCPU, "CPU", color),
                                           (usageMemoryChart, PerfMetric.selfMemory, "内存", memoryColor)]
            where !chart.visibleRect.isEmpty {
            let id = ObjectIdentifier(chart)
            shown.insert(id)
            guard due || !visibleCharts.contains(id) else { continue }
            chart.range = context.range
            chart.end = now
            chart.series = [context.series(name, color, metric) {
                metric == .selfCPU ? $0.selfUsage?.cpu : $0.selfUsage?.memory
            }]
        }
        visibleCharts = shown
    }

    func update(_ sample: Sample) {
        storageCard.refresh()
        if sample.volumes.map(\.mount) != volumeMounts, preferences.isOn("disk") { rebuild(); return }
        for entry in updaters where !entry.view.visibleRect.isEmpty { entry.update(sample) }
        if !usageCard.visibleRect.isEmpty, let usage = sample.selfUsage {
            usageCPU.set(usage.cpu.map { String(format: "%.1f%%", $0) } ?? "—")
            usageMemory.set(formatBytes(usage.memory))
            usageDetails.set(usage.parts.map { "\($0.name)：CPU \(String(format: "%.1f%%", $0.cpu)) · 内存 \(formatBytes($0.memory))" }.joined(separator: "　"))
            usageStatus.set("最近采样 \(formatClock(sample.t, seconds: true)) · 历史每 10 秒汇总，虚线为峰值 · 最多保留 \(context.core.historyConfig.days) 天，容量达到设置上限时提前清理")
        }
        refreshCharts(force: false)
    }
}
