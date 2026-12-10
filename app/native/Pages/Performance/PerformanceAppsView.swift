// 性能监控 · 应用分栏：按 App 汇总、内存排行、热门进程、磁盘读写排行、网络排行，以及单个应用的 CPU / 内存历史。

import AppKit

/// 单个应用的历史曲线（CPU、内存）与时段选择。
final class ApplicationHistoryView: NSView {
    private let context: PerformanceContext
    private let appKey: String
    private let appName: String
    private let cpuChart = TimeChartView(height: 144), memoryChart = TimeChartView(height: 144)
    private let status = Label("", size: 11.5, color: Theme.muted, lines: 2)
    private var range: Double
    private var loadedAt = 0.0
    private var loading = false
    private var points: [AppHistoryPoint] = []
    private var rangeSelect: TimeRangeSelect!
    private var analyzeButton: ActionButton!
    private var analyzing = false
    private var analyzedPeriod: PerformanceAnalysisPeriod?
    private let analysisStatus = Label("", size: 11.5, color: Theme.muted, lines: 2)
    private let rangeNotice = Label("应用历史时段已更改，请重新分析。", size: 11.5, color: Theme.warning, lines: 2)
    private let analysisOutput = VStack(spacing: 8)

    init(_ context: PerformanceContext, appKey: String, appName: String? = nil) {
        self.context = context
        self.appKey = appKey
        self.appName = appName ?? (appKey as NSString).lastPathComponent
        let saved = UserDefaults.standard.double(forKey: "mp-app-history-range")
        range = TimeRangeSelect.clamp(saved > 0 ? saved : 3600, maximumSeconds: context.retentionSeconds)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        cpuChart.percent = false
        cpuChart.floorTop = 1
        cpuChart.format = { String(format: "%.1f%%", $0) }
        cpuChart.emptyText = "此时段暂无应用记录"
        memoryChart.floorTop = 1e6
        memoryChart.format = { formatBytes($0) }
        memoryChart.emptyText = "此时段暂无应用记录"
        rangeSelect = TimeRangeSelect(label: "应用历史时段", value: range, maximumSeconds: context.retentionSeconds) { [weak self] seconds in
            guard let self = self else { return }
            self.range = seconds
            UserDefaults.standard.set(seconds, forKey: "mp-app-history-range")
            self.points = []
            self.rangeNotice.isHidden = self.analyzedPeriod.map { $0.seconds == seconds } ?? true
            self.reload(force: true)
        }
        analyzeButton = ActionButton("分析此应用", symbol: "sparkles", style: .ai,
                                     tip: "分析此应用在所选历史时段内的 CPU、内存走势与异常") { [weak self] in self?.analyze() }
        let tools = HStack(spacing: 8)
        tools.add(rangeSelect).add(ActionButton("刷新历史") { [weak self] in self?.reload(force: true) }).addSpacer().add(analyzeButton)
        let charts = HStack(spacing: 18, alignment: .top)
        charts.distribution = .fillEqually
        for (title, chart) in [("CPU", cpuChart), ("内存", memoryChart)] {
            let column = VStack(spacing: 6)
            column.add(Label(title, size: 12.5, color: Theme.ink2), fill: false).add(chart)
            charts.add(column)
        }
        let stack = VStack(spacing: 10)
        analysisStatus.isHidden = true
        rangeNotice.isHidden = true
        analysisOutput.isHidden = true
        stack.add(tools).add(charts).add(status).add(analysisStatus).add(rangeNotice).add(analysisOutput)
        addSubview(stack)
        stack.pin(to: self)
        reload(force: true)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { draw() }
    }

    /// 应用历史是 1 分钟精度；可见期间每分钟补一次。
    func refreshIfStale(now: Double) { if now - loadedAt >= 60 { reload(force: false) } }

    func configChanged() {
        range = TimeRangeSelect.clamp(range, maximumSeconds: context.retentionSeconds)
        rangeSelect.update(value: range, maximumSeconds: context.retentionSeconds)
        rangeNotice.isHidden = analyzedPeriod.map { $0.seconds == range } ?? true
        reload(force: true)
    }

