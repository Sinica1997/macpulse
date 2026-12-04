// 存储感知：按 Finder 的层级逐层查看空间去向。
// 层级与变化来自扫描记录；进入真实文件夹时现场读取它的内容，并在后台逐个计算子文件夹的实际占用。
// 现场读取只在页面可见时进行：离开页面即暂停，换文件夹即取消；只保留当前文件夹的结果。

import AppKit

final class BrowsePermissionNotice: BoxView {
    var onSettings: (() -> Void)?
    var onRetry: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = Theme.alpha(Theme.warning, 0.08)
        stroke = Theme.alpha(Theme.warning, 0.25)
        radius = 8
        let content = VStack(spacing: 7)
        content.add(Label("请为 MacPulse 开启完全磁盘访问权限", size: 13, weight: .semibold, lines: 0))
        content.add(Label("macOS 拒绝读取此位置。微信等应用的数据需要在「系统设置 → 隐私与安全性 → 完全磁盘访问权限」中允许 MacPulse 访问。", size: 12, color: Theme.ink2, lines: 0))
        content.add(Label("若列表中没有 MacPulse，请点 + 添加当前应用。若开关已开启仍无法读取，请重新添加 MacPulse，并退出后重新打开。返回此页面会自动重试。", size: 12, color: Theme.muted, lines: 0))
        let buttons = HStack(spacing: 10)
        buttons.add(ActionButton("打开权限设置", symbol: "lock.open") { [weak self] in self?.onSettings?() })
        buttons.add(ActionButton("重新读取", style: .link) { [weak self] in self?.onRetry?() }).addSpacer()
        content.add(buttons)
        addSubview(content)
        content.pin(to: self, insets: NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 当前文件夹的 AI 分析摘要（路径栏下方的一条）。
final class BrowseAdviceBox: BoxView {
    private let icon = NSImageView(image: .symbol("sparkles", size: 13))
    private let spinner = NSProgressIndicator()
    private let heading = Label("此文件夹的分析", size: 14, weight: .semibold)
    private let chip = Pill("")
    private let progress = Label("", size: 11, color: Theme.muted)
    private let headingRow = HStack(spacing: 8)
    private let message = Label("", size: 12, color: Theme.ink2, lines: 2)
    private let conclusion = VStack(spacing: 0)
    private let details = VStack(spacing: 6)
    private let collapse = AICollapseButton()
    private var detail: ActionButton!
    private var shown = ""
    var onDetail: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = Theme.alpha(Theme.series[6], 0.08)
        stroke = Theme.alpha(Theme.series[6], 0.22)
        radius = 10
        icon.contentTintColor = Theme.series[6]
        icon.constrain(width: 16, height: 16)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        detail = ActionButton("完整建议", style: .link) { [weak self] in self?.onDetail?() }
        headingRow.add(heading).add(chip).addSpacer().add(progress)
        let texts = VStack(spacing: 6)
        details.add(message).add(conclusion)
        texts.add(headingRow).add(details)
        let row = HStack(spacing: 8, alignment: .top)
        row.add(icon).add(spinner).add(texts).add(detail).add(collapse)
        collapse.onToggle = { [weak self] collapsed in
            self?.details.isHidden = collapsed
        }
        addSubview(row)
        row.pin(to: self, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// `progress` 是整批分析的进度说明（没有在分析时为空）。
    func show(_ state: AIAdvisor.State, progress text: String) {
        var line = "", busy = false, result: AIAdvice?
        switch state {
        case .running:
            busy = true
            line = "正在后台分析，可继续浏览；完成后点击建议查看。"
        case .queued: line = "此文件夹等待分析" + (text.isEmpty ? "" : " · " + text)
        case .failed(let reason): line = "此文件夹分析失败：" + reason
        case .none: line = "点击路径栏右侧的「AI 分析建议」，分析此文件夹，并为下方子项目生成清理建议。"
        case .done(let found): result = found
        }
        let signature = "\(line)|\(busy)|\(result?.verdict ?? "")|\(result?.ts ?? 0)|\(text)"
        guard signature != shown else { return }
        shown = signature
        icon.isHidden = busy
        spinner.isHidden = !busy
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        chip.isHidden = result == nil
        detail.isHidden = result == nil
        message.isHidden = result != nil
        conclusion.isHidden = result == nil
        conclusion.removeAll()
        if let result = result {
            chip.set(result.storageLabel, color: result.color, background: Theme.alpha(result.color, 0.14))
            progress.set(text)
            conclusion.add(AIConclusionView(summary: !result.what.isEmpty ? result.what : result.detail, recommendation: result.how))
            toolTip = result.summary
        } else {
            message.set(line)
            toolTip = nil
        }
    }
}

final class BrowsePage: PageViewController, NSMenuDelegate {
    /// 名称列之外的各列与宽度；窗口变窄时依次去掉占比条、占比、变化。
    private static let columnWidths: [(key: String, width: CGFloat)] = [("bar", 120), ("size", 92), ("share", 56), ("delta", 108)]
    private static let droppable = ["bar", "share", "delta"]
    private static let sortTitles: [(value: String, title: String)] = [
        ("size", "按文件大小"), ("delta", "按增长大小"), ("modified", "按修改时间"), ("name", "按名称"),
    ]

    /// 当前文件夹现场读取的结果。只保留这一个文件夹的内容，换文件夹时丢弃。
    private struct LiveFolder {
        let path: String
        var entries: [DirectoryEntry] = []
        /// 名称 → entries 里的位置。
        var index: [String: Int] = [:]
        var error: String?
        var permissionDenied = false
        var ownBytes = 0.0
        /// 目录内容已经读到（或读取失败）。
        var loaded = false
    }

    // 状态（位置、高亮、内容和读取进度对外只读，便于测试）
    /// 当前位置：ReportData.rootKey 是磁盘根目录，"/System"、"/usr" 是虚拟节点，其余是真实的文件夹路径。
    private(set) var path = ReportData.rootKey
    /// 从其他页面定位过来的项目：在列表里高亮。
    private(set) var highlight: String?
    private var highlightRevealed = false
    private var pendingRoute: String?
    private var sort = "size"
    private var ascending = false
    private(set) var state = BrowseState()
    private var live: LiveFolder?
    let listing = DirectoryListing()
    private let fileHistory = BrowseHistory()
    /// 整批 AI 分析开始时所在的文件夹（进度只显示在这个文件夹的摘要里）。
    private var batchPath: String?
    private var maxBytes = 1.0
    private var maxDelta = 0.0
    private var deltaTitle = "变化"
    private var renderPending = false
    private var lastRenderAt = 0.0
    private var lastRenderCost = 0.0
    private var hints: (data: ObjectIdentifier, titles: [String: String])?
    /// 修改时间的格式器：按修改时间排序时才用到，随页面释放。
    private lazy var dates = SpaceDates()
    private var subscriptions: [Subscription] = []
    private var hiddenCleanup: DispatchWorkItem?

    // 视图
    private let scroll = PageScrollView()
    private var sticky: SpaceStickyHeader?
    private let crumbs = BreadcrumbBar()
    private let folderTools = HStack(spacing: 2)
    private var emptyTrashButton: ActionButton!
    private var refreshButton: ActionButton!
    private let batchButton = AIBatchButton(group: "browse")
    private let adviceBox = BrowseAdviceBox()
    private let permissionNotice = BrowsePermissionNotice()
    private var activation: NSObjectProtocol?
    private let mapTitle = Label("磁盘空间", size: 15, weight: .semibold)
    private let mapCaption = Label("", size: 12, color: Theme.muted)
    private let map = TreemapView()
    private let mapNote = Label("", size: 12, color: Theme.muted)
    private var sortSelect: PopupSelect!
    private let trendHead = Label("", size: 12, color: Theme.muted)
    private let trendRow = TrendTileRow()
    private var trendChart: TrendChartView?
    private let trendEmpty = Label("此时间范围内暂无可比较的空间记录", size: 12, color: Theme.muted)
    private let legend = HeatLegendView()
    private let tableHolder = SpaceTableHost()
    private var table: FileTableView? { tableHolder.table }
    private var tableSignature = ""
    /// 表格里有没有“变化”一列（窗口较窄时放不下）。
    private var showsDelta = true
    private let restStack = VStack(spacing: 0)
    private var restSignature = ""
    /// 最近一次补充行用的数据：拖动列宽后按新的列宽重排。
    private var lastRest: (data: ReportData?, disk: (total: Double, free: Double))?
    private let footnote = Label("", size: 12, color: Theme.muted)

    override func loadView() {
        super.loadView()
        let savedSort = SpacePreferences.string("MacPulseBrowseSort", legacy: "mp-sort", fallback: "size")
        sort = BrowseModel.sorts.contains(savedSort) ? savedSort : "size"
        ascending = SpacePreferences.string("MacPulseBrowseDirection", legacy: "", fallback: sort == "name" ? "asc" : "desc") == "asc"

        // 固定在顶部：标题、对比时段、路径栏
        let header = PageHeader("存储感知")
        if let periods = periods { header.tools.add(PeriodControl(periods)) }
        crumbs.onOpen = { [weak self] target in self?.open(target) }
        folderTools.add(icon("arrow.up.forward.square", "在 Finder 中显示") { [weak self] in
            guard let self = self else { return }
            FileActions.reveal(self.path)
        })
        folderTools.add(icon("doc.on.doc", "复制路径") { [weak self] in
            guard let self = self else { return }
            FileActions.copyPath(self.path)
            self.toast("已复制路径：" + displayPath(self.path))
        })
        refreshButton = icon("arrow.clockwise", "刷新当前文件夹") { [weak self] in self?.reload() }
        emptyTrashButton = icon("trash", "清空废纸篓…") { [weak self] in
            guard let self else { return }
            TrashActions.request(in: self.view.window) { [weak self] _ in self?.reload() }
        }
        emptyTrashButton.contentTintColor = Theme.critical
        emptyTrashButton.isHidden = true
        folderTools.add(emptyTrashButton)
        let line = BoxView(fill: Theme.grid).constrain(width: 1, height: 16)
        let location = BoxView(fill: Theme.surface, stroke: Theme.border, radius: 9)
        let locationRow = HStack(spacing: 6)
        locationRow.add(crumbs).add(line).add(folderTools).add(refreshButton)
        crumbs.setContentHuggingPriority(.init(1), for: .horizontal)
        crumbs.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        location.addSubview(locationRow)
        locationRow.pin(to: location, insets: NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 8))
        batchButton.onNeedsSetup = { [weak self] in self?.fileContext.openAISettings() }
        batchButton.onMessage = { [weak self] text in self?.toast(text, seconds: 3) }
        let bar = SpacePageLayout.row(spacing: 10)
        bar.add(location).add(batchButton)
        let head = VStack(spacing: 10)
        head.add(header).add(bar)
        // 页头固定在顶部，下面的内容整页滚动（要先装好页头，再往滚动区里加内容）
        sticky = SpaceStickyHeader(head: head, over: scroll, in: view)

        // 当前文件夹的 AI 摘要
        adviceBox.onDetail = { [weak self] in
            guard let self = self else { return }
            AIAdviceSheet.present(path: self.path, kb: self.state.node?.kb ?? self.state.total / 1024, context: self.fileContext)
        }

        // 面积图
        let mapCard = CardView()
        let mapHeader = HStack(spacing: 8)
        mapHeader.add(mapTitle).add(InfoTip("矩形始终按当前大小排列，不受时间范围和列表排序影响。点击文件夹逐层查看，右键可在 Finder 中打开。"
            + "读取中的项目待大小可用后纳入；APFS 共享空间及扫描时间差可能造成合计差异。")).add(mapCaption).addSpacer()
        map.onOpen = { [weak self] tile in self?.tileClicked(tile) }
        map.menuProvider = { [weak self] tile in self?.menu(for: tile) }
        mapCard.content.add(mapHeader).add(map).add(mapNote)

        // 空间增长情况：趋势、图例、列表
        let listCard = CardView()
        sortSelect = PopupSelect(BrowsePage.sortTitles, selected: sort) { [weak self] value in self?.setSort(value, ascending: value == "name") }
        sortSelect.setAccessibilityLabel("空间增长情况排序")
        let listHeader = HStack(spacing: 8)
        listHeader.add(Label("空间增长情况", size: 15, weight: .semibold)).addSpacer().add(SpacePageLayout.caption("排序")).add(sortSelect)
        let trendHeader = HStack(spacing: 6)
        trendHeader.add(trendHead).add(InfoTip("按下方列表的排序展示前四个有历史的项目；时间范围同时控制图表与列表变化值。每项使用独立刻度，悬停可查看起止大小。")).addSpacer()
        let legendRow = HStack()
        legendRow.add(legend).addSpacer()
        listCard.content.add(listHeader).add(trendHeader).add(trendRow).add(trendEmpty).add(legendRow).add(tableHolder, spacingAfter: 0)
        listCard.content.add(restStack).add(footnote)
        trendRow.isHidden = true
        footnote.isHidden = true

        permissionNotice.isHidden = true
        permissionNotice.onSettings = { [weak self] in
            self?.appDelegate?.openPermission()
            NSWorkspace.shared.open(fdaURL)
        }
        permissionNotice.onRetry = { [weak self] in self?.reload() }
        scroll.stack.add(permissionNotice).add(adviceBox).add(mapCard).add(listCard)
        // 页面空白处的右键菜单（表格的行、面积图的块各有自己的菜单）
        let pageMenu = NSMenu()
        pageMenu.delegate = self
        view.menu = pageMenu
    }

    private func icon(_ symbol: String, _ tip: String, _ handler: @escaping () -> Void) -> ActionButton {
        let button = ActionButton("", symbol: symbol, style: .icon, tip: tip, handler: handler)
        button.constrain(width: 22, height: 22)
        return button
    }

    // MARK: 生命周期

    override func pageDidShow() {
        super.pageDidShow()
        hiddenCleanup?.cancel()
        hiddenCleanup = nil
        subscriptions = [
            periods?.changed.add { [weak self] in self?.render() },
            core.configChanged.add { [weak self] _ in self?.render() },
            AIAdvisor.shared.changed.add { [weak self] in self?.advisorChanged() },
            DeletedRegistry.shared.changed.add { [weak self] entry in self?.deleted(entry) },
        ].compactMap { $0 }
        applyPendingRoute()
        if activation == nil {
            activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.retryPermissionFailure()
            }
        }
        retryPermissionFailure()
        syncListing()
        advisorChanged()
        render()
    }

    override func pageDidHide() {
        super.pageDidHide()
        subscriptions.removeAll()
        stopObservingActivation()
        // 页面不可见时不再计算；回到页面后从停下的地方继续
        listing.pause()
        let cleanup = DispatchWorkItem { [weak self] in
            guard let self, !self.isCurrent else { return }
            self.listing.cancel()
            self.live = nil
            self.state = BrowseState()
            self.fileHistory.clear()
            self.hints = nil
            self.table?.setRows([])
        }
        hiddenCleanup?.cancel()
        hiddenCleanup = cleanup
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: cleanup)
    }

