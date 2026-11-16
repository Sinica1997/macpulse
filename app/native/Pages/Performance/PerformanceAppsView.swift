// 性能监控 · 应用分栏：按 App 汇总、热门进程、磁盘读写排行、网络排行、内存增长，以及单个应用的 CPU / 内存历史。

import AppKit

/// 单个应用的历史曲线（CPU、内存）与时段选择。
final class ApplicationHistoryView: NSView {
    private let context: PerformanceContext
    private let appKey: String
    private let cpuChart = TimeChartView(height: 144), memoryChart = TimeChartView(height: 144)
    private let status = Label("", size: 11.5, color: Theme.muted, lines: 2)
    private var range: Double
    private var loadedAt = 0.0
    private var loading = false
    private var points: [AppHistoryPoint] = []

    init(_ context: PerformanceContext, appKey: String) {
        self.context = context
        self.appKey = appKey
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
        let select = TimeRangeSelect(label: "应用历史时段", value: range, maximumSeconds: context.retentionSeconds) { [weak self] seconds in
            guard let self = self else { return }
            self.range = seconds
            UserDefaults.standard.set(seconds, forKey: "mp-app-history-range")
            self.points = []
            self.reload(force: true)
        }
        let tools = HStack(spacing: 8)
        tools.add(select).add(ActionButton("刷新历史") { [weak self] in self?.reload(force: true) }).addSpacer()
        let charts = HStack(spacing: 18, alignment: .top)
        charts.distribution = .fillEqually
        for (title, chart) in [("CPU", cpuChart), ("内存", memoryChart)] {
            let column = VStack(spacing: 6)
            column.add(Label(title, size: 12.5, color: Theme.ink2), fill: false).add(chart)
            charts.add(column)
        }
        let stack = VStack(spacing: 10)
        stack.add(tools).add(charts).add(status)
        addSubview(stack)
        stack.pin(to: self)
        reload(force: true)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 应用历史是 1 分钟精度；可见期间每分钟补一次。
    func refreshIfStale(now: Double) { if now - loadedAt >= 60 { reload(force: false) } }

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
                self.draw()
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
        status.set(points.isEmpty ? "此时段暂无记录，应用运行且监控开启后自动积累。" : "实线为均值，虚线为峰值 · 采集间断留空 · 每分钟汇总")
    }
}

final class PerformanceAppsView: NSView, PerformanceTab {
    private let context: PerformanceContext
    private let stack = VStack(spacing: 14)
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
    /// 磁盘读写 / 网络排行的表格（按应用汇总）。
    private var rankingTable: ProcessTableView?
    private var groupCounts: [String: Int] = [:]
    /// 最近 10 分钟内每个进程的内存读数，用于计算净变化。
    private var observed: [String: [(t: Double, memory: Double)]] = [:]
    private var observedAt = 0.0
    private var lastSnapshotAt = 0.0

