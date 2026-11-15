// 规则列表：按分类分组，每行是名称、路径、命中情况和启用开关。
// 基于 NSTableView，只为可见的行创建视图（规则可以有几百条）。

import AppKit

final class RuleListView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    static let ruleHeight: CGFloat = 46
    static let groupHeight: CGFloat = 28
    /// 规则很多时列表在自己的区域内滚动，但至少保留这么高。
    static let minimumHeight: CGFloat = 236
    /// 列表“按内容定高”的优先级；分栏加的“整页不超出窗口”约束要比它强。
    /// 两者都必须弱于“窗口保持当前大小”（优先级 500），否则系统会为了放下列表而自行拉高窗口。
    static let preferredHeightPriority = NSLayoutConstraint.Priority(400)
    static let pageFitPriority = NSLayoutConstraint.Priority(450)

    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let empty = Label("", size: 13, color: Theme.muted, lines: 0)
    private var rules: [CleanupRule] = []
    private var rows: [RuleRow] = []
    private var hits: [RuleMatcher.Hit]?
    private var preferredHeight: NSLayoutConstraint!
    private var minimumHeight: NSLayoutConstraint!

    /// 点按一行（参数是规则的序号）。
    var onOpen: ((Int) -> Void)?
    var onToggle: ((Int, Bool) -> Void)?
    var onDelete: ((Int) -> Void)?
    var emptyText = "" { didSet { empty.set(emptyText) } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("rule"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.rowHeight = RuleListView.ruleHeight
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        table.gridStyleMask = [.solidHorizontalGridLineMask]
        table.gridColor = Theme.grid
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        table.style = .plain
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let box = ClippedBox(fill: Theme.surface, stroke: Theme.border, radius: 10)
        addSubview(box)
        box.pin(to: self)
        box.addSubview(scroll)
        scroll.pin(to: box)
        empty.alignment = .center
        empty.isHidden = true
        addSubview(empty)
        NSLayoutConstraint.activate([
            empty.centerXAnchor.constraint(equalTo: centerXAnchor), empty.centerYAnchor.constraint(equalTo: centerYAnchor),
            empty.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
        ])
        // 高度优先按内容来；窗口放不下时可以被压到最小高度（由分栏加的“整页不超出窗口”约束触发）
        preferredHeight = heightAnchor.constraint(equalToConstant: 96)
        preferredHeight.priority = RuleListView.preferredHeightPriority
        minimumHeight = heightAnchor.constraint(greaterThanOrEqualToConstant: 96)
        NSLayoutConstraint.activate([preferredHeight, minimumHeight])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 更新内容。行的构成没有变化时只刷新已有的行视图（名称、开关、命中情况）。
    func show(rules: [CleanupRule], rows newRows: [RuleRow], hits: [RuleMatcher.Hit]?, resetScroll: Bool = false) {
        let same = newRows == rows
        self.rules = rules
        self.hits = hits
        rows = newRows
        empty.isHidden = !rows.isEmpty
        scroll.isHidden = rows.isEmpty          // 没有行时表格仍会画出空行的分隔线
        updateHeight()
        if same && !resetScroll {
            refreshLoaded()
            return
        }
        let origin = resetScroll ? NSPoint.zero : scroll.contentView.bounds.origin
        table.reloadData()
        scroll.contentView.scroll(to: origin)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// 让某条规则出现在可见范围内（新增之后）。
    func reveal(rule index: Int) {
        guard let row = rows.firstIndex(of: .rule(index)) else { return }
        table.scrollRowToVisible(row)
    }

    private func updateHeight() {
        var content: CGFloat = 0
        for row in rows {
            if case .group = row { content += RuleListView.groupHeight } else { content += RuleListView.ruleHeight }
        }
        let wanted = rows.isEmpty ? 96 : content
        if abs(preferredHeight.constant - wanted) > 0.5 { preferredHeight.constant = wanted }
        let least = min(wanted, RuleListView.minimumHeight)
        if abs(minimumHeight.constant - least) > 0.5 { minimumHeight.constant = least }
    }

    /// 重新填充已经创建的行视图——包括可见范围之外、为滚动预先准备的那些（它们滚入时不会再被要求填充）。
    private func refreshLoaded() {
        table.enumerateAvailableRowViews { [weak self] rowView, row in
            guard let self = self, row < self.rows.count, case .rule(let index) = self.rows[row],
                  let cell = rowView.view(atColumn: 0) as? RuleCell else { return }
            self.configure(cell, index: index)
        }
    }

    private func configure(_ cell: RuleCell, index: Int) {
        guard rules.indices.contains(index) else { return }
        let rule = rules[index]
        let hit = hits.flatMap { $0.indices.contains(index) ? $0[index] : nil }
        let text = RuleForm.hitText(rule, hit: hit, bytes: formatBytes)
        // 悬停在命中情况上可以看到具体是哪些文件夹
        var tip: String?
        if text.invalid {
            tip = "路径里的方括号范围无效（例如 [z-a]），无法匹配。请修改或删除这条规则，否则清理建议无法生成。"
        } else if rule.enabled, let hit = hit, hit.count > 0 {
            var lines = hit.top.prefix(8).map { displayPath($0.path) + "　" + formatBytes($0.kb * 1024) }
            if hit.top.count > 8 { lines.append("…… 另有 \(hit.top.count - 8) 项") }
            tip = lines.joined(separator: "\n")
        }
        cell.configure(rule: rule, hit: text.text, color: text.invalid ? Theme.critical : text.dim ? Theme.muted : Theme.ink2, hitTip: tip)
        cell.onToggle = { [weak self] on in self?.onToggle?(index, on) }
    }

    // MARK: 表格

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < rows.count, case .group = rows[row] else { return RuleListView.ruleHeight }
        return RuleListView.groupHeight
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count else { return nil }
        switch rows[row] {
        case .group(let title, let count):
            let identifier = NSUserInterfaceItemIdentifier("group")
            let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? GroupCell ?? GroupCell()
            cell.identifier = identifier
            cell.configure(title: title, count: count)
            return cell
        case .rule(let index):
            let identifier = NSUserInterfaceItemIdentifier("rule")
            let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? RuleCell ?? RuleCell()
            cell.identifier = identifier
            configure(cell, index: index)
            return cell
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if row < rows.count, case .rule(let index) = rows[row] { onOpen?(index) }
        return false
    }

    // MARK: 右键菜单

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow
        guard row >= 0, row < rows.count, case .rule(let index) = rows[row], rules.indices.contains(index) else { return }
        func add(_ title: String, _ action: Selector) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = index
        }
        add("编辑…", #selector(menuEdit(_:)))
        add(rules[index].enabled ? "停用" : "启用", #selector(menuToggle(_:)))
        menu.addItem(.separator())
        add("删除规则", #selector(menuDelete(_:)))
    }

    @objc private func menuEdit(_ item: NSMenuItem) {
        if let index = item.representedObject as? Int { onOpen?(index) }
    }

    @objc private func menuToggle(_ item: NSMenuItem) {
        if let index = item.representedObject as? Int, rules.indices.contains(index) { onToggle?(index, !rules[index].enabled) }
    }

    @objc private func menuDelete(_ item: NSMenuItem) {
        if let index = item.representedObject as? Int { onDelete?(index) }
    }

    // MARK: 单元格

    private final class GroupCell: NSView {
        private let title = Label("", size: 12, weight: .semibold, color: Theme.ink2)
        private let count = Label("", size: 11.5, color: Theme.muted, digits: true)

        init() {
            super.init(frame: .zero)
            let background = BoxView(fill: Theme.hover)
            addSubview(background)
            background.pin(to: self)
            let row = HStack(spacing: 6)
            row.add(title).add(count).addSpacer()
            addSubview(row)
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
                row.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func configure(title text: String, count number: Int) {
            title.set(text)
            count.set(String(number))
        }
    }

    private final class RuleCell: NSView {
        private let name = Label("", size: 13)
        private let aiTag = Pill("AI")
        private let path = Label("", size: 11.5, color: Theme.muted)
        private let hit = Label("", size: 12, color: Theme.ink2, digits: true)
        private var toggle: ToggleSwitch!
        var onToggle: ((Bool) -> Void)?

        init() {
            super.init(frame: .zero)
            path.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            path.lineBreakMode = .byTruncatingMiddle
            aiTag.label.setContentCompressionResistancePriority(.required, for: .horizontal)
            aiTag.toolTip = "由 AI 生成的规则"
            hit.alignment = .right
            hit.setContentCompressionResistancePriority(.required, for: .horizontal)
            hit.setContentHuggingPriority(.required, for: .horizontal)
            toggle = ToggleSwitch(true, label: "启用此规则") { [weak self] on in self?.onToggle?(on) }
            toggle.toolTip = "启用此规则"
            let chevron = NSImageView(image: .symbol("chevron.right", size: 10, weight: .semibold))
            chevron.contentTintColor = Theme.muted
            chevron.setContentHuggingPriority(.required, for: .horizontal)
            let title = HStack(spacing: 6)
            title.add(name).add(aiTag)
            let texts = VStack(spacing: 2)
            texts.add(title, fill: false).add(path, fill: false)
            let row = HStack(spacing: 10)
            row.add(texts).addSpacer(minimum: 8).add(hit).add(toggle).add(chevron)
            addSubview(row)
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                row.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func configure(rule: CleanupRule, hit text: String, color: NSColor, hitTip: String?) {
            name.set(rule.name.isEmpty ? "未命名规则" : rule.name)
            aiTag.isHidden = rule.source != "ai"
            path.set(rule.path.isEmpty ? "尚未填写路径" : rule.path)
            hit.set(text, color: color)
            hit.toolTip = hitTip
            if toggle.isOn != rule.enabled { toggle.isOn = rule.enabled }
            toolTip = (rule.note.isEmpty ? "" : rule.note + "\n") + "点击编辑"
        }
    }
}