    private func analyze() {
        guard !analyzing else { return }
        analyzing = true
        analyzeButton.isEnabled = false
        analyzeButton.title = "正在分析…"
        analysisStatus.isHidden = false
        analysisStatus.set("正在读取该应用的历史记录…", color: Theme.muted)
        let period = PerformanceAnalysisPeriod(seconds: range, end: Date().timeIntervalSince1970)
        let store = context.core.store, key = appKey
        let snapshot = ApplicationAISnapshot.single(context.latest ?? context.core.engine.latest, appKey: key, name: appName)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let history = PerformanceAIHistory.load(store: store, period: period, appKey: key, system: false)
            DispatchQueue.main.async {
                guard let self else { return }
                guard history.period.recordedFrom != nil else {
                    self.finishAnalysis(error: "此时段暂无该应用的历史记录，应用运行且监控开启后自动积累。")
                    return
                }
                self.analysisStatus.set("正在分析该应用的历史占用…", color: Theme.muted)
                AIAdvisor.shared.beginRequest()
                Backend.shared.call(["ai", "app-perf-analyze"], ["snapshot": history.merging(snapshot)]) { [weak self] response in
                    AIAdvisor.shared.endRequest()
                    guard let self else { return }
                    if response["ok"] as? Bool == true, let result = response["result"] as? [String: Any] {
                        self.analyzedPeriod = history.period
                        self.analysisOutput.removeAll()
                        self.analysisOutput.add(PerformanceHistoryResultView(result, period: history.period))
                        self.analysisOutput.isHidden = false
                        self.rangeNotice.isHidden = history.period.seconds == self.range
                        self.finishAnalysis(error: nil)
                    } else {
                        self.finishAnalysis(error: response["error"] as? String ?? "分析失败，请重试。")
                    }
                }
            }
        }
    }

    private func finishAnalysis(error: String?) {
        analyzing = false
        analyzeButton.isEnabled = true
        analyzeButton.title = "分析此应用"
        analysisStatus.isHidden = error == nil
        if let error { analysisStatus.set(error, color: Theme.critical) }
    }

    private func reload(force: Bool) {
        guard let store = context.core.store, !loading else { return }
        loading = true
        if points.isEmpty { status.set("正在读取应用历史…") }
        let key = appKey, seconds = range
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let loaded = store.applicationHistory(appKey: key, seconds: seconds, maxPoints: 360)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.loading = false
                guard seconds == self.range else { self.reload(force: true); return }
                self.points = loaded
                self.loadedAt = Date().timeIntervalSince1970
                self.context.page?.performWhenIdle(key: "application-history-\(ObjectIdentifier(self))") { [weak self] in
                    guard let self, seconds == self.range, self.context.page?.isShowing(self) == true else { return }
                    self.draw()
                }
            }
        }
    }

    private func draw() {
        let now = Date().timeIntervalSince1970
        cpuChart.range = range; cpuChart.end = now
        memoryChart.range = range; memoryChart.end = now
        cpuChart.series = [ChartSeries(name: "CPU", color: Theme.color(for: .cpu), points: points.map {
            ChartPoint(t: $0.t, value: $0.cpu, peak: $0.cpuPeak, gap: $0.gap)
        })]
        memoryChart.series = [ChartSeries(name: "内存", color: Theme.color(for: .mem), points: points.map {
            ChartPoint(t: $0.t, value: $0.memory, peak: $0.memoryPeak, gap: $0.gap)
        })]
        status.set(points.isEmpty ? (loading ? "正在读取应用历史…" : "此时段暂无记录，应用运行且监控开启后自动积累。") : "实线表示平均值，虚线表示峰值。")
    }
}

final class PerformanceAppsView: NSView, PerformanceTab {
    private let context: PerformanceContext
    private let stack = VStack(spacing: 14)
    private let aiCard: ApplicationAICard
    private var mode: String
    private var sort = "mem"
    private var query = ""
    private var selected: String?
    private var selectedName = ""
    private let status = Label("", size: 12, color: Theme.muted, lines: 2)
    private let listHost = VStack(spacing: 14)
    private let detailHost = VStack(spacing: 0)
    private var sortSelect: PopupSelect!
    private var search: NSSearchField!
    private var history: ApplicationHistoryView?
    private var detailTable: ProcessTableView?
    private var detailSummary: Label?
    private var tables: [(metric: String, table: ProcessTableView)] = []
    private var groupTable: ProcessTableView?
    /// 内存排行的表格（按应用汇总、按内存排序）。
    private var memoryTable: ProcessTableView?
    /// 磁盘读写 / 网络排行的表格（按应用汇总）。
    private var rankingTable: ProcessTableView?
    private var groupCounts: [String: Int] = [:]
    private var lastSnapshotAt = 0.0
    private var refreshRequest = 0
    private var searchWork: DispatchWorkItem?
    private let refreshQueue = DispatchQueue(label: "local.macpulse.app-presentation", qos: .userInitiated)

