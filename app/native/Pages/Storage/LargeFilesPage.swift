// 大文件：扫描范围内不小于清理阈值的单个文件（虚拟机镜像、安装包、视频、模型文件等）。
// 不依赖对比时段。页头固定在上方，表格填满剩余高度，只为可见的行创建视图。

import AppKit

final class LargeFilesPage: PageViewController {
    /// 名称列之外的各列与宽度；窗口很窄时去掉“类型”。
    private static let columnWidths: [(key: String, width: CGFloat)] = [("type", 110), ("size", 86)]

    private var sort = "size"
    private var ascending = false
    /// 最多显示多少项；0 表示全部。
    private var top = 40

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
        topSelect = PopupSelect(LargeFiles.tops.map { (value: String($0), title: $0 == 0 ? "全部" : "前 \($0) 名") }, selected: String(top)) { [weak self] value in
            guard let self = self else { return }
            self.top = Int(value) ?? 40
            SpacePreferences.set(value, for: "MacPulseFilesTop")
            self.refresh()
        }
        topSelect.setAccessibilityLabel("显示数量")
        batchButton.onNeedsSetup = { [weak self] in self?.fileContext.openAISettings() }
        batchButton.onMessage = { [weak self] text in self?.toast(text, seconds: 3) }

        let controls = SpacePageLayout.row(spacing: 6)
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
        // 旧版本曾按增长排序：不再支持的取值改回“最大的在前”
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
            core.configChanged.add { [weak self] _ in self?.refresh() },
            // 删除之后：已删除的文件不再交给整页 AI 分析（表格自己会把这一行标成已删除）
            DeletedRegistry.shared.changed.add { [weak self] _ in self?.refresh() },
        ]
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
        SpaceColumns.fitting(LargeFilesPage.columnWidths, droppable: ["type"], available: tableHost.bounds.width)
    }

    /// 表格的列在创建时确定：放得下的列变化时重新创建（只有可见的行会重建视图）。
    private func ensureTable() -> FileTableView {
        let keys = visibleColumns
        let wanted = keys.joined(separator: ",")
        if let table = table, wanted == tableSignature { return table }
        tableSignature = wanted
        let columns: [FileTableView.Column] = keys.map { key in
            key == "type"
                ? .init(key: key, title: "类型", width: 110, alignment: .left, text: { LargeFiles.kind(of: $0.path) }, color: { _ in Theme.muted })
                : .size()
        }
        let fresh = FileTableView(nameTitle: "文件", columns: columns)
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
        let minimumMB = SpacePreferences.number("cleanup_min_mb", live: core.config, snapshot: report?.data?.config, fallback: 100)
        guard let data = report?.data else {
            caption.set("")
            captionTip.isHidden = true
            batchButton.setPaths([])
            tableHost.emptyText = ScanDataNotice.message(report) ?? ScanDataNotice.noScan
            table.setRows([])
            return
        }
        let all = LargeFiles.files(nodes: data.nodes, minimumBytes: minimumMB * 1e6, sort: sort, ascending: ascending)
        let files = top > 0 ? Array(all.prefix(top)) : all
        caption.set("\(all.count) 个 · 共 \(formatBytes(all.reduce(0) { $0 + $1.bytes })) · 不小于 \(SpaceText.number(minimumMB)) MB")
        captionTip.isHidden = false
        let titles = hintTitles(data)
        tableHost.emptyText = files.isEmpty ? "没有符合条件的大文件" : nil
        table.setRows(files.map { node in
            var row = FileRow(path: node.path, kb: node.kb, isFile: true)
            if let title = titles[node.path] { row.detail = displayPath(node.parent) + " · " + title }
            return row
        })
        let context = fileContext
        batchButton.setPaths(files.filter { context.gone($0.path) == nil }.map(\.path))
    }
}
