import AppKit

struct BrewListRow {
    let id: String
    let title: String
    let subtitle: String
    let version: String
}

/// 虚拟列表：软件目录较大时只创建可见行，刷新时按稳定标识保留选择。
final class BrewListView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let empty = Label("", size: 12, color: Theme.muted, lines: 0)
    private var rows: [BrewListRow] = []
    private var applying = false
    var onSelect: ((String?) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        let name = NSTableColumn(identifier: .init("name"))
        name.title = "软件包 / 软件源"; name.minWidth = 110
        let version = NSTableColumn(identifier: .init("version"))
        version.title = "版本"; version.width = 100; version.minWidth = 64; version.maxWidth = 120
        table.addTableColumn(name); table.addTableColumn(version)
        table.dataSource = self; table.delegate = self
        table.rowHeight = 50
        table.intercellSpacing = NSSize(width: 10, height: 0)
        table.style = .plain
        table.backgroundColor = .clear
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.allowsColumnReordering = false
        table.allowsEmptySelection = true
        table.setAccessibilityLabel("Homebrew 软件包和软件源")
        scroll.documentView = table
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll); scroll.pin(to: self)
        empty.alignment = .center
        addSubview(empty)
        NSLayoutConstraint.activate([
            empty.centerXAnchor.constraint(equalTo: centerXAnchor), empty.centerYAnchor.constraint(equalTo: centerYAnchor),
            empty.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(_ rows: [BrewListRow], selected: String?, placeholder: String) {
        applying = true
        self.rows = rows
        table.reloadData()
        if let index = rows.firstIndex(where: { $0.id == selected }) { table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) }
        else { table.deselectAll(nil) }
        empty.set(placeholder); empty.isHidden = !rows.isEmpty
        applying = false
    }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !applying else { return }
        onSelect?(rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].id : nil)
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let item = rows[row]
        if tableColumn?.identifier.rawValue == "version" {
            let label = Label(item.version, size: 11.5, color: Theme.ink2, digits: true)
            label.toolTip = item.version
            return label
        }
        let id = NSUserInterfaceItemIdentifier("brew-name")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? BrewNameCell ?? BrewNameCell()
        cell.identifier = id
        cell.title.set(item.title); cell.subtitle.set(item.subtitle)
        cell.toolTip = item.title + "\n" + item.subtitle
        return cell
    }
}

private final class BrewNameCell: NSTableCellView {
    let title = Label("", size: 12.5, weight: .medium)
    let subtitle = Label("", size: 10.5, color: Theme.muted)
    override init(frame: NSRect) {
        super.init(frame: frame)
        let stack = VStack(spacing: 3)
        stack.add(title).add(subtitle)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 可复制的详情和操作输出，不随每次状态刷新重建 NSTextView。
final class BrewTextView: NSScrollView {
    private let text = NSTextView()
    private let followsOutput: Bool
    init(monospaced: Bool = false, followsOutput: Bool = false) {
        self.followsOutput = followsOutput
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        drawsBackground = false
        hasVerticalScroller = true; autohidesScrollers = true
        text.isEditable = false; text.isSelectable = true
        text.drawsBackground = false
        text.font = monospaced ? .monospacedSystemFont(ofSize: 11, weight: .regular) : Theme.font(12)
        text.textColor = Theme.ink2
        text.textContainerInset = NSSize(width: 4, height: 6)
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.minSize = .zero; text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        documentView = text
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func set(_ value: String) {
        guard text.string != value else { return }
        let wasAtBottom = documentVisibleRect.maxY >= text.bounds.maxY - 24
        text.string = value
        if followsOutput && wasAtBottom { text.scrollToEndOfDocument(nil) }
    }
}
