// 扫描执行记录：分页读取已有快照的元数据，页面隐藏时停止订阅。

import AppKit

private struct ScanHistoryRecord {
    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    let id: Int
    let time: Double
    let kind: String
    let seconds: Double?
    let recordedItems: Int?
    let roots: [String]
    let denied: [String]
    let deniedCount: Int

    init?(_ json: [String: Any]) {
        guard let id = json["id"] as? NSNumber, let time = json["ts"] as? NSNumber,
              time.doubleValue.isFinite, time.doubleValue > 0 else { return nil }
        self.id = id.intValue
        self.time = time.doubleValue
        kind = json["kind"] as? String ?? ""
        let duration = (json["seconds"] as? NSNumber)?.doubleValue
        seconds = duration.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        recordedItems = (json["recorded_items"] as? NSNumber).map { max(0, $0.intValue) }
        roots = json["roots"] as? [String] ?? []
        denied = json["denied"] as? [String] ?? []
        deniedCount = max(0, (json["denied_count"] as? NSNumber)?.intValue ?? denied.count)
    }

    var title: String {
        switch kind {
        case "full": return "完整扫描"
        case "incremental": return "增量更新"
        default: return "扫描"
        }
    }

    var duration: String { seconds.map { String(format: "%.1f 秒", $0) } ?? "—" }
    var count: String { recordedItems.map { "\($0) 项" } ?? "—" }
    var timestamp: String { Self.timeFormatter.string(from: Date(timeIntervalSince1970: time)) }
}

final class ScanHistoryPage: PageViewController, NSTableViewDataSource, NSTableViewDelegate {
    private static let pageSize = 50
    private let table = NSTableView()
    private let tableScroll = NSScrollView()
    private let status = Label("", size: 12, color: Theme.ink2, lines: 2)
    private let pageLabel = Label("", size: 12, color: Theme.muted, digits: true)
    private let paging = HStack(spacing: 8)
    private let detailCard = CardView()
    private let detailSummary = Label("", size: 13, weight: .medium, digits: true)
    private let detailScope = Label("", size: 12, color: Theme.ink2, lines: 3)
    private let detailCoverage = Label("", size: 12, color: Theme.ink2, lines: 2)
    private var refreshButton: ActionButton!
    private var previousButton: ActionButton!
    private var nextButton: ActionButton!
    private var scanButton: ActionButton!
    private var records: [ScanHistoryRecord] = []
    private var subscriptions: [Subscription] = []
    private var watcher: DirectoryWatcher?
    private var stamp = ""
    private var loaded = false
    private var loading = false
    private var offset = 0
    private var hasMore = false
    private var pendingOffset: Int?
    private var error: String?
    private var releaseGeneration = 0

    override func loadView() {
        super.loadView()
        let header = PageHeader("扫描历史")
        refreshButton = ActionButton("刷新", symbol: "arrow.clockwise") { [weak self] in self?.load(offset: 0) }
        scanButton = ActionButton("立即扫描", symbol: "viewfinder") { [weak self] in self?.appDelegate?.startScan() }
        header.tools.add(refreshButton).add(scanButton)

        table.backgroundColor = .clear
        table.rowHeight = 38
        table.intercellSpacing = NSSize(width: 12, height: 0)
        table.allowsMultipleSelection = false
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.delegate = self
        table.dataSource = self
        table.setAccessibilityLabel("扫描历史记录")
        for (key, title, width) in [("time", "扫描时间", 164.0), ("kind", "方式", 94.0),
                                    ("duration", "用时", 80.0), ("count", "快照记录", 92.0), ("coverage", "覆盖情况", 114.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key))
            column.title = title
            column.width = width
            column.minWidth = key == "time" ? 140 : 64
            column.resizingMask = .userResizingMask
            table.addTableColumn(column)
        }
        tableScroll.documentView = table
        tableScroll.drawsBackground = false
        tableScroll.hasVerticalScroller = true
        tableScroll.hasHorizontalScroller = true
        tableScroll.autohidesScrollers = true
        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        tableScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true

        previousButton = ActionButton("上一页", symbol: "chevron.left") { [weak self] in
            guard let self = self else { return }
            self.load(offset: max(0, self.offset - Self.pageSize))
        }
        nextButton = ActionButton("下一页", symbol: "chevron.right") { [weak self] in
            guard let self = self else { return }
            self.load(offset: self.offset + Self.pageSize)
        }
        paging.add(pageLabel).addSpacer().add(previousButton).add(nextButton)
        let card = CardView(padding: NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
        card.content.add(status).add(tableScroll).add(paging)

        detailCard.addHeader("扫描详情", tip: "快照记录为达到大小阈值的文件和目录。增量更新会复用未变化目录的记录。")
        detailCard.content.add(detailSummary).add(detailScope).add(detailCoverage)
        let heading = VStack(spacing: 12)
        heading.add(header)
        let filling = VStack(spacing: 12)
        filling.add(card).add(detailCard)
        SpacePageLayout.install(head: heading, filling: filling, in: view)
        render()
    }

