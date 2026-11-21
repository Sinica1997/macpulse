// 进程列表：基于 NSTableView，只为可见的几行创建视图。
// 列出全部进程也不会像原网页那样在页面里保留上千个节点。

import AppKit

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
    private var keys: [String] = []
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
            item.headerCell.alignment = .right
            table.addTableColumn(item)
        }
        if showsKill {
            let action = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("act"))
            action.title = "操作"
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
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var count: Int { rows.count }

    /// 更新内容。行的身份和顺序没变时只刷新已创建的单元格的文字
    /// （包括为滚动预先创建、暂时看不见的行：它们滚入时不会再被要求填充）。
    func setRows(_ newRows: [ProcessRow]) {
        let newKeys = newRows.map(\.key)
        let sameOrder = newKeys == keys
        rows = newRows
        keys = newKeys
        let height = min(maximumHeight, contentHeight)
        if abs(heightConstraint.constant - height) > 0.5 { heightConstraint.constant = height }
        // 不需要滚动时去掉滚动条（原因见 FileTableView.updateHeight）
        let needsScroller = contentHeight > maximumHeight + 0.5
        if scroll.hasVerticalScroller != needsScroller { scroll.hasVerticalScroller = needsScroller }
        if sameOrder {
            table.enumerateAvailableRowViews { [weak self] rowView, row in
                guard let self = self, row >= 0, row < self.rows.count else { return }
                for column in 0..<rowView.numberOfColumns {
                    if let cell = rowView.view(atColumn: column) as? NSView { self.configure(cell, column: column, row: self.rows[row]) }
                }
            }
        } else {
            let origin = scroll.contentView.bounds.origin
            table.reloadData()
            scroll.contentView.scroll(to: origin)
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

    private func configure(_ view: NSView, column: Int, row: ProcessRow) {
        if let cell = view as? NameCell {
            cell.configure(icon: AppIconCache.shared.icon(forApp: row.appPath), name: displayName(row), subtitle: subtitle(row),
                           tip: tip(row))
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
        private var shown = ""

        init() {
            super.init(frame: .zero)
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.constrain(width: 20, height: 20)
            let texts = VStack(spacing: 0)
            texts.add(name, fill: false).add(detail, fill: false)
            let row = HStack(spacing: 8)
            row.add(icon).add(texts)
            addSubview(row)
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
                row.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func configure(icon image: NSImage, name text: String, subtitle: String, tip: String) {
            let signature = text + "\n" + subtitle
            guard signature != shown else { return }
            shown = signature
            icon.image = image
            name.set(text)
            detail.set(subtitle)
            detail.isHidden = subtitle.isEmpty
            toolTip = tip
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
