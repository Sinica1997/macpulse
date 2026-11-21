// AI 模型 · API 使用统计与记录：按接口 / 模型汇总的调用次数、耗时与 Token 用量，以及最近的调用记录。
// 数据来自后端（ai get-usage）；只在分栏显示、且记录确有变化时才重新读取。

import AppKit

/// 只读的小表格：各列有最小宽度（窗口最窄时也放得下），窗口较宽时按比例放宽；内容按行给出。
/// 基于 NSTableView，只为可见的行创建视图。
final class AIUsageTable: NSView, NSTableViewDataSource, NSTableViewDelegate {
    struct Column {
        let title: String
        /// 最小宽度；nil 表示这一列占用剩余宽度。
        var width: CGFloat? = nil
        /// 窗口较宽时最多放宽到多少；nil 表示宽度固定。
        var maximum: CGFloat? = nil
        var alignment: NSTextAlignment = .right
    }

    struct Cell {
        var text: String
        /// 第二行的小字（模型名）。
        var detail: String? = nil
        var color: NSColor? = nil
        var tip: String? = nil
    }

    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let columns: [Column]
    private var rows: [[Cell]] = []
    private let rowHeight: CGFloat
    private let maximumHeight: CGFloat
    private var heightConstraint: NSLayoutConstraint!
    private static let headerHeight: CGFloat = 22

