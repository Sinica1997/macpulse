// AI 工具管理。工具按占用排序，展开后使用与缓存清理一致的文件表格。
import AppKit

private final class AIStorageCheckbox: NSButton {
    private var changed: ((Bool) -> Void)?
    convenience init(on: Bool, changed: @escaping (Bool) -> Void) {
        self.init(checkboxWithTitle: "", target: nil, action: nil)
        self.changed = changed
        state = on ? .on : .off
        target = self
        action = #selector(toggle)
        translatesAutoresizingMaskIntoConstraints = false
    }
    func configure(on: Bool, enabled: Bool, changed: @escaping (Bool) -> Void) {
        state = on ? .on : .off
        isEnabled = enabled
        self.changed = changed
    }
    @objc private func toggle() { changed?(state == .on) }
}

private final class AIStorageRowActions: NSView {
    var onAnalyze: (() -> Void)?
    var path = ""
    private var analyze: ActionButton!

    init(showsCopy: Bool) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        analyze = ActionButton("", symbol: "sparkles", style: .icon, tip: "AI 建议") { [weak self] in self?.onAnalyze?() }
        let open = ActionButton("", symbol: "arrow.up.right.square", style: .icon, tip: "在 Finder 中显示") { [weak self] in
            if let path = self?.path { FileActions.reveal(path) }
        }
        let copy = ActionButton("", symbol: "doc.on.doc", style: .icon, tip: "复制路径") { [weak self] in
            if let path = self?.path { FileActions.copyPath(path) }
        }
        let row = HStack(spacing: 4)
        row.add(analyze).add(open)
        if showsCopy { row.add(copy) }
        addSubview(row)
        row.pin(to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func setBusy(_ busy: Bool) {
        analyze.isEnabled = !busy
        analyze.setAccessibilityLabel("AI 建议 " + displayPath(path))
    }
}

final class AIToolsPage: PageViewController {
    private let scroll = PageScrollView()
    private var manager: AIToolsManagementView!

    override func loadView() {
        super.loadView()
        view.addSubview(scroll)
        scroll.pin(to: view)
        manager = AIToolsManagementView(page: self)
        scroll.stack.add(manager)
    }

    override func pageDidShow() {
        super.pageDidShow()
        manager.refresh()
    }
}

final class AIToolsManagementView: NSView {
    static var detectTools: (AIToolCaches.Environment) -> [AIToolReport] = AIToolCaches.detect
    static var request: (_ action: String, _ payload: [String: Any], _ progress: @escaping ([String: Any]) -> Void,
                         _ cancellation: BackendCancellation, _ completion: @escaping ([String: Any]) -> Void) -> Void = { action, payload, progress, cancellation, completion in
        let input = try? JSONSerialization.data(withJSONObject: payload)
        Backend.shared.run(["ai", action, "--progress"], input: input, progress: progress, cancellation: cancellation) { completion($0.json) }
    }

    private weak var page: AIToolsPage?
    private let store: AIToolsStore
    private var saved: AIToolsSavedState
    private let body = VStack(spacing: 12)
    private let summary = Label("", size: 12.5, color: Theme.ink2, lines: 2)
    private let status = Label("", size: 12, color: Theme.muted, lines: 0)
    private let selection = Label("", size: 12, color: Theme.ink2)
    private let search = AppCleanerSearchField(placeholder: "搜索工具或目录…", label: "搜索 AI 工具")
    private var expandButton: ActionButton!
    private var analyzeButton: ActionButton!
    private var refreshButton: ActionButton!
    private var cleanButton: ActionButton!
    private var selectButton: ActionButton!
    private var reports: [AIToolReport]?
    private var expandedTools = Set<String>()
    private var selectedPaths = Set<String>()
    private var detecting = false
    private var analyzing = false
    private var cleaning = false
    private var generation = 0
    private var sortKey = "size"
    private var ascending = false
    private var compact = false
    private var cancellation: BackendCancellation?
    private var scanControl: AIStorageScanControl?
    private var itemRequests: [String: BackendCancellation] = [:]
    private var itemErrors: [String: String] = [:]
    private var fileTables: [FileTableView] = []

