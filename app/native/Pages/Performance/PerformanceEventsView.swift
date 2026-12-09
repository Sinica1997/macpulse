// 性能监控 · 异常事件分栏：所选时段的峰值汇总，以及按类别分组的异常事件。

import AppKit

/// 一条事件：标题行可展开，详情（说明、路径、当时活跃的进程）在展开时才创建。
final class EventRowView: BoxView {
    private let event: PerfEvent
    private let details = VStack(spacing: 8)
    private let chevron = NSImageView(image: .symbol("chevron.right", size: 10, weight: .semibold))
    private var built = false
    private var measuredWidth: NSLayoutConstraint?
    private var iconRequests: [(NSImageView, String?, String?)] = []
    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日 HH:mm:ss"
        return formatter
    }()
    private(set) var isOpen = false
    var onShowApplication: ((String) -> Void)?
    var onToggle: ((Int64, Bool) -> Void)?

    static func valueText(_ event: PerfEvent) -> String {
        guard let value = event.value, value.isFinite else { return "" }
        switch event.kind {
        case "cpu", "application_cpu": return String(format: "%.1f%%", value)
        case "temperature": return String(format: "%.0f°C", value)
        case "application_memory": return String(format: "%.1f GB", value)
        case "application_disk", "application_network": return String(format: "%.1f MB/s", value)
        case "memory": return [1: "正常", 2: "警告", 4: "严重"][Int(value)] ?? String(Int(value))
        case "memory_level": return MemoryPressureTier(rawValue: Int(value))?.title ?? String(Int(value))
        case "swap_rate": return String(format: "%.1f MB/s", value)
        default: return String(format: "%.1f GB", value)
        }
    }

    init(_ event: PerfEvent, open: Bool, timestamp: String? = nil) {
        self.event = event
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        fill = Theme.hover; radius = 8
        chevron.contentTintColor = Theme.muted
        chevron.constrain(width: 10)
        let header = HStack(spacing: 10)
        header.add(Label(event.title, size: 13, weight: .medium))
        header.add(Label(EventRowView.valueText(event), size: 13, weight: .semibold, color: Theme.critical, digits: true))
        header.addSpacer()
        header.add(Label(timestamp ?? EventRowView.stamp.string(from: Date(timeIntervalSince1970: event.ts)), size: 11.5, color: Theme.muted, digits: true)).add(chevron)
        let headerBox = NSView()
        headerBox.translatesAutoresizingMaskIntoConstraints = false
        headerBox.addSubview(header)
        header.pin(to: headerBox, insets: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12))
        headerBox.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(toggle)))
        details.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 12, right: 12)
        details.isHidden = true
        let stack = VStack(spacing: 0)
        stack.add(headerBox).add(details)
        addSubview(stack)
        stack.pin(to: self)
        if open { setOpen(true) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func toggle() {
        setOpen(!isOpen)
        onToggle?(event.id, isOpen)
    }

    func setOpen(_ open: Bool) {
        isOpen = open
        chevron.image = .symbol(open ? "chevron.down" : "chevron.right", size: 10, weight: .semibold)
        if open, !built { build() }
        details.isHidden = !open
    }

    private func build() {
        built = true
        details.add(Label.selectable(event.message, size: 12.5, color: Theme.ink))
        if let path = event.path, !path.isEmpty {
            let label = Label.selectable(displayPath(path), size: 12, color: Theme.ink2)
            label.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
            details.add(label)
        }
        if let appKey = event.appKey, !appKey.isEmpty {
            let row = HStack()
            row.add(ActionButton("查看应用 CPU / 内存历史") { [weak self] in self?.onShowApplication?(appKey) }).addSpacer()
            details.add(row)
        }
        if event.processes.isEmpty {
            details.add(Label("此事件未采集到关联进程。", size: 12, color: Theme.muted))
        } else {
            let head = HStack(spacing: 8)
            head.add(Label("峰值时活跃的应用 / 进程", size: 11.5, color: Theme.muted)).addSpacer()
            head.add(Label("CPU", size: 11.5, color: Theme.muted).constrain(width: 64)).add(Label("内存", size: 11.5, color: Theme.muted).constrain(width: 80))
            details.add(head)
            for process in event.processes.prefix(10) {
                let name = process["app_name"] as? String ?? process["name"] as? String ?? "进程"
                let path = process["app_path"] as? String
                // 旧版异常快照只有进程名；用名称解析应用，不能用可能已复用的历史 PID。
                let icon = AppIconCache.shared.imageView(forApp: path)
                iconRequests.append((icon, path, process["name"] as? String))
                icon.constrain(width: 18, height: 18)
                let cpu = (process["cpu"] as? NSNumber)?.doubleValue, memory = (process["mem"] as? NSNumber)?.doubleValue
                let cpuLabel = Label(cpu.map { String(format: "%.1f%%", $0) } ?? "—", size: 12, digits: true).constrain(width: 64)
                let memoryLabel = Label(memory.map(formatBytes) ?? "—", size: 12, digits: true).constrain(width: 80)
                let row = HStack(spacing: 8)
                row.add(icon).add(Label(name, size: 12.5))
                if let pid = (process["pid"] as? NSNumber)?.intValue { row.add(Label("PID \(pid)", size: 10.5, color: Theme.muted, digits: true)) }
                row.addSpacer().add(cpuLabel).add(memoryLabel)
                details.add(row)
            }
        }
        details.add(Label(event.note, size: 11.5, color: Theme.muted, lines: 0))
        refreshIcons()
    }

    func refreshIcons() {
        for (index, request) in iconRequests.enumerated() {
            let (icon, path, name) = request
            if let path {
                AppIconCache.shared.load(into: icon, forApp: path)
            } else if let name {
                ProcessApplicationIndex.shared.resolveApplicationPath(for: name) { [weak self, weak icon] path in
                    guard let self, self.isVisibleForUpdates, let icon, icon.isDescendant(of: self) else { return }
                    self.iconRequests[index] = (icon, path, nil)
                    AppIconCache.shared.load(into: icon, forApp: path)
                }
            }
        }
    }

    /// 仅为已创建的可见单元格测量展开内容，未显示的事件不创建约束树。
    func preferredHeight(width: CGFloat) -> CGFloat {
        let width = max(120, width)
        if measuredWidth == nil {
            measuredWidth = widthAnchor.constraint(equalToConstant: width)
            measuredWidth?.isActive = true
        } else {
            measuredWidth?.constant = width
        }
        return ceil(fittingSize.height) + 6
    }
}