    override func pageDidShow() {
        super.pageDidShow()
        releaseGeneration += 1
        subscriptions = [appDelegate?.scanChanged.add { [weak self] scanning in
            guard let self = self else { return }
            self.scanButton.isEnabled = !scanning
            if !scanning { self.load(offset: 0) }
        }].compactMap { $0 }
        watcher = DirectoryWatcher(url: cacheDir, debounce: 0.6) { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.isCurrent, self.scanStamp() != self.stamp else { return }
                self.load(offset: 0)
            }
        }
        if !loaded || stamp != scanStamp() { load(offset: 0) }
        else { render() }
    }

    override func pageDidHide() {
        super.pageDidHide()
        subscriptions.removeAll()
        watcher = nil
        pendingOffset = nil
        releaseGeneration += 1
        let generation = releaseGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self = self, !self.isCurrent, generation == self.releaseGeneration else { return }
            self.records.removeAll()
            self.loaded = false
            self.table.reloadData()
        }
    }

    override func route(_ target: String) {
        if target == "refresh" { load(offset: 0) }
    }

    override func reportDidChange() {
        loaded = false
        if isCurrent { load(offset: 0) }
    }

    private func scanStamp() -> String {
        let values = try? cacheDir.appendingPathComponent("scan-stamp.json").resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        return "\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(values?.fileSize ?? 0)"
    }

    private func load(offset requestedOffset: Int) {
        guard isCurrent else { return }
        guard !loading else { pendingOffset = requestedOffset; return }
        loading = true
        error = nil
        let requestedStamp = scanStamp()
        render()
        Backend.shared.call(["app", "scan-history-get"], ["limit": Self.pageSize, "offset": requestedOffset]) { [weak self] json in
            guard let self = self else { return }
            self.loading = false
            if json["ok"] as? Bool == true {
                let selectedID = self.records.indices.contains(self.table.selectedRow) ? self.records[self.table.selectedRow].id : nil
                self.records = (json["scans"] as? [[String: Any]] ?? []).prefix(Self.pageSize).compactMap(ScanHistoryRecord.init)
                self.offset = requestedOffset
                self.hasMore = json["has_more"] as? Bool ?? false
                self.loaded = true
                self.stamp = requestedStamp
                self.table.reloadData()
                if !self.records.isEmpty {
                    let selection = selectedID.flatMap { id in self.records.firstIndex { $0.id == id } } ?? 0
                    self.table.selectRowIndexes(IndexSet(integer: selection), byExtendingSelection: false)
                }
            } else {
                self.error = json["error"] as? String ?? "无法读取扫描历史，请重试。"
            }
            guard self.isCurrent else { return }
            if let pending = self.pendingOffset {
                self.pendingOffset = nil
                self.load(offset: pending)
            } else if requestedStamp != self.scanStamp() {
                self.load(offset: 0)
            } else {
                self.render()
            }
        }
    }

    private func render() {
        guard isViewLoaded else { return }
        refreshButton.isEnabled = !loading
        scanButton.isEnabled = appDelegate?.scanProcess == nil && appDelegate?.maintenanceBusy != true
        previousButton.isEnabled = !loading && offset > 0
        nextButton.isEnabled = !loading && hasMore
        paging.isHidden = offset == 0 && !hasMore
        pageLabel.set(records.isEmpty ? "" : "第 \(offset / Self.pageSize + 1) 页")
        if let error = error { status.set(error, color: Theme.critical) }
        else if loading { status.set("正在读取扫描历史…", color: Theme.ink2) }
        else if records.isEmpty { status.set("暂无扫描记录。完成扫描后可在这里查看执行详情。", color: Theme.muted) }
        else { status.set("", color: Theme.ink2) }
        status.isHidden = status.stringValue.isEmpty
        tableScroll.isHidden = records.isEmpty
        renderSelection()
    }

    private func renderSelection() {
        let index = table.selectedRow
        guard records.indices.contains(index) else { detailCard.isHidden = true; return }
        detailCard.isHidden = false
        let record = records[index]
        detailSummary.set("\(record.title) · 用时 \(record.duration) · 快照记录 \(record.count)")
        detailScope.set(record.roots.isEmpty ? "扫描范围未记录" : "扫描范围  " + record.roots.prefix(4).map(displayPath).joined(separator: "、"))
        detailScope.toolTip = record.roots.map(displayPath).joined(separator: "\n")
        detailCoverage.set(record.deniedCount > 0 ? "\(record.deniedCount) 个位置读取受限" : "未记录读取受限位置",
                           color: record.deniedCount > 0 ? Theme.warningText : Theme.ink2)
        detailCoverage.toolTip = record.denied.prefix(20).map(displayPath).joined(separator: "\n")
    }

    func numberOfRows(in tableView: NSTableView) -> Int { records.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard records.indices.contains(row), let column = tableColumn else { return nil }
        let identifier = column.identifier
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? ScanHistoryCell
            ?? ScanHistoryCell(digits: identifier.rawValue != "kind")
        cell.identifier = identifier
        let record = records[row]
        let text: String
        switch identifier.rawValue {
        case "time": text = record.timestamp
        case "kind": text = record.title
        case "duration": text = record.duration
        case "count": text = record.count
        default: text = record.deniedCount > 0 ? "部分位置受限" : "已完成"
        }
        cell.label.set(text, color: identifier.rawValue == "coverage" && record.deniedCount > 0 ? Theme.warningText : Theme.ink)
        cell.toolTip = text
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { renderSelection() }
}

private final class ScanHistoryCell: NSView {
    let label: Label

    init(digits: Bool) {
        label = Label("", size: 12.5, digits: digits)
        super.init(frame: .zero)
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
