// 增长排行：所选时段内大小变化（增加或减少）最多的文件夹与文件。
// 页头和控件固定在上方，表格填满剩余高度，只为可见的行创建视图；页面隐藏后不做任何工作。

import AppKit

final class GrowthPage: PageViewController {
    private static let rateTip = "变化率 = 变化量 ÷ 原大小；之前不存在的标为「新出现」，已删除的为 −100%。"
    /// 已不在最新扫描里的项目（被删除、移走，或已小于记录门槛）：名称下方的说明。
    private static let goneNote = "已不在最新扫描中（已删除、移走或小于记录门槛）"
    /// 名称列之外的各列与宽度；窗口变窄时依次去掉趋势、现在大小、增长率。
    private static let columnWidths: [(key: String, width: CGFloat)] = [("abs", 104), ("pct", 100), ("size", 84), ("trend", 100)]
    private static let droppable = ["trend", "size", "pct"]

    private var type = "all"
    /// 最多显示多少项；0 表示全部。
    private var top = 20
    /// 页面上额外选择的变化量下限（MB，按绝对值）；0 表示只按设置里的阈值。
    private var minimum = 0.0
    private var sort = "mag"
    private var ascending = false
    private var orderSelect: PopupSelect!
    /// 当前列表里最大的增长量（字节）和最大的增长率：热力条以它们为满格。
    private var maxDelta = 0.0
    private var maxRate = 0.0

    private var typeTabs: SegmentedTabs!
    private var topSelect: PopupSelect!
    private var minimumSelect: PopupSelect!
    private var minimumOptions = ""
    private let batchButton = AIBatchButton(group: "growth")
    private let caption = Label("", size: 12, color: Theme.muted)
    private let captionTip = InfoTip("")
    private let legend = HeatLegendView()
    private let tableHost = SpaceTableHost()
    private var table: FileTableView? { tableHost.table }
    private var tableSignature = ""
    private var hints: (data: ObjectIdentifier, titles: [String: String])?
    private var subscriptions: [Subscription] = []

    override func loadView() {
        super.loadView()
        loadPreferences()
        let header = PageHeader("增长排行")
        if let periods = periods { header.tools.add(PeriodControl(periods)) }

        typeTabs = SegmentedTabs([("all", "全部"), ("dir", "文件夹"), ("file", "文件")], selected: type) { [weak self] value in
            guard let self = self else { return }
            self.type = value
            SpacePreferences.set(value, for: "MacPulseGrowthType")
            self.refresh()
            self.windowController?.updateBadges()       // 侧栏角标按同样的筛选条件计算
        }
        typeTabs.setAccessibilityLabel("类型")
        topSelect = PopupSelect(GrowthRanking.tops.map { (value: String($0), title: $0 == 0 ? "全部" : "前 \($0) 名") }, selected: String(top)) { [weak self] value in
            guard let self = self else { return }
            self.top = Int(value) ?? 20
            SpacePreferences.set(value, for: "MacPulseGrowthTop")
            self.refresh()
        }
        topSelect.setAccessibilityLabel("显示数量")
        minimumSelect = PopupSelect([], selected: "") { [weak self] value in
            guard let self = self else { return }
            self.minimum = Double(value) ?? 0
            SpacePreferences.set(value, for: "MacPulseGrowthMinimum")
            self.refresh()
            self.windowController?.updateBadges()
        }
        minimumSelect.setAccessibilityLabel("变化量过滤（增加或减少）")
        orderSelect = PopupSelect(GrowthRanking.orders, selected: GrowthRanking.order(sort: sort, ascending: ascending)) { [weak self] value in
            guard let self = self, let order = GrowthRanking.parseOrder(value) else { return }
            self.setOrder(order.sort, ascending: order.ascending)
        }
        orderSelect.setAccessibilityLabel("排序")
        batchButton.onNeedsSetup = { [weak self] in self?.fileContext.openAISettings() }
        batchButton.onMessage = { [weak self] text in self?.toast(text, seconds: 3) }

        let controls = SpacePageLayout.row(spacing: 6)
        controls.add(SpacePageLayout.caption("类型")).add(typeTabs)
        controls.setCustomSpacing(16, after: typeTabs)
        controls.add(SpacePageLayout.caption("显示")).add(topSelect)
        controls.setCustomSpacing(16, after: topSelect)
        controls.add(SpacePageLayout.caption("变化")).add(minimumSelect)
        controls.setCustomSpacing(16, after: minimumSelect)
        controls.add(SpacePageLayout.caption("排序")).add(orderSelect)
        controls.addSpacer()
        let head = VStack(spacing: 12)
        head.add(header).add(controls)

        // 说明、图例和整页 AI 分析排在表格上方：说明文字可以截短，最窄的窗口里这一行也排得下
        let summary = SpacePageLayout.row(spacing: 6)
        summary.add(caption).add(captionTip).addSpacer(minimum: 12).add(legend)
        summary.setCustomSpacing(14, after: legend)
        summary.add(batchButton)
        let tall = tableHost.heightAnchor.constraint(greaterThanOrEqualToConstant: 160)
        tall.priority = .defaultHigh
        tall.isActive = true
        let card = CardView(padding: NSEdgeInsets(top: 12, left: 16, bottom: 8, right: 16))
        card.content.add(summary).add(tableHost)
        SpacePageLayout.install(head: head, filling: card, in: view)
    }