    init(_ context: PerformanceContext) {
        self.context = context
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
        stack.add(toolbar).add(detailHost).add(status).add(listHost)
        buildList()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static let modes: [(value: String, title: String)] = [
        ("groups", "按 App 分组"), ("hot", "热门进程"), ("disk", "磁盘读写排行"), ("net", "网络排行"), ("growth", "内存增长"),
    ]

    var attention: Attention {
        var value = Attention()
        value.livePage = true
        value.processLists = true
        // 按进程的网络流量由系统的 nettop 统计，只在看网络排行时每 3 秒读一次
        value.networkProcesses = mode == "net"
        return value
    }

    /// 当前视图对应的排行种类；不是排行视图时为 nil。
    private var rankingKind: AppRanking.Kind? { mode == "disk" ? .disk : mode == "net" ? .network : nil }

    /// 速率两列：读取 / 写入，或下载 / 上传。
    private static func rateColumns(_ kind: AppRanking.Kind, width: CGFloat) -> [ProcessTableView.Column] {
        kind == .disk
            ? [.init(title: "读取", width: width, text: { formatRate($0.diskRead) }), .init(title: "写入", width: width, text: { formatRate($0.diskWrite) })]
            : [.init(title: "下载", width: width, text: { formatRate($0.netIn) }), .init(title: "上传", width: width, text: { formatRate($0.netOut) })]
    }

    func activate() { refresh(force: true) }
    func historyChanged() {}
    func configChanged() { refresh(force: true) }

    @objc private func searchChanged() {
        query = search.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        refresh(force: true)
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
        let icon = NSImageView(image: AppIconCache.shared.icon(forApp: key.hasPrefix("/") ? key : nil, size: 24))
        icon.constrain(width: 24, height: 24)
        let summary = Label("", size: 12, color: Theme.ink2, digits: true)
        let head = HStack(spacing: 10)
        head.add(icon).add(Label(selectedName, size: 15, weight: .semibold)).add(Label("应用 CPU / 内存历史", size: 12, color: Theme.muted)).add(summary).addSpacer()
        head.add(trailing)
        let view = ApplicationHistoryView(context, appKey: key)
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

    private func processColumns(growth: Bool = false) -> [ProcessTableView.Column] {
        var columns: [ProcessTableView.Column] = [
            .init(title: "CPU", width: 70, text: { $0.cpu.map { String(format: "%.1f%%", $0) } ?? "—" }),
            .init(title: "内存", width: 84, text: { formatBytes($0.memory) }),
        ]
        if growth {
            columns.append(.init(title: "内存变化", width: 96, text: { [weak self] row in
                self?.memoryGrowth(row).map(formatBytesSigned) ?? "观察中…"
            }, color: { [weak self] row in
                guard let delta = self?.memoryGrowth(row) else { return Theme.muted }
                return delta > 0 ? Theme.upText : delta < 0 ? Theme.downText : Theme.muted
            }))
        }
        return columns
    }

    private func buildList() {
        listHost.removeAll()
        tables = []
        groupTable = nil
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
        case "disk", "net":
            let disk = mode == "disk"
            let card = CardView()
            card.addHeader(disk ? "磁盘读写最多的应用" : "网络流量最多的应用", caption: "按应用汇总 · 点击查看进程与历史",
                           tip: disk ? "合计同一 App 及其辅助进程每秒从磁盘读取和写入的数据量，按两者之和排序。读数来自系统为每个进程统计的磁盘读写量；权限受限或刚启动的进程显示“—”。"
                                     : "合计同一 App 及其辅助进程每秒下载和上传的数据量，按两者之和排序。读数来自系统的 nettop，只在查看本排行时每 3 秒统计一次；没有读数的进程显示“—”。")
            let table = ProcessTableView(nameTitle: "应用", columns: PerformanceAppsView.rateColumns(disk ? .disk : .network, width: 96),
                                         showsKill: false, maximumHeight: 720)
            table.subtitle = { [weak self] row in "\(self?.groupCounts[row.start] ?? 1) 个进程" }
            table.tip = { row in row.appPath.map(displayPath) ?? row.name }
            table.onSelect = { [weak self] row in self?.showApplication(row.start) }
            card.content.add(table)
            rankingTable = table
            listHost.add(card)
        case "growth":
            let card = CardView()
            card.addHeader("内存增长排行", tip: "按当前占用减去观察窗口首个样本排序；显示内存净变化，不能据此判断内存泄漏。")
            let table = ProcessTableView(columns: processColumns(growth: true), maximumHeight: 640)
            table.onKill = { [weak self] row in self?.context.kill(row) }
            table.onSelect = { [weak self] row in self?.showApplication(row.appKey) }
            card.content.add(table)
            tables.append(("growth", table))
            listHost.add(card)
        default:
            let card = CardView()
            card.addHeader("按 App 汇总", caption: "点击应用查看 CPU / 内存历史和进程",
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

    private func memoryGrowth(_ row: ProcessRow) -> Double? {
        guard let samples = observed[row.key], samples.count >= 2, samples.last!.t - samples.first!.t >= 3 else { return nil }
        return row.memory - samples.first!.memory
    }

    private func observe(_ snapshot: ProcessSnapshot) {
        guard snapshot.sampledAt != observedAt else { return }
        let now = snapshot.sampledAt
        let gap = now - observedAt > 30
        observedAt = now
        var seen = Set<String>()
        for row in snapshot.rows {
            let key = row.key
            seen.insert(key)
            var samples = gap ? [] : (observed[key] ?? [])
            samples.append((now, row.memory))
            while samples.count > 1, samples[0].t < now - 600 { samples.removeFirst() }
            observed[key] = samples
        }
        observed = observed.filter { seen.contains($0.key) }
    }

    func update(_ sample: Sample) {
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
        lastSnapshotAt = snapshot.sampledAt
        observe(snapshot)
        let visible = query.isEmpty ? snapshot.rows : snapshot.rows.filter { row in
            row.name.lowercased().contains(query) || (row.appName?.lowercased().contains(query) ?? false) || String(row.pid).contains(query)
        }
        status.set(mode == "growth" ? "比较当前会话最近 10 分钟内，同一进程的首末内存；新进程先观察，采集间断后重新开始。"
            : "\(visible.count) 个可读取的进程 · CPU 以全部核心占满为 100% · 每 3 秒更新")
        if let table = rankingTable, let kind = rankingKind {
            let entries = AppRanking.entries(visible, kind: kind)
            groupCounts = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0.processes) })
            // 每个应用用一行表示：start 字段携带应用的标识，用于点击后查找
            table.setRows(entries.map { entry in
                var row = ProcessRow(pid: 0, start: entry.key, name: entry.name, appPath: entry.appPath, appName: entry.name, cpu: nil, memory: 0)
                if kind == .disk { row.diskRead = entry.first; row.diskWrite = entry.second } else { row.netIn = entry.first; row.netOut = entry.second }
                return row
            })
            status.set(PerformanceAppsView.rankingStatus(snapshot, kind: kind, entries: entries, off: off))
        }
        for (metric, table) in tables {
            switch metric {
            case "mem": table.setRows(Array(visible.sorted { $0.memory > $1.memory }.prefix(10)))
            case "cpu": table.setRows(Array(visible.sorted { ($0.cpu ?? -1) > ($1.cpu ?? -1) }.prefix(10)))
            default:
                table.setRows(Array(visible.sorted { (memoryGrowth($0) ?? -.infinity) > (memoryGrowth($1) ?? -.infinity) }.prefix(30)))
            }
        }
        if let table = groupTable {
            var groups: [String: AppGroup] = [:]
            for row in visible {
                var group = groups[row.appKey] ?? AppGroup(key: row.appKey, name: row.displayName, appPath: row.appPath, rows: [])
                group.rows.append(row)
                group.cpu = (group.cpu ?? 0) + (row.cpu ?? 0)
                group.memory = (group.memory ?? 0) + row.memory
                groups[row.appKey] = group
            }
            let ordered = groups.values.sorted { a, b in
                switch sort {
                case "name": return a.name.localizedCompare(b.name) == .orderedAscending
                case "cpu": return (a.cpu ?? 0, b.name) > (b.cpu ?? 0, a.name)
                default: return (a.memory ?? 0, b.name) > (b.memory ?? 0, a.name)
                }
            }
            groupCounts = groups.mapValues { $0.rows.count }
            // 每个应用用一行表示：start 字段携带应用的标识，用于点击后查找
            table.setRows(ordered.map { group in
                ProcessRow(pid: 0, start: group.key, name: group.name, appPath: group.appPath, appName: group.name,
                           cpu: group.cpu, memory: group.memory ?? 0)
            })
        }
        if let key = selected, let table = detailTable {
            let mine = snapshot.rows.filter { $0.appKey == key }
            if let kind = rankingKind {
                let total: (ProcessRow) -> Double = { row in
                    let (a, b) = AppRanking.values(row, kind)
                    return a == nil && b == nil ? -1 : (a ?? 0) + (b ?? 0)
                }
                let rows = mine.sorted { (total($0), $1.pid) > (total($1), $0.pid) }
                table.setRows(rows)
                let entry = AppRanking.entries(rows, kind: kind).first
                let names = kind == .disk ? ("读取", "写入") : ("下载", "上传")
                detailSummary?.set(rows.isEmpty ? "当前未运行"
                    : "\(rows.count) 个进程 · \(names.0) \(formatRate(entry?.first)) · \(names.1) \(formatRate(entry?.second))")
            } else {
                let rows = mine.sorted { $0.memory > $1.memory }
                table.setRows(rows)
                let cpu = rows.compactMap(\.cpu).reduce(0, +), memory = rows.map(\.memory).reduce(0, +)
                detailSummary?.set(rows.isEmpty ? "当前未运行" : "\(rows.count) 个进程 · \(String(format: "%.1f%%", cpu)) CPU · \(formatBytes(memory))")
            }
        }
    }

    /// 排行视图下方的说明：读数从哪来、为什么暂时没有。
    static func rankingStatus(_ snapshot: ProcessSnapshot, kind: AppRanking.Kind, entries: [AppRanking.Entry], off: Set<String>) -> String {
        let measured = entries.reduce(0) { $0 + $1.measured }
        switch kind {
        case .disk:
            if off.contains("disk") { return "开启磁盘监控后查看读写排行。" }
            if !snapshot.diskSupported { return "当前权限无法读取进程磁盘统计。" }
            if measured == 0 { return "正在统计各应用的磁盘读写…" }
            return "\(entries.count) 个应用 · \(measured) 个进程提供读写读数 · 按读写合计排序 · 每 3 秒更新"
        case .network:
            if off.contains("net") { return "开启网络监控后查看网络排行。" }
            // 切换到本视图之前的那一轮遍历没有读网络：这是“还没统计”，不是“读不到”
            if !snapshot.netSupported && snapshot.netReason != "未采集按进程网络流量" {
                return snapshot.netReason.isEmpty ? "当前无法读取程序网络占用。" : snapshot.netReason
            }
            if measured == 0 { return "正在统计各应用的网络流量…" }
            return "\(entries.count) 个应用 · \(measured) 个进程提供网络读数 · 按收发合计排序 · 每 3 秒更新"
        }
    }
}
