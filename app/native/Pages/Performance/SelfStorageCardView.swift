// 性能监控与设置共用自身存储清单，按所选历史时段比较文件占用。

import AppKit

final class SelfStorageCardView: CardView {
    var onOpen: ((String) -> Void)?
    private let rateValue = Label("—", size: 13, weight: .medium, digits: true)
    private let writtenValue = Label("—", size: 13, weight: .medium, digits: true)
    private let writtenTip = InfoTip("")
    private let total = Label("—", size: 22, weight: .semibold, digits: true)
    private let detailsTip = InfoTip("")
    private let errorLabel = Label("", size: 11.5, color: Theme.critical, lines: 2)
    private let groups = VStack(spacing: 0)
    private let period = PeriodSelection(defaultsKey: "MacPulseStoragePeriod", defaultKey: "1h")
    private var periodSubscription: Subscription?
    private var previous: SelfStorageSnapshot?
    private var loading = false
    private var requestedAt = -Double.infinity
    private var lastWrite: (uptime: Double, bytes: UInt64)?
    private var expanded: Set<String> = []
    private var comparisonRequest = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        addHeader("MacPulse 日志与缓存写入", tip: "主程序写入量取自 macOS 的进程计数，不含独立后台扫描进程。文件占用按磁盘已分配空间统计，与设置中的「存储与缓存」采用相同口径。文件占用变化不等于实际写入量。",
                  trailing: [ActionButton("刷新", symbol: "arrow.clockwise", style: .link) { [weak self] in self?.refresh(force: true) }])
        let statistics = HStack(spacing: 12, alignment: .top)
        statistics.distribution = .fillEqually
        let rate = VStack(spacing: 1)
        rate.add(Label("主程序写入速率", size: 11.5, color: Theme.muted), fill: false).add(rateValue, fill: false)
        let written = VStack(spacing: 1)
        let writtenHeading = HStack(spacing: 5)
        writtenHeading.add(Label("本次运行累计写入", size: 11.5, color: Theme.muted)).add(writtenTip)
        written.add(writtenHeading, fill: false).add(writtenValue, fill: false)
        statistics.add(rate).add(written)
        let started = SelfStorageProbe.startedAt.map {
            DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .medium)
        } ?? "系统未提供开始时间"
        writtenTip.toolTip = "统计开始时间：\(started)\n累计值从本次主程序进程启动时计起，重启后重新累计。"
        let totalRow = HStack(spacing: 8)
        totalRow.add(Label("文件占用总量", size: 13, weight: .medium)).add(total).add(detailsTip).addSpacer()
        period.fetch = { _, done in done(["ok": true]) }
        let filter = PeriodControl(period, label: "变化统计时段")
        let heading = HStack(spacing: 12)
        heading.add(Label("文件类别", size: 11.5, color: Theme.muted)).addSpacer()
        heading.add(Label("占用空间", size: 11.5, color: Theme.muted).constrain(width: 100))
        heading.add(Label("变化量", size: 11.5, color: Theme.muted).constrain(width: 100))
        heading.add(NSView().constrain(width: 12))
        errorLabel.isHidden = true
        content.add(statistics).add(Divider()).add(totalRow).add(filter).add(heading).add(groups).add(errorLabel)
        periodSubscription = period.changed.add { [weak self] in
            guard let self, let snapshot = self.previous else { return }
            self.compare(snapshot)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refresh(force: Bool = false) {
        guard force || (window != nil && !isHiddenOrHasHiddenAncestor && !visibleRect.isEmpty) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        refreshWrites(now: now)
        guard !loading, force || now - requestedAt >= 60 else { return }
        loading = true
        requestedAt = now
        SelfStorageStore.shared.load(force: force, maxAge: 60) { [weak self] snapshot, error in
            guard let self else { return }
            self.loading = false
            if let snapshot { self.apply(snapshot) }
            else {
                self.errorLabel.set("统计失败：" + (error ?? StorageSettingsText.retryLater))
                self.errorLabel.isHidden = false
            }
        }
    }

    /// 写入计数是一次原生查询，保持实时；目录库存独立按分钟读取。
    private func refreshWrites(now: Double) {
        if let lastWrite, now - lastWrite.uptime < 0.5 { return }
        guard let bytes = SelfStorageProbe.writtenBytes() else {
            lastWrite = nil
            rateValue.set("—")
            writtenValue.set("—")
            return
        }
        if let lastWrite, now > lastWrite.uptime, bytes >= lastWrite.bytes {
            rateValue.set(formatRate(Double(bytes - lastWrite.bytes) / (now - lastWrite.uptime)))
        } else { rateValue.set("—") }
        writtenValue.set(formatBytes(Double(bytes)))
        lastWrite = (now, bytes)
    }

    private func apply(_ snapshot: SelfStorageSnapshot) {
        guard previous?.uptime != snapshot.uptime else { return }
        total.set(snapshot.inventory.totalText)
        errorLabel.isHidden = true
        previous = snapshot
        compare(snapshot)
    }

    private func compare(_ snapshot: SelfStorageSnapshot) {
        comparisonRequest += 1
        let request = comparisonRequest, seconds = period.seconds, label = period.label
        let store = AppCore.shared.store
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let baseline = store?.storageBaseline(seconds: seconds, now: snapshot.time.timeIntervalSince1970)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.comparisonRequest == request else { return }
                self.render(snapshot, baseline: baseline, seconds: seconds, label: label)
            }
        }
    }

    private func render(_ snapshot: SelfStorageSnapshot, baseline: SelfStorageHistoryPoint?, seconds: Double, label: String) {
        groups.removeAll()
        for (index, group) in snapshot.inventory.groups.enumerated() {
            if index > 0 { groups.add(Divider()) }
            let row = HStack(spacing: 12)
            row.add(Label(group.label, size: 13, weight: .medium)).addSpacer()
            row.add(Label((group.items.contains { $0.partial } ? "至少 " : "") + formatBytes(group.bytes), size: 13, digits: true).constrain(width: 100))
            row.add(Label(snapshot.growth(for: "group." + group.id, from: baseline).map(formatBytesSigned) ?? "—", size: 12, color: Theme.muted, digits: true).constrain(width: 100))
            let disclosure = SettingsStorageDisclosure(content: row, insets: NSEdgeInsets(top: 12, left: 0, bottom: 12, right: 0),
                                                      label: group.label, open: expanded.contains(group.id)) { [weak self] in
                self?.fileTable(group, snapshot: snapshot, baseline: baseline) ?? NSView()
            }
            disclosure.onToggle = { [weak self] open in
                if open { self?.expanded.insert(group.id) } else { self?.expanded.remove(group.id) }
            }
            groups.add(disclosure)
        }
        let comparison: String
        if let baseline {
            let span = snapshot.time.timeIntervalSince1970 - baseline.time
            let date = DateFormatter.localizedString(from: Date(timeIntervalSince1970: baseline.time), dateStyle: .medium, timeStyle: .medium)
            comparison = "所选时段：\(label)；基准记录：\(date)；实际对比跨度：\(formatSpan(span))。" + (span < seconds ? "所选时段的历史不足，使用最早可比记录。" : "")
        } else {
            comparison = "所选时段：\(label)。暂无可比历史记录，变化量显示为“—”。"
        }
        detailsTip.toolTip = "展开分类可查看文件。点击文件夹进入存储感知；点击文件可定位并高亮。\n卡片可见时每分钟统计文件占用，写入计数随实时样本更新；可手动刷新文件占用。历史按分钟保存，最长保留 \(AppCore.shared.historyConfig.days) 天；不会补算记录开始前的数据。\n最近统计：\(DateFormatter.localizedString(from: snapshot.time, dateStyle: .medium, timeStyle: .medium))。\n\(comparison)\n文件占用变化包含生成、删除和日志轮转；读取不完整时不计算变化量。"
    }

    private func fileTable(_ group: SettingsStorageGroup, snapshot: SelfStorageSnapshot, baseline: SelfStorageHistoryPoint?) -> NSView {
        let table = FileTableView(columns: [
            .init(key: "size", title: "占用空间", width: 100, sortable: false, text: { $0.texts["size"] ?? "—" }),
            .init(key: "growth", title: "变化量", width: 100, sortable: false, text: { $0.texts["growth"] ?? "—" }),
        ], showsAI: false, showsActions: false, maximumHeight: .greatestFiniteMagnitude)
        table.emptyText = StorageSettingsText.noFiles
        table.onOpen = { [weak self] row in self?.onOpen?(row.path) }
        var seen = Set<String>()
        let rows = group.items.flatMap { item in
            item.locations.compactMap { file -> FileRow? in
                guard seen.insert(file.path).inserted else { return nil }
                var row = FileRow(path: file.path, kb: file.bytes / 1024, isFile: file.isFile,
                                  detail: item.displayLabel + " · " + displayPath((file.path as NSString).deletingLastPathComponent),
                                  allowDelete: false, allowAI: false)
                row.texts["size"] = (file.partial ? "至少 " : "") + formatBytes(file.bytes)
                row.texts["growth"] = snapshot.growth(for: file.path, from: baseline).map(formatBytesSigned) ?? "—"
                return row
            }
        }
        table.setRows(rows)
        return table
    }
}