    private func loadPreferences() {
        let savedType = SpacePreferences.string("MacPulseGrowthType", legacy: "mp-gtype", fallback: "all")
        type = GrowthRanking.types.contains(savedType) ? savedType : "all"
        let savedTop = Int(SpacePreferences.string("MacPulseGrowthTop", legacy: "mp-gtop", fallback: "20")) ?? 20
        top = GrowthRanking.tops.contains(savedTop) ? savedTop : 20
        minimum = max(0, Double(SpacePreferences.string("MacPulseGrowthMinimum", legacy: "mp-gmin", fallback: "0")) ?? 0)
        // 排序存成“方式-方向”。原来的默认是增长量从大到小，只取前几名时减少的项目排不进来，所以换了新的键、默认按变化幅度
        let saved = UserDefaults.standard.string(forKey: "MacPulseGrowthOrder") ?? GrowthRanking.defaultOrder
        let order = GrowthRanking.parseOrder(saved) ?? GrowthRanking.parseOrder(GrowthRanking.defaultOrder)!
        sort = order.sort
        ascending = order.ascending
    }

    /// 选择排序方式（下拉或点表头）：记住选择，同步下拉、表头箭头与列表。
    private func setOrder(_ sort: String, ascending: Bool) {
        self.sort = sort
        self.ascending = ascending
        let value = GrowthRanking.order(sort: sort, ascending: ascending)
        UserDefaults.standard.set(value, forKey: "MacPulseGrowthOrder")
        if orderSelect.selectedValue != value { orderSelect.setItems(GrowthRanking.orders, selected: value) }
        table?.setSort(key: tableSortKey, ascending: tableSortAscending)
        refresh()
    }

    /// 表头上显示箭头的列：按变化幅度排序时箭头画在“变化量”一列。
    private var tableSortKey: String { sort == "mag" ? "abs" : sort }
    private var tableSortAscending: Bool { sort == "mag" ? false : ascending }

    // MARK: 生命周期

    override func pageDidShow() {
        super.pageDidShow()
        subscriptions = [
            periods?.changed.add { [weak self] in self?.refresh() },
            core.configChanged.add { [weak self] _ in self?.refresh() },
            // 删除之后：已删除的项目不再交给整页 AI 分析（表格自己会把这一行标成已删除）
            DeletedRegistry.shared.changed.add { [weak self] _ in self?.refresh() },
        ].compactMap { $0 }
        refresh()
    }

    override func pageDidHide() {
        super.pageDidHide()
        subscriptions.removeAll()
    }

