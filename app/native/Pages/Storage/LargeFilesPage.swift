// 大文件：扫描范围内不小于清理阈值的单个文件（虚拟机镜像、安装包、视频、模型文件等）。
// 历史不足时仍显示文件；变化量复用存储分析的对比时段。表格只为可见的行创建视图。

import AppKit

final class LargeFilesPage: PageViewController {
    override var aiScope: String { "files" }
    /// 名称列之外的各列与宽度；窗口变窄时依次收起类型、变化量，优先保留修改时间。
    private static let columnWidths: [(key: String, width: CGFloat)] = [("type", 110), ("size", 86), ("modified", 142), ("delta", 110)]
    private static let modifiedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    private var sort = "size"
    private var ascending = false
    /// 最多显示多少项；0 表示全部。
    private var top = 40
    private var maxDelta = 0.0

    private var topSelect: PopupSelect!
    private let batchButton = AIBatchButton(group: "files")
    private let caption = Label("", size: 12, color: Theme.muted)
    private let captionTip = InfoTip("扫描范围内的单个文件。虚拟机镜像、安装包、视频和模型文件通常在这里。")
    private let tableHost = SpaceTableHost()
    private var table: FileTableView? { tableHost.table }
    private var tableSignature = ""
    private var hints: (data: ObjectIdentifier, titles: [String: String])?
    private var subscriptions: [Subscription] = []

