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
    /// 标题行右侧、移动按钮之前的附加按钮（例如“详细”）。
    let accessories = HStack(spacing: 8)
    private(set) var isOn = true

    init(metric: Metric, on: Bool, tip: String? = nil, onToggle: @escaping (Bool) -> Void, onMove: @escaping (Int) -> Void) {
        self.metric = metric
        super.init(frame: .zero)
        setPadding(NSEdgeInsets(top: 14, left: 18, bottom: 16, right: 18))
        isOn = on
        let title = HStack(spacing: 8)
        title.add(Label(metric.title, size: 15, weight: .semibold))
        if let tip = tip { title.add(InfoTip(tip)) }
        title.add(sub).addSpacer().add(accessories)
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
    private let head = HStack(spacing: 8)
    private let column = VStack(spacing: 6)
    private let makeTable: () -> ProcessTableView
    /// 首次展开时才创建列表：默认收起的列表不建表，省去表格控件与单元格占用的内存。
    private(set) var table: ProcessTableView?
    private(set) var isOpen = false
    var onToggle: ((Bool) -> Void)?
    /// 列表当前显示的是哪一次进程遍历（避免同一份数据重复排序）。
    var shownSnapshot = -Double.infinity

    init(title: String = "实时程序占用", accessory: NSView? = nil, divider: Bool = true, makeTable: @escaping () -> ProcessTableView) {
        self.makeTable = makeTable
        var toggle: (() -> Void)?
        button = ActionButton(title, symbol: "chevron.right", style: .link) { toggle?() }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        head.add(button).add(countLabel).addSpacer()
        if let accessory = accessory { head.add(accessory) }
        if divider { column.add(Divider()) }
        column.add(head).add(status)
        addSubview(column)
        column.pin(to: self)
        status.isHidden = true
        toggle = { [weak self] in self?.setOpen(!(self?.isOpen ?? false)) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 标题行右侧的附加按钮（例如“详细”）。
    func setAccessory(_ view: NSView) { head.add(view) }

    func setOpen(_ open: Bool) {
        guard open != isOpen else { return }
        isOpen = open
        button.image = .symbol(open ? "chevron.down" : "chevron.right", size: 11)
        if open {
            if table == nil {
                let created = makeTable()
                table = created
                column.add(created)
            }
            table?.isHidden = false
        } else {
            table?.isHidden = true
            status.isHidden = true
        }
        onToggle?(open)
    }

    /// `showNote` 为假时说明只放在数量的悬停提示里（例如“按 CPU 占用排序”），不额外占一行；
    /// 读不到数据、权限不足等需要用户知道的情况才单独显示。
    func update(count: Int, note: String, unit: String = "进程", showNote: Bool? = nil) {
        countLabel.set(count > 0 ? "全部 \(count) 个\(unit)，可滚动查看" : "")
        countLabel.toolTip = note
        status.set(note)
        let visible = showNote ?? (count == 0)
        if status.isHidden == (isOpen && visible) { status.isHidden = !(isOpen && visible) }
    }
}

final class PerformanceMonitorView: NSView, PerformanceTab {
    private let context: PerformanceContext
    private let preferences = PerfPreferences.shared
    private let stack = VStack(spacing: 14)
    private let grid = AdaptiveGrid(minimumColumnWidth: 380, maximumColumns: 2)
    private let barSettings = MenuBarSettingsView()
    private var cards: [Metric: MetricCardView] = [:]
    private var updaters: [(view: NSView, metric: Metric, update: (Sample) -> Void)] = []
    private var processTables: [NSView] = []
    private var chartRefreshers: [(view: NSView, refresh: () -> Void)] = []
    private var volumeMounts: [String] = []
    /// 进程列表的展开状态：默认只展开 CPU、内存；磁盘、网络、GPU 默认收起，点开时才建表。
    /// 展开或收起会记住（下次打开窗口、页面重建后保持），避免不看的列表占用内存。
    static let disclosuresKey = "mp-perf-open-disclosures"
    private static let defaultDisclosures: Set<String> = ["cpu", "mem"]
    private var openDisclosures: Set<String> = PerformanceMonitorView.savedDisclosures()

    private static func savedDisclosures() -> Set<String> {
        guard let stored = UserDefaults.standard.stringArray(forKey: disclosuresKey) else { return defaultDisclosures }
        return Set(stored)
    }

    private func setDisclosure(_ key: String, _ open: Bool) {
        if open { openDisclosures.insert(key) } else { openDisclosures.remove(key) }
        UserDefaults.standard.set(openDisclosures.sorted(), forKey: PerformanceMonitorView.disclosuresKey)
    }
    private var lastChartDraw = 0.0
    /// 每张卡片最近一次用哪个样本（时间戳）更新过。
    private var updatedAt: [ObjectIdentifier: Double] = [:]
    private var visibleCharts: Set<ObjectIdentifier> = []
    private var usageCard: CardView!
    private var usageCPU = Label("—", size: 13, weight: .semibold, digits: true), usageMemory = Label("—", size: 13, weight: .semibold, digits: true)
    private let usageChart = DualAxisChartView(height: 120)
    private let usageTasks = SelfTasksView()
    private let storageCard = SelfStorageCardView()
    /// MacPulse 自身的内容单独成一组，排在系统监控项之后并与它们用分隔线隔开：AI 分析在上，程序占用与日志缓存并排对齐。
    private let selfGrid = AdaptiveGrid(minimumColumnWidth: 380, maximumColumns: 2)
    private let selfAnalysisCard = CardView()
    private let aiCard: PerformanceAICard

    init(_ context: PerformanceContext) {
        self.context = context
        aiCard = context.page?.resourceAnalysis ?? PerformanceAICard(context: context)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        stack.pin(to: self)
        preferences.onError = { [weak self] message in self?.context.page?.toast(message) }
        barSettings.onChange = { [weak self] in self?.rebuild() }
        buildUsageCard()
        storageCard.onOpen = { [weak self] path in self?.context.page?.windowController?.showPage("browse", route: path) }
        // AI 分析需要最新的进程读数：等待期间请求进程遍历
        aiCard.onAttentionChange = { [weak self] in self?.context.page?.attentionChanged() }
        // 两张卡片按各自内容顶部对齐、不强制等高：日志分类展开后会变高，等高会把占用曲线拉长
        selfGrid.setItems([usageCard, storageCard])
        // 先用一条与内容同宽的分隔线把 MacPulse 自身与上面的系统监控项分开；组内 AI 分析在上，两张卡片并排对齐
        stack.add(aiCard).add(barSettings).add(grid, spacingAfter: 28)
            .add(Divider(), spacingAfter: 22)
            .add(PerformanceMonitorView.sectionHeader("MacPulse 自身", caption: "本程序的占用、日志与缓存，与上面的系统监控项分开"))
            .add(selfAnalysisCard).add(selfGrid)
        rebuild()
    }

    /// 分组标题：与卡片标题同一字重、略大，下方有一行说明。
    private static func sectionHeader(_ title: String, caption: String) -> NSView {
        let texts = VStack(spacing: 2)
        texts.add(Label(title, size: 17, weight: .semibold), fill: false).add(Label(caption, size: 12, color: Theme.muted), fill: false)
        return texts
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var attention: Attention {
        var value = Attention()
        value.livePage = true
        // 核心频率只有 CPU 卡片的小卡片显示；卡片被收起或滚出视野时不必读取（每次约 3 毫秒）
        value.cpuFrequency = preferences.isOn("cpu") && cards[.cpu]?.isVisibleForUpdates == true
        value.processLists = aiCard.wantsProcesses || processTables.contains { $0.isVisibleForUpdates }
        value.networkProcesses = openDisclosures.contains("net") && preferences.isOn("net") && cards[.net]?.isVisibleForUpdates == true
        value.gpuProcesses = openDisclosures.contains("gpu") && preferences.isOn("gpu") && cards[.gpu]?.isVisibleForUpdates == true
        return value
    }

    func activate() {
        updatedAt.removeAll()
        storageCard.refresh()
        aiCard.activate()
    }

    /// 滚动时只补刷新刚滚进视野、还没用最新样本更新过的卡片和图表；其余内容等下一个样本再刷新。
    /// （之前每个滚动事件都把整页重算一遍，包括给全部进程排序、重设图表，是滚动卡顿的主要原因。）
    func viewportChanged() {
        guard let sample = context.latest else { return }
        aiCard.sampleArrived(sample)
        for entry in updaters where entry.view.isVisibleForUpdates {
            let id = ObjectIdentifier(entry.view)
            guard updatedAt[id] != sample.t else { continue }
            updatedAt[id] = sample.t
            entry.update(sample)
        }
        refreshCharts(force: false, onlyNew: true)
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
            setDisclosure(key, true)
            rebuild()
        }
        return cards[metric]
    }

    /// 进程列表的高度：表头 + 5 行，更多的进程在列表内滚动。
    static let listRowHeight: CGFloat = 28
    static let listHeight: CGFloat = 22 + 5 * listRowHeight + 2
    /// CPU、内存卡片的曲线高度：两张卡片并排时都不超过窗口高度的一半。
    static let compactChartHeight: CGFloat = 80

    /// 卡片标题行的“详细”按钮：点按弹出浮层显示详细内容，不改变卡片高度，并排的两张卡片保持对齐。
    private func detailPopover(_ card: MetricCardView, title: String, hint: String, body: NSView, onShow: @escaping () -> Void) {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = false
        let host = NSView()
        host.translatesAutoresizingMaskIntoConstraints = false
        let stack = VStack(spacing: 10)
        stack.add(Label(title, size: 13, weight: .semibold)).add(body)
        host.addSubview(stack)
        stack.pin(to: host, insets: NSEdgeInsets(top: 14, left: 16, bottom: 16, right: 16))
        host.widthAnchor.constraint(equalToConstant: 460).isActive = true
        let controller = NSViewController()
        controller.view = host
        popover.contentViewController = controller
        weak var weakButton: ActionButton?
        let button = ActionButton("详细", symbol: "chevron.down", style: .link, tip: hint) {
            guard let anchor = weakButton else { return }
            if popover.isShown { popover.performClose(nil); return }
            host.layoutSubtreeIfNeeded()
            popover.contentSize = host.fittingSize
            popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
            // 浮层显示后再刷新：图表只在可见时重画
            DispatchQueue.main.async { onShow() }
        }
        weakButton = button
        card.accessories.add(button)
    }

    /// 读数行右侧的竖排图例（CPU、内存卡片），省去单独一行。
    private func headlineLegend(_ card: MetricCardView, _ items: [(String, NSColor)]) {
        let legend = VStack(spacing: 3, alignment: .leading)
        for (name, color) in items {
            let item = HStack(spacing: 5)
            item.add(BoxView(fill: color, radius: 1.5).constrain(width: 14, height: 3)).add(Label(name, size: 11.5, color: Theme.ink2))
            legend.add(item, fill: false)
        }
        card.headline.add(legend)
    }

    // MARK: 说明文字

    private static let memoryHelp = "已用内存包括 App 内存、联动内存和被压缩的内存。判断内存是否紧张，请查看内存压力。"

    static let memoryPartHelp: [String: String] = [
        "App 内存": "App 及其进程正在使用的内存（不含可清除的部分）。占用最大的程序可在下方“实时程序占用”中按内存排序查看。",
        "联动内存": "必须常驻物理内存、不能被压缩或换出的内存，主要由系统内核、驱动和图形系统使用。通常比较稳定，过高时多与虚拟机、外接显示器或大量窗口有关。",
        "被压缩": "为腾出空间被压缩的 App 内存。用到时再解压，比写入交换空间快得多；数值持续升高说明内存开始紧张。",
        "已缓存": "最近用过的文件留在内存中的缓存。其他 App 需要内存时会立即释放，不必担心占用。",
        "可用": "完全没有使用的内存。macOS 会尽量把内存用作缓存，可用少不代表内存不足，请以内存压力为准。",
    ]

    /// 交换档位的说明：写明是速率还是用量造成的，以及对使用的影响。
    static func swapCaption(_ m: MemorySample) -> String {
        let rate = m.swapRate ?? 0
        let share = m.total > 0 ? m.swapUsed / m.total * 100 : 0
        switch m.swapTier {
        case .heavy:
            return "换入换出 \(formatRate(rate))，达到 \(formatRate(SwapTier.heavyRate))。\(SwapTier.heavy.meaning)"
        case .moderate where rate >= SwapTier.activeRate:
            return "换入换出 \(formatRate(rate))，达到 \(formatRate(SwapTier.activeRate))。\(SwapTier.moderate.meaning)"
        case .moderate:
            return "交换用量相当于物理内存的 \(formatPercent(share))，但读写只有 \(formatRate(rate))。"
                + "说明内存长期不够用、大量不常用的数据放在了交换文件里；眼下不影响速度，切换到很久没用的 App 时会慢一些。关闭常驻的大型 App 或重启可释放。"
        case .light:
            return "交换用量 \(formatBytes(m.swapUsed))，读写 \(formatRate(rate))。\(SwapTier.light.meaning)"
        case .idle:
            return "\(SwapTier.idle.meaning)"
        }
    }

    // MARK: 构建

    private func rebuild() {
        cards.removeAll()
        updaters.removeAll()
        updatedAt.removeAll()
        chartRefreshers.removeAll()
        processTables.removeAll()
        visibleCharts.removeAll()
        var views: [NSView] = []
        let volumes = context.latest?.volumes ?? []
        volumeMounts = volumes.map(\.mount)
        for key in preferences.order {
            guard let metric = Metric(rawValue: key) else { continue }
            let on = preferences.isOn(key)
            let tip = metric == .sensors ? "默认显示 CPU 温度曲线。点击其他设备卡片叠加对应曲线，再次点击已选卡片可隐藏它，至少保留一条曲线，并记住选择。缺失读数与采集间断会留空；风扇转速为只读监测。"
                : metric == .mem ? PerformanceMonitorView.memoryHelp : nil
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
        // 系统监控项的网格只放系统读数；MacPulse 自身的卡片在下方单独一组。
        // 同排的成对卡片等高（多出的空间留在卡片底部）：CPU 与内存、GPU 与温度
        let pairs: [[Metric]] = [[.cpu, .mem], [.gpu, .sensors]]
        let groups: [[NSView]] = pairs.map { pair in pair.compactMap { cards[$0] }.filter { $0.isOn } }
        grid.setItems(views, equalHeightGroups: groups)
        historyChanged()
        if let latest = context.latest { update(latest) }
    }

    private func stats(_ card: MetricCardView) -> StatRowView {
        let view = StatRowView()
        card.extra.add(view)
        return view
    }

    private func processTable(_ columns: [ProcessTableView.Column], nameTitle: String = "进程", kill: Bool = true) -> ProcessTableView {
        let table = ProcessTableView(nameTitle: nameTitle, columns: columns, showsKill: kill, maximumHeight: PerformanceMonitorView.listHeight,
                                     rowHeight: PerformanceMonitorView.listRowHeight)
        table.onKill = { [weak self] row in self?.context.kill(row) }
        table.scheduleUpdate = { [weak self, weak table] action in
            guard let self, let table, let page = self.context.page, page.isShowing(self) else { return }
            page.performWhenIdle(key: "process-\(ObjectIdentifier(table))") { [weak self] in
                guard let self, self.context.page?.isShowing(self) == true else { return }
                action()
            }
        }
        processTables.append(table)
        return table
    }

    private func addUpdater(_ view: NSView, _ update: @escaping (Sample) -> Void) {
        updaters.append((view, (view as? MetricCardView)?.metric ?? .disk, update))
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
            // 与内存卡片相同的结构（读数与图例 + 曲线 + 两块小卡片 + 前 5 个进程 + 详细），同排时逐行对齐
            let systemColor = Theme.s2
            headlineLegend(card, [("总计", color), ("系统", systemColor)])
            card.chart.chartHeight = PerformanceMonitorView.compactChartHeight
            addChart(card, percent: true) {
                [context.series("总计", color, .cpuTotal) { $0.cpu?.total }, context.series("系统", systemColor, .cpuSystem) { $0.cpu?.system }]
            }
            // 缩略：能效 / 性能核心两块小卡片 + 占用最多的程序；每个核心与系统负载折叠在“详细”里
            let efficiencyTile = CoreClusterTile(title: "能效核心", help: "处理后台任务和轻负载的低功耗核心。显示这类核心的平均使用率和当前工作频率（不计空闲时间）。", color: Theme.s3)
            let performanceTile = CoreClusterTile(title: "性能核心", help: "运行前台应用和重负载任务的高性能核心。显示这类核心的平均使用率和当前工作频率（不计空闲时间）。", color: color)
            let hasClusters = !CPUTopology.clusterTypes.isEmpty
            let tiles = HStack(spacing: 10, alignment: .top)
            tiles.distribution = .fillEqually
            tiles.add(efficiencyTile).add(performanceTile)
            if hasClusters { card.extra.add(tiles) }
            let bars = BarColumnsView(height: 54)
            let statRow = StatRowView()
            let detail = VStack(spacing: 10)
            detail.add(bars).add(statRow)
            detailPopover(card, title: "CPU 详细", hint: "每个核心的使用率与系统负载", body: detail) { [weak self] in
                if let latest = self?.context.latest { self?.update(latest, force: true) }
            }
            let disclosure = makeDisclosure("cpu", card: card, columns: [.init(title: "CPU", width: 70, text: { $0.cpu.map { String(format: "%.1f%%", $0) } ?? "—" })],
                                            title: "按 CPU 排序的程序", divider: !hasClusters) { table in
                table.toolTip = "按 CPU 占用排序，包括以系统身份运行的进程。CPU 占用以全部核心为 100% 计算。"
            }
            let machine = context.core.engine.machine
            addUpdater(card) { sample in
                guard let cpu = sample.cpu else { return }
                card.sub.set([machine.cpuName, "\(cpu.cores.count) 核"].filter { !$0.isEmpty }.joined(separator: "，"))
                card.sub.toolTip = machine.performanceCores > 0 ? "\(machine.performanceCores) 个性能核心，\(machine.efficiencyCores) 个能效核心" : nil
                card.ring.fractions = [cpu.total / 100]
                card.number.set(formatPercent(cpu.total))
                card.note.set("用户 \(formatPercent(cpu.user))，系统 \(formatPercent(cpu.system))"
                              + (cpu.averageFrequency.map { String(format: "，平均 %.0f MHz", $0) } ?? ""))
                efficiencyTile.update(cpu.efficiency)
                performanceTile.update(cpu.performance)
                if detail.isVisibleForUpdates {
                    let types = CPUTopology.clusterTypes
                    bars.bars = cpu.cores.enumerated().map { i, value in
                        let efficiency = types.indices.contains(i) && types[i] == "E"
                        let kind = types.indices.contains(i) ? (efficiency ? "能效核心" : "性能核心") : "核心"
                        return BarColumnsView.Bar(value: Double(value), label: String(i + 1), color: efficiency ? Theme.s3 : Theme.color(for: .cpu),
                                                  tip: "\(kind) \(i + 1)：\(Int(value))%")
                    }
                    statRow.set([("1 分钟负载", String(format: "%.2f", cpu.load[0])), ("5 分钟负载", String(format: "%.2f", cpu.load[1])),
                                 ("15 分钟负载", String(format: "%.2f", cpu.load[2]))].map {
                        (key: $0.0, value: $0.1, tip: "最近\($0.0.replacingOccurrences(of: "负载", with: ""))内，正在运行或等待 CPU 的平均进程数。持续高于核心数说明 CPU 繁忙。")
                    })
                }
                if let snapshot = sample.processes {
                    disclosure.update(count: snapshot.rows.count, note: "共 \(snapshot.rows.count) 个进程，按 CPU 占用排序。")
                    if disclosure.isOpen, let table = disclosure.table {
                        table.setRows(snapshot.rows, revision: snapshot.sampledAt) { ($0.cpu ?? -1, $1.pid) > ($1.cpu ?? -1, $0.pid) }
                    }
                } else {
                    disclosure.update(count: 0, note: "正在统计程序占用…")
                }
            }
        case .mem:
            card.useRingHeadline()
            let pressureColor = Theme.s5
            headlineLegend(card, [("已用", color), ("内存压力", pressureColor)])
            card.chart.chartHeight = PerformanceMonitorView.compactChartHeight
            addChart(card, percent: true) {
                let total = max(1, context.latest?.memory?.total ?? Double(ProcessInfo.processInfo.physicalMemory))
                return [context.series("已用", color, .memUsed, scale: { $0 / total * 100 }) { $0.memory?.usedPercent },
                        context.series("内存压力", pressureColor, .memPressurePercent) { $0.memory?.pressurePercent }]
            }
            let help = PerformanceMonitorView.memoryPartHelp
            let pressureTiers = MemoryPressureTier.allCases, swapTiers = SwapTier.allCases
            let pressureTips = pressureTiers.map { "\($0.title)：\($0.rule)\n\($0.meaning)" }
            let swapTips = swapTiers.map { "\($0.title)：\($0.rule)\n\($0.meaning)" }
            // 缩略：两块小卡片 + 占用最多的程序，一眼看懂；详细内容折叠
            let pressureTile = TierSummaryTile(title: "内存压力", help: MemoryPressureTier.help + "\n\n" + MemoryPressureTier.tierHelp,
                                               tiers: pressureTiers.map { ($0.title, Theme.color(for: $0)) }, tips: pressureTips)
            let swapTile = TierSummaryTile(title: "交换内存", help: SwapTier.help + "\n\n" + SwapTier.tierHelp,
                                           tiers: swapTiers.map { ($0.title, Theme.color(for: $0)) }, tips: swapTips)
            let tiles = HStack(spacing: 10, alignment: .top)
            tiles.distribution = .fillEqually
            tiles.add(pressureTile).add(swapTile)
            card.extra.add(tiles)
            let disclosure = makeDisclosure("mem", card: card, columns: [.init(title: "内存", width: 78, text: { formatBytes($0.memory) })],
                                            title: "按内存排序的程序", divider: false) { table in
                table.toolTip = "按真实内存（含被压缩和写入交换的部分，与活动监视器的“内存”一致）排序，包括以 root 身份运行的系统进程。"
            }

            let detail = VStack(spacing: 10)
            let bars = BarColumnsView(height: 54)
            let statRow = StatRowView()
            // 内存压力：五档刻度 + 当前档位含义
            let pressure = TierSectionView(title: "内存压力", help: MemoryPressureTier.help + "\n\n" + MemoryPressureTier.tierHelp,
                                           tiers: pressureTiers.map { ($0.title, Theme.color(for: $0)) }, tips: pressureTips)
            // 交换内存：四档刻度 + 读数 + 换入换出曲线
            let swap = TierSectionView(title: "交换内存", help: SwapTier.help + "\n\n" + SwapTier.tierHelp,
                                       tiers: swapTiers.map { ($0.title, Theme.color(for: $0)) }, tips: swapTips)
            let swapStats = StatRowView()
            let swapChart = TimeChartView(height: 96)
            swapChart.format = { formatRate($0) }
            swapChart.floorTop = 1e6
            swapChart.emptyText = "此时段没有换入换出记录"
            swap.extra.add(swapStats).add(legendView([("换入", Theme.rateA), ("换出", Theme.rateB)])).add(swapChart)
            chartRefreshers.append((view: swapChart, refresh: { [weak self] in
                guard let self = self else { return }
                swapChart.range = self.context.range
                swapChart.end = Date().timeIntervalSince1970
                swapChart.series = [context.series("换入", Theme.rateA, .memSwapIn) { $0.memory?.swapInRate },
                                    context.series("换出", Theme.rateB, .memSwapOut) { $0.memory?.swapOutRate }]
            }))
            detail.add(bars).add(statRow).add(pressure).add(swap)
            detailPopover(card, title: "内存详细", hint: "内存组成、压力档位说明、交换读写曲线", body: detail) { [weak self] in
                guard let self = self else { return }
                if let latest = self.context.latest { self.update(latest, force: true) }
                self.refreshCharts(force: true)
            }
            addUpdater(card) { sample in
                guard let m = sample.memory else { return }
                let tier = m.pressureTier, swapTier = m.swapTier
                let tierColor = tier.map { Theme.color(for: $0) } ?? Theme.ink2
                // 标题旁不再重复压力与交换：下方两块小卡片已经显示
                card.sub.set("")
                card.ring.fractions = [m.usedPercent / 100]
                card.number.set(formatBytes(m.used))
                card.note.set("已用 \(formatPercent(m.usedPercent))，共 \(formatBytes(m.total))")
                if detail.isVisibleForUpdates {
                    let segments: [(String, Double, NSColor)] = [("App 内存", m.app, Theme.s1), ("联动内存", m.wired, Theme.s2), ("被压缩", m.compressed, Theme.s3),
                                                               ("已缓存", m.cached, Theme.s4), ("可用", m.free, Theme.muted)]
                    bars.bars = segments.map { name, value, color in
                        let p = m.total > 0 ? value / m.total * 100 : 0
                        return BarColumnsView.Bar(value: p, label: formatPercent(p), color: color, tip: "\(name)：\(formatBytes(value))（\(formatPercent(p))）\n\(help[name] ?? "")")
                    }
                    statRow.set(segments.map { (key: $0.0, value: formatBytes($0.1), tip: help[$0.0]) })
                    pressure.update(tier: tier.flatMap { pressureTiers.firstIndex(of: $0) }, title: tier?.title, color: tierColor,
                                    value: m.pressurePercent.map { "压力 " + formatPercent($0) } ?? "",
                                    caption: tier.map { "\($0.rule)。\($0.meaning)" } ?? "暂时无法读取内存压力。")
                }
                let swapColor = Theme.color(for: swapTier)
                pressureTile.update(tier: tier.flatMap { pressureTiers.firstIndex(of: $0) }, title: tier?.title, color: tierColor,
                                    value: m.pressurePercent.map { formatPercent($0) } ?? "—", detail: "被压缩 \(formatBytes(m.compressed))")
                swapTile.update(tier: swapTiers.firstIndex(of: swapTier), title: swapTier.title, color: swapColor,
                                value: formatBytes(m.swapUsed), detail: "读写 \(formatRate(m.swapRate ?? 0))")
                if detail.isVisibleForUpdates {
                    swap.update(tier: swapTiers.firstIndex(of: swapTier), title: swapTier.title, color: swapColor,
                                value: "\(formatBytes(m.swapUsed)) / \(formatBytes(m.swapTotal))",
                                caption: PerformanceMonitorView.swapCaption(m))
                    swapStats.set([
                        (key: "换入", value: m.swapInRate.map(formatRate) ?? "—", tip: "每秒从交换文件读回内存的数据量。数值持续较高时，切换到之前用过的 App 会变慢。"),
                        (key: "换出", value: m.swapOutRate.map(formatRate) ?? "—", tip: "每秒把内存写到交换文件的数据量。持续换出说明物理内存不够用，同时会增加 SSD 写入。"),
                        (key: "交换用量", value: formatBytes(m.swapUsed), tip: "交换文件中当前保存的数据量。只是累计结果，读写很少时不影响速度。"),
                        (key: "占物理内存", value: m.total > 0 ? formatPercent(m.swapUsed / m.total * 100) : "—",
                         tip: "交换用量占物理内存的比例。超过 50% 说明内存长期不够用，可考虑减少常驻程序。"),
                    ])
                }
                if let snapshot = sample.processes {
                    let system = snapshot.rows.filter(\.system).count
                    disclosure.update(count: snapshot.rows.count, note: "共 \(snapshot.rows.count) 个进程，其中系统进程 \(system) 个，按内存占用排序。")
                    if disclosure.isOpen, let table = disclosure.table {
                        table.setRows(snapshot.rows, revision: snapshot.sampledAt) { ($0.memory, $1.pid) > ($1.memory, $0.pid) }
                    }
                } else {
                    disclosure.update(count: 0, note: "正在统计程序占用…")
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
            let disclosure = makeDisclosure("net", card: card, columns: [.init(title: "下载", width: 84, text: { formatRate($0.netIn) }),
                                                                         .init(title: "上传", width: 84, text: { formatRate($0.netOut) })])
            let chart = card.chart
            addUpdater(card) { [weak self] sample in
                guard let n = sample.network else { return }
                card.sub.set(n.interface.isEmpty ? "未连接网络" : n.interface + (n.ip.isEmpty ? "" : "，" + n.ip))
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
            let disclosure = makeDisclosure("gpu", card: card, columns: [.init(title: "GPU 时间", width: 96, text: { $0.gpuMs.map { String(format: "%.1f ms/s", $0) } ?? "—" })],
                                            title: "全部程序", nameTitle: "应用", kill: false) { table in
                table.displayName = { $0.displayName }
                table.subtitle = { _ in "" }
                table.toolTip = "按采样期间的 GPU 执行时间排行，单位为毫秒／秒。并行队列的时间可能重叠，不能与整块 GPU 利用率直接相加或比较。"
            }
            addUpdater(card) { sample in
                let g = sample.gpu ?? GPUSample()
                card.sub.set(sample.gpu == nil ? "未检测到 GPU" : [g.name, g.cores.map { "\($0) 核" } ?? ""].filter { !$0.isEmpty }.joined(separator: "，"))
                card.ring.fractions = [(g.utilization ?? 0) / 100]
                card.number.set(formatPercent(g.utilization))
                card.note.set("利用率")
                var items: [(key: String, value: String, tip: String?)] = []
                if let v = g.renderer { items.append(("渲染器", formatPercent(v), "GPU 渲染单元（着色与像素处理）的使用率。")) }
                if let v = g.tiler { items.append(("拼贴器", formatPercent(v), "GPU 几何处理单元的使用率。")) }
                if let v = g.memory { items.append(("显存占用", formatBytes(v), "GPU 当前占用的内存。Apple 芯片的 GPU 与系统共享内存。")) }
                statRow.set(items)
                guard disclosure.isOpen, let table = disclosure.table else { return }
                guard let snapshotTime = sample.processes?.sampledAt, snapshotTime != disclosure.shownSnapshot || table.count == 0 else { return }
                disclosure.shownSnapshot = snapshotTime
                let apps = sample.processes?.gpuApps ?? []
                // 每个应用用其中占用最高的进程代表，数值为该应用的合计
                table.setRows(apps.compactMap { app in
                    guard var row = app.group.rows.first else { return nil }
                    row.gpuMs = app.gpuMs
                    return row
                })
                table.isHidden = apps.isEmpty
                disclosure.update(count: apps.count, note: sample.processes == nil ? "正在统计 GPU 应用…" : apps.isEmpty
                    ? (sample.processes!.gpuSupported ? "当前采样内没有活跃的 GPU 应用" : "此系统暂不提供应用的 GPU 时间") : "共 \(apps.count) 个应用，按 GPU 时间排序。", unit: "应用",
                    showNote: apps.isEmpty)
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
                if let latest = self.context.latest { self.update(latest, force: true) }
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
                card.sub.set("\(names)温度，\(sensor.fans.count) 个风扇")
                card.sub.toolTip = hottest == nil ? (sensor.reason ?? "当前未提供所选设备的温度读数。") : nil
                card.number.set(hottest.map { String(format: "%.0f°C", $0.1) } ?? "—")
                card.note.set(hottest.map { shown.count == 1 ? "\($0.0) 当前温度" : "当前最高（\($0.0)）" } ?? "暂无温度读数")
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
            // 参照电池弹窗的布局：电池图形 + 电量 + 状态，电量曲线，下面是详细信息、电池、电源适配器
            let glyph = BatteryGlyphView(width: 66, height: 32)
            let status = Pill.status("—", Theme.ink2)
            let texts = VStack(spacing: 0)
            texts.add(card.number, fill: false).add(card.note, fill: false)
            card.headline.add(glyph).add(texts).addSpacer().add(status)
            addChart(card, percent: true) { [context.series("电量", color, .batteryPercent) { $0.battery?.present == true ? $0.battery?.percentage : nil }] }
            // 整机功耗：当前瓦数 + 所选时段的平均与峰值 + 曲线；读不到（部分 Intel 机型）时隐藏
            let power = SystemPowerSection()
            power.isHidden = context.latest?.systemPower == nil
            card.extra.add(power)
            chartRefreshers.append((view: power.chart, refresh: { [weak self] in
                guard let self = self else { return }
                power.chart.range = self.context.range
                power.chart.end = Date().timeIntervalSince1970
                power.chart.series = [context.series("整机功耗", SystemPowerSection.color, .systemPower) { $0.systemPower }]
                power.summarize(range: self.context.range)
            }))
            // 电池 / 详细信息 / 电源适配器默认收起，点按“电池详情”展开（卡片才不会太高）
            // 详情第一次展开时才创建：默认收起时这块约 140 个视图不必带着约束参与打开页面时的排版
            var details: BatteryDetailsView?
            let detailsOpen = openDisclosures.contains("batteryDetails")
            if detailsOpen { details = BatteryDetailsView(columns: true) }
            weak var detailsButton: ActionButton?
            let button = ActionButton("电池详情", symbol: detailsOpen ? "chevron.down" : "chevron.right", style: .link,
                                      tip: "电池容量、电流电压、电源适配器等") { [weak self, weak detailsHost = card.extra] in
                guard let self, let detailsHost else { return }
                let open = details?.isHidden ?? true
                if open, details == nil {
                    let created = BatteryDetailsView(columns: true)
                    details = created
                    detailsHost.add(created)
                }
                details?.isHidden = !open
                detailsButton?.image = .symbol(open ? "chevron.down" : "chevron.right", size: 11)
                self.setDisclosure("batteryDetails", open)
                if open, let latest = self.context.latest { self.update(latest, force: true) }
            }
            detailsButton = button
            let detailsHead = HStack(spacing: 8)
            detailsHead.add(button).addSpacer()
            card.extra.add(Divider()).add(detailsHead)
            if let details { card.extra.add(details) }
            addUpdater(card) { sample in
                if power.isHidden != (sample.systemPower == nil) { power.isHidden = sample.systemPower == nil }
                power.update(watts: sample.systemPower)
                guard let b = sample.battery else { return }
                let condition = PanelViewController.conditionText(b.condition)
                card.sub.set(!b.present ? "此设备没有电池" : "最大容量 \(formatPercent(b.displayHealth))" + (condition.isEmpty ? "" : "，\(condition)"))
                card.sub.toolTip = b.present ? BatteryText.officialHelp : nil
                glyph.level = b.percentage
                glyph.state = b.state
                card.number.set(b.present ? formatPercent(b.percentage) : "—")
                card.note.set(BatteryText.summary(b))
                card.note.toolTip = b.state == .paused ? BatteryText.pausedHelp : nil
                let state = BatteryText.status(b)
                status.set(state.text, color: Theme.textColor(state.color), background: Theme.alpha(state.color, 0.14))
                status.toolTip = b.state == .paused ? BatteryText.pausedHelp : nil
                if let details, !details.isHidden { details.update(b) }
            }
        case .disk:
            card.useRingHeadline()
            addChart(card, legend: [("读取", Theme.rateA), ("写入", Theme.rateB)], percent: false) {
                [context.series("读取", Theme.rateA, .diskRead) { $0.disk?.read }, context.series("写入", Theme.rateB, .diskWrite) { $0.disk?.write }]
            }
            let statRow = stats(card)
            let disclosure = makeDisclosure("disk", card: card, columns: [.init(title: "读取", width: 84, text: { formatRate($0.diskRead) }),
                                                                            .init(title: "写入", width: 84, text: { formatRate($0.diskWrite) })])
            addUpdater(card) { [weak self] sample in
                guard let d = sample.disk else { return }
                let low = d.free.map { $0 < context.core.alertFreeBytes } ?? false
                card.sub.set((d.volume.isEmpty ? "数据卷" : d.volume) + (low ? "，空间不足" : ""), color: low ? Theme.critical : Theme.ink2)
                var tip = "容量：启动数据卷；读写：所属物理磁盘（包括同盘其他卷）"
                if !d.physicalStores.isEmpty { tip += "\n设备：" + d.physicalStores.joined(separator: "、") }
                if !d.ioAvailable { tip += "\n当前无法取得物理磁盘读写统计" }
                if !d.sharedWith.isEmpty { tip += "\n与 \(d.sharedWith.joined(separator: "、")) 共享物理磁盘，读写不能按卷相加" }
                card.sub.toolTip = tip
                card.ring.fractions = [(d.usedPercent ?? 0) / 100]
                card.ring.colors = [low ? Theme.critical : Theme.color(for: .disk)]
                // 与内存卡片一致：主数值为已用量，第二行为已用比例与可用空间
                card.number.set(d.total.flatMap { total in d.free.map { formatBytes(total - $0) } } ?? "—")
                card.note.set(d.free.map { "已用 \(formatPercent(d.usedPercent))，可用 \(formatBytes($0))" } ?? "")
                card.note.toolTip = d.total.map { "共 \(formatBytes($0))" }
                statRow.set([(key: "读取", value: formatRate(d.read), tip: "每秒从磁盘读取的数据量。"), (key: "写入", value: formatRate(d.write), tip: "每秒写入磁盘的数据量。"),
                             (key: "开机以来读取", value: d.readTotal.map(formatBytes) ?? "—", tip: "自开机以来从此卷所属物理磁盘读取的数据总量，包括同一物理磁盘上的其他卷。"),
                             (key: "开机以来写入", value: d.writeTotal.map(formatBytes) ?? "—", tip: "自开机以来写入此卷所属物理磁盘的数据总量，包括同一物理磁盘上的其他卷。")])
                self?.updateIO(disclosure, sample, kind: "disk")
            }
        }
        card.content.add(card.extra)
        if [.gpu, .sensors, .cpu, .mem].contains(card.metric) {
            // 同排等高时把多余空间留在底部，读数和曲线仍保持原来的间距。
            card.headline.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            let space = NSView()
            space.heightAnchor.constraint(greaterThanOrEqualToConstant: 0).isActive = true
            card.content.add(space)
        }
    }

    private func makeDisclosure(_ key: String, card: MetricCardView, columns: [ProcessTableView.Column], title: String = "实时程序占用",
                                nameTitle: String = "进程", kill: Bool = true, accessory: NSView? = nil, divider: Bool = true,
                                configure: @escaping (ProcessTableView) -> Void = { _ in }) -> ProcessDisclosure {
        let disclosure = ProcessDisclosure(title: title, accessory: accessory, divider: divider) { [weak self] in
            let table = self?.processTable(columns, nameTitle: nameTitle, kill: kill)
                ?? ProcessTableView(nameTitle: nameTitle, columns: columns, showsKill: kill,
                                    maximumHeight: PerformanceMonitorView.listHeight, rowHeight: PerformanceMonitorView.listRowHeight)
            configure(table)
            return table
        }
        card.extra.add(disclosure)
        disclosure.setOpen(openDisclosures.contains(key))
        disclosure.onToggle = { [weak self] open in
            guard let self = self else { return }
            self.setDisclosure(key, open)
            self.context.page?.attentionChanged()
            if let latest = self.context.latest { self.update(latest, force: true) }
        }
        return disclosure
    }

    /// 磁盘、网络的进程列表：按读写（收发）合计排序；未展开时只更新数量。
    private func updateIO(_ disclosure: ProcessDisclosure, _ sample: Sample, kind: String) {
        guard let snapshot = sample.processes else { disclosure.update(count: 0, note: "正在统计程序占用…"); return }
        let total: (ProcessRow) -> Double? = kind == "disk" ? { $0.diskTotal } : { $0.netTotal }
        let supported = kind == "disk" ? snapshot.diskSupported : snapshot.netSupported
        let note = !supported ? (kind == "disk" ? "当前权限无法读取进程的磁盘统计。" : (snapshot.netReason.isEmpty ? "当前无法读取程序的网络占用。" : snapshot.netReason))
            : "共 \(snapshot.rows.count) 个进程，按\(kind == "disk" ? "读写" : "收发")合计排序。"
        disclosure.update(count: snapshot.rows.count, note: note, showNote: !supported || snapshot.rows.isEmpty)
        guard disclosure.isOpen, let table = disclosure.table else { return }
        table.setRows(snapshot.rows, revision: snapshot.sampledAt) { (total($0) ?? -1, $1.pid) > (total($1) ?? -1, $0.pid) }
    }

    private func makeVolumeCard(_ volume: VolumeSample, number: Int) -> NSView {
        let card = CardView(padding: NSEdgeInsets(top: 14, left: 18, bottom: 16, right: 18))
        let sub = Label("\(volume.name)（\(volume.isInternal ? "内置" : "外接")）", size: 12, color: Theme.ink2)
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
            note.set("已用 \(formatPercent(used))，可用 \(formatBytes(free))")
            statRow.set([("读取", formatRate(v.read)), ("写入", formatRate(v.write)), ("总容量", formatBytes(total)), ("可用", formatBytes(free))])
        }
        return card
    }

    // MARK: MacPulse 自身占用

    private func buildUsageCard() {
        usageCard = CardView()
        usageCard.addHeader("MacPulse 程序占用", tip: "包含主程序、后台扫描及它们启动的子进程。左轴 CPU 按整机全部核心归一化，100% 表示全部核心占满；右轴为实际内存占用。")
        // 图例即读数：色条对应曲线颜色，CPU 走左轴、内存走右轴
        let head = HStack(spacing: 6)
        head.add(BoxView(fill: Theme.color(for: .cpu), radius: 1.5).constrain(width: 14, height: 3))
            .add(Label("CPU", size: 12.5, color: Theme.ink2)).add(usageCPU)
        head.addSpacer(minimum: 14)
        head.add(BoxView(fill: Theme.color(for: .mem), radius: 1.5).constrain(width: 14, height: 3))
            .add(Label("内存", size: 12.5, color: Theme.ink2)).add(usageMemory).addSpacer()
        usageCard.content.add(head).add(usageChart).add(usageTasks)
        // MacPulse 占用的 AI 分析单独一张卡片；分析视图由页面保留，切换分栏后仍能收到进行中的结果
        selfAnalysisCard.addHeader("MacPulse 占用 AI 分析",
                                   tip: "将 MacPulse 近期 CPU、内存、任务诊断记录及扫描日志摘要发送给已配置的 AI 接口，解释占用原因与各任务的开销。")
        selfAnalysisCard.content.add(context.page?.selfAnalysis ?? SelfPerformanceAnalysis(context: context))
    }

    // MARK: 刷新

    func historyChanged() {
        // 定期补读历史只更新数据，图表到点时再画；切换时间范围、打开页面才立即重画
        let forced = context.historyForced
        if forced { aiCard.rangeChanged() }
        refreshCharts(force: forced)
    }

    /// `onlyNew`：只画刚滚进视野的图表（滚动时使用）。
    /// 每次采样最多按时间推进重画几张图表：图表节奏相同，打开页面后会一起到点；分摊到后面几拍，
    /// 不在同一秒集中绘制（之前约 30–40 毫秒的绘制挤在一秒内，与进程遍历叠加成瞬时占用尖峰）。
    static let chartsPerTick = 2

    /// `deferred`：本拍已有进程遍历等较重的工作，按时间推进的重画顺延到下一拍（刚滚入屏幕的图表仍立即补齐）。
    private func refreshCharts(force: Bool, onlyNew: Bool = false, deferred: Bool = false) {
        let now = Date().timeIntervalSince1970
        var budget = force ? Int.max : deferred ? 0 : PerformanceMonitorView.chartsPerTick
        // 曲线移动满 2pt 且至少隔 30 秒才重画（ChartCadence）；读数仍按采样刷新
        let interval = ChartCadence.interval(range: context.range, plotWidth: Double(usageChart.bounds.width - 79))
        let due = !onlyNew && !deferred && (force || now - lastChartDraw >= interval)
        if due { lastChartDraw = now }
        var shown = Set<ObjectIdentifier>()
        // 历史变化也只更新可见图表；刚滚入屏幕的图表立即补齐最新数据。
        for entry in chartRefreshers where entry.view.isVisibleForUpdates {
            let id = ObjectIdentifier(entry.view)
            shown.insert(id)
            let chart = entry.view as? TimeChartView
            let chartDue = !onlyNew && budget > 0 && (force || (chart?.advanceDue(now: now) ?? due))
            if chartDue || !visibleCharts.contains(id) {
                if chartDue { budget -= 1 }
                entry.refresh()
                chart?.markAdvanced(now)
            }
        }
        if usageChart.isVisibleForUpdates {
            let id = ObjectIdentifier(usageChart)
            shown.insert(id)
            if due || !visibleCharts.contains(id) {
                usageChart.seconds = context.range
                usageChart.end = now
                usageChart.points = usagePoints()
            }
        }
        visibleCharts = shown
    }

    /// CPU 与内存合并到同一张图：左轴 CPU（%），右轴内存占用；间断处在曲线上断开。
    private func usagePoints() -> [DualAxisChartView.Point] {
        var points = context.history.map { item in
            DualAxisChartView.Point(t: item.t, cpu: item.value(.selfCPU),
                                    memory: item.value(.selfMemory).flatMap { $0.isFinite ? $0 : nil }, gap: item.gap)
        }
        // 短时段：补上历史之后的实时样本，曲线跟到当前这一秒
        guard context.range <= PerfStore.fineRange else { return points }
        var previous = context.history.last?.t ?? 0
        for sample in context.core.engine.recent(30) where sample.t > previous {
            points.append(DualAxisChartView.Point(t: sample.t, cpu: sample.selfUsage?.cpu,
                                                 memory: sample.selfUsage.flatMap { $0.memory.isFinite ? $0.memory : nil },
                                                 gap: previous > 0 && sample.t - previous > 15))
            previous = sample.t
        }
        return points
    }

    func update(_ sample: Sample) {
        update(sample, force: false)
    }

    private func update(_ sample: Sample, force: Bool) {
        aiCard.sampleArrived(sample)
        storageCard.refresh()
        if sample.volumes.map(\.mount) != volumeMounts, preferences.isOn("disk") { rebuild(); return }
        for entry in updaters where entry.view.isVisibleForUpdates {
            let id = ObjectIdentifier(entry.view)
            let processChanged = sample.processesFresh && [.cpu, .mem, .disk, .net, .gpu].contains(entry.metric)
            guard force || updatedAt[id] == nil || (sample.freshMetrics?.contains(entry.metric) ?? true) || processChanged else { continue }
            updatedAt[ObjectIdentifier(entry.view)] = sample.t
            entry.update(sample)
        }
        if usageCard.isVisibleForUpdates, let usage = sample.selfUsage,
           force || sample.selfUsageFresh || updatedAt[ObjectIdentifier(usageCard)] == nil {
            updatedAt[ObjectIdentifier(usageCard)] = sample.t
            usageCPU.set(usage.cpu.map { String(format: "%.1f%%", $0) } ?? "—")
            usageMemory.set(formatBytes(usage.memory))
            usageTasks.update(usage)
        }
        refreshCharts(force: false, deferred: sample.processesFresh)
    }
}