    init(page: AIToolsPage, store: AIToolsStore = AIToolsStore()) {
        self.page = page
        self.store = store
        saved = store.load()
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let header = PageHeader("AI 工具管理")
        refreshButton = ActionButton("重新检测", symbol: "arrow.clockwise") { [weak self] in self?.refresh(force: true) }
        analyzeButton = ActionButton("AI 识别与分析", symbol: "sparkles", style: .ai) { [weak self] in
            guard let self else { return }
            if self.analyzing { self.cancelAnalysis() } else { self.analyze() }
        }
        header.tools.add(refreshButton).add(analyzeButton)
        let overview = CardView(padding: NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
        let info = HStack(spacing: 8)
        info.add(summary).addSpacer().add(InfoTip("先在本机检测已知工具。AI 会从真实应用清单和目录中识别其他 AI 软件，按需查看目录子项，再分类并给清理建议。分析会发送应用名称、标识、目录路径、子项名称、占用和本地检查结果。文件正文保留在本机。", label: "AI 工具分析说明"))
        expandButton = ActionButton("全部展开", style: .link) { [weak self] in self?.toggleAll() }
        info.add(expandButton)
        let actions = HStack(spacing: 8)
        selectButton = ActionButton("选择可清理项", style: .link) { [weak self] in self?.selectCleanable() }
        cleanButton = ActionButton("移到废纸篓…", symbol: "trash", style: .destructive) { [weak self] in self?.confirmClean() }
        actions.add(selection).addSpacer().add(selectButton).add(cleanButton)
        overview.content.add(info).add(body).add(actions)
        search.onChange = { [weak self] _ in self?.render() }
        let stack = VStack(spacing: 14)
        stack.add(header, spacingAfter: 4).add(search).add(status).add(overview)
        addSubview(stack)
        stack.pin(to: self)
        render()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit {
        cancellation?.cancel()
        scanControl?.cancel()
        for request in itemRequests.values { request.cancel() }
    }

    override func layout() {
        let narrow = bounds.width > 0 && bounds.width < 760
        if narrow != compact { compact = narrow; render() }
        super.layout()
    }

    private var entries: [AIManagedEntry] { AIToolsModel.entries(reports ?? [], assessments: saved.assessments) }
    private var selected: [AIManagedEntry] { entries.filter { selectedPaths.contains($0.item.path) && $0.selectable } }

    private func environment() -> AIToolCaches.Environment {
        var environment = AIToolCaches.mainThreadEnvironment()
        environment.managedTools = saved.tools
        return environment
    }

    func refresh(force: Bool = false) {
        guard !detecting, !cleaning, !analyzing, itemRequests.isEmpty, force || reports == nil else { return }
        generation += 1
        detect(generation: generation)
    }

    private func detect(generation current: Int, completion: (() -> Void)? = nil) {
        detecting = true
        status.set("正在检测本地目录与实际占用…", color: Theme.muted)
        render()
        var environment = environment()
        let control = AIStorageScanControl()
        scanControl = control
        environment.scanControl = control
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let reports = AIToolsManagementView.detectTools(environment)
            DispatchQueue.main.async {
                guard let self, self.generation == current else { return }
                self.reports = reports
                self.detecting = false
                self.scanControl = nil
                self.selectedPaths.formIntersection(Set(self.entries.filter(\.selectable).map { $0.item.path }))
                if !self.analyzing {
                    let analyzed = self.entries.filter { $0.assessment != nil }.count
                    let previous = self.saved.analyzedAt > 0 ? " · " + formatDateTime(self.saved.analyzedAt) : ""
                    self.status.set(analyzed > 0 ? "已载入 \(analyzed) 处有效的 AI 分析 · \(self.saved.model)" + previous : "点击 AI 识别与分析，发现更多工具并判断数据用途。", color: Theme.muted)
                }
                self.render()
                completion?()
            }
        }
    }

    private func analyze() {
        guard !detecting, !cleaning, !analyzing, itemRequests.isEmpty else { return }
        guard AIAdvisor.shared.configured else {
            page?.windowController?.showPage("settings", route: "ai")
            return
        }
        generation += 1
        analyzing = true
        selectedPaths.removeAll()
        let current = generation
        status.set("AI 正在识别本机软件与数据目录…", color: Theme.muted)
        render()
        let known: [[String: Any]] = (reports ?? []).map { report in
            ["id": report.id, "name": report.name, "app_path": report.appPath ?? "", "paths": report.groups.flatMap(\.items).map(\.path)]
        }
        request("tools-discover", payload: ["known_tools": known], generation: current) { [weak self] result in
            guard let self else { return }
            guard result["ok"] as? Bool == true else { self.finish(error: result["error"] as? String ?? "AI 工具识别失败，请重试。") ; return }
            let discovered = (result["tools"] as? [[String: Any]] ?? []).compactMap { AIManagedTool(json: $0) }
            var definitions = Dictionary(self.saved.tools.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            for tool in discovered { definitions[tool.id] = tool }
            self.saved.tools = definitions.values.sorted { $0.id < $1.id }
            self.detect(generation: current) { [weak self] in self?.classify(generation: current, discovery: result) }
        }
    }

    private func classify(generation current: Int, discovery: [String: Any]) {
        let snapshot = AIToolsModel.payload(entries)
        guard !snapshot.items.isEmpty else { finish(error: "本次未识别到可读取的 AI 工具数据。") ; return }
        status.set("AI 正在分类缓存、模型、会话与其他数据…", color: Theme.muted)
        request("tools-analyze", payload: snapshot.json, generation: current) { [weak self] result in
            guard let self else { return }
            let rows = result["assessments"] as? [[String: Any]] ?? []
            for row in rows {
                guard let id = row["id"] as? String, let item = snapshot.items[id] else { continue }
                self.saved.assessments[item.path] = AIStorageAssessment(json: row, item: item)
            }
            if !rows.isEmpty {
                self.saved.model = result["model"] as? String ?? ""
                self.saved.analyzedAt = Date().timeIntervalSince1970
            }
            var warnings = (discovery["warnings"] as? [String] ?? []) + (result["warnings"] as? [String] ?? [])
            if result["ok"] as? Bool != true, let error = result["error"] as? String, !warnings.contains(error) {
                warnings.append(error)
            }
            do { try self.store.save(self.saved) } catch { warnings.append("结果已显示，暂时无法保存分析缓存。") }
            let count = (result["analyzed"] as? NSNumber)?.intValue ?? rows.count
            let total = (result["total"] as? NSNumber)?.intValue ?? snapshot.items.count
            let message = "AI 已分析 \(count)/\(total) 处" + (self.saved.model.isEmpty ? "" : " · " + self.saved.model)
            self.finish(error: result["ok"] as? Bool == true ? nil : result["error"] as? String ?? "分析未完成，请重试。")
            self.status.set(([message] + warnings.prefix(3)).joined(separator: "\n"), color: warnings.isEmpty ? Theme.muted : Theme.warning)
        }
    }

    private func request(_ action: String, payload: [String: Any], generation current: Int, completion: @escaping ([String: Any]) -> Void) {
        let cancellation = BackendCancellation()
        self.cancellation = cancellation
        AIAdvisor.shared.beginRequest()
        AIToolsManagementView.request(action, payload, { [weak self] event in
            guard let self, self.generation == current else { return }
            let stage = event["stage"] as? String ?? ""
            if stage == "discover" {
                let count = (event["inspected"] as? NSNumber)?.intValue ?? 0
                self.status.set("AI 正在识别软件 · 已查看 \(count) 个目录", color: Theme.muted)
            } else if stage == "generating" {
                let count = (event["received_characters"] as? NSNumber)?.intValue ?? 0
                self.status.set("AI 正在生成分析结果 · 已接收 \(count) 字", color: Theme.muted)
            } else {
                let analyzed = (event["analyzed"] as? NSNumber)?.intValue ?? 0
                let total = (event["total"] as? NSNumber)?.intValue ?? 0
                self.status.set("AI 正在分类与评估 · 已分析 \(analyzed)/\(total) 处", color: Theme.muted)
            }
        }, cancellation) { [weak self] result in
            AIAdvisor.shared.endRequest()
            guard let self, self.generation == current else { return }
            self.cancellation = nil
            completion(result)
        }
    }

    private func cancelAnalysis() {
        generation += 1
        cancellation?.cancel()
        scanControl?.cancel()
        scanControl = nil
        cancellation = nil
        analyzing = false
        detecting = false
        status.set("已取消本次 AI 分析，可重新发起。", color: Theme.muted)
        render()
    }

    private func finish(error: String?) {
        analyzing = false
        cancellation = nil
        if let error { status.set(error, color: Theme.warning) }
        render()
    }

    private func size(_ bytes: Double, complete: Bool) -> String {
        complete ? formatBytes(bytes) : bytes > 0 ? "至少 " + formatBytes(bytes) : "未读取"
    }

    private var visibleCollections: [AIManagedCollection] {
        let needle = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return AIToolsModel.collections(reports ?? []).filter { collection in
            needle.isEmpty || collection.title.localizedCaseInsensitiveContains(needle)
                || collection.reports.contains { report in
                    report.name.localizedCaseInsensitiveContains(needle)
                        || report.groups.flatMap(\.items).contains { $0.path.localizedCaseInsensitiveContains(needle) }
                }
        }
    }

    private func renderControls() {
        let entries = entries
        let collections = AIToolsModel.collections(reports ?? [])
        let total = collections.reduce(0) { $0 + $1.bytes }
        let complete = collections.allSatisfy(\.complete)
        summary.set(reports == nil ? "正在准备本地检测…" : "\(collections.count) 个工具 · \(entries.count) 处 · \(size(total, complete: complete))")
        analyzeButton.title = analyzing ? "取消 AI 分析" : "AI 识别与分析"
        analyzeButton.isEnabled = analyzing || (!detecting && !cleaning && itemRequests.isEmpty)
        refreshButton.isEnabled = !detecting && !cleaning && !analyzing && itemRequests.isEmpty
        let chosen = selected
        selection.set("已选 \(chosen.count) 处 · \(formatBytes(chosen.reduce(0) { $0 + $1.item.bytes }))")
        cleanButton.isEnabled = !chosen.isEmpty && !detecting && !cleaning && !analyzing && itemRequests.isEmpty
        cleanButton.title = cleaning ? "正在清理…" : "移到废纸篓…"
        selectButton.isEnabled = !detecting && !cleaning && !analyzing && entries.contains(where: \.selectable)
    }

    private func render() {
        renderControls()
        let entries = entries
        let visible = visibleCollections
        expandButton.isEnabled = !visible.isEmpty
        expandButton.title = !visible.isEmpty && visible.allSatisfy { expandedTools.contains($0.id) } ? "全部收起" : "全部展开"
        body.removeAll()
        fileTables.removeAll()
        guard reports != nil else { body.add(emptyState("正在检测 AI 工具…")); return }
        if visible.isEmpty { body.add(emptyState(search.stringValue.isEmpty ? "本地规则尚未发现工具，可使用 AI 识别与分析。" : "没有匹配的工具或目录")) }
        for collection in visible {
            body.add(toolSection(collection, entries: entries.filter { collection.reportIDs.contains($0.toolID) }))
        }
    }

    private func toggleAll() {
        let ids = Set(visibleCollections.map(\.id))
        if ids.isSubset(of: expandedTools) { expandedTools.subtract(ids) } else { expandedTools.formUnion(ids) }
        render()
    }

    private func toolSection(_ collection: AIManagedCollection, entries: [AIManagedEntry]) -> NSView {
        let stack = VStack(spacing: 8)
        let open = expandedTools.contains(collection.id)
        let header = CleanupDisclosureHeader(collection.title, appPath: collection.appPath, fallbackSymbol: "terminal")
        header.isExpanded = open
        let running = collection.reports.contains(where: \.running) ? " · 运行中" : ""
        header.set(detail: "\(entries.count) 处" + running, total: size(collection.bytes, complete: collection.complete))
        header.onToggle = { [weak self] in
            guard let self else { return }
            if open { self.expandedTools.remove(collection.id) } else { self.expandedTools.insert(collection.id) }
            self.render()
        }
        stack.add(header)
        if open { stack.add(fileTable(entries), spacingAfter: 6) }
        return stack
    }

    private func fileTable(_ entries: [AIManagedEntry]) -> FileTableView {
        let byPath = Dictionary(entries.map { ($0.item.path, $0) }, uniquingKeysWith: { first, _ in first })
        var columns: [FileTableView.Column] = []
        if !compact {
            columns.append(.init(key: "source", title: "来源与用途", width: 220, alignment: .left, sortable: false,
                                 text: { $0.texts["source"] ?? "" }, tip: { $0.texts["note"] }))
        }
        columns += [
            .init(key: "size", title: "大小", width: 94, text: { $0.texts["size"] ?? "—" }),
            .init(key: "advice", title: "AI 建议", width: 86, alignment: .left, sortable: false,
                  text: { [weak self] row in
                if self?.itemRequests[row.path] != nil { return "分析中" }
                if self?.itemErrors[row.path] != nil { return "分析失败" }
                guard let entry = byPath[row.path] else { return "待分析" }
                return self?.currentEntry(entry).assessment?.verdictText ?? "待分析"
            }, color: { [weak self] row in
                if self?.itemErrors[row.path] != nil { return Theme.critical }
                guard let entry = byPath[row.path], let advice = self?.currentEntry(entry).assessment else { return Theme.ink2 }
                return advice.verdict == "clean" ? Theme.good : advice.verdict == "keep" ? Theme.ink2 : Theme.warningText
            }, tip: { [weak self] row in self?.itemErrors[row.path] ?? row.texts["reason"] }),
        ]
        columns.append(.init(key: "select", title: "", width: 28, alignment: .center, sortable: false,
                             make: { AIStorageCheckbox(on: false, changed: { _ in }) }, update: { [weak self] view, row in
            guard let self, let checkbox = view as? AIStorageCheckbox, let entry = byPath[row.path] else { return }
            checkbox.configure(on: self.selectedPaths.contains(row.path), enabled: self.currentEntry(entry).selectable && !self.detecting && !self.analyzing && !self.cleaning && self.itemRequests.isEmpty) { [weak self] on in
                guard let self else { return }
                if on { self.selectedPaths.insert(row.path) } else { self.selectedPaths.remove(row.path) }
                self.refreshAnalysis()
            }
            checkbox.setAccessibilityLabel("选择 " + displayPath(row.path))
            checkbox.toolTip = entry.originalGroup.needsQuit && entry.running ? "请先退出相关工具" : entry.item.blockedReason
        }))
        let showsCopy = !compact
        columns.append(.init(key: "actions", title: "", width: compact ? 60 : 88, sortable: false,
                             make: { AIStorageRowActions(showsCopy: showsCopy) }, update: { [weak self] view, row in
            guard let self, let actions = view as? AIStorageRowActions, let entry = byPath[row.path] else { return }
            actions.path = row.path
            actions.setBusy(self.detecting || self.analyzing || self.cleaning || self.itemRequests[row.path] != nil)
            actions.setAccessibilityLabel("AI 建议 " + displayPath(row.path))
            actions.onAnalyze = { [weak self] in self?.showAdvice(entry) }
        }))
        let table = FileTableView(nameTitle: "文件与目录", columns: columns, showsAI: false, showsActions: false,
                                  maximumHeight: 24 + FileTableView.rowHeight * 10 + 2,
                                  widthsKey: "ai-tools-files", allowsColumnCompression: true)
        table.context = { [weak self] in self?.page?.fileContext ?? FileContext() }
        table.onDoubleOpen = { row in FileActions.openInFinder(row.path) }
        let rows = entries.map { entry in
            FileRow(path: entry.item.path, kb: entry.item.bytes / 1024, isFile: entry.item.identity.map { $0.mode & S_IFMT != S_IFDIR } ?? false,
                    name: (entry.item.path as NSString).lastPathComponent,
                    detail: compact ? AIToolsModel.source(entry) + " · " + entry.label : displayPath(entry.item.path),
                    texts: ["source": AIToolsModel.source(entry) + " · " + entry.label,
                            "note": entry.item.note, "size": size(entry.item.bytes, complete: entry.item.complete),
                            "advice": entry.assessment?.verdictText ?? "待分析", "reason": entry.assessment?.reason ?? entry.item.note],
                    allowDelete: false, allowAI: false)
        }
        table.onSort = { [weak self, weak table] key, ascending in
            self?.sortKey = key
            self?.ascending = ascending
            let sorted = rows.sorted { first, second in
                let order = key == "size" ? first.bytes < second.bytes : first.displayName.localizedStandardCompare(second.displayName) == .orderedAscending
                return ascending ? order : (key == "size" ? first.bytes > second.bytes : first.displayName.localizedStandardCompare(second.displayName) == .orderedDescending)
            }
            table?.setSort(key: key, ascending: ascending)
            table?.setRows(sorted)
        }
        table.onSort?(sortKey, ascending)
        fileTables.append(table)
        return table
    }

    private func currentEntry(_ entry: AIManagedEntry) -> AIManagedEntry {
        let assessment = saved.assessments[entry.item.path]
        return AIManagedEntry(toolID: entry.toolID, toolName: entry.toolName, originalGroup: entry.originalGroup,
                              item: entry.item, running: entry.running,
                              assessment: assessment?.stamp == entry.item.analysisStamp ? assessment : nil)
    }

    /// 单项进度只更新现有单元格，保留展开状态、滚动位置和表格视图。
    private func refreshAnalysis() {
        renderControls()
        let byPath = Dictionary(entries.map { ($0.item.path, $0) }, uniquingKeysWith: { first, _ in first })
        for table in fileTables {
            table.setRows(table.currentRows.map { original in
                guard let entry = byPath[original.path] else { return original }
                var row = original
                let source = AIToolsModel.source(entry) + " · " + entry.label
                row.texts["source"] = source
                row.texts["reason"] = entry.assessment?.reason ?? entry.item.note
                if compact { row.detail = source }
                return row
            })
        }
    }

    private func showAdvice(_ original: AIManagedEntry) {
        let entry = currentEntry(original)
        guard itemRequests[entry.item.path] == nil else { return }
        if entry.assessment != nil { presentAdvice(entry); return }
        guard !detecting, !analyzing, !cleaning else { return }
        guard AIAdvisor.shared.configured else {
            page?.windowController?.showPage("settings", route: "ai")
            return
        }
        let snapshot = AIToolsModel.payload([entry])
        let path = entry.item.path
        let cancellation = BackendCancellation()
        itemRequests[path] = cancellation
        itemErrors[path] = nil
        status.set("正在分析 \(itemRequests.count) 个项目，可继续分析其他目录。", color: Theme.ink2)
        refreshAnalysis()
        AIAdvisor.shared.beginRequest()
        AIToolsManagementView.request("tools-analyze", snapshot.json, { _ in }, cancellation) { [weak self] result in
            AIAdvisor.shared.endRequest()
            guard let self, self.itemRequests[path] === cancellation else { return }
            self.itemRequests[path] = nil
            let rows = result["assessments"] as? [[String: Any]] ?? []
            if let row = rows.first(where: { ($0["id"] as? String).flatMap { snapshot.items[$0] }?.path == path }),
               result["ok"] as? Bool == true {
                self.saved.assessments[path] = AIStorageAssessment(json: row, item: entry.item)
                self.saved.model = result["model"] as? String ?? ""
                self.saved.analyzedAt = Date().timeIntervalSince1970
                do { try self.store.save(self.saved) } catch { self.page?.toast("结果已显示，暂时无法保存分析缓存。") }
            } else {
                self.itemErrors[path] = result["error"] as? String ?? "AI 未返回此目录的建议，请重试。"
            }
            self.status.set(self.itemRequests.isEmpty ? "单项分析已完成，点击 AI 建议查看结果；失败项可重试。"
                            : "仍有 \(self.itemRequests.count) 个项目正在分析，可继续浏览。", color: Theme.ink2)
            self.refreshAnalysis()
        }
    }

    private func presentAdvice(_ entry: AIManagedEntry) {
        guard let advice = entry.assessment else { return }
        let alert = NSAlert()
        alert.messageText = advice.verdictText + " · " + (entry.item.path as NSString).lastPathComponent
        alert.informativeText = [displayPath(entry.item.path), advice.reason, advice.impact.isEmpty ? "" : "清理影响  " + advice.impact,
                                 advice.action].filter { !$0.isEmpty }.joined(separator: "\n\n")
        alert.addButton(withTitle: "完成")
        if let window, window.isVisible { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    private func selectCleanable() {
        selectedPaths = Set(entries.filter(\.selectable).map { $0.item.path })
        render()
    }

    private func confirmClean() {
        let picked = selected
        guard !picked.isEmpty, !detecting, !analyzing, !cleaning, itemRequests.isEmpty else { return }
        let bytes = picked.reduce(0) { $0 + $1.item.bytes }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "将所选项目移到废纸篓？"
        alert.informativeText = "已选 \(picked.count) 处，共约 \(formatBytes(bytes))。执行前会重新检测用途、运行状态和文件变化。可在清理历史中放回原处。"
        alert.addButton(withTitle: "移到废纸篓")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.clean(picked)
        }
        if let window, window.isVisible { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
    }

    private func clean(_ picked: [AIManagedEntry]) {
        let delegate = page?.appDelegate
        guard delegate?.maintenanceBusy != true, delegate?.scanProcess == nil, AIAdvisor.shared.activeRequests == 0 else {
            page?.toast("请等待当前扫描、分析或清理结束。")
            return
        }
        delegate?.maintenanceBusy = true
        cleaning = true
        render()
        let environment = environment()
        let keys = Set(picked.map { $0.originalGroup.key })
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = AIToolCaches.clean(keys: keys, environment: environment, approvedItems: picked.map(\.item))
            DispatchQueue.main.async {
                delegate?.maintenanceBusy = false
                CleanupHistory.shared.record(source: "AI 工具管理", title: Array(Set(picked.map(\.toolName))).sorted().joined(separator: "、"), items: result.moved)
                for item in result.moved { DeletedRegistry.shared.mark(item.original, mode: "trash") }
                guard let self else { return }
                self.cleaning = false
                self.selectedPaths.removeAll()
                self.refresh(force: true)
                if result.skipped.isEmpty { self.page?.toast("已将 \(result.moved.count) 处项目移到废纸篓", seconds: 4) }
                else { FileActions.alert("已移动 \(result.moved.count) 处，跳过 \(result.skipped.count) 处", result.skipped.prefix(8).map { displayPath($0.path) + "  " + $0.reason }.joined(separator: "\n"), in: self.window) }
            }
        }
    }
}
