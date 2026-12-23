// 进程列表：基于 NSTableView，只为可见的几行创建视图。
// 列出全部进程也不会像原网页那样在页面里保留上千个节点。

import AppKit

/// AI 说明只保存在内存中，以 PID 和启动时间对应到分析时的进程实例。
final class ProcessAIExplanations {
    static let shared = ProcessAIExplanations()
    private var descriptions: [String: String] = [:]
    private var sampledAt = -Double.infinity
    private let tables = NSHashTable<ProcessTableView>.weakObjects()

    func register(_ table: ProcessTableView) { tables.add(table) }

    func apply(_ response: [String: Any], sample: Sample) {
        guard response["ok"] as? Bool == true, sample.t >= sampledAt,
              let result = response["result"] as? [String: Any],
              let items = result["process_descriptions"] as? [[String: Any]],
              let snapshot = sample.processes else { return }
        let known = Set(snapshot.rows.filter { !$0.start.isEmpty }.map(\.key))
        var fresh: [String: String] = [:]
        for item in items {
            guard let id = item["id"] as? String, known.contains(id), fresh[id] == nil,
                  let raw = item["description"] as? String else { continue }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { fresh[id] = String(text.prefix(600)) }
        }
        descriptions = fresh
        sampledAt = sample.t
        for table in tables.allObjects { table.refreshToolTips() }
    }

    func tip(for row: ProcessRow) -> String? {
        guard let description = descriptions[row.key] else { return nil }
        return "AI 分析 · \(formatDateTime(sampledAt))\n\(description)"
    }
}

