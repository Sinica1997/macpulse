// 应用卸载页的界面构件：搜索框、分类筛选、空状态、可展开的说明，以及应用列表和关联文件列表。
// 两个列表都基于 NSTableView，只为可见的行创建视图。

import AppKit

/// 搜索框：每次输入都回调（列表随输入即时过滤）。
final class AppCleanerSearchField: NSSearchField, NSSearchFieldDelegate {
    var onChange: ((String) -> Void)?
    private var reported = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        font = Theme.font(13)
        delegate = self
        target = self
        action = #selector(changed)      // 点按清除按钮时只触发 action
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    convenience init(placeholder: String, label: String) {
        self.init(frame: .zero)
        placeholderString = placeholder
        setAccessibilityLabel(label)
    }

    func controlTextDidChange(_ notification: Notification) { changed() }

    @objc private func changed() {
        guard stringValue != reported else { return }
        reported = stringValue
        onChange?(stringValue)
    }

    /// 由页面写入（例如重新扫描后清空），不触发回调；内容相同时不打断正在进行的输入。
    func setText(_ text: String) {
        if stringValue != text { stringValue = text }
        reported = text
    }
}

/// 分类筛选：一排可点按的小标签，放不下时自动换行。
final class AppCleanerChips: NSView {
    private final class Chip: BoxView {
        let key: String
        private let label: Label
        var onClick: (() -> Void)?
        var isActive = false { didSet { if isActive != oldValue { refresh() } } }

        init(key: String, title: String) {
            self.key = key
            label = Label(title, size: 11.5, color: Theme.ink2)
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = true      // 位置由 AppCleanerChips 直接摆放
            radius = 6
            addSubview(label)
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                label.topAnchor.constraint(equalTo: topAnchor, constant: 4), label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            ])
            addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(clicked)))
            setAccessibilityRole(.button)
            setAccessibilityLabel(title)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        @objc private func clicked() { onClick?() }

        private func refresh() {
            fill = isActive ? Theme.highlight : nil
            label.textColor = isActive ? Theme.accent : Theme.ink2
            label.font = Theme.font(11.5, isActive ? .semibold : .regular)
            needsLayout = true
            superview?.needsLayout = true        // 加粗后宽度会变
        }
    }

    private var chips: [Chip] = []
    private var keys: [String] = []
    private var height: CGFloat = 0
    var onSelect: ((String) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel("文件分类")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: height) }

    func set(_ items: [(key: String, title: String)], selected: String) {
        if items.map(\.key) != keys {
            keys = items.map(\.key)
            chips.forEach { $0.removeFromSuperview() }
            chips = items.map { item in
                let chip = Chip(key: item.key, title: item.title)
                chip.onClick = { [weak self] in self?.onSelect?(item.key) }
                addSubview(chip)
                return chip
            }
            needsLayout = true
        }
        for chip in chips { chip.isActive = chip.key == selected }
    }

    override func layout() {
        super.layout()
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for chip in chips {
            let size = chip.fittingSize
            if x > 0 && x + size.width > bounds.width {
                x = 0
                y += rowHeight + 4
            }
            chip.frame = NSRect(x: x, y: y, width: size.width, height: size.height)
            x += size.width + 4
            rowHeight = max(rowHeight, size.height)
        }
        let wanted = chips.isEmpty ? 0 : y + rowHeight
        if abs(wanted - height) > 0.5 {
            height = wanted
            invalidateIntrinsicContentSize()
        }
    }
}

