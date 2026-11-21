// 应用增长：按需批量查询存储快照。没有独立采样器、后台定时器或应用目录大小遍历。
import AppKit

final class AppGrowthPage: PageViewController {
    private let selection = PeriodSelection(defaultsKey: "MacPulseAppGrowthPeriod", loadsCustomHistory: false)
    private let search = AppCleanerSearchField(placeholder: "搜索应用或 Bundle ID…", label: "搜索应用增长")
    private var filter: SegmentedTabs!
    private var refreshButton: ActionButton!
    private var scanButton: ActionButton!
    private let status = Label("", size: 12, color: Theme.ink2, lines: 2)
    private let summary = Label("", size: 12, color: Theme.muted)
    private let scopeTip = InfoTip("只汇总已识别的关联文件；大小来自已有存储快照。共享目录单独列出。未统计、权限受限和缺少可比快照时显示 —。增长是磁盘占用净变化。")
    private let host = SpaceTableHost()
    private var tableSignature = ""
    private let detailCard = CardView(padding: NSEdgeInsets(top: 12, left: 14, bottom: 8, right: 14))
    private let detailTitle = Label("", size: 14, weight: .semibold)
    private var detailTable: FileTableView!
    private let detailNote = Label("", size: 11, color: Theme.muted, lines: 2)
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
        refreshButton = ActionButton("刷新", symbol: "arrow.clockwise", tip: "重新读取应用归属和已有快照，不扫描应用数据目录") { [weak self] in self?.load(refresh: true) }
        scanButton = ActionButton("重新扫描", symbol: "viewfinder", tip: "运行一次完整存储扫描，更新大小记录") { [weak self] in self?.appDelegate?.startScan() }
        header.tools.add(refreshButton).add(scanButton)
        filter = SegmentedTabs([("user", "我的应用"), ("all", "全部"), ("shared", "共享目录")], selected: group) { [weak self] key in self?.group = key; self?.render() }
        search.onChange = { [weak self] _ in self?.render() }
        let controls = HStack(spacing: 12)
        controls.add(search).add(filter)
        let heading = VStack(spacing: 12)
        heading.add(header).add(PeriodControl(selection), fill: false).add(controls).add(status)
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
        ], showsAI: false, showsActions: false)
        detailTable.context = { [weak self] in self?.fileContext ?? FileContext() }
        detailTable.onOpen = { [weak self] row in self?.windowController?.showPage("browse", route: row.path) }
        detailCard.content.add(detailHeading).add(detailNote).add(detailTable)
        let detailHeight = detailCard.heightAnchor.constraint(equalToConstant: 224)
        detailHeight.priority = .init(480); detailHeight.isActive = true
        let filling = VStack(spacing: 12)
        filling.add(card).add(detailCard)
        SpacePageLayout.install(head: heading, filling: filling, in: view)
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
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
        if !refreshIndex, let cached = cache[seconds] { result = cached; render(); return }
        guard !loading else { render(); return }
        loading = true
        let requestedRefresh = refreshIndex
        refreshIndex = false
        generation += 1
        let token = generation, requestedStamp = stamp
        render()
        process = Backend.shared.call(["app", "app-growth-get"], ["seconds": seconds, "refresh": requestedRefresh]) { [weak self] json in
            guard let self = self, token == self.generation else { return }
            self.process = nil; self.loading = false
            if json["ok"] as? Bool == true {
                let data = AppGrowthSnapshot(json)
                if requestedStamp == self.scanStamp() {
                    if self.cache.count >= 8 { self.cache.removeAll() }
                    self.cache[seconds] = data
                    if self.selection.seconds == seconds { self.result = data }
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
        SpaceColumns.fitting([("size", 104), ("delta", 104), ("rate", 84), ("trend", 100)], droppable: ["trend", "rate"], available: host.bounds.width)
    }
    private func signature() -> String { visibleColumns.joined(separator: "|") }
    private func ensureTable() -> FileTableView {
        let wanted = signature()
        if let table = host.table, wanted == tableSignature { return table }
        tableSignature = wanted
        let columns: [FileTableView.Column] = visibleColumns.map { key in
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
        let table = FileTableView(nameTitle: "应用", columns: columns, showsAI: false, showsActions: false)
        table.context = { [weak self] in self?.fileContext ?? FileContext() }
        table.onOpen = { [weak self] row in self?.selectedPath = row.path; self?.renderDetail() }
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
        summary.set("\(items.count) 项 · \(items.filter { $0.delta != nil }.count) 项可完整比较 · 点击应用查看关联目录")
        renderDetail()
    }

    private func renderDetail() {
        guard isViewLoaded else { return }
        guard let item = result?.items.first(where: { $0.path == selectedPath }) else { detailCard.isHidden = true; return }
        detailCard.isHidden = false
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