final class ProcessTableView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    struct Column {
        var title: String
        var width: CGFloat
        var text: (ProcessRow) -> String
        var color: ((ProcessRow) -> NSColor)? = nil
    }

    private let table = NSTableView()
    private let scroll = NSScrollView()
    private var rows: [ProcessRow] = []
    private struct RowsUpdate {
        var rows: [ProcessRow]
        var revision: Double?
        var request: Int
    }
    private var rowRequest = 0
    private var sortedRevision: Double?
    private var sortingRevision: Double?
    private var scrolling = false
    private var pendingRows: RowsUpdate?
    private var scrollObservers: [NSObjectProtocol] = []
    /// 性能页面统一延迟提交后台排序结果，其他调用者由表格自己的滚动状态协调。
    var scheduleUpdate: ((@escaping () -> Void) -> Void)?
    private let columns: [Column]
    private let nameTitle: String
    private let showsKill: Bool
    private var heightConstraint: NSLayoutConstraint!
    /// 名称列显示的文字（GPU 排行显示应用名）。
    var displayName: (ProcessRow) -> String = { $0.name }
    var subtitle: (ProcessRow) -> String = { "PID \($0.pid)" + ($0.system ? "（系统进程）" : "") }
    var tip: (ProcessRow) -> String = {
        "\($0.name)\nPID \($0.pid)" + ($0.system ? "\n系统进程以管理员身份运行，无法在此结束，也不提供磁盘读写统计。" : "")
    }
    var onKill: ((ProcessRow) -> Void)?
    var onSelect: ((ProcessRow) -> Void)?
    /// 最多显示的高度；行数较少时按内容收缩。
    var maximumHeight: CGFloat = 264

    static let rowHeight: CGFloat = 34
    /// 每行高度；卡片里的紧凑列表用 28。
    let rowHeight: CGFloat

    init(nameTitle: String = "进程", columns: [Column], showsKill: Bool = true, maximumHeight: CGFloat = 264, rowHeight: CGFloat = ProcessTableView.rowHeight) {
        self.columns = columns
        self.nameTitle = nameTitle
        self.showsKill = showsKill
        self.maximumHeight = maximumHeight
        self.rowHeight = rowHeight
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let name = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        name.title = nameTitle
        name.headerCell.alignment = .left
        name.minWidth = 120
        name.resizingMask = .autoresizingMask
        table.addTableColumn(name)
        for (index, column) in columns.enumerated() {
            let item = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("v\(index)"))
            item.title = column.title
            item.width = column.width
            item.minWidth = column.width
            item.maxWidth = column.width
            item.resizingMask = []
            item.headerCell.alignment = .left
            table.addTableColumn(item)
        }
        if showsKill {
            let action = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("act"))
            action.title = "操作"
            action.headerCell.alignment = .left
            action.width = 44; action.minWidth = 44; action.maxWidth = 44
            action.resizingMask = []
            table.addTableColumn(action)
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
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        table.style = .plain
        table.headerView = NSTableHeaderView(frame: NSRect(x: 0, y: 0, width: 0, height: 22))
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        scroll.pin(to: self)
        heightConstraint = heightAnchor.constraint(equalToConstant: 60)
        heightConstraint.isActive = true
        scrollObservers = [
            NotificationCenter.default.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: scroll, queue: .main) { [weak self] _ in
                self?.scrolling = true
            },
            NotificationCenter.default.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: scroll, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.scrolling = false
                if let pending = self.pendingRows {
                    self.pendingRows = nil
                    self.submit(pending)
                }
            },
        ]
        ProcessAIExplanations.shared.register(self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { scrollObservers.forEach { NotificationCenter.default.removeObserver($0) } }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            scrolling = false
            pendingRows = nil
        }
    }

    var count: Int { rows.count }

    func setRows(_ newRows: [ProcessRow]) {
        rowRequest += 1
        sortingRevision = nil
        submit(RowsUpdate(rows: newRows, revision: nil, request: rowRequest))
    }

    /// 同一进程快照只排序一次，排序完成后再次检查请求版本。
    /// 新快照到达后延后多久刷新已有内容的列表（秒）。
    static let refreshDelay = 1.5

    func setRows(_ newRows: [ProcessRow], revision: Double, sortedBy order: @escaping (ProcessRow, ProcessRow) -> Bool) {
        guard sortedRevision != revision, sortingRevision != revision else { return }
        rowRequest += 1
        let request = rowRequest
        sortingRevision = revision
        // 已有内容时延后一点再排序、刷新：进程遍历刚在这一秒完成，错开后瞬时占用不叠加（总量不变）；
        // 列表为空（刚显示、刚展开）时立即填充
        let delay = rows.isEmpty ? 0 : ProcessTableView.refreshDelay
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
            // 对下标排序再按序取出：进程行带多个字符串，直接排序整行会反复复制、增减引用计数（每张表约 800 行）
            let sorted = newRows.indices.sorted { order(newRows[$0], newRows[$1]) }.map { newRows[$0] }
            DispatchQueue.main.async {
                guard let self, self.rowRequest == request else { return }
                self.sortingRevision = nil
                self.submit(RowsUpdate(rows: sorted, revision: revision, request: request))
            }
        }
    }

    private func submit(_ update: RowsUpdate) {
        let apply = { [weak self] in
            guard let self, self.rowRequest == update.request else { return }
            if self.scrolling { self.pendingRows = update }
            else { self.applyRows(update) }
        }
        if let scheduleUpdate { scheduleUpdate(apply) }
        else { apply() }
    }

    /// 排行变化时复用现有行视图，在对应位置替换内容，避免整表 reloadData 重建单元格。
    private func applyRows(_ update: RowsUpdate) {
        let previousCount = rows.count
        rows = update.rows
        sortedRevision = update.revision
        let height = min(maximumHeight, contentHeight)
        if abs(heightConstraint.constant - height) > 0.5 { heightConstraint.constant = height }
        // 不需要滚动时去掉滚动条（原因见 FileTableView.updateHeight）
        let needsScroller = contentHeight > maximumHeight + 0.5
        if scroll.hasVerticalScroller != needsScroller { scroll.hasVerticalScroller = needsScroller }
        // 列表里是全部进程（只显示前几行，其余在列表内滚动），进程数每次遍历都会变：只在末尾增删行，
        // 不让整张表重新排版重画（之前每次刷新整表重画几十次，是性能页主线程开销最大的一项）。
        if previousCount != rows.count {
            table.beginUpdates()
            if rows.count > previousCount { table.insertRows(at: IndexSet(previousCount..<rows.count), withAnimation: []) }
            else { table.removeRows(at: IndexSet(rows.count..<previousCount), withAnimation: []) }
            table.endUpdates()
        }
        table.enumerateAvailableRowViews { [weak self] rowView, row in
            guard let self, row >= 0, row < self.rows.count else { return }
            for column in 0..<rowView.numberOfColumns {
                if let cell = rowView.view(atColumn: column) as? NSView { self.configure(cell, column: column, row: self.rows[row]) }
            }
        }
    }

    private var contentHeight: CGFloat { 22 + CGFloat(max(1, rows.count)) * rowHeight + 2 }

    /// 列表没有超出高度上限、不需要自己滚动时，把滚轮事件交给外层页面（否则指针停在表格上页面就滚不动）。
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if hit != nil, contentHeight <= maximumHeight + 0.5, NSApp.currentEvent?.type == .scrollWheel { return self }
        return hit
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func toolTip(for row: ProcessRow) -> String {
        [tip(row), ProcessAIExplanations.shared.tip(for: row)].compactMap { $0 }.joined(separator: "\n\n")
    }

    func refreshToolTips() {
        table.enumerateAvailableRowViews { [weak self] rowView, index in
            guard let self, self.rows.indices.contains(index),
                  let cell = rowView.view(atColumn: 0) as? NameCell else { return }
            cell.toolTip = self.toolTip(for: self.rows[index])
        }
    }

    private func configure(_ view: NSView, column: Int, row: ProcessRow) {
        if let cell = view as? NameCell {
            cell.onOpen = onSelect.map { open in { open(row) } }
            cell.configure(appPath: row.appPath, name: displayName(row), subtitle: subtitle(row),
                           tip: toolTip(for: row))
        } else if let cell = view as? ValueCell {
            let spec = columns[column - 1]
            cell.label.set(spec.text(row), color: spec.color?(row) ?? Theme.ink)
        } else if let cell = view as? KillCell {
            cell.row = row
            // 系统进程以 root 身份运行，普通权限无法结束
            cell.isHidden = row.system
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let identifier = tableColumn?.identifier, row < rows.count else { return nil }
        let column = tableView.column(withIdentifier: identifier)
        var view = tableView.makeView(withIdentifier: identifier, owner: self)
        if view == nil {
            if identifier.rawValue == "name" { view = NameCell() }
            else if identifier.rawValue == "act" {
                view = KillCell { [weak self] process in self?.onKill?(process) }
            } else { view = ValueCell() }
            view?.identifier = identifier
        }
        if let view = view { configure(view, column: column, row: rows[row]) }
        return view
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if row < rows.count { onSelect?(rows[row]) }
        return false
    }

    private final class NameCell: NSView {
        private let icon = NSImageView()
        private let name = Label("", size: 12.5)
        private let detail = Label("", size: 10.5, color: Theme.muted, digits: true)
        private let openButton = NSButton(title: "", target: nil, action: nil)
        var onOpen: (() -> Void)?
        private var shown = ""
        private var shownPath: String?
        private var configured = false

        init() {
            super.init(frame: .zero)
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.constrain(width: 20, height: 20)
            openButton.image = .symbol("chevron.right", size: 10)
            openButton.imagePosition = .imageOnly
            openButton.isBordered = false
            openButton.contentTintColor = Theme.muted
            openButton.target = self
            openButton.action = #selector(openDetails)
            openButton.constrain(width: 18, height: 22)
            let texts = VStack(spacing: 0)
            texts.add(name, fill: false).add(detail, fill: false)
            let row = HStack(spacing: 8)
            row.add(icon).add(texts).addSpacer().add(openButton)
            addSubview(row)
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), row.trailingAnchor.constraint(equalTo: trailingAnchor),
                row.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        @objc private func openDetails() { onOpen?() }

        func configure(appPath: String?, name text: String, subtitle: String, tip: String) {
            if !configured || appPath != shownPath {
                configured = true
                shownPath = appPath
                AppIconCache.shared.load(into: icon, forApp: appPath)
            }
            toolTip = tip
            openButton.isHidden = onOpen == nil
            openButton.toolTip = "查看" + text + "的进程与历史"
            openButton.setAccessibilityLabel(openButton.toolTip)
            let signature = text + "\n" + subtitle
            guard signature != shown else { return }
            shown = signature
            name.set(text)
            detail.set(subtitle)
            detail.isHidden = subtitle.isEmpty
        }
    }

    private final class ValueCell: NSView {
        let label = Label("", size: 12.5, digits: true)

        init() {
            super.init(frame: .zero)
            label.alignment = .right
            addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor), label.trailingAnchor.constraint(equalTo: trailingAnchor),
                label.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }

    private final class KillCell: NSView {
        var row: ProcessRow?

        init(onKill: @escaping (ProcessRow) -> Void) {
            super.init(frame: .zero)
            let button = ActionButton("结束", style: .link, tip: "结束此进程（将先确认）") { [weak self] in if let row = self?.row { onKill(row) } }
            button.attributedTitle = NSAttributedString(string: "结束", attributes: [.foregroundColor: Theme.critical, .font: Theme.font(11.5)])
            addSubview(button)
            NSLayoutConstraint.activate([button.centerXAnchor.constraint(equalTo: centerXAnchor), button.centerYAnchor.constraint(equalTo: centerYAnchor)])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }
}

/// 时间范围选择：只列出不超过保留期的选项。
final class TimeRangeSelect: NSView {
    static let presets: [(seconds: Double, title: String)] = [
        (3600, "1 小时"), (3 * 3600, "3 小时"), (6 * 3600, "6 小时"), (86_400, "24 小时"),
        (2 * 86_400, "2 天"), (3 * 86_400, "3 天"), (7 * 86_400, "7 天"), (30 * 86_400, "30 天"),
    ]
    private var popup: PopupSelect!
    private let onChange: (Double) -> Void

    init(label: String = "时间范围", value: Double, maximumSeconds: Double, onChange: @escaping (Double) -> Void) {
        self.onChange = onChange
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        popup = PopupSelect([], selected: "") { [weak self] selected in if let seconds = Double(selected) { self?.onChange(seconds) } }
        let row = HStack(spacing: 6)
        row.add(Label(label, size: 12, color: Theme.muted)).add(popup)
        addSubview(row)
        row.pin(to: self)
        update(value: value, maximumSeconds: maximumSeconds)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(value: Double, maximumSeconds: Double) {
        let options = TimeRangeSelect.presets.filter { $0.seconds <= maximumSeconds }
        let nearest = options.min { abs($0.seconds - value) < abs($1.seconds - value) }?.seconds ?? 3600
        popup.setItems(options.map { (value: String(Int($0.seconds)), title: $0.title) }, selected: String(Int(nearest)))
    }

    /// 把保存的值规范到可选范围内。
    static func clamp(_ value: Double, maximumSeconds: Double) -> Double {
        let options = presets.filter { $0.seconds <= maximumSeconds }
        return options.min { abs($0.seconds - value) < abs($1.seconds - value) }?.seconds ?? 3600
    }
}
