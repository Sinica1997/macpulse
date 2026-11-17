// 缓存清理 ·「缓存清理」分栏：按清理规则找出的常见缓存与临时文件，按分类分组列出。
// 各分类默认收起，只显示项目数与合计；点击标题行展开这个分类的文件表格。
// 表格在展开时才创建、收起时释放；整页一起滚动，表格只为看得见的行创建视图。

import AppKit

/// 可折叠分类的标题行：箭头、图标、分类名、项目数，右侧是合计。整行可点击。
final class CleanupDisclosureHeader: BoxView {
    private let chevron = NSImageView()
    private let detail = Label("", size: 12, color: Theme.muted, digits: true)
    private let total = Label("", size: 13, weight: .semibold, digits: true)
    private let title: String
    private var hovering = false { didSet { fill = hovering ? Theme.alpha(Theme.ink, 0.07) : Theme.hover } }
    var onToggle: (() -> Void)?
    var isExpanded = false { didSet { updateChevron() } }

    /// 分类对应的图标。
    static func symbol(for category: String) -> String {
        ["系统与个人": "person.crop.circle", "应用": "square.grid.2x2", "AI 工具缓存": "sparkles", "开发工具": "hammer",
         "包管理器": "shippingbox", "Xcode": "chevron.left.forwardslash.chevron.right", "容器与虚拟机": "cube"][category] ?? "ellipsis.circle"
    }

    init(_ title: String) {
        self.title = title
        super.init(frame: .zero)
        fill = Theme.hover
        radius = 9
        chevron.contentTintColor = Theme.muted
        chevron.constrain(width: 12)
        let icon = NSImageView(image: .symbol(CleanupDisclosureHeader.symbol(for: title), size: 14))
        icon.contentTintColor = Theme.accent
        icon.constrain(width: 18)
        let row = HStack(spacing: 8, insets: NSEdgeInsets(top: 9, left: 12, bottom: 9, right: 14))
        row.add(chevron).add(icon).add(Label(title, size: 13.5, weight: .semibold)).add(detail).addSpacer().add(total)
        addSubview(row)
        row.pin(to: self)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        updateChevron()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 标题旁的项目数等说明，与右侧的合计。
    func set(detail text: String, total value: String) {
        detail.set(text)
        total.set(value)
        setAccessibilityLabel("\(title)，\(text)，\(value)")
    }

    private func updateChevron() {
        chevron.image = .symbol(isExpanded ? "chevron.down" : "chevron.right", size: 11, weight: .semibold)
        setAccessibilityValue(isExpanded ? "已展开" : "已收起")
        toolTip = isExpanded ? "点击收起" : "点击展开"
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onToggle?() }
    }
    override func accessibilityPerformPress() -> Bool { onToggle?(); return true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
}

/// 一个分类：可点击的标题行（分类名、项目数与小计），展开后是这个分类的文件表格。
final class CleanupGroupSection: NSView {
    private let header: CleanupDisclosureHeader
    private let stack = VStack(spacing: 6)
    private let makeTable: () -> FileTableView
    private(set) var table: FileTableView?
    private var rows: [FileRow] = []
    private var sortKey = "size"
    private var ascending = false
    /// 用户展开或收起了这个分类。
    var onToggle: ((Bool) -> Void)?

    init(category: String, expanded: Bool, makeTable: @escaping () -> FileTableView) {
        header = CleanupDisclosureHeader(category)
        self.makeTable = makeTable
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        stack.add(header)
        addSubview(stack)
        stack.pin(to: self)
        header.onToggle = { [weak self] in
            guard let self = self else { return }
            self.setExpanded(!self.header.isExpanded)
            self.onToggle?(self.header.isExpanded)
        }
        setExpanded(expanded)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var isExpanded: Bool { header.isExpanded }

    /// 展开时才创建表格；收起时释放。
    func setExpanded(_ on: Bool) {
        header.isExpanded = on
        if on, table == nil {
            let fresh = makeTable()
            table = fresh
            fresh.setSort(key: sortKey, ascending: ascending)
            fresh.setRows(rows)
            stack.add(fresh, spacingAfter: 4)
        } else if !on, let old = table {
            stack.removeArrangedSubview(old)
            old.removeFromSuperview()
            table = nil
        }
    }

    func setRows(_ rows: [FileRow], sortKey: String, ascending: Bool) {
        self.rows = rows
        self.sortKey = sortKey
        self.ascending = ascending
        table?.setSort(key: sortKey, ascending: ascending)
        table?.setRows(rows)
    }

    func setSummary(count: Int, bytes: Double) {
        header.set(detail: "\(count) 项", total: count > 0 ? "约 " + formatBytes(bytes) : "—")
    }
}

final class CleanupHintsView: NSView {
    private static let sortDefaultsKey = "MacPulseCleanupSort"
    /// 不窄于这个宽度时多显示一列“说明”（规则自带的清理方式）；再窄会把名称挤得看不全。
    private static let adviceMinimumWidth: CGFloat = 830

