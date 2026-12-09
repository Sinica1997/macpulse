// 文件列表：路径、大小、变化、AI 建议与操作按钮。
// 基于 NSTableView，只为可见的行创建视图；增长排行、大文件、存储感知和清理建议共用。

import AppKit

struct FileRow {
    let path: String
    var kb: Double
    var isFile: Bool
    /// 显示名称；默认取路径的最后一段。
    var name: String? = nil
    /// 名称下方的小字；默认显示所在目录。
    var detail: String? = nil
    /// 页面自定义的数值（增长量、增长率等），供列的取值闭包使用。
    var numbers: [String: Double] = [:]
    var texts: [String: String] = [:]
    var allowDelete = true
    var allowAI = true

    var bytes: Double { kb * 1024 }
    var displayName: String { name ?? ((path as NSString).lastPathComponent.isEmpty ? path : (path as NSString).lastPathComponent) }
}

/// 变化量的文字与颜色：增长偏红、减少偏绿，不足 1 MB 视为没有变化。
func formatDelta(bytes: Double?) -> (text: String, color: NSColor) {
    guard let bytes = bytes, abs(bytes) >= 1e6 else { return ("—", Theme.muted) }
    return ((bytes > 0 ? "▲ " : "▼ ") + formatBytesSigned(bytes), bytes > 0 ? Theme.upText : Theme.downText)
}

final class FileTableView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    struct Column {
        let key: String
        let title: String
        var width: CGFloat
        var alignment: NSTextAlignment = .right
        var sortable = true
        var text: (FileRow) -> String = { _ in "" }
        var color: ((FileRow) -> NSColor)? = nil
        var tip: ((FileRow) -> String?)? = nil
        /// 自定义视图（趋势线、占比条等）：`make` 创建一次，`update` 填入一行的数据。
        var make: (() -> NSView)? = nil
        var update: ((NSView, FileRow) -> Void)? = nil