/// 查询结果保留完整内容签名，峰值更新与相同事件不会触发列表重建。
private struct LoadedPerformanceEvent {
    struct Content: Equatable {
        let timestamp: Double
        let kind: String
        let title: String
        let message: String
        let value: Double?
        let threshold: Double?
        let processes: Data
        let path: String?
        let appKey: String?
    }
    let event: PerfEvent
    let timestamp: String
    let content: Content

    init(_ event: PerfEvent, formatter: DateFormatter) {
        self.event = event
        timestamp = formatter.string(from: Date(timeIntervalSince1970: event.ts))
        content = Content(timestamp: event.ts, kind: event.kind, title: event.title, message: event.message,
            value: event.value, threshold: event.threshold,
            processes: (try? JSONSerialization.data(withJSONObject: event.processes, options: [.sortedKeys])) ?? Data(),
            path: event.path, appKey: event.appKey)
    }
}

private final class PerformanceEventCell: FlippedView {
    private var content: EventRowView?
    private var signature: LoadedPerformanceEvent.Content?
    private var eventID: Int64?
    private var measuredWidth: CGFloat = 0
    private var measuredHeight: CGFloat = 0
    var onToggle: ((Int64, Bool) -> Void)?
    var onHeight: ((Int64, CGFloat, CGFloat) -> Void)?
    var onShowApplication: ((String) -> Void)?

