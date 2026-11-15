// 应用卸载页：左侧列出已安装应用，右侧显示所选应用的本体与关联文件。
// 勾选后经原生确认框移到废纸篓；还可以请 AI 对关联文件的归属与删除影响给出建议。
// 应用清单只在页面第一次显示时读取；页面没有任何定时器，隐藏后不做周期性工作。

import AppKit

/// 本页对 `maintenanceBusy` 的占用，对应旧外壳里的两个状态：读取（应用清单、扫描）可以并行，用计数；
/// 移到废纸篓则是独占的。整个程序只有一份：页面随窗口释放后，还没结束的操作仍然能正确归还，
/// 重新打开的页面也知道上一次的操作还在进行。
private enum CleanerMaintenance {
    private static var reads = 0
    private static var trashing = false

    /// 只执行一次的归还动作。
    private static func once(_ body: @escaping () -> Void) -> () -> Void {
        var done = false
        return {
            guard !done else { return }
            done = true
            body()
        }
    }

    /// 有清理正在进行：本页的移到废纸篓，或别处占用着 `maintenanceBusy`（不是本页的读取）。
    static func cleaning(_ delegate: AppDelegate?) -> Bool {
        trashing || (reads == 0 && delegate?.maintenanceBusy == true)
    }

    /// 开始读取应用清单或扫描；有清理正在进行时返回 nil。返回的闭包在读取结束时调用。
    static func beginRead(_ delegate: AppDelegate?) -> (() -> Void)? {
        guard !cleaning(delegate) else { return nil }
        reads += 1
        delegate?.maintenanceBusy = true
        return once {
            reads -= 1
            if reads == 0 && !trashing { delegate?.maintenanceBusy = false }
        }
    }

    /// 此刻能否开始移到废纸篓：没有任何磁盘扫描、数据重新生成、应用清单读取、应用扫描或其他清理在进行。
    static func isIdle(_ delegate: AppDelegate?, reportLoading: Bool) -> Bool {
        reads == 0 && !trashing && delegate?.maintenanceBusy != true && delegate?.scanProcess == nil && !reportLoading
    }

    /// 占用到整个移到废纸篓的流程结束（校验、确认、执行）。调用前先用 `isIdle` 确认。
    static func beginTrash(_ delegate: AppDelegate?) -> () -> Void {
        trashing = true
        delegate?.maintenanceBusy = true
        return once {
            trashing = false
            if reads == 0 { delegate?.maintenanceBusy = false }
        }
    }
}

/// 页面主体的外框：圆角内裁掉左侧栏的底色。
private final class ClippedCard: BoxView {
    override func updateLayer() {
        super.updateLayer()
        layer?.masksToBounds = true
    }
}

final class ApplicationsPage: PageViewController {
    private let session = AppCleanerSession(formatBytes: formatBytes, displayPath: displayPath)

    // 左侧：应用清单
    private let appSearch = AppCleanerSearchField(placeholder: "搜索应用…", label: "搜索已安装应用")
    private var sensitivitySelect: PopupSelect!
    private var refreshButton: ActionButton!
    private let contentOption = NSButton(checkboxWithTitle: "搜索 Spotlight 内容索引", target: nil, action: nil)
    private let scanNote = Label("", size: 11, color: Theme.muted, lines: 0)
    private let listError = Label("", size: 12, color: Theme.critical, lines: 0)
    private let listWarnings = Label("", size: 11, color: Theme.muted, lines: 4)
    private let appList = AppCleanerAppList()

    // 右侧：扫描结果
    private let fileSearch = AppCleanerSearchField(placeholder: "搜索关联文件…", label: "搜索关联文件")
    private var aiButton: ActionButton!
    private let errorLabel = Label.selectable("", size: 12, color: Theme.critical)
    private let statusLabel = Label("", size: 12, color: Theme.ink2, lines: 0)
    private let empty = AppCleanerEmptyView()
    private let resultView = VStack(spacing: 8)
    private let headingIcon = NSImageView()
    private let headingTitle = Label("", size: 18, weight: .semibold)
    private let headingSubtitle = Label("", size: 12, color: Theme.muted)
    private let foundLabel = Label("", size: 12.5, color: Theme.ink2, digits: true)
    private let shownLabel = Label("", size: 11.5, color: Theme.muted, digits: true)
    private let engineLabel = Label("", size: 11, color: Theme.muted)
    private var notesToggle: AppCleanerDisclosureButton!
    private var aiToggle: AppCleanerDisclosureButton!
    private let notesBox = AppCleanerNoteBox()
    private let aiBox = AppCleanerNoteBox()
    private let chips = AppCleanerChips()
    private let fileList = AppCleanerFileList()
    private let listEmpty = AppCleanerEmptyView()
    private let footer = VStack(spacing: 10)
    private let selectAllBox = NSButton(checkboxWithTitle: "已选 0 项", target: nil, action: nil)
    private var trashButton: ActionButton!