    private weak var page: CleanupPage?
    private var header: CleanupCardHeader!
    private var suggestButton: ActionButton!
    private let batchButton = AIBatchButton(group: "cleanup")
    private let body = VStack(spacing: 8)
    /// 用户展开的分类（只在本页存在期间记住；每次打开页面都从全部收起开始）。
    private var expanded = Set<String>()
    private var expandAllButton: ActionButton!
    private var sections: [String: CleanupGroupSection] = [:]
    /// 当前排在页面上的分类（顺序变了才重排）。
    private var arranged: [String] = []
    private var placeholder: String?
    private var sortKey = "size"
    private var ascending = false
    private var showsAdvice = true
    /// 「AI 工具缓存」：现场检测，不依赖扫描数据，排在「应用」分类下面。
    private var aiSection: AIToolCacheSection!

    init(page: CleanupPage) {
        self.page = page
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let saved = (UserDefaults.standard.string(forKey: CleanupHintsView.sortDefaultsKey) ?? "").split(separator: "-").map(String.init)
        if saved.count == 2, ["name", "size"].contains(saved[0]) {
            sortKey = saved[0]
            ascending = saved[1] == "asc"
        }
        suggestButton = ActionButton("AI 生成规则", symbol: "sparkles", style: .accent, tip: RuleSuggestText.buttonHelp) { [weak self] in
            self?.suggestRules()
        }
        batchButton.onNeedsSetup = { [weak self] in self?.page?.fileContext.openAISettings() }
        batchButton.onMessage = { [weak self] text in self?.page?.toast(text, seconds: 4) }
        expandAllButton = ActionButton("全部展开", style: .link) { [weak self] in self?.toggleAll() }
        header = CleanupCardHeader("缓存与空间占用", trailing: [expandAllButton, suggestButton, batchButton])
        aiSection = AIToolCacheSection(page: page)
        aiSection.onToggle = { [weak self] on in self?.remember(AIToolCacheSection.title, on) }
        let explanation = Label(RuleSuggestText.buttonHelp, size: 12, color: Theme.ink2, lines: 0)
        let card = CardView()
        card.content.spacing = 14
        card.content.add(header).add(explanation).add(body)
        addSubview(card)
        card.pin(to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        // 表格的列在创建时就定下了：宽度跨过界线时重建表格
        let wide = bounds.width >= CleanupHintsView.adviceMinimumWidth
        if bounds.width > 0, wide != showsAdvice {
            showsAdvice = wide
            sections.removeAll()
            arranged = []
            update()
        }
        super.layout()
    }

    // MARK: 内容

    /// 按当前的扫描数据重画。
    func update() {
        aiSection.refresh()
        let store = page?.report
        guard let data = store?.data else {
            header.setCaption("")
            header.setTip(CleanupModel.tip(rules: 0))
            suggestButton.isHidden = true
            batchButton.setPaths([])
            show(placeholder: store?.loading == true ? "正在读取扫描数据…" : store?.error ?? "暂无扫描记录")
            return
        }
        suggestButton.isHidden = false
        header.setTip(CleanupModel.tip(rules: data.hintRules))
        guard !data.hints.isEmpty else {
            header.setCaption("")
            batchButton.setPaths([])
            show(placeholder: CleanupModel.emptyText(minimumMB: CleanupModel.minimumMB(data.config, AppCore.shared.config)))
            return
        }
        let groups = CleanupModel.groups(data.hints)
        let categories = groups.map(\.category)
        // AI 工具缓存排在「应用」之后：没有「应用」分类时，排在原本位于它后面的第一个分类之前
        let after = CleanupModel.categoryOrder.firstIndex(of: "应用") ?? 0
        let slot = categories.firstIndex { (CleanupModel.categoryOrder.firstIndex(of: $0) ?? Int.max) > after } ?? categories.count
        var order = categories
        order.insert(AIToolCacheSection.title, at: slot)
        if order != arranged || placeholder != nil {
            body.removeAll()
            placeholder = nil
            sections = sections.filter { categories.contains($0.key) }      // 不再出现的分类连同表格一起释放
            for name in order {
                if name == AIToolCacheSection.title { body.add(aiSection); continue }
                let section = sections[name] ?? makeSection(name)
                sections[name] = section
                body.add(section)
            }
            arranged = order
        }
        for group in groups {
            guard let section = sections[group.category] else { continue }
            // 清理规则只匹配文件夹，所以不必为了图标去查每个路径是不是文件
            section.setRows(CleanupModel.sorted(group.hints, by: sortKey, ascending: ascending).map { hint in
                FileRow(path: hint.path, kb: hint.kb, isFile: false, name: hint.title.isEmpty ? nil : hint.title,
                        detail: displayPath(hint.path), texts: ["advice": hint.advice])
            }, sortKey: sortKey, ascending: ascending)
        }
        summarize()
        updateExpandAll()
    }

    /// 列表所处的环境（扫描根目录、自有路径、扫描时间）：删除保护由公共代码按它判断。
    private func tableContext() -> FileContext { page?.fileContext ?? FileContext() }

    /// 项目数与合计：扫描之后删除的项目不再计入（列表里仍留着，标为已删除）。
    func summarize() {
        guard let data = page?.report?.data, !data.hints.isEmpty else { return }
        let context = tableContext()
        let deleted = data.hints.filter { context.gone($0.path) != nil }
        let all = deleted.isEmpty ? (count: data.hints.count, bytes: data.hintsTotalBytes) : CleanupModel.remaining(data.hints, deleted: deleted)
        header.setCaption(CleanupModel.caption(count: all.count, bytes: all.bytes,
                                               minimumMB: CleanupModel.minimumMB(data.config, AppCore.shared.config)))
        for group in CleanupModel.groups(data.hints) {
            let part = CleanupModel.remaining(group.hints, deleted: deleted)
            sections[group.category]?.setSummary(count: part.count, bytes: part.bytes)
        }
        let gone = Set(deleted.map(\.path))
        batchButton.setPaths(data.hints.filter { !gone.contains($0.path) }.map(\.path))
    }

    private func show(placeholder text: String) {
        guard text != placeholder else { return }
        placeholder = text
        arranged = []
        sections.removeAll()
        body.removeAll()
        body.add(emptyState(text))
        body.add(aiSection)         // 没有扫描数据时也能检测和清理 AI 工具缓存
    }

    private func makeSection(_ category: String) -> CleanupGroupSection {
        let section = CleanupGroupSection(category: category, expanded: expanded.contains(category)) { [unowned self] in self.makeTable() }
        section.onToggle = { [weak self] on in self?.remember(category, on) }
        return section
    }

    private func remember(_ category: String, _ on: Bool) {
        if on { expanded.insert(category) } else { expanded.remove(category) }
        updateExpandAll()
    }

    /// 页面上的全部分类（含 AI 工具缓存）。
    private var visibleCategories: [String] { arranged.isEmpty ? [AIToolCacheSection.title] : arranged }

    private func updateExpandAll() {
        let text = visibleCategories.allSatisfy(expanded.contains) ? "全部收起" : "全部展开"
        expandAllButton.attributedTitle = NSAttributedString(string: text, attributes: [.foregroundColor: Theme.accent, .font: Theme.font(12.5)])
    }

    private func toggleAll() {
        let all = visibleCategories
        let open = !all.allSatisfy(expanded.contains)
        for name in all {
            if name == AIToolCacheSection.title { aiSection.setExpanded(open) } else { sections[name]?.setExpanded(open) }
            if open { expanded.insert(name) } else { expanded.remove(name) }
        }
        updateExpandAll()
    }

    private func makeTable() -> FileTableView {
        var columns: [FileTableView.Column] = []
        if showsAdvice {
            columns.append(FileTableView.Column(
                key: "advice", title: "说明", width: 250, alignment: .left, sortable: false,
                make: { Label("", size: 11.5, color: Theme.ink2, lines: 2) },
                update: { view, row in
                    let text = row.texts["advice"] ?? ""
                    (view as? Label)?.set(text)
                    view.toolTip = text.isEmpty ? nil : text
                }))
        }
        columns.append(.size())
        let table = FileTableView(nameTitle: "项目", columns: columns, maximumHeight: .greatestFiniteMagnitude)
        table.context = { [weak self] in self?.tableContext() ?? FileContext() }
        table.onOpen = { [weak self] row in self?.page?.fileContext.navigate?(row.path) }
        table.onSort = { [weak self] key, ascending in self?.sort(by: key, ascending: ascending) }
        return table
    }

    /// 点表头排序：各个分类用同一种排序。
    private func sort(by key: String, ascending: Bool) {
        sortKey = key == "name" ? "name" : "size"
        self.ascending = ascending
        UserDefaults.standard.set("\(sortKey)-\(ascending ? "asc" : "desc")", forKey: CleanupHintsView.sortDefaultsKey)
        update()
    }

    private func suggestRules() {
        guard let page = page else { return }
        let context = page.fileContext
        CleanupRuleSuggestSheet.present(in: page.view.window, openAISettings: context.openAISettings) { [weak page] message in
            page?.toast(message, seconds: 5)
            // 后端已按新规则更新了扫描数据：立即载入，不等文件监视的回调
            page?.report?.reloadIfChanged()
        }
    }
}