    func configure(_ loaded: LoadedPerformanceEvent, open: Bool, width: CGFloat) {
        if eventID != loaded.event.id || signature != loaded.content {
            content?.removeFromSuperview()
            let content = EventRowView(loaded.event, open: open, timestamp: loaded.timestamp)
            content.translatesAutoresizingMaskIntoConstraints = true
            content.onToggle = { [weak self] id, open in
                self?.onToggle?(id, open)
                self?.measure(force: true)
            }
            content.onShowApplication = { [weak self] key in self?.onShowApplication?(key) }
            addSubview(content)
            self.content = content
            eventID = loaded.event.id
            signature = loaded.content
            measuredWidth = 0
        } else if content?.isOpen != open {
            content?.setOpen(open)
            measuredWidth = 0
        }
        frame.size.width = width
        measure(force: false)
        content?.refreshIcons()
    }

    override func layout() {
        super.layout()
        measure(force: false)
    }

    func refreshHeight() { measure(force: true) }

    private func measure(force: Bool) {
        guard let content, let eventID else { return }
        let width = max(120, bounds.width - 8)
        guard force || abs(width - measuredWidth) > 0.5 else { return }
        measuredWidth = width
        measuredHeight = max(40, content.preferredHeight(width: width))
        content.frame = NSRect(x: 4, y: 3, width: width, height: measuredHeight - 6)
        onHeight?(eventID, measuredHeight, width)
    }
}

final class PerformanceEventsView: NSView, PerformanceTab, NSTableViewDataSource, NSTableViewDelegate {
    private static let groups: [(kind: String, title: String)] = [
        ("application_cpu", "应用 CPU"), ("application_memory", "应用内存"), ("application_disk", "应用磁盘读写"),
        ("application_network", "应用网络"), ("cpu", "系统 CPU"), ("memory_level", "内存压力"), ("memory", "内存压力（旧记录）"),
        ("swap_rate", "交换读写"), ("swap_used", "交换用量"), ("temperature", "温度"),
        ("disk_free", "磁盘空间"), ("directory_growth", "目录增长"),
    ]
    private struct Row {
        let key: String
        let heading: String?
        let event: LoadedPerformanceEvent?
    }
    private struct Height {
        let width: CGFloat
        let value: CGFloat
    }
    private let context: PerformanceContext
    private let peaks = StatRowView()
    private let status = Label("正在读取事件…", size: 12.5, color: Theme.muted)
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private var rows: [Row] = []
    private var open: Set<Int64> = []
    private var heights: [Int64: Height] = [:]
    private var pendingHeights: [Int64: (height: Height, content: LoadedPerformanceEvent.Content)] = [:]
    private var heightUpdateScheduled = false
    private var peakTexts: [String] = []
    private var loadedRange: Double?
    private var loadedDatabaseVersion: Int64?
    private var requestedRange: Double?
    private var loading = false
    private var reloadPending = false
    private var requestVersion = 0
    private var liveScrolling = false
    private var pendingResult: (version: Int, range: Double, databaseVersion: Int64?, events: [LoadedPerformanceEvent]?)?
    private var scrollObservers: [NSObjectProtocol] = []