    private var notesOpen = false
    private var aiOpen = false
    private var shownHeadingPath = ""
    private var scanProcess: Process?
    private var scanCancelled = false
    /// 等应用清单读完后要定位的应用（见 route）。
    private var pendingRoute: String?
    /// 截图用：扫描完成后要应用的展示选项。
    private var previewOptions: Set<String> = []

    deinit {
        // 窗口关闭后扫描结果已无人查看；移到废纸篓的操作不在这里取消
        if let process = scanProcess, process.isRunning { process.terminate() }
    }

    // MARK: 界面

    override func loadView() {
        super.loadView()
        let header = PageHeader("应用卸载")
        let card = ClippedCard(fill: Theme.surface, stroke: Theme.border, radius: Theme.cardRadius)
        let sidebar = buildSidebar(), result = buildResult()
        let line = BoxView(fill: Theme.grid)
        view.addSubview(header)
        view.addSubview(card)
        card.addSubview(sidebar)
        card.addSubview(line)
        card.addSubview(result)
        let padding = Theme.pagePadding
        // 左侧栏宽 200–264：窗口较窄时先压缩它，给文件列表留出位置。这两个“希望”的优先级都低于
        // “窗口保持当前大小”（500），否则切换到本页时会把窗口撑大
        let sidebarWidth = sidebar.widthAnchor.constraint(equalToConstant: 264)
        sidebarWidth.priority = .init(480)
        let resultWidth = result.widthAnchor.constraint(greaterThanOrEqualToConstant: 360)
        resultWidth.priority = .init(490)
        // 多行文字随所在区域的宽度换行，不能反过来把窗口撑宽
        for label in [scanNote, listError, listWarnings, errorLabel, statusLabel] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.topAnchor, constant: 18),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: padding),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -padding),
            card.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 14),
            card.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: padding),
            card.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -padding),
            card.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -20),
            sidebar.leadingAnchor.constraint(equalTo: card.leadingAnchor), sidebar.topAnchor.constraint(equalTo: card.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: card.bottomAnchor), sidebarWidth,
            sidebar.widthAnchor.constraint(greaterThanOrEqualToConstant: 200), sidebar.widthAnchor.constraint(lessThanOrEqualToConstant: 264),
            line.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor), line.widthAnchor.constraint(equalToConstant: 1),
            line.topAnchor.constraint(equalTo: card.topAnchor), line.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            result.leadingAnchor.constraint(equalTo: line.trailingAnchor), result.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            result.topAnchor.constraint(equalTo: card.topAnchor), result.bottomAnchor.constraint(equalTo: card.bottomAnchor), resultWidth,
        ])
        render()
    }

    private func buildSidebar() -> NSView {
        appSearch.onChange = { [weak self] text in
            guard let self = self else { return }
            self.session.search = text
            self.renderApps()
        }
        sensitivitySelect = PopupSelect(AppCleanerSession.sensitivities, selected: session.sensitivity) { [weak self] value in
            guard let self = self else { return }
            self.session.setSensitivity(value)
            self.render()
        }
        sensitivitySelect.toolTip = "用于下一次应用扫描"
        sensitivitySelect.setAccessibilityLabel("关联文件匹配范围")
        refreshButton = ActionButton("刷新") { [weak self] in self?.loadApps(refresh: true) }
        refreshButton.controlSize = .small
        refreshButton.font = Theme.font(11.5)
        contentOption.target = self
        contentOption.action = #selector(contentOptionChanged)
        contentOption.controlSize = .small
        contentOption.font = Theme.font(11.5)
        contentOption.toolTip = "仅在深度模式下查询本机 Spotlight 内容索引，AI 不读取文件内容"
        appList.onSelect = { [weak self] app in self?.scan(app) }
        let tools = HStack(spacing: 6)
        tools.add(Label("匹配范围", size: 11.5, color: Theme.muted)).add(sensitivitySelect).addSpacer().add(refreshButton)
        let stack = VStack(spacing: 8, insets: NSEdgeInsets(top: 14, left: 12, bottom: 10, right: 12))
        stack.add(appSearch).add(tools).add(contentOption, fill: false).add(scanNote).add(listError).add(listWarnings).add(appList)
        let pane = BoxView(fill: Theme.hover)
        pane.addSubview(stack)
        stack.pin(to: pane)
        return pane
    }

    private func buildResult() -> NSView {
        fileSearch.onChange = { [weak self] text in
            guard let self = self else { return }
            self.session.fileSearch = text
            self.renderResult()
        }
        aiButton = ActionButton("AI 深度建议", symbol: "sparkles", tip: "使用已配置的 AI 接口，分析文件归属与删除影响") { [weak self] in self?.aiClicked() }
        errorLabel.maximumNumberOfLines = 8
        empty.onAction = { [weak self] in self?.cancelScan() }
        let toolbar = HStack(spacing: 10)
        toolbar.add(fileSearch).add(aiButton)

        // 应用名称与概要
        headingIcon.imageScaling = .scaleProportionallyUpOrDown
        headingIcon.constrain(width: 40, height: 40)
        let titles = VStack(spacing: 2)
        titles.add(headingTitle, fill: false).add(headingSubtitle, fill: false)
        foundLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        shownLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let overview = VStack(spacing: 2, alignment: .trailing)
        overview.add(foundLabel, fill: false).add(shownLabel, fill: false)
        let heading = HStack(spacing: 12)
        heading.add(headingIcon).add(titles).addSpacer(minimum: 8).add(overview)

        // 规则来源与可展开的说明
        notesToggle = AppCleanerDisclosureButton(color: Theme.muted) { [weak self] in
            guard let self = self else { return }
            self.notesOpen.toggle()
            self.renderResult()
        }
        aiToggle = AppCleanerDisclosureButton(color: Theme.accent) { [weak self] in
            guard let self = self else { return }
            self.aiOpen.toggle()
            self.renderResult()
        }
        let info = HStack(spacing: 14)
        info.add(engineLabel).addSpacer(minimum: 8).add(aiToggle).add(notesToggle)
        chips.onSelect = { [weak self] kind in
            guard let self = self else { return }
            self.session.setCategory(kind)
            self.renderResult()
        }

        // 文件列表
        fileList.onSelect = { [weak self] item, on in
            guard let self = self else { return }
            self.session.setSelected(item, on)
            self.renderResult()
        }
        fileList.onExpand = { [weak self] item, open in
            guard let self = self else { return }
            self.session.setExpanded(item, open)
            self.renderResult()
        }
        fileList.onReveal = { item in FileActions.reveal(item.path) }
        let listArea = NSView()
        listArea.translatesAutoresizingMaskIntoConstraints = false
        listArea.addSubview(fileList)
        listArea.addSubview(listEmpty)
        fileList.pin(to: listArea)
        listEmpty.pin(to: listArea)
        // 窗口很矮时先压缩展开的说明，再压缩列表，都不把窗口撑高
        let listHeight = listArea.heightAnchor.constraint(greaterThanOrEqualToConstant: 76)
        listHeight.priority = .init(495)
        listHeight.isActive = true

        // 选择与移到废纸篓
        selectAllBox.target = self
        selectAllBox.action = #selector(selectAllClicked)
        selectAllBox.allowsMixedState = true
        selectAllBox.font = Theme.digits(12)
        selectAllBox.toolTip = "选择或取消当前列表中可清理的项目"
        selectAllBox.setAccessibilityLabel("选择全部可清理项目")
        trashButton = ActionButton("移到废纸篓…", symbol: "trash", style: .destructive, tip: "经原生窗口确认后，将所选文件移到废纸篓") { [weak self] in
            self?.trashSelected()
        }
        let selection = HStack(spacing: 10)
        selection.add(selectAllBox).addSpacer(minimum: 8).add(trashButton)
        footer.add(Divider()).add(selection)

        resultView.add(heading).add(info).add(aiBox).add(notesBox).add(chips).add(listArea).add(footer)
        resultView.setCustomSpacing(10, after: info)
        let body = NSView()
        body.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(resultView)
        body.addSubview(empty)
        resultView.pin(to: body)
        empty.pin(to: body)
        let column = VStack(spacing: 10, insets: NSEdgeInsets(top: 16, left: 20, bottom: 14, right: 20))
        column.add(toolbar).add(errorLabel).add(statusLabel).add(body)
        let pane = NSView()
        pane.translatesAutoresizingMaskIntoConstraints = false
        pane.addSubview(column)
        column.pin(to: pane)
        return pane
    }

    // MARK: 显示状态

    private func render() {
        guard isViewLoaded else { return }
        let idle = session.busy == .none
        sensitivitySelect.isEnabled = idle
        let refreshTitle = session.loading ? "读取中…" : "刷新"
        if refreshButton.title != refreshTitle { refreshButton.title = refreshTitle }
        refreshButton.isEnabled = !session.loading && idle
        contentOption.isHidden = session.sensitivity != "deep"
        contentOption.isEnabled = idle
        contentOption.state = session.searchTextContent ? .on : .off
        scanNote.set(session.sensitivityNote)
        listError.set(session.listError)
        listError.isHidden = session.listError.isEmpty
        let warnings = session.listWarnings.joined(separator: "\n")
        listWarnings.set(warnings)
        listWarnings.isHidden = warnings.isEmpty
        listWarnings.toolTip = warnings
        renderApps()
        renderResult()
    }

    private func renderApps() {
        guard isViewLoaded else { return }
        appList.isEnabled = session.busy == .none
        appList.update(groups: session.appGroups, selectedPath: session.appPath, placeholder: session.appListPlaceholder) { [session] app in
            session.sizeText(for: app)
        }
    }

    private func renderResult() {
        guard isViewLoaded else { return }
        let state = session
        fileSearch.setText(state.fileSearch)
        fileSearch.isEnabled = !(state.scan == nil || state.busy == .scan || state.busy == .trash)
        let ai = state.aiButton
        if aiButton.title != ai.title { aiButton.title = ai.title }
        aiButton.isEnabled = ai.enabled
        errorLabel.set(state.error)
        errorLabel.isHidden = state.error.isEmpty
        errorLabel.toolTip = state.error
        statusLabel.set(state.status)
        statusLabel.isHidden = state.status.isEmpty

        if state.busy == .scan {
            empty.show(symbol: nil, title: "正在查找关联文件", detail: "在本机查找应用及其关联文件，请稍候。",
                       action: scanCancelled ? "正在取消…" : "取消扫描", actionEnabled: !scanCancelled)
            empty.isHidden = false
            resultView.isHidden = true
            return
        }
        guard let scan = state.scan else {
            empty.show(symbol: "app.dashed", title: "选择一个应用", detail: "从左侧选择应用，查看程序本体、缓存和关联数据。")
            empty.isHidden = false
            resultView.isHidden = true
            return
        }
        empty.isHidden = true
        resultView.isHidden = false

        if shownHeadingPath != scan.appPath {
            shownHeadingPath = scan.appPath
            headingIcon.image = AppIconCache.shared.icon(forApp: scan.appPath, size: 40)
        }
        headingTitle.set(scan.appName.isEmpty ? "应用关联文件" : scan.appName)
        headingSubtitle.set([scan.appVersion, scan.appBundleID].filter { !$0.isEmpty }.joined(separator: " · "))
        headingSubtitle.toolTip = scan.appPath
        let overview = state.overview
        foundLabel.set(overview.found)
        shownLabel.set(overview.shown)
        let engine = state.engineLine
        engineLabel.set(engine?.text ?? "")
        engineLabel.toolTip = engine?.tip
        notesToggle.set(title: "扫描范围与隐私", open: notesOpen)
        notesBox.isHidden = !notesOpen
        if notesOpen { notesBox.set(state.notes) }
        if let summary = state.aiSummary {
            aiToggle.isHidden = false
            aiToggle.set(title: summary.title, open: aiOpen)
            aiBox.isHidden = !aiOpen
            if aiOpen { aiBox.set([summary.summary, summary.footer]) }
        } else {
            aiToggle.isHidden = true
            aiBox.isHidden = true
        }

        let items = state.items, visible = state.visibleItems
        chips.isHidden = items.isEmpty
        if !items.isEmpty { chips.set([(key: "all", title: "全部文件")] + state.kinds.map { (key: $0, title: $0) }, selected: state.category) }
        fileList.update(visible, session: state)
        fileList.isHidden = visible.isEmpty
        listEmpty.isHidden = !visible.isEmpty
        if items.isEmpty {
            let text = state.emptyResult
            listEmpty.show(symbol: "folder", title: text.title, detail: text.text)
        } else if visible.isEmpty {
            listEmpty.show(symbol: "magnifyingglass", title: "没有匹配的文件", detail: "试试其他名称、路径或文件分类。")
        }
        footer.isHidden = items.isEmpty
        let all = state.selectAll
        selectAllBox.state = all.state == .on ? .on : all.state == .mixed ? .mixed : .off
        selectAllBox.isEnabled = all.enabled
        let selectionText = state.selectionText
        if selectAllBox.title != selectionText { selectAllBox.title = selectionText }
        let trashTitle = state.busy == .trash ? "正在处理…" : "移到废纸篓…"
        if trashButton.title != trashTitle { trashButton.title = trashTitle }
        trashButton.isEnabled = state.busy == .none && !state.selectedItems.isEmpty
    }

    // MARK: 生命周期与跳转

    override func pageDidShow() {
        super.pageDidShow()
        empty.setAnimating(true)
        if session.needsInitialLoad { loadApps(refresh: false) }
    }

    override func pageDidHide() {
        super.pageDidHide()
        empty.setAnimating(false)
    }

    /// 定位到一个应用并开始扫描：`target` 是应用的路径。
    /// 离屏截图时可以在路径后用“|”附加展示选项（只改变显示，不调用 AI 接口，也不移动任何文件）：
    /// enhanced / deep（匹配范围）、expand（展开前两项）、notes（展开扫描说明）、ai（填入示例 AI 建议）、
    /// q=文字（搜索关联文件）、kind=分类、error / cancelled（示例的失败与取消提示）、cancel（随即取消扫描）。
    override func route(_ target: String) {
        pendingRoute = target
        applyPendingRoute()
    }

    private func applyPendingRoute() {
        guard let target = pendingRoute, let apps = session.apps, session.busy == .none else { return }
        pendingRoute = nil
        // 展示选项只在离屏截图时生效；平时整个 target 就是路径
        let parts = CommandLine.arguments.contains("--snapshot") ? target.split(separator: "|").map(String.init) : [target]
        guard let path = parts.first, let app = apps.first(where: { $0.path == path }) else { return }
        previewOptions = Set(parts.dropFirst())
        if previewOptions.isEmpty, let shown = session.scan, shown.appPath == path, !shown.changed {
            appList.reveal(path)        // 已经在显示这个应用的结果：不重复扫描
            return
        }
        if let level = AppCleanerSession.sensitivities.first(where: { previewOptions.contains($0.value) }) {
            session.setSensitivity(level.value)
            sensitivitySelect.setItems(AppCleanerSession.sensitivities, selected: session.sensitivity)
        }
        scan(app)
        appList.reveal(app.path)
        if previewOptions.contains("cancel") { cancelScan() }
    }

    private func applyPreviewOptions() {
        guard !previewOptions.isEmpty, session.scan != nil else { return }
        let options = previewOptions
        previewOptions = []
        notesOpen = options.contains("notes")
        for option in options {
            if option.hasPrefix("q=") { session.fileSearch = String(option.dropFirst(2)) }
            if option.hasPrefix("kind=") { session.setCategory(String(option.dropFirst(5))) }
        }
        if options.contains("error"), session.beginTrash() != nil {
            session.finishTrash(["ok": false, "errors": [["path": session.appPath, "error": "示例：应用仍在运行，请先退出后重新操作。"]]])
        }
        if options.contains("cancelled"), session.beginTrash() != nil { session.finishTrash(["cancelled": true]) }
        if options.contains("ai"), session.beginAI() {
            let verdicts = ["safe", "caution", "keep"]
            let samples: [[String: Any]] = session.items.prefix(6).enumerated().map { index, item in
                ["id": item.id, "verdict": verdicts[index % 3], "reason": "示例：名称与完整 Bundle ID 一致，位于应用专用的目录。",
                 "impact": "示例：删除后应用会在下次启动时重新生成。"]
            }
            _ = session.applyAI(["ok": true, "summary": "示例：多数项目归属明确，偏好设置删除后会恢复默认。", "model": "example-model",
                                 "suggestions": samples, "total_count": session.items.count])
            session.finishAI(completed: true)
            aiOpen = true
        }
        if options.contains("expand") {
            // 等列表显示出来之后再展开，走的是和点按一样的路径
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                for item in self.session.visibleItems.prefix(2) { self.session.setExpanded(item, true) }
                self.renderResult()
            }
        }
    }

    // MARK: 应用清单

    private func loadApps(refresh: Bool) {
        guard session.beginLoad(refresh: refresh) else { return }
        guard let release = CleanerMaintenance.beginRead(appDelegate) else {
            session.finishLoad(["ok": false, "error": AppCleanerSession.cleaningMessage])
            render()
            return
        }
        render()
        Backend.shared.call(["app", "apps-list"]) { [weak self] result in
            release()
            guard let self = self else { return }
            self.session.finishLoad(result)
            self.render()
            self.applyPendingRoute()
        }
    }

    @objc private func contentOptionChanged() {
        session.setSearchTextContent(contentOption.state == .on)
        render()
    }

    // MARK: 扫描

    private func scan(_ app: InstalledApplication) {
        guard let payload = session.beginScan(app) else { return }
        scanCancelled = false
        notesOpen = false
        aiOpen = false
        guard let release = CleanerMaintenance.beginRead(appDelegate) else {
            session.finishScan(["ok": false, "error": AppCleanerSession.cleaningMessage], app: app)
            render()
            return
        }
        render()
        scanProcess = Backend.shared.call(["app", "apps-scan"], payload) { [weak self] result in
            release()
            guard let self = self else { return }
            self.scanProcess = nil
            if self.scanCancelled { self.session.cancelScan() } else { self.session.finishScan(result, app: app) }
            self.applyPreviewOptions()
            self.render()
            self.applyPendingRoute()        // 扫描期间从别处跳转过来的应用，现在开始扫描
        }
    }

    /// 取消扫描：结束后端进程，等它退出后回到空闲状态。
    private func cancelScan() {
        guard session.busy == .scan, !scanCancelled else { return }
        scanCancelled = true
        terminateScan(attempt: 0)
        renderResult()
    }

    private func terminateScan(attempt: Int) {
        guard scanCancelled, let process = scanProcess else { return }
        if process.isRunning {
            process.terminate()
        } else if attempt < 10 {
            // 进程还没来得及启动：稍后再试几次
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.terminateScan(attempt: attempt + 1) }
        }
    }

    @objc private func selectAllClicked() {
        session.toggleSelectAll()
        renderResult()
    }

    // MARK: AI 建议

    private func aiClicked() {
        if session.busy == .ai {
            session.stopAI()
            renderResult()
            return
        }
        guard AIAdvisor.shared.configured else {
            toast("请先在「设置 → AI 模型」中添加接口", seconds: 2.4)
            windowController?.showPage("settings", route: "ai")
            return
        }
        guard session.beginAI() else { return }
        render()
        continueAI()
    }

    /// 每批最多 20 项，一批返回后再请求下一批；用户可以在两批之间停止。
    private func continueAI() {
        guard let request = session.nextAIRequest else {
            session.finishAI(completed: true)
            render()
            return
        }
        guard !CleanerMaintenance.cleaning(appDelegate) else {
            _ = session.applyAI(["ok": false, "error": AppCleanerSession.cleaningMessage])
            session.finishAI(completed: false)
            render()
            return
        }
        AIAdvisor.shared.beginRequest()         // 分析期间不允许清理 AI 缓存
        Backend.shared.call(["ai", "app-residue"], request) { [weak self] result in
            AIAdvisor.shared.endRequest()
            guard let self = self else { return }
            if self.session.applyAI(result) {
                self.renderResult()
                self.continueAI()
            } else {
                self.session.finishAI(completed: false)
                self.render()
            }
        }
    }

    // MARK: 移到废纸篓

    private static func runningApplicationPaths() -> [String] {
        let applications = NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.standardizedFileURL.path }
        return Array(Set(applications + readableProcessExecutablePaths()))
    }

    private static func makeTrash() -> ApplicationTrash {
        ApplicationTrash(
            home: NSHomeDirectory(),
            own: ApplicationTrash.OwnLocations(
                data: dataDir.path, cache: cacheDir.path, logs: logDir.path,
                temporary: FileManager.default.temporaryDirectory.appendingPathComponent("MacPulse").path,
                project: projectDirectory, bundle: Bundle.main.bundlePath),
            displayPath: displayPath, formatBytes: formatBytes,
            runValidator: { input in
                guard FileManager.default.isExecutableFile(atPath: pythonPath) else { return nil }
                let result = Backend.shared.runSync(["app", "apps-validate"], input: input)
                return (result.status, result.output)
            },
            runningPaths: {
                // NSWorkspace 的状态要在主线程读取
                if Thread.isMainThread { return runningApplicationPaths() }
                return DispatchQueue.main.sync { runningApplicationPaths() }
            })
    }

    /// 把所选项目移到废纸篓。页面只交出快照标识和项目标识；路径由后端按快照重新给出，
    /// 校验、逐项检查和执行都在 ApplicationTrash 里，这里只负责排队、确认框和结果显示。
    private func trashSelected() {
        guard let request = session.beginTrash() else { return }
        render()
        let done: ([String: Any]) -> Void = { [weak self] result in
            guard let self = self else { return }
            self.session.finishTrash(result)
            self.render()
        }
        let delegate = appDelegate
        // 拒绝时不占用、也不归还别的维护任务持有的标志
        guard CleanerMaintenance.isIdle(delegate, reportLoading: report?.loading == true) else {
            done(["ok": false, "error": ApplicationTrash.busyMessage])
            return
        }
        guard let input = ApplicationTrash.request(scanID: request.scanID, selectedIDs: request.ids) else {
            done(["ok": false, "error": ApplicationTrash.selectionMessage])
            return
        }
        let release = CleanerMaintenance.beginTrash(delegate)
        // 页面可能在操作结束前被释放（窗口关闭）：结束处理不依赖页面，保证标志一定归还
        let finish: ([String: Any]) -> Void = { result in
            release()
            done(result)
        }
        let trash = ApplicationsPage.makeTrash()
        let window = windowController?.window ?? view.window
        DispatchQueue.global(qos: .userInitiated).async { [weak window] in
            do {
                let plan = try trash.validate(input: input)
                DispatchQueue.main.async { ApplicationsPage.confirmTrash(trash, input: input, plan: plan, window: window, finish: finish) }
            } catch {
                DispatchQueue.main.async { finish(["ok": false, "error": error.localizedDescription]) }
            }
        }
    }

    private static func confirmTrash(_ trash: ApplicationTrash, input: Data, plan: [String: Any], window: NSWindow?,
                                     finish: @escaping ([String: Any]) -> Void) {
        let items: [[String: Any]]
        do {
            items = try trash.itemsForConfirmation(plan)
        } catch {
            finish(["ok": false, "error": error.localizedDescription])
            return
        }
        // 校验期间主窗口已经关闭：没有地方请用户确认，就什么都不移动
        guard let window = window, window.isVisible else {
            finish(["ok": false, "cancelled": true, "removed": [], "errors": []])
            return
        }
        let text = trash.confirmation(plan: plan, items: items)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = text.title
        alert.informativeText = text.message
        let list = NSTextView(frame: NSRect(x: 0, y: 0, width: 490, height: 180))
        list.isEditable = false
        list.isSelectable = true
        list.font = .systemFont(ofSize: 11)
        list.string = text.paths
        list.textContainer?.widthTracksTextView = true
        list.isVerticallyResizable = true
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 490, height: 180))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = list
        alert.accessoryView = scroll
        alert.addButton(withTitle: "取消")
        let confirm = alert.addButton(withTitle: "移到废纸篓")
        confirm.hasDestructiveAction = true
        confirm.keyEquivalent = ""          // 回车仍然是默认的“取消”
        alert.beginSheetModal(for: window) { response in
            guard response == .alertSecondButtonReturn else {
                finish(["ok": false, "cancelled": true, "removed": [], "errors": []])
                return
            }
            performTrash(trash, input: input, approvedItems: items, finish: finish)
        }
    }

    private static func performTrash(_ trash: ApplicationTrash, input: Data, approvedItems: [[String: Any]],
                                     finish: @escaping ([String: Any]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = trash.perform(input: input, approvedItems: approvedItems)
            DispatchQueue.main.async {
                // 登记到公共的删除记录，其他页面的列表据此显示“已移到废纸篓”
                for path in result["removed"] as? [String] ?? [] { DeletedRegistry.shared.mark(path, mode: "trash") }
                finish(result)
            }
        }
    }
}