    /// 隐藏期间的数据更新在下次显示时一并处理。
    override func reportDidChange() {
        guard isCurrent else { return }
        applyPendingRoute()
        render()
    }

    deinit { stopObservingActivation() }

    private func stopObservingActivation() {
        if let activation { NotificationCenter.default.removeObserver(activation) }
        activation = nil
    }

    private func retryPermissionFailure() {
        guard isCurrent, state.permissionDenied, !listing.isRunning else { return }
        reload()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard table != nil, signature() != tableSignature else { return }
        // 宽度变了、放得下的列不同：不在布局过程中改动视图，下一轮再换表格
        DispatchQueue.main.async { [weak self] in if self?.isCurrent == true { self?.render() } }
    }

    // MARK: 导航

    /// 定位到某个路径：文件夹直接打开；文件则打开它所在的文件夹并高亮这一项。
    override func route(_ target: String) {
        pendingRoute = target
        applyPendingRoute()
    }

    private func applyPendingRoute() {
        guard let target = pendingRoute, isViewLoaded else { return }
        // 扫描数据还在载入：等载入之后再定位（要先知道这个路径是文件还是文件夹）
        if report?.data == nil && report?.loading == true { return }
        pendingRoute = nil
        let destination = BrowseModel.destination(for: target, data: report?.data) { candidate in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory) ? isDirectory.boolValue : nil
        }
        open(destination.path, highlight: destination.highlight)
        scroll.scrollToTop()
    }

    /// 根目录和虚拟节点只用扫描记录；其余文件夹需要现场读取。
    private var needsLive: Bool { path != ReportData.rootKey && !FinderLayout.isVirtual(path) }

    /// 打开一个文件夹。页面的滚动位置保持不变（进入子文件夹时不会跳回面积图）。
    private func open(_ target: String, highlight item: String? = nil) {
        listing.cancel()
        live = nil
        fileHistory.clear()
        path = target
        highlight = item
        highlightRevealed = false
        syncListing()
        render()
    }

    /// 刷新：真实文件夹重新读取内容与大小；根目录和虚拟节点重新载入扫描数据。
    private func reload() {
        fileHistory.clear()
        if needsLive { open(path, highlight: highlight) } else { report?.load(force: true) }
    }

    private func setSort(_ key: String, ascending direction: Bool) {
        guard BrowseModel.sorts.contains(key), key != sort || direction != ascending else { return }
        sort = key
        ascending = direction
        SpacePreferences.set(key, for: "MacPulseBrowseSort")
        SpacePreferences.set(direction ? "asc" : "desc", for: "MacPulseBrowseDirection")
        sortSelect.setItems(BrowsePage.sortTitles, selected: key)
        table?.setSort(key: key, ascending: direction)
        render()
    }

    private func rowClicked(_ row: FileRow) {
        guard !row.isFile, row.numbers["link"] == nil, fileContext.gone(row.path) == nil else { return }
        open(row.path)
    }

    private func tileClicked(_ tile: BrowseTile) {
        guard let target = tile.path else { return }
        if tile.isFile || tile.isLink { FileActions.reveal(target) } else { open(target) }
    }

    /// 右键菜单：面积图上的某一块，或（在页面空白处）当前文件夹。
    private func menu(for tile: BrowseTile?) -> NSMenu {
        let menu = NSMenu()
        fill(menu, tile: tile)
        return menu
    }

    private func fill(_ menu: NSMenu, tile: BrowseTile?) {
        menu.removeAllItems()
        if let target = tile?.path ?? (state.isRoot ? nil : path) {
            let shown = FinderLayout.finderPath(target)
            if let tile = tile, tile.isFile || tile.isLink {
                menu.addItem(SpaceMenuItem("在 Finder 中显示") { FileActions.reveal(target) })
            } else {
                menu.addItem(SpaceMenuItem("在 Finder 中打开") {
                    var isDirectory: ObjCBool = false
                    if FileManager.default.fileExists(atPath: shown, isDirectory: &isDirectory), isDirectory.boolValue {
                        NSWorkspace.shared.open(URL(fileURLWithPath: shown, isDirectory: true))
                    }
                })
            }
            menu.addItem(SpaceMenuItem("复制路径") { [weak self] in
                FileActions.copyPath(shown)
                self?.toast("已复制路径：" + displayPath(shown))
            })
            menu.addItem(.separator())
        }
        menu.addItem(SpaceMenuItem(needsLive ? "刷新当前文件夹" : "刷新当前页面") { [weak self] in self?.reload() })
    }

    /// 页面空白处的右键菜单：针对当前文件夹。
    func menuNeedsUpdate(_ menu: NSMenu) { fill(menu, tile: nil) }

    // MARK: 现场读取

    /// 让现场读取与当前位置一致：需要读取而还没开始就开始，暂停中的继续。只在页面可见时进行。
    private func syncListing() {
        guard isCurrent, needsLive else { return }
        if let folder = live, folder.path == path {
            listing.resume()
            return
        }
        let target = path
        live = LiveFolder(path: target)
        listing.start(target, listed: { [weak self] contents, error in
            guard let self = self, self.live?.path == target else { return }
            self.live?.loaded = true
            self.live?.error = error?.message
            self.live?.permissionDenied = error?.permissionDenied ?? false
            if let contents = contents {
                self.live?.entries = contents.entries
                self.live?.ownBytes = contents.ownBytes
                self.live?.index = Dictionary(contents.entries.enumerated().map { ($1.name, $0) }, uniquingKeysWith: { first, _ in first })
            }
            self.scheduleRender()
        }, sized: { [weak self] sizes in
            guard let self = self, self.live?.path == target else { return }
            for size in sizes {
                guard let index = self.live?.index[size.name] else { continue }
                self.live?.entries[index].size = size.bytes
                self.live?.entries[index].partial = !size.complete
                self.live?.entries[index].permissionDenied = size.permissionDenied
            }
            self.scheduleRender()
        }, finished: { [weak self] in self?.scheduleRender() })
    }

    /// 删除了当前文件夹里的项目：从列表中去掉，不必把整个文件夹重算一遍。
    private func deleted(_ entry: DeletedRegistry.Entry) {
        if entry.mode == "restored" {
            // 从清理历史放回原处的项目：重新读取它所在的文件夹
            if let folder = live, (entry.path as NSString).deletingLastPathComponent == folder.path { open(path, highlight: highlight); return }
            render()
            return
        }
        if var folder = live, folder.loaded, (entry.path as NSString).deletingLastPathComponent == folder.path,
           let index = folder.index[(entry.path as NSString).lastPathComponent] {
            folder.entries.remove(at: index)
            folder.index = Dictionary(folder.entries.enumerated().map { ($1.name, $0) }, uniquingKeysWith: { first, _ in first })
            live = folder
        }
        render()
    }

    /// 陆续算出的大小合并刷新：两次刷新至少间隔上一次耗时的 8 倍，项目很多的文件夹也不会占住主线程。
    private func scheduleRender() {
        guard !renderPending else { return }
        renderPending = true
        let wait = max(0, lastRenderAt + max(0.1, lastRenderCost * 8) - CFAbsoluteTimeGetCurrent())
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self = self else { return }
            self.renderPending = false
            if self.isCurrent { self.render() }
        }
    }

    // MARK: 刷新界面

    private func hintTitles(_ data: ReportData) -> [String: String] {
        if let cached = hints, cached.data == ObjectIdentifier(data) { return cached.titles }
        let titles = Dictionary(data.hints.map { ($0.path, $0.title) }, uniquingKeysWith: { first, _ in first })
        hints = (ObjectIdentifier(data), titles)
        return titles
    }

    private func render() {
        guard isViewLoaded else { return }
        let started = CFAbsoluteTimeGetCurrent()
        let data = report?.data
        let selection = periods
        let disk: (total: Double, free: Double) = data.map { ($0.latest.total, $0.latest.free) } ?? diskSpace() ?? (0, 0)
        let found = live.flatMap { $0.loaded ? BrowseLive(entries: $0.entries, error: $0.error, ownBytes: $0.ownBytes,
                                                       permissionDenied: $0.permissionDenied) : nil }
        state = BrowseModel.state(path: path, data: data, disk: disk, live: needsLive ? found : nil, sort: sort, ascending: ascending) { node in
            data.flatMap { selection?.delta(node, in: $0) }
        }
        let period = data.flatMap { selection?.period(in: $0) }
        let context = fileContext

        // 路径栏与当前位置的操作
        crumbs.set(FinderLayout.crumbs(for: path, volumeName: data?.volumeName ?? "", home: data?.home ?? NSHomeDirectory()))
        folderTools.isHidden = state.isRoot
        emptyTrashButton.isHidden = path != TrashActions.store.root.path
        emptyTrashButton.isEnabled = !TrashActions.busy
        refreshButton.toolTip = needsLive ? "刷新当前文件夹（重新读取内容与大小）" : "刷新当前页面（重新载入扫描数据）"
        refreshButton.setAccessibilityLabel(needsLive ? "刷新当前文件夹" : "刷新当前页面")
        renderAdvice()
        if state.permissionDenied && permissionNotice.isHidden { scroll.scrollToTop() }
        permissionNotice.isHidden = !state.permissionDenied

        // 面积图
        mapTitle.set(state.isRoot ? "磁盘空间" : "空间分布")
        mapCaption.set(state.isRoot
            ? "\(data?.volumeName ?? "Macintosh HD") · 可用 \(formatBytes(disk.free)) · 共 \(formatBytes(disk.total))"
            : "\(state.allItems.count) 个项目 · \(state.amountText)")
        map.emptyText = state.loading || state.pending ? "正在计算实际占用…" : "暂无可展示的空间数据"
        map.tiles = BrowseModel.tiles(state, path: path, free: disk.free) { context.gone($0) != nil }
        mapNote.set(state.mapNote)

        renderTrend(data, period)
        renderTable(data, period, context)
        renderRest(data, disk)
        revealHighlight()
        lastRenderAt = CFAbsoluteTimeGetCurrent()
        lastRenderCost = lastRenderAt - started
    }

    private func advisorChanged() {
        if let batch = AIAdvisor.shared.batch, batch.group == "browse" {
            if batchPath == nil { batchPath = path }
        } else {
            batchPath = nil
        }
        renderAdvice()
    }

    private func renderAdvice() {
        adviceBox.isHidden = path == ReportData.rootKey
        guard !adviceBox.isHidden else { return }
        var progress = ""
        if let batch = AIAdvisor.shared.batch, batch.group == "browse", batchPath == path {
            progress = batch.stopping ? "正在停止分析…" : "正在统一分析，完成后显示全部建议 · 再次点击「AI 分析建议」可停止"
        }
        adviceBox.show(AIAdvisor.shared.state(of: path), progress: progress)
    }

    /// 趋势：按列表的排序取前四个有历史的项目；没有时画当前文件夹自己的走势。
    private func renderTrend(_ data: ReportData?, _ period: ReportPeriod?) {
        trendHead.set("当前位置 " + state.locationText + (period.map { " · " + $0.label } ?? ""))
        var series: [(item: BrowseItem, points: [(t: Double, value: Double)])] = []
        if let data = data, let selection = periods {
            let candidates = Array(state.allItems.filter { !$0.live && !$0.isLink }.prefix(4))
            fileHistory.load(candidates.filter { data.history[$0.path] == nil }.map(\.path), data: data) { [weak self] in
                self?.scheduleRender()
            }
            for item in state.allItems where !item.live {
                let saved = selection.series(item.path, in: data)
                let points = saved.isEmpty ? fileHistory.series(item.path, from: selection.start(reference: data.latest.ts, in: data)) : saved
                guard points.count > 1 else { continue }
                series.append((item, points))
                if series.count == 4 { break }
            }
        }
        trendRow.isHidden = series.isEmpty
        for (tile, entry) in zip(trendRow.prepare(series.count), series) {
            let first = entry.points[0], last = entry.points[entry.points.count - 1]
            tile.set(name: entry.item.name, points: entry.points, bytes: entry.item.bytes, delta: entry.item.delta.map { $0 * 1024 },
                     tip: FinderLayout.finderPath(entry.item.path) + "\n\(formatDateTime(first.t))：\(formatBytes(first.value))\n\(formatDateTime(last.t))：\(formatBytes(last.value))", isFile: entry.item.isFile)
            let target = entry.item
            tile.onClick = { [weak self] in
                if target.isFile { FileActions.reveal(target.path) } else { self?.open(target.path) }
            }
        }
        var own: [(t: Double, value: Double)] = []
        if series.isEmpty, let data = data, let node = state.node, let selection = periods { own = selection.series(node.path, in: data) }
        if own.count > 1 {
            if trendChart == nil {
                let chart = TrendChartView(height: 112)
                trendChart = chart
                // 放在“暂无记录”说明的位置
                if let content = trendEmpty.superview as? VStack, let index = content.arrangedSubviews.firstIndex(of: trendEmpty) {
                    content.insertArrangedSubview(chart, at: index)
                    chart.leadingAnchor.constraint(equalTo: content.leadingAnchor).isActive = true
                    chart.trailingAnchor.constraint(equalTo: content.trailingAnchor).isActive = true
                }
            }
            trendChart?.points = own
        }
        trendChart?.isHidden = own.count <= 1
        trendEmpty.isHidden = !series.isEmpty || own.count > 1
    }

    private var visibleColumns: [String] {
        SpaceColumns.fitting(BrowsePage.columnWidths, droppable: BrowsePage.droppable, available: tableHolder.bounds.width)
    }

    private func signature() -> String { deltaTitle + "|" + visibleColumns.joined(separator: ",") }

    /// 表格的列在创建时确定：“变化”一列的标题（含时段）或放得下的列变化时重新创建（只有可见的行会重建视图）。
    private func ensureTable() -> FileTableView {
        let wanted = signature()
        if let table = table, wanted == tableSignature { return table }
        tableSignature = wanted
        let width = Dictionary(uniqueKeysWithValues: BrowsePage.columnWidths.map { ($0.key, $0.width) })
        let visible = visibleColumns
        showsDelta = visible.contains("delta")
        let columns: [FileTableView.Column] = visible.map { key in
            let size = width[key] ?? 90
            switch key {
            case "bar":
                return .init(key: key, title: "", width: size, sortable: false, make: { ShareBarView() }, update: { [weak self] view, row in
                    let bytes = row.numbers["bytes"] ?? 0
                    (view as? ShareBarView)?.fraction = bytes > 0 ? bytes / max(1, self?.maxBytes ?? 1) : nil
                })
            case "share":
                return .init(key: key, title: "占比", width: size, sortable: false,
                             text: { [weak self] row in SpaceText.share(row.numbers["bytes"], of: self?.state.total ?? 0) }, color: { _ in Theme.muted })
            case "delta":
                return .init(key: key, title: deltaTitle, width: size, make: { HeatValueView() },
                             update: { [weak self] view, row in self?.fillDelta(view, row) })
            default:
                return .init(key: key, title: "大小", width: size, make: { HeatValueView() },
                             update: { [weak self] view, row in self?.fillSize(view, row) })
            }
        }
        // 默认保留十行，更多项目在列表内部滚动。
        let fresh = FileTableView(columns: columns, maximumHeight: 24 + FileTableView.rowHeight * 10 + 2)
        fresh.storageWording = true
        fresh.context = { [weak self] in self?.fileContext ?? FileContext() }
        fresh.onOpen = { [weak self] row in self?.rowClicked(row) }
        fresh.onSort = { [weak self] key, direction in self?.setSort(key, ascending: direction) }
        fresh.onColumnsResized = { [weak self] in
            guard let self = self, let last = self.lastRest else { return }
            self.renderRest(last.data, last.disk)
        }
        fresh.setSort(key: sort, ascending: ascending)
        tableHolder.install(fresh)
        return fresh
    }

    /// “大小”一列：还在计算的写“计算中…”，只读到一部分的加“≥”。这一列始终存在，所以整行的高亮也由它负责；
    /// 窗口较窄、放不下“变化”一列时，变化写在大小下面（旧界面里这一列从不隐藏）。
    private func fillSize(_ view: NSView, _ row: FileRow) {
        guard let cell = view as? HeatValueView else { return }
        if let bytes = row.numbers["bytes"] {
            var content = HeatValueView.Content(text: (row.numbers["partial"] == nil ? "" : "≥ ") + formatBytes(bytes), tone: .ink, weight: .regular)
            if !showsDelta, row.numbers["live"] == nil, let delta = row.numbers["delta"].map({ $0 * 1024 }),
               row.isFile ? delta != 0 : abs(delta) >= 1e6 {
                content.note = BrowseModel.changeText(bytes: delta, isFile: row.isFile)
                content.noteTone = delta > 0 ? .up : .down
            }
            if !showsDelta, row.numbers["live"] != nil {
                content.note = "无历史"
                content.noteTone = .muted
            }
            cell.content = content
        } else {
            let unavailable = state.error != nil || row.numbers["partial"] != nil
            cell.content = HeatValueView.Content(text: unavailable ? "无法读取" : "计算中…", tone: .muted, weight: .regular)
        }
        cell.rowHighlighted = highlight == row.path
    }

    /// “变化”一列：有扫描记录的项目显示所选时段内的变化和热力条。
    private func fillDelta(_ view: NSView, _ row: FileRow) {
        guard let cell = view as? HeatValueView else { return }
        if row.numbers["live"] != nil {
            cell.content = HeatValueView.Content(text: "无历史", tone: .muted, weight: .regular)
            cell.toolTip = "当前大小来自现场读取。此项目未被历史扫描记录，无法计算所选时段内的增长。"
        } else {
            let bytes = row.numbers["delta"].map { $0 * 1024 }
            let value = bytes ?? 0
            let changed = row.isFile ? value != 0 : abs(value) >= 1e6
            cell.content = HeatValueView.Content(text: BrowseModel.changeText(bytes: bytes, isFile: row.isFile), tone: !changed ? .muted : value > 0 ? .up : .down,
                                                 weight: abs(value) >= 1e9 ? .bold : .medium, heat: HeatScale.fraction(bytes, max: maxDelta))
            cell.toolTip = nil
        }
    }

    private func renderTable(_ data: ReportData?, _ period: ReportPeriod?, _ context: FileContext) {
        deltaTitle = period.map { formatSpan($0.span) + "变化" } ?? "变化"
        let table = ensureTable()
        maxBytes = max(1, state.items.reduce(0) { max($0, $1.bytes ?? 0) })
        maxDelta = HeatScale.maxAbs(state.items.map { $0.live ? nil : $0.delta.map { $0 * 1024 } })
        // 图例说明“变化”一列的热力条：这一列因为窗口太窄没有显示时一并隐藏
        if maxDelta >= 1e6 && visibleColumns.contains("delta") { legend.show(rate: false) } else { legend.hide() }
        let titles = data.map(hintTitles) ?? [:]
        let rows: [FileRow] = state.items.map { item in
            // 名称下方的小字：旧界面里是名称旁的标签（带悬停说明），表格的名称单元格放不了标签，所以把话说全
            var tags: [String] = []
            if item.hidden { tags.append("Finder 中默认隐藏") }
            if item.isLink { tags.append("替身 / 链接") }
            if let title = titles[item.path] { tags.append(title) }
            if sort == "modified", let modified = item.modified { tags.append("修改于 " + dates.text(modified)) }
            var row = FileRow(path: item.path, kb: (item.bytes ?? 0) / 1024, isFile: item.isFile || item.isLink, name: item.name,
                              detail: tags.joined(separator: " · "), allowDelete: !item.isLink, allowAI: !item.isLink)
            if let bytes = item.bytes { row.numbers["bytes"] = bytes }
            if let delta = item.delta { row.numbers["delta"] = delta }
            if item.partial { row.numbers["partial"] = 1 }
            if item.live { row.numbers["live"] = 1 }
            if item.isLink { row.numbers["link"] = 1 }
            return row
        }

        // 列表为空或还不完整时的说明
        var empty = "", notes: [String] = []
        if let error = fileHistory.error { notes.append("文件趋势读取失败，点击刷新重试（\(error)）") }
        if state.items.contains(where: { $0.isFile && $0.live }) {
            notes.append("标为「无历史」的文件未被过去的扫描记录，当前可查看实际大小")
        }
        if state.hiddenCount > 0 { notes.append("另有 \(state.hiddenCount) 个较小的项目未显示") }
        let reading = state.loading ? "正在读取…" : state.error.map { "无法读取：" + $0 }
        if rows.isEmpty {
            if let reading = reading {
                empty = reading
            } else if state.isRoot {
                empty = ScanDataNotice.message(report) ?? ((data?.scanCount ?? 0) == 0 ? ScanDataNotice.noScan : "")
            } else if live?.loaded == true {
                empty = "空文件夹"
            } else {
                let minimum = SpacePreferences.number("min_dir_mb", live: core.config, snapshot: data?.config, fallback: 10)
                empty = "没有大于 \(SpaceText.number(minimum)) MB 的子目录"
            }
        } else if let reading = reading {
            notes.append(reading)
        }
        tableHolder.emptyText = rows.isEmpty ? empty : nil
        table.setRows(rows)
        footnote.set(notes.joined(separator: " · "))
        footnote.isHidden = notes.isEmpty

        // 整页 AI 分析：当前文件夹连同列表中的项目（根目录不提供）
        var paths: [String] = []
        if !state.isRoot {
            paths.append(path)
            paths += state.items.filter { !$0.isLink && context.gone($0.path) == nil }.map(\.path)
        }
        batchButton.setPaths(paths)
    }

    /// 列表末尾的补充行：系统保留空间、未统计的部分等。
    private func renderRest(_ data: ReportData?, _ disk: (total: Double, free: Double)) {
        lastRest = (data, disk)
        let rows = BrowseModel.rest(path: path, data: data, disk: disk)
        let visible = visibleColumns
        // 右侧留出表格里其余各列的宽度，大小与占比和表格里的列对齐（按表格当前的实际列宽，列宽可以拖动）
        let showsShare = visible.contains("share")
        let anchor = showsShare ? "share" : "size"
        let trailing = table?.trailingWidth(after: anchor)
            ?? SpaceColumns.trailing(after: anchor, in: visible, widths: BrowsePage.columnWidths)
        let sizeWidth = table?.width(of: "size") ?? 92, shareWidth = table?.width(of: "share") ?? 56
        let signature = rows.map { "\($0.label)|\($0.bytes ?? -1)|\($0.tip ?? "")" }.joined(separator: "\n")
            + "#\(state.total)|\(visible)|\(Int(trailing))|\(Int(sizeWidth))|\(Int(shareWidth))"
        guard signature != restSignature else { return }
        restSignature = signature
        restStack.removeAll()
        restStack.isHidden = rows.isEmpty
        for (index, rest) in rows.enumerated() {
            if index > 0 { restStack.add(Divider()) }
            let share = showsShare ? SpaceText.share(rest.bytes.flatMap { $0 > 0 ? $0 : nil }, of: state.total) : nil
            var action: (() -> Void)?
            if let tab = rest.cleanupTab { action = { [weak self] in self?.windowController?.showPage("cleanup", route: tab) } }
            restStack.add(BrowseRestRow(rest, share: share, trailing: trailing, sizeWidth: sizeWidth, shareWidth: shareWidth, action: action))
        }
    }

    /// 把高亮的项目滚到看得见的位置（找到它之后只滚一次）。
    private func revealHighlight() {
        guard let target = highlight, !highlightRevealed, let table = table,
              let index = table.currentRows.firstIndex(where: { $0.path == target }) else { return }
        highlightRevealed = true
        DispatchQueue.main.async { [weak self, weak table] in
            guard let self = self, let table = table, self.highlight == target else { return }
            self.view.layoutSubtreeIfNeeded()
            // 表格完全展开：按行号算出这一行在表格里的位置（表头 24 点），让页面滚到那里。
            // 上方多留出页头的高度（页头盖在滚动区顶部），下方留两行。
            let top = 24 + CGFloat(index) * FileTableView.rowHeight
            let above = (self.sticky?.bounds.height ?? 0) + 12, below = FileTableView.rowHeight * 2
            let y = table.isFlipped ? top - above : table.bounds.height - top - FileTableView.rowHeight - below
            table.scrollToVisible(NSRect(x: 0, y: y, width: table.bounds.width, height: FileTableView.rowHeight + above + below))
        }
    }
}