    init(_ context: PerformanceContext) {
        self.context = context
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let card = CardView()
        card.addHeader("峰值与异常事件", tip: "按所选时间查看峰值和异常。事件时间对应本次异常的最高读数（磁盘空间为最低值）；展开可查看当时活跃的应用。",
            trailing: [ActionButton("刷新") { [weak self] in self?.reload() }])
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("events"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self
        table.headerView = nil
        table.rowHeight = 40
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.style = .plain
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: 520).isActive = true
        card.content.add(peaks).add(Divider()).add(status).add(scroll)
        addSubview(card)
        card.pin(to: self)
        let center = NotificationCenter.default
        scrollObservers = [
            center.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: scroll, queue: .main) { [weak self] _ in
                self?.liveScrolling = true
            },
            center.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: scroll, queue: .main) { [weak self] _ in
                self?.liveScrolling = false
                self?.publishWhenIdle()
                self?.updateVisibleHeights()
                self?.scheduleHeightUpdate()
            },
        ]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { scrollObservers.forEach { NotificationCenter.default.removeObserver($0) } }

    var attention: Attention {
        var value = Attention()
        value.historyPage = true
        return value
    }
    func activate() {
        liveScrolling = false
        publishWhenIdle()
        scheduleHeightUpdate()
        reload()
    }
    func update(_ sample: Sample) {}
    func configChanged() {}
    func eventsChanged() { reload() }
    func viewportChanged() { publishWhenIdle() }

    func historyChanged() {
        let history = context.history
        func peak(_ metric: PerfMetric) -> Double? { history.compactMap { $0.peakValue(metric) }.max() }
        let total = context.latest?.memory?.total ?? Double(ProcessInfo.processInfo.physicalMemory)
        let values = [
            ("CPU 峰值", formatPercent(peak(.cpuTotal))),
            ("内存峰值", formatPercent(peak(.memUsed).map { $0 / max(1, total) * 100 })),
            ("GPU 峰值", formatPercent(peak(.gpuUtil))),
            ("最高温度", peak(.tempMax).map { String(format: "%.0f°C", $0) } ?? "—"),
        ]
        let texts = values.map { $0.1 }
        if texts != peakTexts { peakTexts = texts; peaks.set(values) }
        reload(force: requestedRange != context.range || loadedRange != context.range)
    }

    private func reload(force: Bool = true) {
        guard context.page?.isShowing(self) == true, window != nil, !isHiddenOrHasHiddenAncestor,
              let store = context.core.store else { return }
        if loading { reloadPending = true; return }
        loading = true
        requestVersion += 1
        let version = requestVersion, range = context.range
        let previousVersion = loadedDatabaseVersion
        requestedRange = range
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let databaseVersion = store.eventsDataVersion()
            var events: [LoadedPerformanceEvent]?
            if force || databaseVersion == nil || databaseVersion != previousVersion {
                let formatter = DateFormatter()
                formatter.dateFormat = "M月d日 HH:mm:ss"
                events = store.events(seconds: range, limit: 1000).map { LoadedPerformanceEvent($0, formatter: formatter) }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.loading = false
                guard version == self.requestVersion else { return }
                if range == self.context.range {
                    self.pendingResult = (version, range, databaseVersion, events)
                    self.publishWhenIdle()
                }
                if self.reloadPending || range != self.context.range {
                    self.reloadPending = false
                    self.reload()
                }
            }
        }
    }

    private func publishWhenIdle() {
        guard pendingResult != nil else { return }
        context.page?.performWhenIdle(key: "performance-events") { [weak self] in
            guard let self, !self.liveScrolling, self.context.page?.isShowing(self) == true,
                  self.window != nil, !self.isHiddenOrHasHiddenAncestor, let pending = self.pendingResult else { return }
            guard pending.version == self.requestVersion, pending.range == self.context.range else {
                self.pendingResult = nil
                return
            }
            self.pendingResult = nil
            if let events = pending.events {
                self.apply(events)
            } else {
                let cutoff = Date().timeIntervalSince1970 - pending.range
                if self.rows.contains(where: { ($0.event?.event.ts ?? .infinity) < cutoff }) {
                    self.apply(self.rows.compactMap(\.event).filter { $0.event.ts >= cutoff })
                }
            }
            self.loadedRange = pending.range
            self.loadedDatabaseVersion = pending.databaseVersion
        }
    }

    private func apply(_ events: [LoadedPerformanceEvent]) {
        let known = Set(PerformanceEventsView.groups.map(\.kind))
        let grouped = Dictionary(grouping: events) { known.contains($0.event.kind) ? $0.event.kind : "other" }
        var next: [Row] = []
        for (kind, title) in PerformanceEventsView.groups + [("other", "其他异常")] {
            guard let entries = grouped[kind], !entries.isEmpty else { continue }
            next.append(Row(key: "section:" + kind, heading: "\(title)（\(entries.count) 条）", event: nil))
            next.append(contentsOf: entries.map { Row(key: "event:\($0.event.id)", heading: nil, event: $0) })
        }
        status.set(events.isEmpty ? "此时段暂无异常事件" : "")
        status.isHidden = !events.isEmpty
        scroll.isHidden = events.isEmpty
        let old = Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0) })
        let oldKeys = rows.map(\.key), newKeys = next.map(\.key)
        let changed = IndexSet(next.indices.filter { index in
            let row = next[index]
            guard let previous = old[row.key] else { return false }
            return previous.heading != row.heading || previous.event?.content != row.event?.content
        })
        for index in changed { if let event = next[index].event { heights.removeValue(forKey: event.event.id) } }
        let currentIDs = Set(events.map { $0.event.id })
        heights = heights.filter { currentIDs.contains($0.key) }
        rows = next
        if oldKeys != newKeys {
            let difference = newKeys.difference(from: oldKeys)
            var removed = IndexSet(), inserted = IndexSet()
            for change in difference {
                switch change {
                case let .remove(offset, _, _): removed.insert(offset)
                case let .insert(offset, _, _): inserted.insert(offset)
                }
            }
            table.beginUpdates()
            table.removeRows(at: removed, withAnimation: [])
            table.insertRows(at: inserted, withAnimation: [])
            table.endUpdates()
        }
        if !changed.isEmpty {
            table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0))
            table.noteHeightOfRows(withIndexesChanged: changed)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard rows.indices.contains(row), let event = rows[row].event else { return 32 }
        let width = max(120, table.bounds.width - 8)
        if let height = heights[event.event.id], abs(height.width - width) <= 0.5 { return height.value }
        return open.contains(event.event.id) ? 240 : 40
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let item = rows[row]
        if let heading = item.heading {
            let identifier = NSUserInterfaceItemIdentifier("event-section")
            let label = (table.makeView(withIdentifier: identifier, owner: self) as? NSTextField)
                ?? Label("", size: 13, weight: .semibold, color: Theme.ink2)
            label.identifier = identifier
            label.stringValue = heading
            return label
        }
        guard let loaded = item.event else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("event-content")
        let cell = (table.makeView(withIdentifier: identifier, owner: self) as? PerformanceEventCell) ?? PerformanceEventCell()
        cell.identifier = identifier
        cell.onToggle = { [weak self] id, isOpen in
            guard let self else { return }
            if isOpen { self.open.insert(id) } else { self.open.remove(id) }
        }
        cell.onShowApplication = { [weak self] key in self?.context.page?.showApplication(key) }
        cell.onHeight = { [weak self] id, height, width in
            self?.updateHeight(id: id, height: height, width: width, content: loaded.content)
        }
        cell.configure(loaded, open: open.contains(loaded.event.id), width: table.bounds.width)
        return cell
    }

    private func updateHeight(id: Int64, height: CGFloat, width: CGFloat, content: LoadedPerformanceEvent.Content) {
        if let previous = heights[id], abs(previous.value - height) <= 0.5, abs(previous.width - width) <= 0.5 { return }
        pendingHeights[id] = (Height(width: width, value: height), content)
        scheduleHeightUpdate()
    }

    private func scheduleHeightUpdate() {
        guard !pendingHeights.isEmpty, !heightUpdateScheduled else { return }
        heightUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.heightUpdateScheduled = false
            self.context.page?.performWhenIdle(key: "performance-event-heights") { [weak self] in
                guard let self, !self.liveScrolling, self.context.page?.isShowing(self) == true else { return }
                let pending = self.pendingHeights
                self.pendingHeights.removeAll()
                let width = max(120, self.table.bounds.width - 8)
                var changed = IndexSet()
                for (index, row) in self.rows.enumerated() {
                    guard let event = row.event, let update = pending[event.event.id],
                          update.content == event.content, abs(update.height.width - width) <= 0.5 else { continue }
                    self.heights[event.event.id] = update.height
                    changed.insert(index)
                }
                if !changed.isEmpty { self.table.noteHeightOfRows(withIndexesChanged: changed) }
            }
        }
    }

    private func updateVisibleHeights() {
        table.enumerateAvailableRowViews { [weak self] rowView, row in
            guard let self, self.rows.indices.contains(row), let event = self.rows[row].event,
                  let cell = rowView.view(atColumn: 0) as? PerformanceEventCell else { return }
            cell.configure(event, open: self.open.contains(event.event.id), width: self.table.bounds.width)
            cell.refreshHeight()
        }
    }
}
