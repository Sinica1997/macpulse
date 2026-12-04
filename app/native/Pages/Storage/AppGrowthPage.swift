// 应用增长：按需批量查询存储快照。没有独立采样器、后台定时器或应用目录大小遍历。
import AppKit

final class AppGrowthPage: PageViewController {
    var query: (_ payload: [String: Any], _ completion: @escaping ([String: Any]) -> Void) -> Process? = { payload, completion in
        Backend.shared.call(["app", "app-growth-get"], payload, completion: completion)
    }
    var hiddenCleanupDelay: TimeInterval = 30
    private let selection = PeriodSelection(defaultsKey: "MacPulseAppGrowthPeriod", loadsCustomHistory: false)
    private let search = AppCleanerSearchField(placeholder: "搜索应用或 Bundle ID…", label: "搜索应用增长")
    private var filter: SegmentedTabs!
    private var refreshButton: ActionButton!
    private var scanButton: ActionButton!
    private var analysisButton: ActionButton!
    private let overallAnalysis = GrowthAISummaryView()
    private let status = Label("", size: 12, color: Theme.ink2, lines: 2)
    private let summary = Label("", size: 12, color: Theme.muted)
    private let scopeTip = InfoTip("只汇总已识别的关联文件；大小来自已有存储快照。共享目录单独列出。未统计、权限受限和缺少可比快照时显示 —。增长是磁盘占用净变化。")
    private let scroll = PageScrollView()
    private var sticky: SpaceStickyHeader?
    private let host = SpaceTableHost()
    private var tableSignature = ""
    private let detailCard = CardView(padding: NSEdgeInsets(top: 12, left: 14, bottom: 8, right: 14))
    private let detailTitle = Label("", size: 14, weight: .semibold)
    private var detailTable: FileTableView!
    private let analysisHost = VStack(spacing: 0)
    private var analyses: [String: GrowthAISummaryView] = [:]
    private var analysisIdentity = ""
    private let detailNote = Label("", size: 11, color: Theme.muted, lines: 2)
    private var resultSeconds: Double?
    private var result: AppGrowthSnapshot?
    private var cache: [Double: AppGrowthSnapshot] = [:]
    private var stamp = ""
    private var watcher: DirectoryWatcher?
    private var subscriptions: [Subscription] = []
    private var process: Process?
    private var loading = false
    private var refreshIndex = false
    private var generation = 0
    private var selectedPath: String?
    private var group = "user"
    private var sort = "delta"
    private var ascending = false

    override func loadView() {
        super.loadView()
        let header = PageHeader("应用增长")
        analysisButton = ActionButton("AI 分析建议", symbol: "sparkles", style: .ai) { [weak self] in self?.analyzeAll() }
        refreshButton = ActionButton("刷新", symbol: "arrow.clockwise", tip: "重新读取应用归属和已有快照，不扫描应用数据目录") { [weak self] in self?.load(refresh: true) }
        scanButton = ActionButton("重新扫描", symbol: "viewfinder", tip: "运行一次完整存储扫描，更新大小记录") { [weak self] in self?.appDelegate?.startScan() }
        header.tools.add(analysisButton).add(refreshButton).add(scanButton)
        overallAnalysis.action = "app-growth-analyze"
        overallAnalysis.onChange = { [weak self] in self?.updateAnalysisButton() }
        overallAnalysis.onOpen = { [weak self] path in self?.showDetail(path) }
        filter = SegmentedTabs([("user", "我的应用"), ("all", "全部"), ("shared", "共享目录")], selected: group) { [weak self] key in self?.group = key; self?.render() }
        search.onChange = { [weak self] _ in self?.render() }
        let controls = HStack(spacing: 12)
        controls.add(search).add(filter)
        let heading = VStack(spacing: 12)
        heading.add(header).add(PeriodControl(selection), fill: false).add(controls).add(status)
        sticky = SpaceStickyHeader(head: heading, over: scroll, in: view)
        let overview = HStack(spacing: 6)
        overview.add(summary).add(scopeTip).addSpacer()
        let card = CardView(padding: NSEdgeInsets(top: 12, left: 14, bottom: 8, right: 14))
        card.content.add(overview).add(host)

        let close = ActionButton("", symbol: "xmark", style: .icon, tip: "收起关联目录") { [weak self] in self?.selectedPath = nil; self?.renderDetail() }
        let detailHeading = HStack(spacing: 8)
        detailHeading.add(detailTitle).addSpacer().add(close)
        detailTable = FileTableView(nameTitle: "关联文件与目录", columns: [
            .init(key: "size", title: "已统计大小", width: 96, sortable: false, text: { $0.texts["size"] ?? "—" }),
            .init(key: "delta", title: "变化量", width: 104, sortable: false, text: { $0.texts["delta"] ?? "—" }, color: { formatDelta(bytes: $0.numbers["delta"]).color }),
        ], showsAI: false, showsActions: false, maximumHeight: 24 + FileTableView.rowHeight * 10 + 2)
        detailTable.context = { [weak self] in self?.fileContext ?? FileContext() }
        detailTable.onOpen = { [weak self] row in self?.windowController?.showPage("browse", route: row.path) }
        detailCard.content.add(detailHeading).add(detailNote).add(detailTable).add(analysisHost)
        scroll.stack.add(overallAnalysis).add(card)
        render()
    }