        static func size(_ title: String = "大小", key: String = "size", width: CGFloat = 86) -> Column {
            Column(key: key, title: title, width: width, text: { formatBytes($0.bytes) })
        }
    }

    static let rowHeight: CGFloat = 40
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let empty = Label("", size: 13, color: Theme.muted, lines: 0)
    private let selectionColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("select"))
    private let selectionFooter = VStack(spacing: 0)
    private let selectAllBox = NSButton(checkboxWithTitle: "选择全部", target: nil, action: nil)
    private var batchDeleteButton: ActionButton!
    private var rows: [FileRow] = []
    private var keys: [String] = []
    private var selectedPaths = Set<String>()
    private var batchDeleting = false
    private let columns: [Column]
    private let showsAI: Bool
    private let showsActions: Bool
    private let allowsColumnCompression: Bool
    private let nameKey: String
    private var heightConstraint: NSLayoutConstraint?
    private var subscriptions: [Subscription] = []
    private var applyingSort = false
    private var expandedPath: String?
    private var expandedContent: NSView?
    private var expandedHeight: CGFloat = 0
    private var expandedRow: Int? {
        guard expandedContent != nil, let index = rows.firstIndex(where: { $0.path == expandedPath }) else { return nil }
        return index + 1
    }

    private func itemIndex(at tableRow: Int) -> Int? {
        if tableRow == expandedRow { return nil }
        let index = tableRow - (expandedRow.map { tableRow > $0 ? 1 : 0 } ?? 0)
        return rows.indices.contains(index) ? index : nil
    }
    /// 记住列宽用的名字（默认是名称列的标题）；同名的表格共用一组宽度。
    private let widthsKey: String
    private var defaultWidths: [String: CGFloat] = [:]
    /// 用户想要的列宽（调过的或默认）；窗口变窄时临时收回，变宽后恢复到这个宽度。
    private var preferredWidths: [String: CGFloat] = [:]
    private var adjustingColumns = false
    static let nameMinimum: CGFloat = 160
    /// 用户调过列宽之后（数据列宽度变了）：页面里与表格列对齐的内容据此重新排版。
    var onColumnsResized: (() -> Void)?
    /// 取当前环境（扫描根目录、窗口等）；每次使用时读取，页面数据更新后无需重建表格。
    var context: () -> FileContext = { FileContext() }
    /// 点按一行（通常是跳到“存储感知”里的这个位置）。
    var onOpen: ((FileRow) -> Void)?
    /// 双击行时执行的操作，与单击导航独立。
    var onDoubleOpen: ((FileRow) -> Void)?
    var onSort: ((_ key: String, _ ascending: Bool) -> Void)?
    /// 行内“AI 建议”：首次点击后台分析，已有结果时打开详情。
    var onAnalyze: ((FileRow) -> Void)?
    var onToast: ((String) -> Void)?
    var storageWording = false
    var emptyText = "" { didSet { empty.set(emptyText) } }
    /// 设了上限时按内容收缩、超出后在表内滚动；不设时由外部约束决定高度（填满页面）。
    var maximumHeight: CGFloat? {
        didSet { updateHeight() }
    }

    init(nameTitle: String = "名称", nameKey: String = "name", columns: [Column], showsAI: Bool = true, showsActions: Bool = true,
         maximumHeight: CGFloat? = nil, widthsKey: String? = nil, sortsAI: Bool = false, allowsColumnCompression: Bool = false) {
        self.columns = columns
        self.showsAI = showsAI
        self.showsActions = showsActions
        self.allowsColumnCompression = allowsColumnCompression
        self.nameKey = nameKey
        self.maximumHeight = maximumHeight
        self.widthsKey = widthsKey ?? nameTitle
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        if showsActions {
            selectionColumn.title = ""
            selectionColumn.width = 30
            selectionColumn.minWidth = 30
            selectionColumn.maxWidth = 30
            selectionColumn.resizingMask = []
            selectionColumn.isHidden = true
            table.addTableColumn(selectionColumn)
        }
        let name = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        name.title = nameTitle
        name.minWidth = allowsColumnCompression ? 128 : FileTableView.nameMinimum
        name.maxWidth = 10_000
        // 名称列填满剩下的宽度；拖动它右边的分隔线等于在名称和下一列之间挪动边界
        name.resizingMask = .userResizingMask
        name.sortDescriptorPrototype = NSSortDescriptor(key: nameKey, ascending: true)
        table.addTableColumn(name)
        let saved = FileTableView.savedWidths(self.widthsKey)
        for column in columns {
            let item = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c:" + column.key))
            item.title = column.title
            // 可以左右拖动调节：最窄约为默认的一半，最宽为默认的 3 倍；调过的宽度会记住
            item.minWidth = min(column.width, max(44, (column.width * 0.5).rounded()))
            item.maxWidth = max(column.width * 3, 240)
            item.width = min(item.maxWidth, max(item.minWidth, saved[column.key] ?? column.width))
            item.resizingMask = .userResizingMask
            item.headerCell.alignment = column.alignment
            if column.sortable { item.sortDescriptorPrototype = NSSortDescriptor(key: column.key, ascending: false) }
            table.addTableColumn(item)
            defaultWidths[column.key] = column.width
            preferredWidths[column.key] = item.width
        }
        if showsAI {
            let item = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ai"))
            item.title = "AI 建议"
            item.width = 92; item.minWidth = 92; item.maxWidth = 92
            item.resizingMask = []
            if sortsAI { item.sortDescriptorPrototype = NSSortDescriptor(key: "ai", ascending: true) }
            table.addTableColumn(item)
        }
        if showsActions {
            let item = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("act"))
            item.title = ""
            let width: CGFloat = showsAI ? 108 : 84
            item.width = width; item.minWidth = width; item.maxWidth = width
            item.resizingMask = []
            table.addTableColumn(item)
        }
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        table.rowHeight = FileTableView.rowHeight
        table.intercellSpacing = NSSize(width: 10, height: 0)
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        table.gridStyleMask = [.solidHorizontalGridLineMask]
        table.gridColor = Theme.grid
        table.selectionHighlightStyle = .none
        // 列宽由 fillWidth 统一管理（名称列补齐剩余宽度）：表格自带的“只调第一列”会挡住拖动其他列
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsColumnReordering = false
        table.allowsColumnResizing = true
        table.style = .plain
        table.headerView = NSTableHeaderView(frame: NSRect(x: 0, y: 0, width: 0, height: 24))
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.setContentHuggingPriority(.init(1), for: .vertical)
        batchDeleteButton = ActionButton("移到废纸篓…", symbol: "trash", style: .destructive,
                                         tip: "经确认后批量处理所选项目") { [weak self] in self?.deleteSelected() }
        selectAllBox.target = self
        selectAllBox.action = #selector(selectAllClicked)
        selectAllBox.allowsMixedState = true
        selectAllBox.font = Theme.digits(12)
        selectAllBox.toolTip = "选择或取消当前列表中可删除的项目"
        selectAllBox.setAccessibilityLabel("选择全部可删除项目")
        let selectionControls = HStack(spacing: 10, insets: NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10))
        selectionControls.add(selectAllBox).addSpacer(minimum: 8).add(batchDeleteButton)
        selectionFooter.add(Divider()).add(selectionControls)
        selectionFooter.isHidden = true
        let content = VStack(spacing: 0)
        content.add(scroll).add(selectionFooter)
        addSubview(content)
        content.pin(to: self)
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(visibleWidthChanged),
                                               name: NSView.frameDidChangeNotification, object: scroll.contentView)
        empty.alignment = .center
        empty.isHidden = true
        addSubview(empty)
        NSLayoutConstraint.activate([
            empty.centerXAnchor.constraint(equalTo: centerXAnchor), empty.topAnchor.constraint(equalTo: topAnchor, constant: 54),
            empty.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
        ])
        subscriptions.append(AIAdvisor.shared.changed.add { [weak self] in self?.refreshVisible() })
        subscriptions.append(DeletedRegistry.shared.changed.add { [weak self] _ in
            self?.updateSelectionUI()
            self?.refreshVisible()
        })
        subscriptions.append(TrashActions.changed.add { [weak self] _ in self?.updateSelectionUI() })
        updateHeight()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var count: Int { rows.count }
    var currentRows: [FileRow] { rows }

    /// 在指定项目下一行展开跨列内容，数据行和排序仍使用原来的文件列表。
    func setExpandedContent(_ content: NSView?, after path: String? = nil) {
        guard expandedContent !== content || expandedPath != path else {
            needsLayout = true
            return
        }
        expandedContent?.removeFromSuperview()
        expandedContent = content
        expandedPath = path
        expandedHeight = content.map { ceil($0.fittingSize.height) + 16 } ?? 0
        table.reloadData()
        updateHeight()
        needsLayout = true
    }

    /// 展开项可能原先在列表的滚动范围之外，先把它的应用行带回可见范围。
    func revealExpandedContent() -> NSRect? {
        guard let row = expandedRow else { return nil }
        scrollToTop()
        var target = table.rect(ofRow: row - 1).union(table.rect(ofRow: row))
        if row == 1, let header = table.headerView {
            target = target.union(table.convert(header.bounds, from: header))
        }
        return convert(target, from: table)
    }

    override func layout() {
        super.layout()
        guard let row = expandedRow, let content = expandedContent else { return }
        content.layoutSubtreeIfNeeded()
        let wanted = ceil(content.fittingSize.height) + 16
        if abs(expandedHeight - wanted) > 0.5 {
            expandedHeight = wanted
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                table.noteHeightOfRows(withIndexesChanged: IndexSet(integer: row))
            }
            updateHeight()
        }
    }

    /// 当前排序（让表头显示箭头）。
    func setSort(key: String, ascending: Bool) {
        applyingSort = true
        table.sortDescriptors = [NSSortDescriptor(key: key, ascending: ascending)]
        applyingSort = false
    }

    func setRows(_ newRows: [FileRow]) {
        let newKeys = newRows.map(\.path)
        let same = newKeys == keys
        rows = newRows
        keys = newKeys
        updateSelectionUI()
        empty.isHidden = !rows.isEmpty || emptyText.isEmpty
        // 没有内容时表格仍会在空白处画分隔线，会从“暂无内容”的说明文字中间穿过去
        let grid: NSTableView.GridLineStyle = rows.isEmpty ? [] : [.solidHorizontalGridLineMask]
        if table.gridStyleMask != grid { table.gridStyleMask = grid }
        updateHeight()
        if same { refreshVisible() } else {
            table.reloadData()
            scrollToTop()
        }
    }

    /// 回到列表顶部。表头浮在内容上方，顶部并不是 (0, 0)：滚到 (0, 0) 第一行会被表头盖住一截。
    private func scrollToTop() {
        let clip = scroll.contentView
        guard clip.bounds.height > 1 else { return }            // 还没有排版：首次排版时自然落在顶部
        let top = clip.constrainBoundsRect(NSRect(x: 0, y: -1e7, width: clip.bounds.width, height: clip.bounds.height)).origin
        if clip.bounds.origin != top {
            clip.scroll(to: top)
            scroll.reflectScrolledClipView(clip)
        }
    }

    /// 表格是否需要在自己的范围内滚动（内容超出了高度上限，或由外部决定高度）。
    private var scrollsItself: Bool {
        if expandedRow != nil { return false }
        guard let maximum = maximumHeight else { return true }
        return tableContentHeight > maximum + 0.5
    }

    private var tableContentHeight: CGFloat {
        24 + CGFloat(max(1, rows.count)) * FileTableView.rowHeight + 2 + (expandedRow == nil ? 0 : expandedHeight) + (rows.isEmpty && !emptyText.isEmpty ? 60 : 0)
    }

    private var selectionFooterHeight: CGFloat { selectionFooter.isHidden ? 0 : 43 }
    private var contentHeight: CGFloat { tableContentHeight + selectionFooterHeight }

    /// 表格随内容展开、不需要自己滚动时，内部的滚动视图仍会吃掉滚轮事件，指针停在表格上页面就滚不动。
    /// 分发滚轮事件时让本视图成为命中的视图，事件便沿响应链交给页面的滚动视图；点击等其他事件照常落到表格里。
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if hit != nil, !scrollsItself, NSApp.currentEvent?.type == .scrollWheel { return self }
        return hit
    }

    private func updateHeight() {
        guard let maximum = maximumHeight else {
            heightConstraint?.isActive = false
            heightConstraint = nil
            return
        }
        // 详情展开后由整页滚动，避免表头浮层盖住应用行或嵌套的详情内容。
        let limit = expandedRow == nil ? maximum : tableContentHeight
        let wanted = min(limit, tableContentHeight) + selectionFooterHeight
        // 不滚动时去掉滚动条。不只是为了好看：macOS 26 上带表头又带滚动条的滚动视图会在表头下垫一层模糊背景，
        // 它整个落在可见范围之外时，离屏渲染会把同一张卡片里的文字画丢。
        let needsScroller = tableContentHeight > limit + 0.5
        if scroll.hasVerticalScroller != needsScroller { scroll.hasVerticalScroller = needsScroller }
        if let constraint = heightConstraint {
            if abs(constraint.constant - wanted) > 0.5 { constraint.constant = wanted }
        } else {
            heightConstraint = heightAnchor.constraint(equalToConstant: wanted)
            heightConstraint?.isActive = true
        }
    }

    /// 重新填充已经创建的单元格（AI 结果、删除状态变化时）。
    /// 不只是看得见的行：表格会为滚动预先创建可见范围之外的一些行，它们滚入时不会再被要求填充，漏掉就会显示旧内容。
    func refreshVisible() {
        table.enumerateAvailableRowViews { [weak self] rowView, row in
            guard let self = self, let index = self.itemIndex(at: row) else { return }
            for column in 0..<rowView.numberOfColumns {
                if let cell = rowView.view(atColumn: column) as? NSView { self.configure(cell, row: self.rows[index]) }
            }
        }
    }

    // MARK: 表格

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count + (expandedRow == nil ? 0 : 1) }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        row == expandedRow ? expandedHeight : FileTableView.rowHeight
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard row == expandedRow, let content = expandedContent else { return nil }
        let view = NSTableRowView()
        content.removeFromSuperview()
        view.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            content.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
        ])
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let identifier = tableColumn?.identifier, let index = itemIndex(at: row) else { return nil }
        var view = tableView.makeView(withIdentifier: identifier, owner: self)
        if view == nil {
            switch identifier.rawValue {
            case "select": view = SelectionCell(owner: self)
            case "name": view = FileNameCell()
            case "ai":
                let chip = VerdictChip()
                chip.storageWording = storageWording
                view = chip
            case "act": view = ActionCell(owner: self, showsAI: showsAI)
            default:
                let key = String(identifier.rawValue.dropFirst(2))
                if let column = columns.first(where: { $0.key == key }), let make = column.make { view = CustomCell(key: key, content: make()) }
                else { view = ValueCell(key: key, alignment: columns.first { $0.key == key }?.alignment ?? .right) }
            }
            view?.identifier = identifier
        }
        if let view = view { configure(view, row: rows[index]) }
        return view
    }

    private func configure(_ view: NSView, row: FileRow) {
        let context = self.context()
        let gone = context.gone(row.path)
        if let cell = view as? SelectionCell {
            let blocked = row.allowDelete ? context.blockedReason(row.path) : nil
            cell.configure(row, selected: selectedPaths.contains(row.path), gone: gone != nil,
                           blocked: blocked, busy: batchDeleting || TrashActions.busy)
        } else if let cell = view as? FileNameCell {
            cell.configure(row, gone: gone != nil)
        } else if let cell = view as? ValueCell {
            guard let column = columns.first(where: { $0.key == cell.key }) else { return }
            cell.label.set(column.text(row), color: column.color?(row) ?? Theme.ink)
            cell.label.toolTip = column.tip?(row)
            cell.alphaValue = gone != nil ? 0.45 : 1
        } else if let cell = view as? CustomCell {
            columns.first { $0.key == cell.key }?.update?(cell.content, row)
            cell.alphaValue = gone != nil ? 0.45 : 1
        } else if let chip = view as? VerdictChip {
            chip.show(row.allowAI && gone == nil ? context.advisor.state(of: row.path) : .none)
            chip.onOpen = row.allowAI && gone == nil ? { [weak self] in self?.analyze(row) } : nil
        } else if let cell = view as? ActionCell {
            cell.configure(row, gone: gone, blocked: row.allowDelete ? context.blockedReason(row.path) : nil)
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if let index = itemIndex(at: row) { onOpen?(rows[index]) }
        return false
    }

    @objc private func doubleClicked(_ sender: NSTableView) {
        guard let index = itemIndex(at: sender.clickedRow), context().gone(rows[index].path) == nil else { return }
        onDoubleOpen?(rows[index])
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !applyingSort, let descriptor = tableView.sortDescriptors.first, let key = descriptor.key else { return }
        onSort?(key, descriptor.ascending)
    }

    // MARK: 列宽

    private var dataColumns: [NSTableColumn] { table.tableColumns.filter { $0.identifier.rawValue.hasPrefix("c:") } }

    /// 用户拖动列的分隔线。只处理被拖动的那一列（拖动期间表格自动调整别的列也会发这个通知）。
    func tableViewColumnDidResize(_ notification: Notification) {
        guard !adjustingColumns, let header = table.headerView, header.resizedColumn >= 0,
              let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn,
              table.tableColumns.firstIndex(of: column) == header.resizedColumn else { return }
        adjustingColumns = true
        defer { adjustingColumns = false }
        if column.identifier.rawValue == "name", let old = (notification.userInfo?["NSOldWidth"] as? NSNumber).map({ CGFloat($0.doubleValue) }) {
            // 名称列变宽，右边的列依次让出宽度；变窄，紧挨着的一列变宽
            var delta = column.width - old
            for next in dataColumns where abs(delta) >= 0.5 {
                let target = min(next.maxWidth, max(next.minWidth, next.width - delta))
                delta -= next.width - target
                next.width = target
            }
        }
        func rememberPreferred() {
            for column in dataColumns { preferredWidths[String(column.identifier.rawValue.dropFirst(2))] = column.width }
        }
        rememberPreferred()
        fillWidth()
        rememberPreferred()          // 名称列放不下时被拖动的列会被收回一点：记实际的宽度
        saveWidths()
        onColumnsResized?()
    }

    /// 名称列补齐剩下的宽度，表格不会超出可见范围。窗口变窄、名称列已到最小宽度时，
    /// 先把调宽过的列从右往左收回到默认宽度；允许压缩时继续收回到各列的最小宽度。
    private func fillWidth() {
        guard let name = table.tableColumns.first(where: { $0.identifier.rawValue == "name" }) else { return }
        let available = scroll.contentView.bounds.width
        guard available > 0 else { return }
        let spacing = table.intercellSpacing.width
        func others() -> CGFloat {
            table.tableColumns.filter { $0 !== name && !$0.isHidden }.reduce(spacing) { $0 + $1.width + spacing }
        }
        var target = available - others()
        var shrank = false
        if target < name.minWidth {
            var deficit = name.minWidth - target
            for column in dataColumns.reversed() where deficit > 0 {
                let floor = allowsColumnCompression ? column.minWidth : max(column.minWidth, defaultWidths[String(column.identifier.rawValue.dropFirst(2))] ?? column.width)
                let cut = min(deficit, max(0, column.width - floor))
                if cut > 0 { column.width -= cut; deficit -= cut; shrank = true }
            }
            target = available - others()
        }
        target = max(name.minWidth, target)
        // 空间又够了：把之前因窗口变窄而收回的列恢复到用户调过的宽度
        if !shrank, target > name.minWidth {
            var surplus = target - name.minWidth
            for column in dataColumns where surplus > 0.5 {
                let key = String(column.identifier.rawValue.dropFirst(2))
                guard let preferred = preferredWidths[key], column.width < preferred - 0.5 else { continue }
                let grow = min(surplus, preferred - column.width)
                column.width += grow
                surplus -= grow
                shrank = true          // 列宽变了，同样需要通知页面
            }
            target = max(name.minWidth, available - others())
        }
        if abs(name.width - target) > 0.5 { name.width = target }
        // 收回列宽发生在排版过程中：通知页面放到下一轮，避免在排版中途改动别的视图
        if shrank { DispatchQueue.main.async { [weak self] in self?.onColumnsResized?() } }
    }

    /// 表格可见宽度变了（窗口缩放、侧栏开合）。
    @objc private func visibleWidthChanged() {
        guard !adjustingColumns else { return }
        adjustingColumns = true
        fillWidth()
        adjustingColumns = false
        // 第一次得到实际宽度：页面里对齐表格列的内容此前只能按默认列宽排
        if !fitted, scroll.contentView.bounds.width > 0 {
            fitted = true
            DispatchQueue.main.async { [weak self] in self?.onColumnsResized?() }
        }
    }
    private var fitted = false

    private static let widthsDefaultsKey = "mp-file-column-widths"

    private static func savedWidths(_ key: String) -> [String: CGFloat] {
        let all = UserDefaults.standard.dictionary(forKey: widthsDefaultsKey) as? [String: [String: Double]] ?? [:]
        return (all[key] ?? [:]).mapValues { CGFloat($0) }
    }

    /// 只记与默认不同的列；调回默认宽度的列不再记录。
    private func saveWidths() {
        var all = UserDefaults.standard.dictionary(forKey: FileTableView.widthsDefaultsKey) as? [String: [String: Double]] ?? [:]
        var mine = all[widthsKey] ?? [:]
        for column in dataColumns {
            let key = String(column.identifier.rawValue.dropFirst(2))
            if let base = defaultWidths[key], abs(column.width - base) < 1 { mine[key] = nil } else { mine[key] = Double(column.width.rounded()) }
        }
        all[widthsKey] = mine.isEmpty ? nil : mine
        UserDefaults.standard.set(all, forKey: FileTableView.widthsDefaultsKey)
    }

    /// 某一数据列当前的宽度（不含列间距）。
    func width(of key: String) -> CGFloat? {
        let index = table.column(withIdentifier: NSUserInterfaceItemIdentifier("c:" + key))
        return index >= 0 ? table.tableColumns[index].width : nil
    }

    /// 某一数据列右侧各列（含 AI 建议和操作）实际占用的宽度：表格下方的补充行据此与列对齐。
    func trailingWidth(after key: String) -> CGFloat? {
        let index = table.column(withIdentifier: NSUserInterfaceItemIdentifier("c:" + key))
        guard index >= 0, table.bounds.width > 0 else { return nil }
        return table.bounds.width - table.rect(ofColumn: index).maxX + table.intercellSpacing.width / 2
    }

    // MARK: 操作

    private var visibleSelectionRows: [FileRow] {
        let context = self.context()
        return rows.filter { $0.allowDelete && context.gone($0.path) == nil }
    }

    private var selectableRows: [FileRow] {
        let context = self.context()
        return visibleSelectionRows.filter { context.blockedReason($0.path) == nil }
    }

    private func updateSelectionUI() {
        guard batchDeleteButton != nil else { return }
        let visible = visibleSelectionRows
        let selectable = selectableRows
        let allowed = Set(selectable.map(\.path))
        selectedPaths.formIntersection(allowed)
        let show = showsActions && !visible.isEmpty
        let changedVisibility = selectionColumn.isHidden == show
        selectionColumn.isHidden = !show
        selectionFooter.isHidden = !show

        let selected = selectable.filter { selectedPaths.contains($0.path) }
        selectAllBox.state = selected.isEmpty ? .off : selected.count == selectable.count ? .on : .mixed
        selectAllBox.isEnabled = !selectable.isEmpty && !batchDeleting && !TrashActions.busy
        let bytes = selected.reduce(0) { $0 + max(0, $1.bytes) }
        let title = selected.isEmpty ? "选择全部" : "已选 \(selected.count) 项 · \(formatBytes(bytes))"
        if selectAllBox.title != title { selectAllBox.title = title }

        let inTrash = selected.filter { TrashActions.contains($0.path) }.count
        batchDeleteButton.title = inTrash == 0 ? "移到废纸篓…"
            : inTrash == selected.count ? "永久删除…" : "删除所选项目…"
        batchDeleteButton.isEnabled = !selected.isEmpty && !batchDeleting && !TrashActions.busy
        if changedVisibility {
            table.reloadData()
            updateHeight()
            DispatchQueue.main.async { [weak self] in self?.visibleWidthChanged() }
        } else {
            updateHeight()
        }
    }

    fileprivate func setSelected(_ selected: Bool, for row: FileRow) {
        guard selectableRows.contains(where: { $0.path == row.path }), !batchDeleting else { return }
        if selected { selectedPaths.insert(row.path) } else { selectedPaths.remove(row.path) }
        updateSelectionUI()
        refreshVisible()
    }

    @objc private func selectAllClicked() {
        guard !batchDeleting else { return }
        let paths = Set(selectableRows.map(\.path))
        if selectAllBox.state == .on { selectedPaths.formUnion(paths) } else { selectedPaths.subtract(paths) }
        updateSelectionUI()
        refreshVisible()
    }

    private func deleteSelected() {
        let selected = selectableRows.filter { selectedPaths.contains($0.path) }
        guard !selected.isEmpty, !batchDeleting else { return }
        batchDeleting = true
        updateSelectionUI()
        refreshVisible()
        let context = self.context()
        let items = selected.map { FileActions.BatchItem(path: $0.path, bytes: $0.bytes, name: $0.displayName) }
        FileActions.requestDeleteBatch(items, in: context.window, roots: context.roots, extraProtected: context.protectedOwn,
                                       source: context.source) { [weak self] result in
            guard let self else { return }
            self.batchDeleting = false
            self.selectedPaths.subtract(result.completed)
            self.updateSelectionUI()
            self.refreshVisible()
            let parts = [result.moved.isEmpty ? nil : "\(result.moved.count) 项已移到废纸篓",
                         result.deleted.isEmpty ? nil : "\(result.deleted.count) 项已永久删除",
                         result.missing.isEmpty ? nil : "\(result.missing.count) 项已不存在"].compactMap { $0 }
            if !parts.isEmpty { self.say(parts.joined(separator: "，"), seconds: 4) }
        }
    }

    fileprivate func analyze(_ row: FileRow) {
        if let custom = onAnalyze { custom(row); return }
        AIAdviceSheet.present(path: row.path, kb: row.kb, context: context())
    }

    fileprivate func reveal(_ row: FileRow) { FileActions.reveal(row.path) }

    fileprivate func copy(_ row: FileRow) {
        FileActions.copyPath(row.path)
        say("已复制路径：" + displayPath(row.path))
    }

    fileprivate func delete(_ row: FileRow) {
        let context = self.context()
        if let reason = context.blockedReason(row.path) { say("不能删除：" + reason, seconds: 6); return }
        context.delete(row.path, kb: row.kb) { [weak self] mode in
            guard let mode = mode else { return }
            let size = row.kb > 0 ? "（" + formatBytes(row.bytes) + "）" : ""
            self?.say(mode == "trash" ? "已移到废纸篓：\(row.displayName)\(size)" : mode == "deleted" ? "已永久删除：\(row.displayName)\(size)"
                      : mode == "emptied" ? "废纸篓已清空" : "「\(row.displayName)」已不存在", seconds: 4)
        }
    }

    private func say(_ text: String, seconds: TimeInterval = 1.8) {
        if let custom = onToast { custom(text) } else { ToastView.show(text, in: window?.contentView, seconds: seconds) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let index = itemIndex(at: table.clickedRow) else { return }
        let row = rows[index]
        let context = self.context()
        if context.gone(row.path) != nil { return }
        func add(_ title: String, _ action: Selector) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = index
        }
        if showsAI && row.allowAI { add("AI 建议", #selector(menuAnalyze(_:))) }
        add("在 Finder 中显示", #selector(menuReveal(_:)))
        add("复制路径", #selector(menuCopy(_:)))
        if row.allowDelete && context.blockedReason(row.path) == nil {
            menu.addItem(.separator())
            add(row.path == TrashActions.store.root.path ? "清空废纸篓…" : TrashActions.contains(row.path) ? "永久删除…" : "删除…", #selector(menuDelete(_:)))
        }
    }

    private func row(of item: NSMenuItem) -> FileRow? {
        guard let index = item.representedObject as? Int, index < rows.count else { return nil }
        return rows[index]
    }

    @objc private func menuAnalyze(_ item: NSMenuItem) { if let row = row(of: item) { analyze(row) } }
    @objc private func menuReveal(_ item: NSMenuItem) { if let row = row(of: item) { reveal(row) } }
    @objc private func menuCopy(_ item: NSMenuItem) { if let row = row(of: item) { copy(row) } }
    @objc private func menuDelete(_ item: NSMenuItem) { if let row = row(of: item) { delete(row) } }

    // MARK: 单元格

    private final class SelectionCell: NSView {
        private weak var owner: FileTableView?
        private var row: FileRow?
        private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)

        init(owner: FileTableView) {
            self.owner = owner
            super.init(frame: .zero)
            checkbox.target = self
            checkbox.action = #selector(toggle)
            checkbox.translatesAutoresizingMaskIntoConstraints = false
            addSubview(checkbox)
            NSLayoutConstraint.activate([
                checkbox.centerXAnchor.constraint(equalTo: centerXAnchor), checkbox.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func configure(_ row: FileRow, selected: Bool, gone: Bool, blocked: String?, busy: Bool) {
            self.row = row
            checkbox.isHidden = !row.allowDelete || gone
            checkbox.state = selected ? .on : .off
            checkbox.isEnabled = row.allowDelete && !gone && blocked == nil && !busy
            checkbox.toolTip = blocked.map { "不能选择：" + $0 }
            checkbox.setAccessibilityLabel("选择 " + displayPath(row.path))
        }

        @objc private func toggle() {
            if let row { owner?.setSelected(checkbox.state == .on, for: row) }
        }
    }

    private final class ValueCell: NSView {
        let key: String
        let label = Label("", size: 12.5, digits: true)

        init(key: String, alignment: NSTextAlignment) {
            self.key = key
            super.init(frame: .zero)
            label.alignment = alignment
            addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor), label.trailingAnchor.constraint(equalTo: trailingAnchor),
                label.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }

    private final class CustomCell: NSView {
        let key: String
        let content: NSView

        init(key: String, content: NSView) {
            self.key = key
            self.content = content
            super.init(frame: .zero)
            content.translatesAutoresizingMaskIntoConstraints = false
            addSubview(content)
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
                content.centerYAnchor.constraint(equalTo: centerYAnchor), content.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }

    private final class ActionCell: NSView {
        private weak var owner: FileTableView?
        private var row: FileRow?
        private let buttons = HStack(spacing: 2)
        private let goneLabel = Label("", size: 11.5, color: Theme.muted)
        private var analyzeButton: ActionButton?
        private var deleteButton: ActionButton!
        private var blocked: String?
        private var trashPath: String?

        init(owner: FileTableView, showsAI: Bool) {
            self.owner = owner
            super.init(frame: .zero)
            if showsAI {
                let button = ActionButton("", symbol: "sparkles", style: .icon, tip: "AI 建议：分析这一项能否删除") { [weak self] in
                    if let row = self?.row { self?.owner?.analyze(row) }
                }
                analyzeButton = button
                buttons.add(button)
            }
            buttons.add(ActionButton("", symbol: "arrow.up.forward.square", style: .icon, tip: "在 Finder 中显示") { [weak self] in
                if let row = self?.row { self?.owner?.reveal(row) }
            })
            buttons.add(ActionButton("", symbol: "doc.on.doc", style: .icon, tip: "复制路径") { [weak self] in
                if let row = self?.row { self?.owner?.copy(row) }
            })
            deleteButton = ActionButton("", symbol: "trash", style: .icon, tip: "删除…（默认移到废纸篓）") { [weak self] in
                if let row = self?.row { self?.owner?.delete(row) }
            }
            buttons.add(deleteButton)
            for case let button as NSButton in buttons.arrangedSubviews { button.constrain(width: 22, height: 22) }
            addSubview(buttons)
            addSubview(goneLabel)
            NSLayoutConstraint.activate([
                buttons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2), buttons.centerYAnchor.constraint(equalTo: centerYAnchor),
                goneLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2), goneLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                goneLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func configure(_ row: FileRow, gone: DeletedRegistry.Entry?, blocked: String?) {
            self.row = row
            buttons.isHidden = gone != nil
            goneLabel.isHidden = gone == nil
            if let gone = gone { goneLabel.set(gone.label) }
            analyzeButton?.isHidden = !row.allowAI
            deleteButton.isHidden = !row.allowDelete
            let trash = TrashActions.contains(row.path) ? row.path : nil
            guard blocked != self.blocked || trash != trashPath || deleteButton.image == nil else { return }
            self.blocked = blocked
            trashPath = trash
            deleteButton.image = .symbol(blocked == nil ? "trash" : "lock", size: 13)
            deleteButton.contentTintColor = blocked == nil ? Theme.critical : Theme.muted
            deleteButton.toolTip = blocked.map { "不能删除：" + $0 }
                ?? (row.path == TrashActions.store.root.path ? "清空废纸篓…" : trash != nil ? "永久删除…" : "删除…（默认移到废纸篓）")
        }
    }
}

/// 文件和文件夹的名称行：存储感知、自身存储详情共用图标、字形、路径与尺寸。
final class FileNameCell: NSView {
    private let icon = NSImageView()
    private let name = Label("", size: 13)
    private let detail = Label("", size: 11, color: Theme.muted)
    private var shown = ""

    init() {
        super.init(frame: .zero)
        icon.constrain(width: 18, height: 18)
        detail.lineBreakMode = .byTruncatingHead
        let texts = VStack(spacing: 1)
        texts.add(name, fill: false).add(detail, fill: false)
        let row = HStack(spacing: 9)
        row.add(icon).add(texts)
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ row: FileRow, gone: Bool) {
        let secondary = row.detail ?? displayPath((row.path as NSString).deletingLastPathComponent)
        let signature = "\(row.path)\n\(row.displayName)\n\(secondary)\n\(row.isFile)\n\(gone)"
        guard signature != shown else { return }
        shown = signature
        let isApp = (row.path as NSString).pathExtension.lowercased() == "app"
        AppIconCache.shared.load(into: icon, forApp: isApp ? row.path : nil)
        if !isApp { icon.image = .symbol(row.isFile ? "doc" : "folder.fill", size: 14) }
        icon.contentTintColor = isApp ? nil : row.isFile ? Theme.muted : Theme.accent
        name.set(row.displayName)
        detail.set(secondary)
        detail.isHidden = secondary.isEmpty
        toolTip = row.path
        alphaValue = gone ? 0.45 : 1
    }
}
