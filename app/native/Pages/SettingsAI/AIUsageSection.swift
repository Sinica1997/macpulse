// AI 模型 · API 使用统计与记录：按接口 / 模型汇总的调用次数、耗时与 Token 用量，以及最近的调用记录。
// 数据来自后端（ai get-usage）；只在分栏显示、且记录确有变化时才重新读取。

import AppKit

/// 各列保留最小宽度，空间不足时横向滚动；接口列有宽度上限，操作或 Token 列占用剩余空间。
/// 基于 NSTableView，只为可见的行创建视图。
final class AIUsageTable: NSView, NSTableViewDataSource, NSTableViewDelegate {
    struct Column {
        let title: String
        /// 最小宽度。
        var width: CGFloat = 96
        /// 最大宽度；nil 表示这一列可以占用剩余空间。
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
    var onOpen: ((Int) -> Void)? {
        didSet { table.selectionHighlightStyle = onOpen == nil ? .none : .regular }
    }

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
            item.width = column.width
            item.minWidth = column.width
            item.maxWidth = column.maximum ?? .greatestFiniteMagnitude
            item.resizingMask = .autoresizingMask
            table.addTableColumn(item)
        }
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(openRecord)
        table.doubleAction = #selector(openRecord)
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
        table.deselectAll(nil)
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

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { onOpen != nil }

    @objc private func openRecord() {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard rows.indices.contains(row) else { return }
        onOpen?(row)
    }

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
    let statsTable = AIUsageTable(columns: [
        .init(title: "接口 / 模型", width: 128, maximum: 180, alignment: .left),
        .init(title: "调用", width: 44, maximum: 64), .init(title: "成功 / 失败", width: 76, maximum: 100),
        .init(title: "平均耗时", width: 84, maximum: 110), .init(title: "输入 / 输出 Token", width: 152),
        .init(title: "总 Token", width: 90, maximum: 140),
    ], rowHeight: 38, maximumHeight: 250)
    let recordsTable = AIUsageTable(columns: [
        .init(title: "时间", width: 104, maximum: 120, alignment: .left),
        .init(title: "接口 / 模型", width: 128, maximum: 180, alignment: .left),
        .init(title: "操作", width: 156, alignment: .left), .init(title: "结果", width: 44, maximum: 56, alignment: .left),
        .init(title: "耗时", width: 88, maximum: 116), .init(title: "Token", width: 80, maximum: 112),
        .init(title: "日志", width: 44, maximum: 44, alignment: .left),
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
        rangePopup.setAccessibilityLabel("API 使用统计时间范围")
        endpointPopup.setAccessibilityLabel("API 使用统计接口")
        refreshButton = ActionButton("刷新") { [weak self] in self?.load() }
        recordsTable.onOpen = { [weak self] index in
            guard let self = self, let report = self.report, report.records.indices.contains(index), let window = self.window else { return }
            self.showDetails(report.records[index], in: window)
        }
        recordsTable.setAccessibilityLabel("AI 调用记录，点击记录查看日志详情")
        records = DisclosureView(title: "调用记录", content: recordsTable, open: false)
        let body = VStack(spacing: 12)
        body.add(note).add(statsTable).add(records)
        let section = FormSection("API 使用统计与记录", tip: "记录最近 90 天、最多 10,000 次调用，列表显示最近 200 条。点击调用记录查看日志详情。缓存分析结果不产生接口调用，未返回的 Token 用量显示为「—」。", rows: [
            FormRow("查看范围", controls: [rangePopup, endpointPopup, refreshButton]),
            FormBlock(body),
        ])
        addSubview(section)
        section.pin(to: self)
        showNote("正在读取使用记录…")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func showDetails(_ record: AIUsageReport.Record, in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = "AI 调用详情"
        alert.informativeText = record.purposeText + " · " + record.resultText
        alert.alertStyle = record.success ? .informational : .warning
        alert.addButton(withTitle: "关闭")
        alert.addButton(withTitle: "复制日志")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 560, height: 340))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false
        text.isSelectable = true
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.textColor = Theme.ink
        text.backgroundColor = Theme.surface
        text.textContainerInset = NSSize(width: 10, height: 10)
        text.autoresizingMask = [.width]
        text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = true
        text.string = record.logText
        scroll.documentView = text
        alert.accessoryView = scroll
        alert.beginSheetModal(for: window) { response in
            if response == .alertSecondButtonReturn {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(record.logText, forType: .string)
                ToastView.show("已复制调用日志", in: window.contentView)
            }
        }
    }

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
            [.init(text: item.endpointName, detail: item.model, tip: item.endpointName + "\n" + item.model), .init(text: item.callsText), .init(text: item.resultText),
             .init(text: item.latencyText), .init(text: item.throughputText), .init(text: item.totalText, tip: item.totalTip)]
        })
        records.isHidden = report.records.isEmpty
        records.setTitle("调用记录 · 最近 \(report.records.count) 条")
        recordsTable.setRows(report.records.map { row in
            [.init(text: formatDateTime(row.ts)), .init(text: row.endpointName, detail: row.model, tip: row.endpointName + "\n" + row.model),
             .init(text: row.purposeText, tip: "点击查看调用日志 · " + row.purposeText),
             .init(text: row.resultText, color: row.success ? Theme.good : Theme.critical, tip: row.error.isEmpty ? nil : row.error),
             .init(text: row.latencyText), .init(text: row.tokenText, tip: row.tokenTip),
             .init(text: "详情 ›", color: Theme.accent, tip: "查看调用日志")]
        })
    }
}
