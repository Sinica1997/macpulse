// 缓存清理页：「缓存清理」（按清理规则找出的可清理项）与「已删除但仍占用」两个分栏。
// 内容来自扫描数据和按需的后端调用；页面隐藏后没有任何定时器或订阅在工作。

import AppKit

final class CleanupPage: PageViewController {
    static let tabs: [(key: String, title: String)] = [("hints", "缓存清理"), ("od", "已删除但仍占用")]
    private static let tabDefaultsKey = "MacPulseCleanupTab"

    private let scroll = PageScrollView()
    private var segmented: SegmentedTabs?
    private let host = VStack(spacing: 14)
    private var tab = UserDefaults.standard.string(forKey: CleanupPage.tabDefaultsKey) == "od" ? "od" : "hints"
    private var hintsView: CleanupHintsView?
    private var openDeletedView: CleanupOpenDeletedView?
    private var deletions: Subscription?
    private var trashSubscription: Subscription?
    private var emptyTrashButton: ActionButton!

    override func loadView() {
        super.loadView()
        view.addSubview(scroll)
        scroll.pin(to: view)
        let segmented = SegmentedTabs(CleanupPage.tabs, selected: tab) { [weak self] key in self?.select(key) }
        self.segmented = segmented
        let bar = HStack()
        bar.add(segmented).addSpacer()
        let header = PageHeader("缓存清理")
        emptyTrashButton = ActionButton("清空废纸篓…", symbol: "trash", style: .destructive) { [weak self] in
            TrashActions.request(in: self?.view.window)
        }
        header.tools.add(emptyTrashButton)
        scroll.stack.add(header, spacingAfter: 12)
        scroll.stack.add(bar)
        scroll.stack.add(host)
        show(tab)
    }

    // MARK: 分栏

    /// 其他页面跳过来时指定分栏：hints 或 od（概览的“查看可清理项”、存储感知的“已删除但仍被占用的文件”）。
    override func route(_ target: String) { select(target) }

    private func select(_ key: String) {
        guard key != tab, CleanupPage.tabs.contains(where: { $0.key == key }) else { return }
        tab = key
        UserDefaults.standard.set(key, forKey: CleanupPage.tabDefaultsKey)
        guard isViewLoaded else { return }
        segmented?.selectedKey = key
        show(key)
        scroll.scrollToTop()
        if isCurrent { refresh() }
    }

    /// 分栏的内容在第一次切到时才创建。
    private func show(_ key: String) {
        host.removeAll()
        if key == "od" {
            let view = openDeletedView ?? CleanupOpenDeletedView(page: self)
            openDeletedView = view
            host.add(view)
        } else {
            let view = hintsView ?? CleanupHintsView(page: self)
            hintsView = view
            host.add(view)
        }
    }

    private func refresh() {
        if tab == "od" { openDeletedView?.update() } else { hintsView?.update() }
    }

    // MARK: 生命周期

    override func pageDidShow() {
        super.pageDidShow()
        emptyTrashButton.isEnabled = !TrashActions.busy
        trashSubscription = TrashActions.changed.add { [weak self] in self?.emptyTrashButton.isEnabled = !TrashActions.busy }
        // 删除之后合计要跟着变；表格里的行由 FileTableView 自己刷新
        deletions = DeletedRegistry.shared.changed.add { [weak self] _ in
            if self?.tab == "hints" { self?.hintsView?.summarize() }
        }
        refresh()
    }

    override func pageDidHide() {
        super.pageDidHide()
        deletions = nil
        trashSubscription = nil
    }

    override func reportDidChange() {
        // 隐藏期间不重画；再次显示时 pageDidShow 会按最新数据刷新
        if isCurrent { refresh() }
    }
}

/// 卡片的标题区（布局同旧界面）：标题与说明图标，下面一行小字，右侧是操作按钮。
final class CleanupCardHeader: NSView {
    private let tip = InfoTip("")
    private let caption = Label("", size: 12, color: Theme.muted, digits: true)

    init(_ title: String, tip text: String = "", trailing: [NSView] = []) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        tip.toolTip = text
        caption.isHidden = true
        let heading = HStack(spacing: 6)
        heading.add(Label(title, size: 15, weight: .semibold)).add(tip)
        let texts = VStack(spacing: 3)
        texts.add(heading, fill: false).add(caption, fill: false)
        let row = HStack(spacing: 8)
        row.add(texts).addSpacer().add(trailing)
        addSubview(row)
        row.pin(to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setCaption(_ text: String) {
        caption.set(text)
        caption.isHidden = text.isEmpty
    }

    func setTip(_ text: String) { tip.toolTip = text }
}