    /// 隐藏期间的数据更新在下次显示时一并处理。
    override func reportDidChange() { if isCurrent { refresh() } }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard table != nil, signature() != tableSignature else { return }
        // 宽度变了、放得下的列不同：不在布局过程中改动视图，下一轮再换表格
        DispatchQueue.main.async { [weak self] in if self?.isCurrent == true { self?.refresh() } }
    }

    // MARK: 表格

    private var visibleColumns: [String] {
        SpaceColumns.fitting(GrowthPage.columnWidths, droppable: GrowthPage.droppable, available: tableHost.bounds.width)
    }

    private func signature() -> String { "\(type == "file")|" + visibleColumns.joined(separator: ",") }

    /// 表格的列在创建时确定：名称列的标题或放得下的列变化时重新创建（只有可见的行会重建视图）。
    private func ensureTable() -> FileTableView {
        let wanted = signature()
        if let table = table, wanted == tableSignature { return table }
        tableSignature = wanted
        let width = Dictionary(uniqueKeysWithValues: GrowthPage.columnWidths.map { ($0.key, $0.width) })
        let columns: [FileTableView.Column] = visibleColumns.map { key in
            let size = width[key] ?? 90
            switch key {
            case "abs":
                return .init(key: key, title: "变化量", width: size, make: { HeatValueView() },
                             update: { [weak self] view, row in self?.fillAmount(view, row) })
            case "pct":
                return .init(key: key, title: "变化率", width: size, make: { HeatValueView() },
                             update: { [weak self] view, row in self?.fillRate(view, row) })
            case "trend":
                return .init(key: key, title: "趋势", width: size, alignment: .left, sortable: false,
                             make: { TrendSparkView(width: nil, height: 24) },
                             update: { [weak self] view, row in (view as? TrendSparkView)?.set(self?.series(row.path) ?? []) })
            default:
                return .size("现在大小", width: size)
            }
        }
        let fresh = FileTableView(nameTitle: type == "file" ? "文件" : "名称", columns: columns)
        fresh.context = { [weak self] in self?.fileContext ?? FileContext() }
        fresh.onOpen = { [weak self] row in self?.fileContext.navigate?(row.path) }
        fresh.onSort = { [weak self] key, ascending in
            guard let self = self, GrowthRanking.sorts.contains(key) else { return }
            self.setOrder(key, ascending: ascending)
        }
        fresh.setSort(key: tableSortKey, ascending: tableSortAscending)
        tableHost.install(fresh)
        return fresh
    }

    /// 变化量：按变化率排序时热力条画在变化率一列，否则画在这里。增加为红、减少为绿。
    private func fillAmount(_ view: NSView, _ row: FileRow) {
        guard let cell = view as? HeatValueView else { return }
        let bytes = (row.numbers["delta"] ?? 0) * 1024
        var content = HeatValueView.Content(text: formatDelta(bytes: bytes).text, tone: abs(bytes) < 1e6 ? .muted : bytes > 0 ? .up : .down,
                                            weight: abs(bytes) >= 1e9 ? .bold : .medium)
        if sort != "pct" { content.heat = HeatScale.fraction(bytes, max: maxDelta) }
        cell.content = content
    }

    private func fillRate(_ view: NSView, _ row: FileRow) {
        guard let cell = view as? HeatValueView else { return }
        let rate = row.numbers["rate"] ?? 0
        let isNew = rate == .infinity
        var content = HeatValueView.Content(text: SpaceText.rate(rate), tone: rate < 0 ? .down : .up,
                                            weight: !isNew && abs(rate) >= 1 ? .bold : .medium, outlined: isNew)
        if sort == "pct" {
            content.heat = HeatScale.fraction(rate, max: maxRate > 0 ? maxRate : 1, isNew: isNew)
            content.striped = isNew
        }
        cell.content = content
    }

    /// 某个路径在所选时段内的大小变化（趋势小图）。
    private func series(_ path: String) -> [(t: Double, value: Double)] {
        guard let data = report?.data, let periods = periods else { return [] }
        return periods.series(path, in: data)
    }

    /// 清理规则命中的位置：名称下方附上规则的名字。
    private func hintTitles(_ data: ReportData) -> [String: String] {
        if let cached = hints, cached.data == ObjectIdentifier(data) { return cached.titles }
        let titles = Dictionary(data.hints.map { ($0.path, $0.title) }, uniquingKeysWith: { first, _ in first })
        hints = (ObjectIdentifier(data), titles)
        return titles
    }

    // MARK: 刷新

    private func refresh() {
        guard isViewLoaded else { return }
        let threshold = SpacePreferences.number("min_growth_mb", live: core.config, snapshot: report?.data?.config, fallback: 50)
        let options = GrowthRanking.minimumOptions(thresholdMB: threshold)
        // 设置里的阈值调高后，原来选的档位可能已经不在选项里：当作“全部”，偏好本身不改
        let effective = options.contains { $0.value == minimum } ? minimum : 0
        let optionsSignature = options.map(\.title).joined(separator: "|") + "#\(effective)"
        if optionsSignature != minimumOptions {
            minimumOptions = optionsSignature
            minimumSelect.setItems(options.map { (value: SpaceText.number($0.value), title: $0.title) }, selected: SpaceText.number(effective))
        }
        let table = ensureTable()

        func showEmpty(_ text: String) {
            caption.set("")
            captionTip.isHidden = true
            legend.hide()
            batchButton.setPaths([])
            tableHost.emptyText = text
            table.setRows([])
        }
        if let message = ScanDataNotice.message(report) { showEmpty(message); return }
        guard let data = report?.data, let periods = periods else { showEmpty(ScanDataNotice.noScan); return }
        guard let period = periods.period(in: data) else {
            showEmpty(periods.customPending ? "正在读取所选时间范围…" : periods.customError.isEmpty ? "至少需要 2 次扫描才能比较增长" : periods.customError)
            return
        }

        let result = GrowthRanking.selection(type: type, minimumMB: effective, thresholdMB: threshold, sort: sort, ascending: ascending,
                                      culprits: periods.culprits(in: data), nodes: data.nodes,
                                      delta: { periods.delta($0, in: data) }, isFile: { data.node($0)?.isFile ?? false }, limit: top)
        let list = result.items
        let kind = type == "all" ? "项" : type == "dir" ? "个文件夹" : "个文件"
        let grown = list.filter { $0.delta > 0 }.count, shrunk = list.filter { $0.delta < 0 }.count
        caption.set("\(result.count) \(kind) · 对比 \(formatSpan(period.span))前 · 变化 ≥ \(SpaceText.threshold(megabytes: max(effective, threshold)))（增加或减少）")
        caption.toolTip = caption.stringValue + "\n当前列出：\(grown) 项增加、\(shrunk) 项减少"     // 窗口较窄时这行字会被截短
        captionTip.isHidden = false
        captionTip.toolTip = (type == "file" ? "" : "已定位到实际变化的最深一层目录，父目录与子目录不重复列出；净增长的目录里减少的部分也会单独列出。\n")
            + GrowthPage.rateTip

        maxDelta = HeatScale.maxAbs(list.map { $0.delta * 1024 })
        maxRate = HeatScale.maxAbs(list.map { $0.rate })
        if list.isEmpty { legend.hide() } else { legend.show(rate: sort == "pct", hasNew: sort == "pct" && list.contains { $0.rate == .infinity }) }
        let titles = hintTitles(data)
        tableHost.emptyText = list.isEmpty ? "这段时间内没有符合条件的项目" : nil
        table.setRows(list.map { item in
            var row = FileRow(path: item.path, kb: item.kb, isFile: item.isFile)
            row.numbers = ["delta": item.delta, "rate": item.rate]
            if let title = titles[item.path] { row.detail = displayPath((item.path as NSString).deletingLastPathComponent) + " · " + title }
            if data.node(item.path) == nil { row.detail = GrowthPage.goneNote }
            return row
        })
        // 已删除或已不在最新扫描里的项目不交给整页 AI 分析
        let context = fileContext
        batchButton.setPaths(list.filter { context.gone($0.path) == nil && data.node($0.path) != nil }.map(\.path))
    }
}