/// 居中的空状态：图标（或转圈）、标题、说明，以及可选的按钮。
final class AppCleanerEmptyView: NSView {
    private let spinner = NSProgressIndicator()
    private let icon = NSImageView()
    private let title = Label("", size: 17, weight: .semibold)
    private let detail = Label("", size: 12, color: Theme.muted, lines: 0)
    private var button: ActionButton!
    private var busy = false
    private var animates = true
    var onAction: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.isDisplayedWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        icon.contentTintColor = Theme.muted
        icon.translatesAutoresizingMaskIntoConstraints = false
        detail.alignment = .center
        detail.preferredMaxLayoutWidth = 300
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button = ActionButton("") { [weak self] in self?.onAction?() }
        let stack = VStack(spacing: 8, alignment: .centerX)
        stack.add(spinner, fill: false).add(icon, fill: false, spacingAfter: 14).add(title, fill: false).add(detail, fill: false, spacingAfter: 14)
        stack.add(button, fill: false)
        stack.setCustomSpacing(14, after: spinner)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24),
            detail.widthAnchor.constraint(lessThanOrEqualToConstant: 300),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// `symbol` 为 nil 时显示转圈（进行中）。`action` 是按钮文字，nil 时不显示按钮。
    func show(symbol: String?, title text: String, detail description: String, action: String? = nil, actionEnabled: Bool = true) {
        busy = symbol == nil
        spinner.isHidden = !busy
        icon.isHidden = busy
        if let symbol = symbol { icon.image = .symbol(symbol, size: 34, weight: .light) }
        title.set(text)
        detail.set(description)
        button.isHidden = action == nil
        if let action = action, button.title != action { button.title = action }
        button.isEnabled = actionEnabled
        updateAnimation()
    }

    /// 页面隐藏时停止转圈，不留下任何动画。
    func setAnimating(_ on: Bool) {
        animates = on
        updateAnimation()
    }

    private func updateAnimation() {
        if busy && animates && !isHidden { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    override var isHidden: Bool { didSet { updateAnimation() } }
}

/// 可展开的说明：标题按钮在页面里，展开后显示这个文字框（内容多时在框内滚动）。
final class AppCleanerNoteBox: BoxView {
    private let scroll = NSScrollView()
    private let text = NSTextView()
    private var heightConstraint: NSLayoutConstraint!
    private var shown = ""
    private let maximumHeight: CGFloat = 156

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = Theme.hover
        radius = 8
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 6, height: 8)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        scroll.documentView = text
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        scroll.pin(to: self)
        heightConstraint = heightAnchor.constraint(equalToConstant: 60)
        heightConstraint.priority = .init(490)      // 窗口很矮时先压缩说明框，不把窗口撑高
        heightConstraint.isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(_ paragraphs: [String]) {
        let joined = paragraphs.joined(separator: "\n")
        guard joined != shown else { return }
        shown = joined
        let style = NSMutableParagraphStyle()
        style.paragraphSpacing = 4
        style.lineSpacing = 1.5
        text.textStorage?.setAttributedString(NSAttributedString(string: joined, attributes: [
            .font: Theme.font(11.5), .foregroundColor: Theme.ink2, .paragraphStyle: style,
        ]))
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let container = text.textContainer, let manager = text.layoutManager else { return }
        manager.ensureLayout(for: container)
        let wanted = min(maximumHeight, ceil(manager.usedRect(for: container).height) + text.textContainerInset.height * 2)
        if abs(heightConstraint.constant - wanted) > 0.5 { heightConstraint.constant = wanted }
    }
}

/// 展开 / 收起说明的小按钮（文字前带一个箭头）。
final class AppCleanerDisclosureButton: NSButton {
    private var handler: (() -> Void)?
    private var color = Theme.muted
    private(set) var isOpen = false

    convenience init(color: NSColor, handler: @escaping () -> Void) {
        self.init(frame: .zero)
        self.color = color
        self.handler = handler
        isBordered = false
        imagePosition = .imageLeading
        contentTintColor = color
        target = self
        action = #selector(fire)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    func set(title text: String, open: Bool) {
        isOpen = open
        image = .symbol(open ? "chevron.down" : "chevron.right", size: 8, weight: .semibold)
        if attributedTitle.string != text {
            attributedTitle = NSAttributedString(string: text, attributes: [.foregroundColor: color, .font: Theme.font(11.5)])
        }
    }