    init(columns: [Column], rowHeight: CGFloat = 36, maximumHeight: CGFloat = 320) {
        self.columns = columns
        self.rowHeight = rowHeight
        self.maximumHeight = maximumHeight
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        for (index, column) in columns.enumerated() {
            let item = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c\(index)"))
            item.title = column.title
            item.headerCell.alignment = column.alignment
            if let width = column.width {
                item.width = width; item.minWidth = width; item.maxWidth = column.maximum ?? width
                item.resizingMask = column.maximum == nil ? [] : .autoresizingMask
            } else {
                item.minWidth = 96
                item.resizingMask = .autoresizingMask
            }
            table.addTableColumn(item)
        }
        table.dataSource = self
        table.delegate = self
        table.rowHeight = rowHeight
        table.intercellSpacing = NSSize(width: 8, height: 0)
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        table.gridStyleMask = [.solidHorizontalGridLineMask]
        table.gridColor = Theme.grid
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        table.style = .plain
        table.headerView = NSTableHeaderView(frame: NSRect(x: 0, y: 0, width: 0, height: AIUsageTable.headerHeight))
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true         // 窗口很窄、列放不下时可以横向滚动
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        scroll.pin(to: self)
        heightConstraint = heightAnchor.constraint(equalToConstant: AIUsageTable.headerHeight + rowHeight)
        heightConstraint.isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var count: Int { rows.count }

    func setRows(_ newRows: [[Cell]]) {
        rows = newRows
        let height = min(maximumHeight, AIUsageTable.headerHeight + CGFloat(max(1, rows.count)) * rowHeight + 2)
        if abs(heightConstraint.constant - height) > 0.5 { heightConstraint.constant = height }
        table.reloadData()
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let identifier = tableColumn?.identifier, row < rows.count else { return nil }
        let index = tableView.column(withIdentifier: identifier)
        guard index >= 0, index < columns.count, index < rows[row].count else { return nil }
        let view = tableView.makeView(withIdentifier: identifier, owner: self) as? ValueCell ?? ValueCell(alignment: columns[index].alignment)
        view.identifier = identifier
        view.configure(rows[row][index])
        return view
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    private final class ValueCell: NSView {
        private let text = Label("", size: 12.5, digits: true)
        private let detail = Label("", size: 11, color: Theme.muted)

        init(alignment: NSTextAlignment) {
            super.init(frame: .zero)
            text.alignment = alignment
            detail.alignment = alignment
            let stack = VStack(spacing: 1)
            stack.add(text).add(detail)
            addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
                stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func configure(_ cell: AIUsageTable.Cell) {
            text.set(cell.text, color: cell.color ?? Theme.ink)
            detail.set(cell.detail ?? "")
            detail.isHidden = (cell.detail ?? "").isEmpty
            toolTip = cell.tip
        }
    }
}

final class AIUsageSection: NSView {
    private let backend: SettingsBackendCall
    private(set) var days = 30
    private(set) var endpoint = ""
    private var sequence = 0
    private var loading = false
    private var loaded = false
    private var loadedStamp: DataFileStamp?
    private(set) var report: AIUsageReport?

    private(set) var rangePopup: PopupSelect!
    private(set) var endpointPopup: PopupSelect!
    private(set) var refreshButton: ActionButton!
    let note = Label("", size: 12.5, color: Theme.muted, lines: 0)
    // 最小宽度按主窗口最窄时也放得下来定；窗口较宽时数字列可以放宽，放得下更大的数
    let statsTable = AIUsageTable(columns: [
        .init(title: "接口 / 模型", alignment: .left), .init(title: "调用", width: 44, maximum: 64), .init(title: "成功 / 失败", width: 72, maximum: 96),
        .init(title: "平均耗时", width: 70, maximum: 96), .init(title: "输入 / 输出 Token", width: 116, maximum: 190),
        .init(title: "总 Token", width: 70, maximum: 110),
    ], rowHeight: 38, maximumHeight: 250)
    let recordsTable = AIUsageTable(columns: [
        .init(title: "时间", width: 100, maximum: 120, alignment: .left), .init(title: "接口 / 模型", alignment: .left),
        .init(title: "操作", width: 58, maximum: 80, alignment: .left), .init(title: "结果", width: 40, maximum: 56, alignment: .left),
        .init(title: "耗时", width: 70, maximum: 96), .init(title: "Token", width: 64, maximum: 100),
    ], rowHeight: 38, maximumHeight: 300)
    private(set) var records: DisclosureView!

    init(backend: @escaping SettingsBackendCall) {
        self.backend = backend
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        rangePopup = PopupSelect(AIUsageReport.ranges, selected: String(days)) { [weak self] value in
            self?.days = Int(value) ?? 30
            self?.load()
        }
        endpointPopup = PopupSelect([(value: "", title: "全部接口")], selected: "") { [weak self] value in
            self?.endpoint = value
            self?.load()
        }
        refreshButton = ActionButton("刷新") { [weak self] in self?.load() }
        records = DisclosureView(title: "调用记录", content: recordsTable, open: false)
        let body = VStack(spacing: 12)
        body.add(note).add(statsTable).add(records)
        let section = FormSection("API 使用统计与记录", rows: [
            FormRow("查看范围", controls: [rangePopup, endpointPopup, refreshButton]),
            FormBlock(body),
        ], footer: "记录最近 90 天、最多 10,000 次调用；列表显示最近 200 条。缓存分析结果不产生接口调用；未返回的 Token 用量显示为「—」。")
        addSubview(section)
        section.pin(to: self)
        showNote("正在读取使用记录…")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 分栏显示时调用：还没读过、或调用记录所在的数据库有变化时才重新读取；已经在读取时不重复发起。
    func refreshIfNeeded() {
        guard !loading else { return }
        if !loaded || DataFileStamp.aiUsage != loadedStamp { load() }
    }

    func load() {
        sequence += 1
        let current = sequence
        loading = true
        if report == nil { showNote("正在读取使用记录…") }
        refreshButton.isEnabled = false
        backend(["ai", "get-usage"], ["days": days, "endpoint_id": endpoint]) { [weak self] result in
            guard let self = self, current == self.sequence else { return }       // 只采用最后一次查询的结果
            self.loading = false
            self.refreshButton.isEnabled = true
            self.loaded = true
            self.loadedStamp = .aiUsage
            guard let report = AIUsageReport(response: result) else {
                self.report = nil
                self.showNote(result["error"] as? String ?? "读取失败", error: true)
                return
            }
            self.show(report)
        }
    }

    private func showNote(_ text: String, error: Bool = false) {
        note.set(text, color: error ? Theme.critical : Theme.muted)
        note.isHidden = false
        statsTable.isHidden = true
        records.isHidden = true
    }

    private func show(_ report: AIUsageReport) {
        self.report = report
        let choices = report.endpointChoices
        if !choices.contains(where: { $0.value == endpoint }) {
            // 筛选的接口已经没有记录：回到“全部接口”
            endpoint = ""
            endpointPopup.setItems(choices, selected: "")
            load()
            return
        }
        endpointPopup.setItems(choices, selected: endpoint)
        guard !report.stats.isEmpty else {
            showNote("这段时间没有 API 调用记录")
            return
        }
        note.isHidden = true
        statsTable.isHidden = false
        statsTable.setRows(report.stats.map { item in
            [.init(text: item.endpointName, detail: item.model), .init(text: item.callsText), .init(text: item.resultText),
             .init(text: item.latencyText), .init(text: item.throughputText), .init(text: item.totalText, tip: item.totalTip)]
        })
        records.isHidden = report.records.isEmpty
        records.setTitle("调用记录 · 最近 \(report.records.count) 条")
        recordsTable.setRows(report.records.map { row in
            [.init(text: formatDateTime(row.ts)), .init(text: row.endpointName, detail: row.model), .init(text: row.purposeText),
             .init(text: row.resultText, color: row.success ? Theme.good : Theme.critical, tip: row.error.isEmpty ? nil : row.error),
             .init(text: row.latencyText), .init(text: row.tokenText, tip: row.tokenTip)]
        })
    }
}