    override func loadView() {
        super.loadView()
        loadPreferences()
        let header = PageHeader("大文件")
        if let periods = periods { header.tools.add(PeriodControl(periods)) }
        topSelect = PopupSelect(LargeFiles.tops.map { (value: String($0), title: $0 == 0 ? "全部" : "前 \($0) 名") }, selected: String(top)) { [weak self] value in
            guard let self = self else { return }
            self.top = Int(value) ?? 40
            SpacePreferences.set(value, for: "MacPulseFilesTop")
            self.refresh()
        }
        topSelect.setAccessibilityLabel("显示数量")
        batchButton.onNeedsSetup = { [weak self] in self?.fileContext.openAISettings() }
        batchButton.onMessage = { [weak self] text in self?.toast(text, seconds: 3) }

        let controls = HStack(spacing: 6)
        controls.heightAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true
        controls.add(caption).add(captionTip).addSpacer(minimum: 12)
        controls.add(SpacePageLayout.caption("显示")).add(topSelect)
        controls.setCustomSpacing(12, after: topSelect)
        controls.add(batchButton)
        let head = VStack(spacing: 12)
        head.add(header).add(controls)

        let tall = tableHost.heightAnchor.constraint(greaterThanOrEqualToConstant: 160)
        tall.priority = .defaultHigh
        tall.isActive = true
        let card = CardView(padding: NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 16))
        card.content.add(tableHost)
        SpacePageLayout.install(head: head, filling: card, in: view)
    }

    private func loadPreferences() {
        let savedSort = SpacePreferences.string("MacPulseFilesSort", legacy: "mp-fsort", fallback: "size")
        if LargeFiles.sorts.contains(savedSort) {
            sort = savedSort
            ascending = SpacePreferences.string("MacPulseFilesDirection", legacy: "mp-fdir", fallback: "desc") == "asc"
        }
        let savedTop = Int(SpacePreferences.string("MacPulseFilesTop", legacy: "mp-ftop", fallback: "40")) ?? 40
        top = LargeFiles.tops.contains(savedTop) ? savedTop : 40
    }

    // MARK: 生命周期

    override func pageDidShow() {
        super.pageDidShow()
        subscriptions = [
            periods?.changed.add { [weak self] in self?.refresh() },
            core.configChanged.add { [weak self] _ in self?.refresh() },
            // 删除之后：已删除的文件不再交给整页 AI 分析（表格自己会把这一行标成已删除）
            DeletedRegistry.shared.changed.add { [weak self] _ in self?.refresh() },
            AIAdvisor.shared.changed.add { [weak self] in if self?.sort == "ai" { self?.refresh() } },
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
        guard table != nil, visibleColumns.joined(separator: ",") != tableSignature else { return }
        // 宽度变了、放得下的列不同：不在布局过程中改动视图，下一轮再换表格
        DispatchQueue.main.async { [weak self] in if self?.isCurrent == true { self?.refresh() } }
    }

    // MARK: 表格

    private var visibleColumns: [String] {
        SpaceColumns.fitting(LargeFilesPage.columnWidths, droppable: ["type", "delta"], available: tableHost.bounds.width)
    }

    /// 表格的列在创建时确定：放得下的列变化时重新创建（只有可见的行会重建视图）。
    private func ensureTable() -> FileTableView {
        let keys = visibleColumns
        let wanted = keys.joined(separator: ",")
        if let table = table, wanted == tableSignature { return table }
        tableSignature = wanted
        let columns: [FileTableView.Column] = keys.map { key in
            switch key {
            case "type": return .init(key: key, title: "类型", width: 110, alignment: .left, text: { LargeFiles.kind(of: $0.path) }, color: { _ in Theme.muted })
            case "modified":
                return .init(key: key, title: "最近修改时间", width: 142, alignment: .left,
                             text: { row in row.numbers["modified"].map { LargeFilesPage.modifiedFormatter.string(from: Date(timeIntervalSince1970: $0)) } ?? "—" },
                             color: { _ in Theme.muted }, tip: { $0.texts["modifiedTip"] })
            case "delta":
                return .init(key: key, title: "变化量", width: 110, tip: { $0.texts["deltaTip"] }, make: { HeatValueView() },
                             update: { [weak self] view, row in
                    guard let cell = view as? HeatValueView else { return }
                    let bytes = row.numbers["delta"].map { $0 * 1024 }
                    cell.content = HeatValueView.Content(text: formatDelta(bytes: bytes).text,
                        tone: bytes.map { abs($0) < 1e6 ? .muted : $0 > 0 ? .up : .down } ?? .muted,
                        heat: HeatScale.fraction(bytes, max: self?.maxDelta ?? 0))
                })
            default: return .size()
            }
        }
        let fresh = FileTableView(nameTitle: "文件", columns: columns, sortsAI: true, allowsColumnCompression: true)
        fresh.context = { [weak self] in self?.fileContext ?? FileContext() }
        fresh.onOpen = { [weak self] row in self?.fileContext.navigate?(row.path) }
        fresh.onSort = { [weak self] key, ascending in
            guard let self = self, LargeFiles.sorts.contains(key) else { return }
            self.sort = key
            self.ascending = ascending
            SpacePreferences.set(key, for: "MacPulseFilesSort")
            SpacePreferences.set(ascending ? "asc" : "desc", for: "MacPulseFilesDirection")
            self.refresh()
        }
        fresh.setSort(key: sort, ascending: ascending)
        tableHost.install(fresh)
        return fresh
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
        let table = ensureTable()
        let minimumMB = SpacePreferences.number("cleanup_min_mb", live: core.config, snapshot: report?.data?.config, fallback: 10)
        guard let data = report?.data else {
            caption.set("")
            captionTip.isHidden = true
            batchButton.setPaths([])
            tableHost.emptyText = ScanDataNotice.message(report) ?? ScanDataNotice.noScan
            table.setRows([])
            return
        }
        let delta: (ReportNode) -> Double? = { [weak self] in self?.periods?.delta($0, in: data) }
        let all = LargeFiles.files(nodes: data.nodes, minimumBytes: minimumMB * 1e6, sort: sort, ascending: ascending,
                                   modified: data.modified, advice: { AIAdvisor.scoped("files").advice(for: $0.path)?.verdict }, delta: delta)
        let files = top > 0 ? Array(all.prefix(top)) : all
        maxDelta = HeatScale.maxAbs(files.map { delta($0).map { $0 * 1024 } })
        caption.set("\(all.count) 个 · 共 \(formatBytes(all.reduce(0) { $0 + $1.bytes })) · 不小于 \(SpaceText.number(minimumMB)) MB")
        captionTip.isHidden = false
        let comparison: String
        if let period = periods?.period(in: data) {
            comparison = "对比 \(formatSpan(period.span))前的扫描；基准：\(formatDateTime(period.baseTs))。无可比记录的文件显示「—」。"
        } else {
            comparison = periods?.customPending == true ? "正在读取所选时间范围…" : periods?.customError.isEmpty == false ? periods!.customError : "至少需要 2 次扫描才能比较变化，当前仍可查看大文件。"
        }
        captionTip.toolTip = "扫描范围内的单个文件。\n" + comparison
        caption.toolTip = caption.stringValue + "\n" + comparison
        let titles = hintTitles(data)
        tableHost.emptyText = files.isEmpty ? "没有符合条件的大文件" : nil
        table.setRows(files.map { node in
            var row = FileRow(path: node.path, kb: node.kb, isFile: true)
            row.numbers["delta"] = delta(node)
            row.numbers["modified"] = data.modified[node.path].flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            row.texts["modifiedTip"] = row.numbers["modified"].map {
                LargeFilesPage.modifiedFormatter.string(from: Date(timeIntervalSince1970: $0)) + "\n最近一次报告更新时读取的文件修改时间"
            } ?? "未能读取最近修改时间"
            row.texts["deltaTip"] = comparison
            if let title = titles[node.path] { row.detail = displayPath(node.parent) + " · " + title }
            return row
        })
        let context = fileContext
        batchButton.setPaths(files.filter { context.gone($0.path) == nil }.map(\.path))
    }
}