    @objc private func fire() { handler?() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

// MARK: - 应用列表

/// 左侧的应用列表：按“我的应用 / 系统应用”分组，点按一个应用开始扫描。
final class AppCleanerAppList: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private enum Row {
        case group(title: String, count: Int)
        case app(InstalledApplication)
    }

    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let placeholder = Label("", size: 12, color: Theme.muted, lines: 0)
    private var rows: [Row] = []
    private var keys: [String] = []
    private var selectedPath = ""
    private var sizeText: (InstalledApplication) -> String = { _ in "" }
    var onSelect: ((InstalledApplication) -> Void)?
    /// 扫描、分析或清理进行中：列表变淡，点按无效。
    var isEnabled = true { didSet { if isEnabled != oldValue { table.alphaValue = isEnabled ? 1 : 0.65 } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("app"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self
        table.headerView = nil
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.intercellSpacing = .zero
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.style = .plain
        table.setAccessibilityLabel("已安装应用")
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        scroll.pin(to: self)
        placeholder.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.topAnchor.constraint(equalTo: topAnchor, constant: 18),
            placeholder.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            placeholder.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// `placeholder` 在列表为空时显示。行没有变化时只刷新可见的行，不打断滚动位置。
    func update(groups: [(title: String, apps: [InstalledApplication])], selectedPath: String, placeholder text: String,
                sizeText: @escaping (InstalledApplication) -> String) {
        var newRows: [Row] = [], newKeys: [String] = []
        for group in groups {
            newRows.append(.group(title: group.title, count: group.apps.count))
            newKeys.append("group:\(group.title):\(group.apps.count)")
            for app in group.apps {
                newRows.append(.app(app))
                newKeys.append(app.path)
            }
        }
        self.selectedPath = selectedPath
        self.sizeText = sizeText
        rows = newRows
        placeholder.set(text)
        placeholder.isHidden = !rows.isEmpty
        if newKeys == keys {
            refreshVisible()
        } else {
            keys = newKeys
            table.reloadData()
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    /// 重新填充已经创建的行，包括为滚动预先创建、暂时看不见的行（它们滚入时不会再被要求填充）。
    private func refreshVisible() {
        table.enumerateAvailableRowViews { [weak self] rowView, row in
            guard let self = self, row >= 0, row < self.rows.count, let view = rowView.view(atColumn: 0) as? NSView else { return }
            self.configure(view, self.rows[row])
        }
    }

    /// 把某个应用所在的行滚到可见位置（从别处跳转过来时，它可能在列表下方）。
    func reveal(_ path: String) {
        // 等这一轮布局完成后再滚动：列表上方的说明文字刚更新，列表的高度可能还会变
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let index = self.keys.firstIndex(of: path) else { return }
            self.table.scrollRowToVisible(index)
        }
    }

    private func configure(_ view: NSView, _ row: Row) {
        switch row {
        case .group(let title, let count): (view as? GroupRow)?.configure(title, count)
        case .app(let app): (view as? AppRow)?.configure(app, selected: app.path == selectedPath, size: sizeText(app))
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < rows.count, case .app = rows[row] else { return 32 }
        return 48
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count else { return nil }
        let isGroup: Bool
        if case .group = rows[row] { isGroup = true } else { isGroup = false }
        let identifier = NSUserInterfaceItemIdentifier(isGroup ? "group" : "app")
        let view = tableView.makeView(withIdentifier: identifier, owner: self) ?? (isGroup ? GroupRow() as NSView : AppRow())
        view.identifier = identifier
        configure(view, rows[row])
        return view
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if isEnabled, row < rows.count, case .app(let app) = rows[row] { onSelect?(app) }
        return false
    }

    private final class GroupRow: NSView {
        private let title = Label("", size: 11, weight: .semibold, color: Theme.muted)
        private let count = Pill("")

        init() {
            super.init(frame: .zero)
            count.label.font = Theme.digits(10, .medium)
            addSubview(title)
            addSubview(count)
            NSLayoutConstraint.activate([
                title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), title.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
                count.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8), count.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func configure(_ text: String, _ number: Int) {
            title.set(text)
            count.label.set("\(number)")
        }
    }

    private final class AppRow: NSView {
        private let box = BoxView(fill: nil, radius: 8)
        private let icon = NSImageView()
        private let name = Label("", size: 13, weight: .medium)
        private let detail = Label("", size: 11, color: Theme.muted)
        private let measure = Label("", size: 10.5, color: Theme.muted, digits: true)
        private let lock = NSImageView(image: .symbol("lock.fill", size: 10))
        private var shownPath = ""
        private var selected = false
        private var hovering = false

        init() {
            super.init(frame: .zero)
            icon.imageScaling = .scaleProportionallyUpOrDown
            lock.contentTintColor = Theme.muted
            lock.toolTip = "受保护应用"
            measure.setContentCompressionResistancePriority(.required, for: .horizontal)
            measure.setContentHuggingPriority(.required, for: .horizontal)
            addSubview(box)
            for view in [icon, name, detail, measure, lock] as [NSView] {
                view.translatesAutoresizingMaskIntoConstraints = false
                box.addSubview(view)
            }
            NSLayoutConstraint.activate([
                box.leadingAnchor.constraint(equalTo: leadingAnchor), box.trailingAnchor.constraint(equalTo: trailingAnchor),
                box.topAnchor.constraint(equalTo: topAnchor, constant: 1), box.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
                icon.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8), icon.centerYAnchor.constraint(equalTo: box.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 32), icon.heightAnchor.constraint(equalToConstant: 32),
                name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10), name.topAnchor.constraint(equalTo: box.topAnchor, constant: 7),
                name.trailingAnchor.constraint(lessThanOrEqualTo: measure.leadingAnchor, constant: -8),
                name.trailingAnchor.constraint(lessThanOrEqualTo: lock.leadingAnchor, constant: -6),
                detail.leadingAnchor.constraint(equalTo: name.leadingAnchor), detail.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 1),
                detail.trailingAnchor.constraint(lessThanOrEqualTo: measure.leadingAnchor, constant: -8),
                detail.trailingAnchor.constraint(lessThanOrEqualTo: lock.leadingAnchor, constant: -6),
                measure.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8), measure.centerYAnchor.constraint(equalTo: box.centerYAnchor),
                lock.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -9), lock.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            ])
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func configure(_ app: InstalledApplication, selected: Bool, size: String) {
            if app.path != shownPath {
                shownPath = app.path
                // 图标只在这一行第一次显示时读取，并由 AppIconCache 缩成小图保存
                AppIconCache.shared.load(into: icon, forApp: app.path, size: 32)
                hovering = false
                toolTip = app.path
            }
            name.set(app.title)
            detail.set(app.subtitle)
            measure.set(size)
            lock.isHidden = !size.isEmpty || !app.isProtected
            self.selected = selected
            refresh()
        }

        override func mouseEntered(with event: NSEvent) { hovering = true; refresh() }
        override func mouseExited(with event: NSEvent) { hovering = false; refresh() }

        private func refresh() {
            let wanted = selected ? Theme.highlight : hovering ? Theme.hover : nil
            if box.fill != wanted { box.fill = wanted }
        }
    }
}

// MARK: - 关联文件列表

/// 文件列表各列的位置（表头和每一行共用）。
private enum FileListMetrics {
    static let rowHeight: CGFloat = 52
    /// 名称文字的起点：勾选框和图标之后。
    static let textLeading: CGFloat = 74
    static let kindWidth: CGFloat = 76
    static let sizeWidth: CGFloat = 90
    static let statusWidth: CGFloat = 106
    static let chevronWidth: CGFloat = 12
    static let columnSpacing: CGFloat = 10
    static let trailing: CGFloat = 10
    /// 列表较窄时依次省去“分类”和“状态”两列（展开后仍能看到）。
    static let kindMinimumWidth: CGFloat = 500
    static let statusMinimumWidth: CGFloat = 390
    static let detailLeading: CGFloat = 46
    static let detailPadding: CGFloat = 12
    /// 展开卡片的上下留白、标题、操作栏，以及与下一项的间隔。
    static let detailChrome: CGFloat = 12 + 22 + 8 + 12 + 24 + 12 + 8
}

/// 右侧的文件列表：勾选框、名称与路径、分类、大小、状态（受保护 / 共享 / AI 建议）。
/// 点按一项，在它下面展开一行归属证据（和 AI 的分析）。
final class AppCleanerFileList: NSView, NSTableViewDataSource, NSTableViewDelegate {
    /// 表格的一行：一个项目，或它展开后的说明。
    private enum Entry {
        case item(AppCleanerItem)
        case detail(AppCleanerItem)

        var key: String {
            switch self {
            case .item(let item): return "item:" + item.id
            case .detail(let item): return "detail:" + item.id
            }
        }
    }

    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let headerKind = Label("分类", size: 11, color: Theme.muted)
    private let headerStatus = Label("状态", size: 11, color: Theme.muted)
    private var entries: [Entry] = []
    private var keys: [String] = []
    private var ids: [String] = []
    private var heights: [String: (text: String, height: CGFloat)] = [:]
    private var detailedItems = Set<String>()
    private var laidOutWidth: CGFloat = 0
    private weak var session: AppCleanerSession?
    var onSelect: ((AppCleanerItem, Bool) -> Void)?
    var onExpand: ((AppCleanerItem, Bool) -> Void)?
    var onReveal: ((AppCleanerItem) -> Void)?

    private var showsKind: Bool { laidOutWidth == 0 || laidOutWidth >= FileListMetrics.kindMinimumWidth }
    private var showsStatus: Bool { laidOutWidth == 0 || laidOutWidth >= FileListMetrics.statusMinimumWidth }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        let header = buildHeader()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("file"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self
        table.headerView = nil
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.intercellSpacing = .zero
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.style = .plain
        table.setAccessibilityLabel("关联文件")
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(header)
        addSubview(scroll)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor), header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor), header.heightAnchor.constraint(equalToConstant: 24),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor), scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildHeader() -> NSView {
        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        let name = Label("名称", size: 11, color: Theme.muted)
        let size = Label("大小", size: 11, color: Theme.muted)
        size.alignment = .right
        let columns = HStack(spacing: FileListMetrics.columnSpacing)
        columns.add(headerKind.constrain(width: FileListMetrics.kindWidth)).add(size.constrain(width: FileListMetrics.sizeWidth))
        columns.add(headerStatus.constrain(width: FileListMetrics.statusWidth))
        let spacer = NSView()
        columns.add(spacer.constrain(width: FileListMetrics.chevronWidth))
        let line = Divider()
        header.addSubview(name)
        header.addSubview(columns)
        header.addSubview(line)
        NSLayoutConstraint.activate([
            name.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: FileListMetrics.textLeading),
            name.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            columns.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -FileListMetrics.trailing),
            columns.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            line.leadingAnchor.constraint(equalTo: header.leadingAnchor), line.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            line.bottomAnchor.constraint(equalTo: header.bottomAnchor),
        ])
        return header
    }

    /// 更新内容。行没有变化时只刷新可见的行（勾选、AI 建议）；只是展开 / 收起时保持滚动位置。
    func update(_ items: [AppCleanerItem], session: AppCleanerSession) {
        self.session = session
        var newEntries: [Entry] = []
        for item in items {
            newEntries.append(.item(item))
            if session.expanded.contains(item.id) { newEntries.append(.detail(item)) }
        }
        let newKeys = newEntries.map(\.key), newIDs = items.map(\.id)
        entries = newEntries
        if newKeys == keys {
            // AI 建议到达后，展开行的内容会变长
            noteDetailHeights()
            refreshVisible()
            return
        }
        let sameItems = newIDs == ids
        keys = newKeys
        ids = newIDs
        if !sameItems {
            heights.removeAll()
            detailedItems.formIntersection(newIDs)
        }
        var origin = NSPoint.zero
        if sameItems {
            // 只是展开或收起：留在原来的位置（收起后内容变短时不超出末尾）
            origin = scroll.contentView.bounds.origin
            table.reloadData()
            let contentHeight = entries.isEmpty ? 0 : table.rect(ofRow: entries.count - 1).maxY
            origin.y = max(0, min(origin.y, contentHeight - scroll.contentSize.height))
        } else {
            table.reloadData()
        }
        scroll.contentView.scroll(to: origin)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// 展开行的高度随内容和列表宽度变化，需要让表格重新询问。
    private func noteDetailHeights() {
        let indexes = IndexSet(entries.indices.filter { if case .detail = entries[$0] { return true } else { return false } })
        guard !indexes.isEmpty else { return }
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        table.noteHeightOfRows(withIndexesChanged: indexes)
        NSAnimationContext.endGrouping()
    }

    /// 重新填充已经创建的行，包括为滚动预先创建、暂时看不见的行：
    /// 漏掉它们的话，全选之后滚入的行仍会显示成未选中。
    private func refreshVisible() {
        table.enumerateAvailableRowViews { [weak self] rowView, row in
            guard let self = self, row >= 0, row < self.entries.count, let view = rowView.view(atColumn: 0) as? NSView else { return }
            self.configure(view, self.entries[row])
        }
    }

    override func layout() {
        super.layout()
        let width = scroll.contentSize.width
        guard abs(width - laidOutWidth) > 0.5 else { return }
        laidOutWidth = width
        headerKind.isHidden = !showsKind
        headerStatus.isHidden = !showsStatus
        // 宽度变了：展开行的文字会重新换行
        heights.removeAll()
        DispatchQueue.main.async { [weak self] in
            self?.noteDetailHeights()
            self?.refreshVisible()
        }
    }

    // MARK: 展开行

    /// 先显示简短的原因和影响，完整建议与本地证据可继续展开。
    private static func detailText(_ item: AppCleanerItem, _ suggestion: AppCleanerSuggestion?, detailed: Bool) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let plain = NSMutableParagraphStyle()
        plain.paragraphSpacing = 6
        plain.lineSpacing = 2
        let bullet = NSMutableParagraphStyle()
        bullet.headIndent = 11
        bullet.paragraphSpacing = 2
        func add(_ string: String, _ font: NSFont, _ color: NSColor, _ style: NSParagraphStyle) {
            if out.length > 0 { out.append(NSAttributedString(string: "\n")) }
            out.append(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }
        func preview(_ text: String) -> String {
            let text = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
            return detailed || text.count <= 80 ? text : String(text.prefix(80)) + "…"
        }
        if let suggestion = suggestion {
            if !suggestion.reason.isEmpty { add(preview(suggestion.reason), Theme.font(12), Theme.ink, plain) }
            if !suggestion.impact.isEmpty {
                add("删除后", Theme.font(11, .semibold), Theme.muted, plain)
                add(preview(suggestion.impact), Theme.font(12), Theme.ink2, plain)
            }
        } else {
            let explanation = item.isShared ? "此项目由多个应用共用，建议保留。"
                : item.isProtected ? "此项目受到保护，可能包含设置或个人数据，建议保留。"
                : "尚无 AI 建议，可先查看匹配依据，确认文件用途。"
            add(explanation, Theme.font(12), Theme.ink2, plain)
        }
        if item.sizePartial {
            add("大小尚未统计完整，显示的占用仅为已读取的部分。", Theme.font(11.5), Theme.muted, plain)
        }
        if detailed {
            add("本地匹配依据 · 可信度" + item.confidenceText, Theme.font(11, .semibold), Theme.muted, plain)
            if item.evidence.isEmpty {
                add("匹配依据不足，请先确认文件用途。", Theme.font(12), Theme.ink2, plain)
            } else {
                for line in item.evidence { add("• " + line, Theme.font(11.5), Theme.ink2, bullet) }
            }
        }
        return out
    }

    private static let measuringCell: NSTextFieldCell = {
        let cell = NSTextFieldCell(textCell: "")
        cell.wraps = true
        cell.lineBreakMode = .byWordWrapping
        return cell
    }()

    private var detailTextWidth: CGFloat {
        max(120, (laidOutWidth > 0 ? laidOutWidth : 600) - FileListMetrics.detailLeading - FileListMetrics.trailing - FileListMetrics.detailPadding * 2)
    }

    /// 展开行文字的高度（按当前列表宽度换行）；同一内容只量一次。
    private func detailTextHeight(_ item: AppCleanerItem, _ text: NSAttributedString) -> CGFloat {
        if let cached = heights[item.id], cached.text == text.string { return cached.height }
        AppCleanerFileList.measuringCell.attributedStringValue = text
        let size = AppCleanerFileList.measuringCell.cellSize(forBounds: NSRect(x: 0, y: 0, width: detailTextWidth, height: 100_000))
        let height = ceil(size.height) + 2
        heights[item.id] = (text.string, height)
        return height
    }

    // MARK: 表格

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < entries.count, case .detail(let item) = entries[row] else { return FileListMetrics.rowHeight }
        let text = AppCleanerFileList.detailText(item, session?.suggestions[item.id], detailed: detailedItems.contains(item.id))
        return detailTextHeight(item, text) + FileListMetrics.detailChrome
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < entries.count else { return nil }
        let isDetail: Bool
        if case .detail = entries[row] { isDetail = true } else { isDetail = false }
        let identifier = NSUserInterfaceItemIdentifier(isDetail ? "detail" : "item")
        let view = tableView.makeView(withIdentifier: identifier, owner: self) ?? (isDetail ? DetailRow(list: self) as NSView : ItemRow(list: self))
        view.identifier = identifier
        configure(view, entries[row])
        return view
    }

    private func configure(_ view: NSView, _ entry: Entry) {
        guard let session = session else { return }
        let busy = session.busy != .none
        switch entry {
        case .item(let item):
            (view as? ItemRow)?.configure(item, selected: session.isSelected(item), busy: busy, suggestion: session.suggestions[item.id],
                                          size: item.sizeText(session.formatBytes), path: session.displayPath(item.path),
                                          open: session.expanded.contains(item.id), showsKind: showsKind, showsStatus: showsStatus)
        case .detail(let item):
            let suggestion = session.suggestions[item.id]
            let detailed = detailedItems.contains(item.id)
            let text = AppCleanerFileList.detailText(item, suggestion, detailed: detailed)
            (view as? DetailRow)?.configure(item, suggestion: suggestion, text: text, textHeight: detailTextHeight(item, text), busy: busy, detailed: detailed)
        }
    }

    /// 点按一个项目：展开或收起它的说明。勾选框和按钮自己处理点按；点按展开行本身没有动作。
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if row < entries.count, case .item(let item) = entries[row], let session = session {
            onExpand?(item, !session.expanded.contains(item.id))
        }
        return false
    }

    fileprivate func toggled(_ item: AppCleanerItem, _ on: Bool) { onSelect?(item, on) }
    fileprivate func reveal(_ item: AppCleanerItem) { onReveal?(item) }
    private func toggleDetails(_ item: AppCleanerItem) {
        if detailedItems.contains(item.id) { detailedItems.remove(item.id) } else { detailedItems.insert(item.id) }
        noteDetailHeights()
        refreshVisible()
    }

    /// 行底部的分隔线（表格自带的网格线会画满没有内容的区域，所以不用）。
    private static func addSeparator(to row: NSView) -> NSView {
        let line = BoxView(fill: Theme.grid)
        row.addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: row.leadingAnchor), line.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            line.bottomAnchor.constraint(equalTo: row.bottomAnchor), line.heightAnchor.constraint(equalToConstant: 1),
        ])
        return line
    }

    private final class ItemRow: NSView {
        private weak var list: AppCleanerFileList?
        private var item: AppCleanerItem?
        private let check = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        private let icon = NSImageView()
        private let name = Label("", size: 13, weight: .medium)
        private let path = Label("", size: 11, color: Theme.muted)
        private let kind = Label("", size: 12, color: Theme.ink2)
        private let size = Label("", size: 12.5, digits: true)
        private let sizeNote = Label("未统计完", size: 10, color: Theme.muted)
        private let status = Pill("")
        private let statusBox = HStack(spacing: 0)
        private let chevron = NSImageView()
        private var separator: NSView!
        private var shownIcon = ""
        private var shownOpen: Bool?

        init(list: AppCleanerFileList) {
            self.list = list
            super.init(frame: .zero)
            check.target = self
            check.action = #selector(checked)
            check.translatesAutoresizingMaskIntoConstraints = false
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.translatesAutoresizingMaskIntoConstraints = false
            path.lineBreakMode = .byTruncatingMiddle
            size.alignment = .right
            chevron.contentTintColor = Theme.muted
            let sizeBox = VStack(spacing: 0, alignment: .trailing)
            sizeBox.add(size, fill: false).add(sizeNote, fill: false)
            statusBox.add(status).addSpacer()
            let columns = HStack(spacing: FileListMetrics.columnSpacing)
            columns.add(kind.constrain(width: FileListMetrics.kindWidth)).add(sizeBox.constrain(width: FileListMetrics.sizeWidth))
            columns.add(statusBox.constrain(width: FileListMetrics.statusWidth)).add(chevron.constrain(width: FileListMetrics.chevronWidth))
            for view in [check, icon, name, path, columns] as [NSView] { addSubview(view) }
            separator = AppCleanerFileList.addSeparator(to: self)
            NSLayoutConstraint.activate([
                check.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), check.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 36), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 28), icon.heightAnchor.constraint(equalToConstant: 28),
                name.leadingAnchor.constraint(equalTo: leadingAnchor, constant: FileListMetrics.textLeading),
                name.topAnchor.constraint(equalTo: topAnchor, constant: 9),
                name.trailingAnchor.constraint(lessThanOrEqualTo: columns.leadingAnchor, constant: -10),
                path.leadingAnchor.constraint(equalTo: name.leadingAnchor), path.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 2),
                path.trailingAnchor.constraint(lessThanOrEqualTo: columns.leadingAnchor, constant: -10),
                columns.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -FileListMetrics.trailing),
                columns.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        @objc private func checked() {
            if let item = item { list?.toggled(item, check.state == .on) }
        }

        func configure(_ item: AppCleanerItem, selected: Bool, busy: Bool, suggestion: AppCleanerSuggestion?, size sizeText: String, path location: String,
                       open: Bool, showsKind: Bool, showsStatus: Bool) {
            self.item = item
            check.state = selected ? .on : .off
            check.isEnabled = item.isSelectable && !busy
            check.setAccessibilityLabel("选择 " + item.title)
            if shownIcon != item.path {
                shownIcon = item.path
                if item.kind == "应用" {
                    AppIconCache.shared.load(into: icon, forApp: item.path, size: 28)
                    icon.contentTintColor = nil
                } else {
                    // 没有文件身份时按名字猜：偏好设置是文件，其余多半是目录
                    let folder = item.isDirectory ?? !item.path.hasSuffix(".plist")
                    icon.image = .symbol(folder ? "folder.fill" : "doc.text", size: 19)
                    icon.contentTintColor = Theme.accent
                }
                toolTip = item.path
            }
            name.set(item.title)
            path.set(location)
            kind.set(item.kind)
            kind.isHidden = !showsKind
            size.set(sizeText)
            sizeNote.isHidden = !item.sizePartial
            // 有 AI 建议时显示 AI 的结论，否则显示不能勾选的原因
            if let suggestion = suggestion {
                // 配色与其他页面的 AI 建议标签一致；“建议保留”和不能勾选的标记一样用灰色
                let color = suggestion.verdict == "safe" ? Theme.good : suggestion.verdict == "caution" ? Theme.warning : Theme.muted
                status.set(suggestion.label, color: color, background: suggestion.verdict == "keep" ? Theme.hover : Theme.alpha(color, 0.14))
                status.isHidden = false
            } else if !item.label.isEmpty {
                status.set(item.label, color: Theme.muted, background: Theme.hover)
                status.isHidden = false
            } else {
                status.isHidden = true
            }
            statusBox.isHidden = !showsStatus
            if shownOpen != open {
                shownOpen = open
                chevron.image = .symbol(open ? "chevron.down" : "chevron.right", size: 9, weight: .semibold)
                separator.isHidden = open           // 展开时分隔线画在说明的下面
            }
        }
    }

    private final class DetailRow: NSView {
        private weak var list: AppCleanerFileList?
        private var item: AppCleanerItem?
        private let box = BoxView(fill: Theme.surface, stroke: Theme.border, radius: 10)
        private let icon = NSImageView()
        private let title = Label("", size: 12, weight: .semibold)
        private let category = Label("", size: 11, color: Theme.muted)
        private let label = Label("", size: 12, color: Theme.ink2, lines: 0)
        private var detailsButton: AppCleanerDisclosureButton!
        private var revealButton: ActionButton!
        private var labelHeight: NSLayoutConstraint!
        private var shown = ""

        init(list: AppCleanerFileList) {
            self.list = list
            super.init(frame: .zero)
            revealButton = ActionButton("在 Finder 中显示", symbol: "arrow.up.forward.square") { [weak self] in
                if let self = self, let item = self.item { self.list?.reveal(item) }
            }
            revealButton.controlSize = .small
            revealButton.font = Theme.font(11)
            detailsButton = AppCleanerDisclosureButton(color: Theme.accent) { [weak self] in
                if let self = self, let item = self.item { self.list?.toggleDetails(item) }
            }
            let header = HStack(spacing: 7)
            header.add(icon.constrain(width: 14, height: 14)).add(title).addSpacer(minimum: 8).add(category)
            let actions = HStack(spacing: 8)
            actions.add(detailsButton).addSpacer(minimum: 8).add(revealButton)
            addSubview(box)
            box.addSubview(header)
            box.addSubview(label)
            box.addSubview(actions)
            _ = AppCleanerFileList.addSeparator(to: self)
            labelHeight = label.heightAnchor.constraint(equalToConstant: 0)
            NSLayoutConstraint.activate([
                box.topAnchor.constraint(equalTo: topAnchor), box.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
                box.leadingAnchor.constraint(equalTo: leadingAnchor, constant: FileListMetrics.detailLeading),
                box.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -FileListMetrics.trailing),
                header.topAnchor.constraint(equalTo: box.topAnchor, constant: 12),
                header.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: FileListMetrics.detailPadding),
                header.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -FileListMetrics.detailPadding),
                header.heightAnchor.constraint(equalToConstant: 22),
                label.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
                label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: FileListMetrics.detailPadding),
                label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -FileListMetrics.detailPadding),
                labelHeight,
                actions.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 12),
                actions.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: FileListMetrics.detailPadding),
                actions.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -FileListMetrics.detailPadding),
                actions.heightAnchor.constraint(equalToConstant: 24),
                actions.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -12),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func configure(_ item: AppCleanerItem, suggestion: AppCleanerSuggestion?, text: NSAttributedString, textHeight: CGFloat, busy: Bool, detailed: Bool) {
            self.item = item
            let color = suggestion.map { $0.verdict == "safe" ? Theme.good : $0.verdict == "caution" ? Theme.warningText : Theme.ink2 } ?? Theme.ink2
            title.set(suggestion?.label.replacingOccurrences(of: "AI：", with: "AI · ") ?? "文件说明", color: color)
            icon.image = .symbol(suggestion == nil ? "doc.text.magnifyingglass" : "sparkles", size: 13)
            icon.contentTintColor = color
            category.set([item.kind, item.label].filter { !$0.isEmpty }.joined(separator: " · "))
            detailsButton.set(title: detailed ? "收起详细依据" : "查看详细依据", open: detailed)
            if shown != text.string {
                shown = text.string
                label.attributedStringValue = text
            }
            if labelHeight.constant != textHeight { labelHeight.constant = textHeight }
            revealButton.isEnabled = !busy
        }
    }
}