    init(_ context: PerformanceContext) {
        self.context = context
        aiCard = context.page?.applicationAnalysis ?? ApplicationAICard(context: context)
        let saved = UserDefaults.standard.string(forKey: "mp-app-tab") ?? "groups"
        mode = PerformanceAppsView.modes.contains { $0.value == saved } ? saved : "groups"
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        stack.pin(to: self)
        let modeSelect = PopupSelect(PerformanceAppsView.modes, selected: mode, small: false) { [weak self] value in
            guard let self = self else { return }
            self.mode = value
            UserDefaults.standard.set(value, forKey: "mp-app-tab")
            // 网络排行需要按进程统计网络流量：切换视图后让内核调整采集
            self.context.page?.attentionChanged()
            if self.selected != nil { self.buildDetail() }     // 展开的应用跟着显示对应的列
            self.buildList()
        }
        sortSelect = PopupSelect([("mem", "按内存占用"), ("cpu", "按 CPU 占用"), ("name", "按应用名称")], selected: sort, small: false) { [weak self] value in
            self?.sort = value
            self?.refresh(force: true)
        }
        search = NSSearchField()
        search.placeholderString = "搜索应用或进程"
        search.target = self
        search.action = #selector(searchChanged)
        search.sendsSearchStringImmediately = true
        search.constrain(width: 220)
        let toolbar = HStack(spacing: 10)
        toolbar.add(modeSelect).addSpacer().add(sortSelect).add(search)
        aiCard.onAttentionChange = { [weak self] in self?.context.page?.attentionChanged() }
        stack.add(aiCard).add(toolbar).add(detailHost).add(status).add(listHost)
        buildList()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static let modes: [(value: String, title: String)] = [
        ("groups", "按 App 分组"), ("memory", "内存排行"), ("hot", "热门进程"), ("disk", "磁盘读写排行"),
        ("diskVolume", "磁盘读写量排行"), ("net", "网络排行"),
    ]

    var attention: Attention {
        var value = Attention()
        value.livePage = true
        value.processLists = true
        // 按进程的网络流量由系统的 nettop 统计，只在看网络排行时读取，至少隔 15 秒
        value.networkProcesses = mode == "net" || aiCard.wantsProcesses
        return value
    }

    /// 当前视图对应的排行种类；不是排行视图时为 nil。
    private var rankingKind: AppRanking.Kind? { AppRanking.Kind(mode: mode) }

    /// 排行的两列：读取 / 写入速率、累计读取 / 写入量，或下载 / 上传速率。
    private static func rateColumns(_ kind: AppRanking.Kind, width: CGFloat) -> [ProcessTableView.Column] {
        AppRanking.columns(kind).map { column in .init(title: column.title, width: width, text: column.text) }
    }

    func activate() {
        aiCard.activate()
        refresh(force: true)
    }
    func viewportChanged() {
        if let sample = context.latest { aiCard.sampleArrived(sample) }
    }
    func historyChanged() {}
    func configChanged() {
        aiCard.rangeChanged()
        history?.configChanged()
        refresh(force: true)
    }

    @objc private func searchChanged() {
        query = search.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        searchWork?.cancel()
        refreshRequest += 1
        let work = DispatchWorkItem { [weak self] in self?.refresh(force: true) }
        searchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    // MARK: 选中的应用

    func showApplication(_ appKey: String) {
        selected = appKey
        selectedName = appKey.hasPrefix("process:") ? String(appKey.dropFirst(8))
            : ((appKey as NSString).lastPathComponent as NSString).deletingPathExtension
        buildDetail()
        refresh(force: true)
        if let card = detailHost.arrangedSubviews.first { context.page?.scrollTo(card) }
    }

    private func buildDetail() {
        detailHost.removeAll()
        history = nil
        detailTable = nil
        detailSummary = nil
        guard let key = selected else { return }
        let card = CardView()
        let close = ActionButton("关闭") { [weak self] in
            self?.selected = nil
            self?.buildDetail()
        }
        var trailing: [NSView] = [close]
        if key.hasPrefix("/") {
            trailing.insert(ActionButton("", symbol: "folder", style: .icon, tip: "在 Finder 中显示此应用") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: key)])
            }, at: 0)
        }
        let icon = AppIconCache.shared.imageView(forApp: key.hasPrefix("/") ? key : nil, size: 24)
        icon.constrain(width: 24, height: 24)
        let summary = Label("", size: 12, color: Theme.ink2, digits: true)
        let head = HStack(spacing: 10)
        head.add(icon).add(Label(selectedName, size: 15, weight: .semibold)).add(Label("应用 CPU / 内存历史", size: 12, color: Theme.muted)).add(summary).addSpacer()
        head.add(trailing)
        let view = ApplicationHistoryView(context, appKey: key, appName: selectedName)
        let columns: [ProcessTableView.Column] = rankingKind.map { PerformanceAppsView.rateColumns($0, width: 84) } ?? [
            .init(title: "CPU", width: 70, text: { $0.cpu.map { String(format: "%.1f%%", $0) } ?? "—" }),
            .init(title: "内存", width: 84, text: { formatBytes($0.memory) }),
        ]
        let table = ProcessTableView(columns: columns, maximumHeight: 200)
        table.onKill = { [weak self] row in self?.context.kill(row) }
        card.content.add(head).add(view).add(Divider()).add(table)
        detailHost.add(card)
        history = view
        detailTable = table
        detailSummary = summary
    }

    // MARK: 列表

    private func processColumns() -> [ProcessTableView.Column] {
        [
            .init(title: "CPU", width: 70, text: { $0.cpu.map { String(format: "%.1f%%", $0) } ?? "—" }),
            .init(title: "内存", width: 84, text: { formatBytes($0.memory) }),
        ]
    }

    /// 应用占物理内存的比例。
    private func memoryShare(_ bytes: Double) -> String {
        let total = context.latest?.memory?.total ?? Double(ProcessInfo.processInfo.physicalMemory)
        return total > 0 ? formatPercent(bytes / total * 100) : "—"
    }

    private func buildList() {
        listHost.removeAll()
        tables = []
        groupTable = nil
        memoryTable = nil
        rankingTable = nil
        sortSelect.isHidden = mode != "groups"
        switch mode {
        case "hot":
            let grid = AdaptiveGrid(minimumColumnWidth: 380, maximumColumns: 2)
            var cards: [NSView] = []
            for (metric, title) in [("mem", "内存占用最多的应用"), ("cpu", "CPU 占用最多的应用")] {
                let card = CardView()
                card.addHeader(title, caption: "前 10 个进程")
                let table = ProcessTableView(columns: processColumns(), maximumHeight: 420)
                table.onKill = { [weak self] row in self?.context.kill(row) }
                table.onSelect = { [weak self] row in self?.showApplication(row.appKey) }
                card.content.add(table)
                tables.append((metric, table))
                cards.append(card)
            }
            grid.setItems(cards)
            listHost.add(grid)
        case "disk", "diskVolume", "net":
            let kind = AppRanking.Kind(mode: mode) ?? .disk
            let card = CardView()
            switch kind {
            case .disk:
                card.addHeader("磁盘读写最多的应用",
                               tip: "合计同一 App 及其辅助进程每秒从磁盘读取和写入的数据量，按两者之和排序。读数来自系统为每个进程统计的磁盘读写量；权限受限或刚启动的进程显示“—”。")
            case .diskVolume:
                card.addHeader("累计读写磁盘最多的应用",
                               tip: "合计同一 App 及其辅助进程自各自启动以来从磁盘读取和写入的数据总量，按两者之和排序，与活动监视器“磁盘”中的“读取字节”“写入字节”一致。"
                                   + "进程退出后其读写量不再计入；以系统身份运行的进程读不到，不在此列。")
            case .network:
                card.addHeader("网络流量最多的应用",
                               tip: "合计同一 App 及其辅助进程每秒下载和上传的数据量，按两者之和排序。读数来自系统的 nettop，只在查看本排行时统计，至少每 15 秒一次；没有读数的进程显示“—”。")
            }
            let table = ProcessTableView(nameTitle: "应用", columns: PerformanceAppsView.rateColumns(kind, width: 96),
                                         showsKill: false, maximumHeight: 720)
            table.subtitle = { [weak self] row in "\(self?.groupCounts[row.start] ?? 1) 个进程" }
            table.tip = { row in row.appPath.map(displayPath) ?? row.name }
            table.onSelect = { [weak self] row in self?.showApplication(row.start) }
            card.content.add(table)
            rankingTable = table
            listHost.add(card)
        case "memory":
            let card = CardView()
            card.addHeader("内存占用最多的应用",
                           tip: "实时显示各应用的内存占用，包含其辅助进程及以系统身份运行的进程。内存为实际占用，包括被压缩和写入交换的部分，与活动监视器一致。")
            let table = ProcessTableView(nameTitle: "应用", columns: [
                .init(title: "内存", width: 90, text: { formatBytes($0.memory) }),
                .init(title: "占物理内存", width: 84, text: { [weak self] row in self?.memoryShare(row.memory) ?? "—" }),
                .init(title: "CPU", width: 70, text: { $0.cpu.map { String(format: "%.1f%%", $0) } ?? "—" }),
            ], showsKill: false, maximumHeight: 720)
            table.subtitle = { [weak self] row in "\(self?.groupCounts[row.start] ?? 1) 个进程" }
            table.tip = { row in row.appPath.map(displayPath) ?? row.name }
            table.onSelect = { [weak self] row in self?.showApplication(row.start) }
            card.content.add(table)
            memoryTable = table
            listHost.add(card)
        default:
            let card = CardView()
            card.addHeader("按 App 汇总",
                           tip: "合并同一 App 及系统能识别责任归属的辅助进程。无法确定归属的进程按名称分组；内存求和可能包含共享页。")
            let table = ProcessTableView(nameTitle: "应用", columns: [
                .init(title: "CPU", width: 80, text: { $0.cpu.map { String(format: "%.1f%% CPU", $0) } ?? "—" }),
                .init(title: "内存", width: 90, text: { formatBytes($0.memory) }),
            ], showsKill: false, maximumHeight: 720)
            table.subtitle = { [weak self] row in "\(self?.groupCounts[row.start] ?? 1) 个进程" }
            table.tip = { row in row.appPath.map(displayPath) ?? row.name }
            table.onSelect = { [weak self] row in self?.showApplication(row.start) }
            card.content.add(table)
            groupTable = table
            listHost.add(card)
        }
        refresh(force: true)
    }

    func update(_ sample: Sample) {
        aiCard.sampleArrived(sample)
        history?.refreshIfStale(now: sample.t)
        guard let snapshot = sample.processes, snapshot.sampledAt != lastSnapshotAt else { return }
        refresh(force: false)
    }

    private func refresh(force: Bool) {
        let off = Set(context.core.config["perf_off"] as? [String] ?? [])
        guard let snapshot = context.latest?.processes ?? context.core.engine.latest?.processes else {
            status.set(off.contains("cpu") && off.contains("mem") ? "开启 CPU 或内存监控后查看应用占用。" : "正在采集应用…")
            return
        }
        guard force || snapshot.sampledAt != lastSnapshotAt else { return }
        refreshRequest += 1
        let request = refreshRequest
        let query = self.query, mode = self.mode, sort = self.sort, selected = self.selected
        refreshQueue.async { [weak self] in
            let presentation = PerformanceAppPresentation(snapshot: snapshot, query: query, mode: mode, sort: sort, selected: selected, off: off)
            DispatchQueue.main.async {
                guard let self, self.refreshRequest == request else { return }
                self.context.page?.performWhenIdle(key: "application-list") { [weak self] in
                    guard let self, self.refreshRequest == request,
                          self.context.page?.isShowing(self) == true else { return }
                    self.lastSnapshotAt = snapshot.sampledAt
                    self.status.set(presentation.status)
                    self.groupCounts = presentation.counts
                    self.rankingTable?.setRows(presentation.rankedRows)
                    for (metric, table) in self.tables {
                        table.setRows(metric == "mem" ? presentation.memoryRows : presentation.cpuRows)
                    }
                    (self.groupTable ?? self.memoryTable)?.setRows(presentation.groupRows)
                    self.detailTable?.setRows(presentation.detailRows)
                    self.detailSummary?.set(presentation.detailSummary)
                }
            }
        }
    }

    /// 排行视图下方的说明：读数从哪来、为什么暂时没有。
    static func rankingStatus(_ snapshot: ProcessSnapshot, kind: AppRanking.Kind, entries: [AppRanking.Entry], off: Set<String>) -> String {
        let measured = entries.reduce(0) { $0 + $1.measured }
        switch kind {
        case .disk, .diskVolume:
            if off.contains("disk") { return "开启磁盘监控后查看读写排行。" }
            if !snapshot.diskSupported { return "当前权限无法读取进程磁盘统计。" }
            if kind == .diskVolume {
                return measured == 0 ? "正在统计各应用的磁盘读写量…" : "共 \(entries.count) 个应用，按启动以来的累计读写合计排序。"
            }
            if measured == 0 { return "正在统计各应用的磁盘读写…" }
            return "共 \(entries.count) 个应用，按读写合计排序。"
        case .network:
            if off.contains("net") { return "开启网络监控后查看网络排行。" }
            // 切换到本视图之前的那一轮遍历没有读网络：这是“还没统计”，不是“读不到”
            if !snapshot.netSupported && snapshot.netReason != "未采集按进程网络流量" {
                return snapshot.netReason.isEmpty ? "当前无法读取程序网络占用。" : snapshot.netReason
            }
            if measured == 0 { return "正在统计各应用的网络流量…" }
            return "共 \(entries.count) 个应用，按收发合计排序。"
        }
    }
}
