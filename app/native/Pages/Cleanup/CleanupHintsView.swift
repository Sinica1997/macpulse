// 缓存清理 ·「缓存清理」分栏：按清理规则找出的常见缓存与临时文件，按分类分组列出。
// 每个分类是一张完全展开的文件表格，整页一起滚动；表格只为看得见的行创建视图。

import AppKit

/// 完全展开的表格不需要自己滚动，但它内部的滚动视图仍会吃掉滚轮事件，指针停在表格上时页面就滚不动。
/// 分发滚轮事件时让本视图成为命中的视图，事件便沿响应链交给页面的滚动视图；点击等其他事件照常落到表格里。
final class CleanupScrollPassthrough: NSView {
    /// 当前正在分发的是不是滚轮事件（测试时替换）。
    var isScrolling: () -> Bool = { NSApp.currentEvent?.type == .scrollWheel }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit != nil && isScrolling() ? self : hit
    }
}

/// 一个分类：分类名、项目数与小计，下面是这个分类的文件表格。
final class CleanupGroupSection: NSView {
    let table: FileTableView
    private let summary = Label("", size: 12, color: Theme.muted, digits: true)

    init(category: String, table: FileTableView) {
        self.table = table
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        // 表格随内容完全展开、从不自己滚动，内部滚动视图的滚动条用不上，去掉。
        // 这不只是省事：macOS 26 上，带表头又带滚动条的滚动视图会在表头下垫一层模糊背景，
        // 它整个落在可见范围之外时，离屏渲染（截图）会把同一张卡片里的文字全部画丢。
        for scroll in CleanupGroupSection.scrollViews(in: table) {
            scroll.hasVerticalScroller = false
            scroll.hasHorizontalScroller = false
        }
        let heading = HStack(spacing: 8)
        heading.add(Label(category, size: 13, weight: .semibold)).add(summary).addSpacer()
        let holder = CleanupScrollPassthrough()
        holder.addSubview(table)
        table.pin(to: holder)
        let stack = VStack(spacing: 6)
        stack.add(heading).add(holder)
        addSubview(stack)
        stack.pin(to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setSummary(_ text: String) { summary.set(text) }

    /// 更新这个分类的行。
    /// FileTableView 在内容变化后把内部的滚动位置设为 (0, 0)；表头浮在内容之上时，真正的顶部还要再往上一个表头的高度，
    /// 否则第一行会被表头盖住一截，所以这里再滚回真正的顶部。（公共代码修正后可以去掉。）
    func setRows(_ rows: [FileRow]) {
        table.setRows(rows)
        for scroll in CleanupGroupSection.scrollViews(in: table) {
            let clip = scroll.contentView
            guard clip.bounds.height > 1 else { continue }      // 还没有排版：首次排版时自然落在顶部
            let top = clip.constrainBoundsRect(NSRect(x: 0, y: -1e7, width: clip.bounds.width, height: clip.bounds.height)).origin
            if clip.bounds.origin != top {
                clip.scroll(to: top)
                scroll.reflectScrolledClipView(clip)
            }
        }
    }

    /// 表格内部的滚动视图（FileTableView 没有公开它，按类型在子视图里找）。
    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        view.subviews.flatMap { sub -> [NSScrollView] in
            if let scroll = sub as? NSScrollView { return [scroll] }
            return scrollViews(in: sub)
        }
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
    private let body = VStack(spacing: 18)
    private var sections: [String: CleanupGroupSection] = [:]
    /// 当前排在页面上的分类（顺序变了才重排）。
    private var arranged: [String] = []
    private var placeholder: String?
    private var sortKey = "size"
    private var ascending = false
    private var showsAdvice = true
    /// 公共保护规则漏掉的系统目录（见 CleanupModel.unguardedSystemPaths）；数据更新时算一次。
    private var guardedPaths: [String] = []

    init(page: CleanupPage) {
        self.page = page
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let saved = (UserDefaults.standard.string(forKey: CleanupHintsView.sortDefaultsKey) ?? "").split(separator: "-").map(String.init)
        if saved.count == 2, ["name", "size"].contains(saved[0]) {
            sortKey = saved[0]
            ascending = saved[1] == "asc"
        }
        suggestButton = ActionButton("AI 生成规则", symbol: "sparkles", tip: "让 AI 根据上一次扫描结果生成新的清理规则") { [weak self] in
            self?.suggestRules()
        }
        batchButton.onNeedsSetup = { [weak self] in self?.page?.fileContext.openAISettings() }
        batchButton.onMessage = { [weak self] text in self?.page?.toast(text, seconds: 4) }
        header = CleanupCardHeader("常见缓存与临时文件", trailing: [suggestButton, batchButton])
        let card = CardView()
        card.content.spacing = 14
        card.content.add(header).add(body)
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
        let store = page?.report
        guardedPaths = []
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
        let base = page?.fileContext ?? FileContext()
        guardedPaths = CleanupModel.unguardedSystemPaths(data.hints) { base.blockedReason($0) != nil }
        let groups = CleanupModel.groups(data.hints)
        let order = groups.map(\.category)
        if order != arranged || placeholder != nil {
            body.removeAll()
            placeholder = nil
            sections = sections.filter { order.contains($0.key) }      // 不再出现的分类连同表格一起释放
            for name in order {
                let section = sections[name] ?? CleanupGroupSection(category: name, table: makeTable())
                sections[name] = section
                body.add(section)
            }
            arranged = order
        }
        for group in groups {
            guard let section = sections[group.category] else { continue }
            section.table.setSort(key: sortKey, ascending: ascending)
            // 清理规则只匹配文件夹，所以不必为了图标去查每个路径是不是文件
            section.setRows(CleanupModel.sorted(group.hints, by: sortKey, ascending: ascending).map { hint in
                FileRow(path: hint.path, kb: hint.kb, isFile: false, name: hint.title.isEmpty ? nil : hint.title,
                        detail: displayPath(hint.path), texts: ["advice": hint.advice])
            })
        }
        summarize()
    }

    /// 列表所处的环境。漏保护的系统目录当作“基础目录”交给公共代码，
    /// 这样删除在列表、右键菜单、AI 对话框和最终确认处都会被拦下。
    private func tableContext() -> FileContext {
        var context = page?.fileContext ?? FileContext()
        context.roots += guardedPaths
        return context
    }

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
            sections[group.category]?.setSummary(CleanupModel.groupSummary(count: part.count, bytes: part.bytes))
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