    override func pageDidShow() {
        super.pageDidShow()
        subscriptions = [selection.changed.add { [weak self] in self?.load() },
                         appDelegate?.scanChanged.add { [weak self] scanning in
                             self?.scanButton.isEnabled = !scanning
                             if !scanning { self?.load() }
                         }].compactMap { $0 }
        watcher = DirectoryWatcher(url: cacheDir, debounce: 0.6) { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.isCurrent, self.scanStamp() != self.stamp else { return }
                self.load()
            }
        }
        load()
    }

    override func pageDidHide() {
        super.pageDidHide()
        subscriptions.removeAll(); watcher = nil
        // 已经发出的只读查询自行结束，页面隐藏期间不启动后续查询。
        // 延迟释放结果，短暂切页不用再启动 Python。
        let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + hiddenCleanupDelay) { [weak self] in
            guard let self = self, !self.isCurrent, self.generation == token else { return }
            self.cache.removeAll(); self.result = nil
            self.host.table?.setRows([]); self.detailTable.setRows([])
        }
    }

    private func scanStamp() -> String {
        let url = cacheDir.appendingPathComponent("scan-stamp.json")
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        return "\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(values?.fileSize ?? 0)"
    }

    private func load(refresh: Bool = false) {
        guard isCurrent else { return }
        refreshIndex = refreshIndex || refresh
        let freshStamp = scanStamp()
        if freshStamp != stamp || refresh { stamp = freshStamp; cache.removeAll() }
        let seconds = selection.seconds
        if !refreshIndex, let cached = cache[seconds] { result = cached; resultSeconds = seconds; render(); return }
        guard !loading else { render(); return }
        loading = true
        let requestedRefresh = refreshIndex
        refreshIndex = false
        generation += 1
        let token = generation, requestedStamp = stamp
        render()
        process = query(["seconds": seconds, "refresh": requestedRefresh]) { [weak self] json in
            guard let self = self, token == self.generation else { return }
            self.process = nil; self.loading = false
            if json["ok"] as? Bool == true {
                let data = AppGrowthSnapshot(json)
                if requestedStamp == self.scanStamp() {
                    if self.cache.count >= 8 { self.cache.removeAll() }
                    self.cache[seconds] = data
                    if self.selection.seconds == seconds { self.result = data; self.resultSeconds = seconds }
                }
            } else {
                self.status.set(json["error"] as? String ?? "读取应用增长失败。", color: Theme.critical)
                self.refreshButton.isEnabled = true
                if self.isCurrent && self.selection.seconds != seconds { self.load() }
                return
            }
            guard self.isCurrent else { return }
            if self.selection.seconds != seconds || self.refreshIndex || requestedStamp != self.scanStamp() { self.load() }
            else { self.render() }
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if isCurrent && signature() != tableSignature { DispatchQueue.main.async { [weak self] in self?.render() } }
    }

    private var visibleColumns: [String] {
        SpaceColumns.fitting([("size", 104), ("delta", 104), ("rate", 84), ("trend", 100)], droppable: ["trend", "rate"], available: host.bounds.width - 100)
    }
    private func signature() -> String { visibleColumns.joined(separator: "|") }
    private func ensureTable() -> FileTableView {
        let wanted = signature()
        if let table = host.table, wanted == tableSignature { return table }
        tableSignature = wanted
        var columns: [FileTableView.Column] = visibleColumns.map { key in
            switch key {
            case "delta": return .init(key: key, title: "变化量", width: 104, text: { $0.texts["delta"] ?? "—" }, color: { formatDelta(bytes: $0.numbers["delta"]).color })
            case "rate": return .init(key: key, title: "增长率", width: 84, text: { $0.texts["rate"] ?? "—" })
            case "trend": return .init(key: key, title: "趋势", width: 100, alignment: .left, sortable: false,
                                        make: { AppGrowthSpark() }, update: { [weak self] view, row in
                    (view as? AppGrowthSpark)?.set(self?.result?.items.first { $0.path == row.path }?.history ?? [])
                })
            default: return .init(key: "size", title: "已识别占用", width: 104, text: { $0.texts["size"] ?? "—" })
            }
        }
        columns.append(.init(key: "ai", title: "AI 分析", width: 88, alignment: .center, sortable: false,
                             make: { AppGrowthAIButton() }, update: { [weak self] view, row in
            guard let self = self, let button = view as? AppGrowthAIButton else { return }
            button.configure(self.analyses[row.path], enabled: !self.loading && self.resultSeconds == self.selection.seconds && (self.result?.latest ?? 0) > 0)
            button.onOpen = { [weak self] in self?.analyze(row.path) }
        }))
        let table = FileTableView(nameTitle: "应用", columns: columns, showsAI: false, showsActions: false,
                                  maximumHeight: 24 + FileTableView.rowHeight * 10 + 2)
        table.context = { [weak self] in self?.fileContext ?? FileContext() }
        table.onOpen = { [weak self] row in self?.showDetail(row.path) }
        table.onSort = { [weak self] key, ascending in
            guard ["name", "size", "delta", "rate"].contains(key) else { return }
            self?.sort = key; self?.ascending = ascending; self?.render()
        }
        host.install(table)
        return table
    }

    private func amount(_ bytes: Double?, partial: Bool) -> String {
        bytes.map { (partial ? "≥ " : "") + formatBytes($0) } ?? "—"
    }
    private func change(_ bytes: Double?) -> String {
        guard let bytes = bytes else { return "—" }
        return bytes == 0 ? "0 B" : formatBytesSigned(bytes)
    }

    private func render() {
        guard isViewLoaded else { return }
        // 读取请求的代次和暂时释放的表格数据不改变正在分析的快照。
        if let data = result, resultSeconds == selection.seconds {
            let identity = "\(selection.seconds)|\(data.latest)|\(data.base ?? 0)"
            analysisIdentity = identity
        }
        let table = ensureTable()
        table.setSort(key: sort, ascending: ascending)
        refreshButton.isEnabled = !loading
        scanButton.isEnabled = appDelegate?.scanProcess == nil && appDelegate?.maintenanceBusy != true
        if loading { status.set("正在查询已有快照…", color: Theme.ink2) }
        else if let data = result {
            let latest = data.latest > 0 ? DateFormatter.localizedString(from: Date(timeIntervalSince1970: data.latest), dateStyle: .short, timeStyle: .short) : "暂无扫描"
            status.set("统计于 \(latest)" + (data.span.map { " · 实际对比跨度 " + formatSpan($0) } ?? " · 至少需要两次可比扫描"), color: Theme.ink2)
            scopeTip.toolTip = data.message + (data.warnings.isEmpty ? "" : "\n" + data.warnings.joined(separator: "\n"))
        }
        let needle = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var items = (result?.items ?? []).filter {
            (group == "all" || (group == "shared" ? $0.shared : !$0.system && !$0.shared)) &&
            (needle.isEmpty || [$0.name, $0.bundleID, $0.path].contains { $0.lowercased().contains(needle) })
        }
        items.sort { a, b in
            if sort == "name" { return ascending ? a.name.localizedStandardCompare(b.name) == .orderedAscending : a.name.localizedStandardCompare(b.name) == .orderedDescending }
            let left = sort == "size" ? a.bytes : sort == "rate" ? a.rate : a.delta
            let right = sort == "size" ? b.bytes : sort == "rate" ? b.rate : b.delta
            if left == nil || right == nil { if left == nil && right == nil { return a.name < b.name }; return left != nil }
            if left == right { return a.name < b.name }
            return ascending ? left! < right! : left! > right!
        }
        let rows = items.map { item -> FileRow in
            var note = item.shared ? "共享目录单独统计，不计入各应用" : "\(item.parts.count) 个已识别关联位置"
            if item.partial { note += " · 统计不完整" }
            if item.sharedCount > 0 { note += " · 另有 \(item.sharedCount) 个共享位置" }
            if item.delta == nil { note += " · 暂无完整可比数据" }
            var row = FileRow(path: item.path, kb: (item.bytes ?? 0) / 1024, isFile: false, name: item.name, detail: note, allowDelete: false, allowAI: false)
            row.texts = ["size": amount(item.bytes, partial: item.partial), "delta": change(item.delta), "rate": item.rate.map(SpaceText.rate) ?? "—"]
            if let delta = item.delta { row.numbers["delta"] = delta }
            return row
        }
        host.emptyText = rows.isEmpty ? (loading ? "正在读取应用与存储快照…" : result?.latest == 0 ? "请点击“重新扫描”建立存储记录。" : "没有符合条件的应用。") : nil
        table.setRows(rows)
        summary.set("\(items.count) 项 · \(items.filter { $0.delta != nil }.count) 项可完整比较")
        if result != nil, resultSeconds == selection.seconds, !loading {
            overallAnalysis.configure(identity: analysisIdentity + "|\(group)|\(needle)") { [weak self] in
                guard let self = self, !self.loading, self.resultSeconds == self.selection.seconds,
                      let data = self.result, data.latest > 0, !items.isEmpty else { return nil }
                return AppGrowthAISnapshot.build(items, data: data, requested: self.selection.label)
            }
        }
        updateAnalysisButton()
        renderDetail()
    }

    private func updateAnalysisButton() {
        guard isViewLoaded, analysisButton != nil else { return }
        analysisButton.title = overallAnalysis.running ? "分析中 · 停止" : "AI 分析建议"
        analysisButton.isEnabled = overallAnalysis.running || (!loading && resultSeconds == selection.seconds && (result?.latest ?? 0) > 0 && (host.table?.count ?? 0) > 0)
        analysisButton.toolTip = "分析当前筛选应用在所选时段的增长，生成整体总结与主要应用建议"
    }

    private func analyzeAll() {
        if overallAnalysis.running { overallAnalysis.stop(); updateAnalysisButton(); return }
        guard AIAdvisor.shared.configured else {
            fileContext.openAISettings()
            toast("请先在 AI 模型设置中添加接口。")
            return
        }
        overallAnalysis.start()
    }

    private func analyze(_ path: String) {
        guard AIAdvisor.shared.configured else {
            fileContext.openAISettings()
            toast("请先在 AI 模型设置中添加接口。")
            return
        }
        guard !loading, resultSeconds == selection.seconds, let data = result, data.latest > 0, let item = data.items.first(where: { $0.path == path }) else { return }
        selectedPath = path
        if analyses[path] == nil {
            let analysis = GrowthAISummaryView()
            analysis.action = "app-growth-analyze"
            analysis.onOpen = { [weak self] path in self?.fileContext.navigate?(path) }
            analysis.onChange = { [weak self] in if self?.isCurrent == true { self?.render() } }
            analyses[path] = analysis
        }
        guard let analysis = analyses[path] else { return }
        let identity = "\(data.latest)|\(data.base ?? 0)|\(selection.seconds)|\(path)"
        let snapshot = AppGrowthAISnapshot.build(item, data: data, requested: selection.label)
        analysis.configure(identity: identity, snapshot: { snapshot })
        if !analysis.completed { analysis.start() }
        showDetail(path)
    }

    private func showDetail(_ path: String) {
        selectedPath = path
        renderDetail()
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isCurrent, self.selectedPath == path, !self.detailCard.isHidden,
                  let document = self.scroll.documentView else { return }
            self.view.layoutSubtreeIfNeeded()
            guard let table = self.host.table, let expanded = table.revealExpandedContent() else { return }
            self.view.layoutSubtreeIfNeeded()
            let frame = document.convert(expanded, from: table)
            let clip = self.scroll.contentView
            var visible = clip.bounds
            let top = visible.minY + (self.sticky?.bounds.height ?? 0) + 12
            if frame.minY < top || frame.maxY > visible.maxY {
                visible.origin.y = max(0, frame.minY - (self.sticky?.bounds.height ?? 0) - 12)
                clip.scroll(to: clip.constrainBoundsRect(visible).origin)
                self.scroll.reflectScrolledClipView(clip)
            }
        }
    }

    private func renderDetail() {
        guard isViewLoaded else { return }
        guard let table = host.table,
              let item = result?.items.first(where: { $0.path == selectedPath }),
              table.currentRows.contains(where: { $0.path == item.path }) else {
            host.table?.setExpandedContent(nil)
            detailCard.isHidden = true
            return
        }
        detailCard.isHidden = false
        analysisHost.removeAll()
        if let analysis = analyses[item.path] {
            let path = item.path
            analysis.configure(identity: analysisIdentity + "|" + path) { [weak self] in
                guard let self, !self.loading, self.resultSeconds == self.selection.seconds,
                      let data = self.result, let current = data.items.first(where: { $0.path == path }) else { return nil }
                return AppGrowthAISnapshot.build(current, data: data, requested: self.selection.label)
            }
            analysisHost.add(analysis)
        }
        detailTitle.set(item.name + " · 关联文件")
        detailNote.set(item.shared ? "这些目录只在共享汇总中计数。关联应用见每行说明。" : "仅展示已识别位置；未记录的大小与增长显示 —。点击目录进入存储感知。")
        detailTable.emptyText = "暂无可确认的关联位置。"
        detailTable.setRows(item.parts.map { part in
            let note = part.kind + " · " + displayPath(part.path) + (item.shared ? " · " + part.owners.joined(separator: "、") : "")
            var row = FileRow(path: part.path, kb: (part.bytes ?? 0) / 1024, isFile: (part.path as NSString).pathExtension == "plist", detail: note, allowDelete: false, allowAI: false)
            row.texts = ["size": amount(part.bytes, partial: part.partial), "delta": change(part.delta)]
            if let delta = part.delta { row.numbers["delta"] = delta }
            return row
        })
        table.setExpandedContent(detailCard, after: item.path)
    }
}

/// 缺失快照会断开曲线，避免把未知数据连成连续趋势。
private final class AppGrowthSpark: NSView {
    private var points: [(t: Double, bytes: Double?)] = []
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 24) }
    override init(frame: NSRect) { super.init(frame: frame); translatesAutoresizingMaskIntoConstraints = false }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func set(_ points: [(t: Double, bytes: Double?)]) { self.points = points; needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        let known = points.compactMap(\.bytes)
        guard known.count > 1, let first = points.first, let last = points.last, last.t > first.t else { return }
        let low = known.min()!, high = max(low + 1, known.max()!)
        let line = NSBezierPath()
        var continuing = false
        for point in points {
            guard let value = point.bytes else { continuing = false; continue }
            let position = NSPoint(x: 3 + (point.t - first.t) / (last.t - first.t) * (bounds.width - 6), y: 3 + (1 - (value - low) / (high - low)) * (bounds.height - 6))
            if continuing { line.line(to: position) } else { line.move(to: position) }
            continuing = true
        }
        line.lineWidth = 1.5; Theme.muted.setStroke(); line.stroke()
    }
}
