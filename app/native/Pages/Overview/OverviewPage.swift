// 概览：磁盘空间、性能摘要、工具入口、空间去向、空间趋势，以及增长最多与可清理的项目。
// 只有性能摘要随采样刷新（页面可见时）；其余内容在扫描数据或对比时段变化时重建。

import AppKit

final class OverviewPage: PageViewController {
    private let scroll = PageScrollView()
    private let header = PageHeader("概览")
    private let banner = VStack(spacing: 8)
    // 磁盘
    private let ring = DiskRingView()
    private let heroStatus = Pill("")
    private let heroTitle = Label("", size: 26, weight: .bold, digits: true)
    private let heroDescription = Label("", size: 13, color: Theme.ink2, lines: 2)
    private var scanButton: ActionButton!
    private var hintsButton: ActionButton!
    private let heroMeta = Label("", size: 12, color: Theme.ink2)
    // 性能摘要
    private let perfCard = CardView()
    private let perfGrid = AdaptiveGrid(minimumColumnWidth: 150, maximumColumns: 7)
    private var perfTiles: [String: PerfTile] = [:]
    private var perfSignature = ""
    // 其余分区
    private let tools = HStack(spacing: 14, alignment: .top)
    private let kpis = HStack(spacing: 12, alignment: .top)
    private let breakdownCard = CardView()
    private let trendCard = CardView()
    private let growthCard = CardView()
    private let hintsCard = CardView()
    private var tableShown = false
    private var subscriptions: [Subscription] = []
    private var sampleSubscription: Subscription?
    private var netTop = 1e5
    private var needsRefresh = true

    private var trendView: String {
        get { UserDefaults.standard.string(forKey: "MacPulseTrendView") == "delta" ? "delta" : "used" }
        set { UserDefaults.standard.set(newValue, forKey: "MacPulseTrendView") }
    }
    private var trendZoom: Bool {
        get { UserDefaults.standard.bool(forKey: "MacPulseTrendZoom") }
        set { UserDefaults.standard.set(newValue, forKey: "MacPulseTrendZoom") }
    }

    override func loadView() {
        super.loadView()
        view.addSubview(scroll)
        scroll.pin(to: view)
        if let periods = periods { header.tools.add(PeriodControl(periods)) }

        // 磁盘卡片
        let hero = CardView(padding: NSEdgeInsets(top: 26, left: 30, bottom: 26, right: 30))
        scanButton = ActionButton("立即扫描", style: .primary) { [weak self] in self?.appDelegate?.startScan() }
        hintsButton = ActionButton("查看可清理项") { [weak self] in self?.windowController?.showPage("cleanup", route: "hints") }
        for button in [scanButton!, hintsButton!] {
            button.controlSize = .large
            // 宽一点更好看，但不能为此把窗口撑宽：优先级低于“窗口保持大小”（500），窗口窄时按钮收到文字的宽度
            let wide = button.widthAnchor.constraint(greaterThanOrEqualToConstant: 150)
            wide.priority = .init(400)
            wide.isActive = true
        }
        let actions = HStack(spacing: 12)
        actions.add(scanButton).add(hintsButton).addSpacer()
        let main = VStack(spacing: 0)
        main.add(heroStatus, fill: false, spacingAfter: 10).add(heroTitle, fill: false, spacingAfter: 6)
        main.add(heroDescription, spacingAfter: 18).add(actions, spacingAfter: 8).add(heroMeta, fill: false)
        let heroRow = HStack(spacing: 36)
        ring.constrain(width: 188, height: 188)
        heroRow.add(ring).add(main)
        hero.content.add(heroRow)

        // 性能摘要
        perfCard.addHeader("性能", trailing: [ActionButton("性能监控 ›", style: .link) { [weak self] in self?.windowController?.showPage("perf") }])
        perfCard.content.add(perfGrid)
        perfGrid.spacing = 10

        tools.distribution = .fillEqually
        kpis.distribution = .fillEqually
        let lists = AdaptiveGrid(minimumColumnWidth: 340, maximumColumns: 2)
        lists.setItems([growthCard, hintsCard])

        scroll.stack.add(header).add(banner).add(hero).add(perfCard).add(tools).add(kpis).add(breakdownCard).add(trendCard).add(lists)

        if let periods = periods { subscriptions.append(periods.changed.add { [weak self] in self?.refresh() }) }
        if let delegate = appDelegate { subscriptions.append(delegate.scanChanged.add { [weak self] _ in self?.refreshScanButton() }) }
        subscriptions.append(core.configChanged.add { [weak self] _ in self?.refresh() })
        subscriptions.append(DeletedRegistry.shared.changed.add { [weak self] _ in
            guard let self = self else { return }
            if self.isCurrent { self.refreshLists() } else { self.needsRefresh = true }
        })
        refresh()
    }

    override var attention: Attention { Attention(livePage: true) }

    override func pageDidShow() {
        super.pageDidShow()
        if needsRefresh { refresh() } else { refreshHero() }
        sampleSubscription = core.samples.add { [weak self] sample in self?.updatePerformance(sample) }
        if let latest = core.engine.latest { updatePerformance(latest) }
    }

    override func pageDidHide() {
        super.pageDidHide()
        sampleSubscription = nil
    }

    override func reportDidChange() { refresh() }

    private var data: ReportData? { report?.data }
    private var hasScans: Bool { (data?.scanCount ?? 0) > 0 }
    private func number(_ key: String, _ fallback: Double) -> Double { (core.config[key] as? NSNumber)?.doubleValue ?? fallback }
    private var cleanupMinimumBytes: Double { number("cleanup_min_mb", 100) * 1e6 }

    private func refresh() {
        guard isCurrent else { needsRefresh = true; return }
        needsRefresh = false
        refreshHeader()
        refreshHero()
        rebuildPerformanceTiles()
        refreshTools()
        refreshKPIs()
        refreshBreakdown()
        refreshTrend()
        refreshLists()
    }

    // MARK: 页头与提示

    static func intervalText(_ hours: Double) -> String {
        hours <= 0 ? "关闭定期完整扫描" : hours == 24 ? "每天一次" : "每 \(hours == hours.rounded() ? String(Int(hours)) : String(hours)) 小时"
    }

    private func refreshHeader() {
        banner.removeAll()
        guard let data = data else {
            header.setSubtitle(report?.loading == true ? "正在读取扫描数据…" : "暂无扫描记录 · 可立即扫描，性能监控与设置仍可使用")
            if let error = report?.error { banner.add(NoticeView(error, symbol: "exclamationmark.triangle", color: Theme.warning)) }
            return
        }
        if !hasScans {
            header.setSubtitle("暂无扫描记录 · 可立即扫描，性能监控与设置仍可使用")
        } else {
            let hours = number("scan_interval_hours", 6)
            let schedule = data.installed ? (hours > 0 ? "自动扫描：" + OverviewPage.intervalText(hours) : "仅手动扫描") : "后台监控未开启"
            header.setSubtitle("最近扫描 \(formatDateTime(data.latest.ts)) · 用时 \(Int(data.latest.seconds.rounded())) 秒 · 共 \(data.scanCount) 次扫描 · \(schedule)")
        }
        if data.scanCount < 2 {
            banner.add(NoticeView(data.scanCount > 0 ? "仅有 1 次扫描记录，增长数据将在下次扫描后显示" : "暂无扫描记录，扫描后可查看目录占用与增长；性能监控与设置可直接使用",
                                  trailing: [ActionButton("立即扫描", style: .link) { [weak self] in self?.appDelegate?.startScan() }]))
        }
        if data.limited {
            let notice = NoticeView("未获得完全磁盘访问权限，部分受保护目录未计入统计", symbol: "lock", color: Theme.warning,
                                    trailing: [ActionButton("授权", style: .link) { [weak self] in self?.appDelegate?.openPermission() }])
            notice.toolTip = "邮件、信息、Safari、废纸篓、文稿 / 桌面 / 下载及其他应用的数据需要该权限，未读取的部分计入「未统计」。授权前后的数据会自动校正，不会计为增长。"
            banner.add(notice)
        }
        if !data.installed {
            banner.add(NoticeView("后台监控未开启：在终端运行 macpulse install 后，会定时扫描并在空间不足时提醒"))
        }
        banner.isHidden = banner.arrangedSubviews.isEmpty
    }

    // MARK: 磁盘

    private func refreshHero() {
        let live = diskSpace()
        let recorded = data?.diskNow
        guard let total = live?.total ?? recorded?.total, let free = live?.free ?? recorded?.free, total > 0 else { return }
        let used = total - free
        let alert = core.alertFreeBytes
        let level: DiskRingView.Level = free < alert ? .stop : free < alert * 2 ? .warn : .ok
        ring.fraction = used / total
        ring.level = level
        let color = level == .ok ? Theme.good : level == .warn ? Theme.warning : Theme.critical
        let status = level == .ok ? ("空间充足", "磁盘空间充足") : level == .warn ? ("空间偏少", "磁盘空间偏少，建议清理") : ("空间紧张", "磁盘空间紧张，请尽快清理")
        heroStatus.set(status.0, color: level == .warn ? Theme.ink : color, background: Theme.alpha(color, 0.16))
        heroStatus.toolTip = status.1
        ring.setAccessibilityLabel("已用空间 \(Int((used / total * 100).rounded()))%，\(status.1)")
        heroTitle.set("可用 " + formatBytes(free))
        var description = "共 \(formatBytes(total)) · 已用 \(formatBytes(used))"
        if let data = data, let periods = periods, let base = periods.diskBaseline(in: data) {
            let change = used - (base.total - base.free)
            if abs(change) >= 1e6 { description += " · \(periods.label)\(change > 0 ? "增加" : "减少") \(formatBytes(abs(change)))" }
        }
        heroDescription.set(description)
        let hints = data?.hints ?? []
        hintsButton.isHidden = hints.isEmpty
        heroMeta.isHidden = hints.isEmpty
        if !hints.isEmpty { heroMeta.set("可清理项 \(hints.count) 项 · 约 \(formatBytes(data?.hintsTotalBytes ?? 0))") }
        refreshScanButton()
    }

    private func refreshScanButton() {
        let scanning = appDelegate?.scanProcess != nil
        scanButton.title = scanning ? "扫描中…" : "立即扫描"
        scanButton.isEnabled = !scanning
    }

    // MARK: 性能摘要

    private final class PerfTile: TapCard {
        let value = Label("—", size: 18, weight: .semibold, digits: true)
        let sub = Label(" ", size: 11.5, color: Theme.muted, digits: true, lines: 2)
        let meter = MeterView(height: 4)
        /// 标题右侧的状态标签（例如内存压力档位），用档位颜色强调。
        let badge = Pill("")

        init(title: String, tip: String, action: @escaping () -> Void) {
            super.init(frame: .zero)
            radius = 9
            restingFill = nil
            hoverFill = Theme.hover
            onTap = action
            let stack = VStack(spacing: 3)
            let head = HStack(spacing: 6)
            head.add(Label(title, size: 12, weight: .medium, color: Theme.ink2)).addSpacer().add(badge)
            badge.isHidden = true
            stack.add(head).add(value, fill: false)
            stack.add(meter, spacingAfter: 4).add(sub, fill: false)
            addSubview(stack)
            stack.pin(to: self, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
            toolTip = tip
            setAccessibilityLabel(title)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func set(_ text: String, _ detail: String, fraction: Double, color: NSColor) {
            value.set(text)
            sub.set(detail)
            meter.fraction = min(1, max(0, fraction / 100))
            meter.color = color
        }

        func setBadge(_ text: String?, color: NSColor) {
            badge.isHidden = text == nil
            if let text = text { badge.set(text, color: Theme.textColor(color), background: Theme.alpha(color, 0.18)) }
        }
    }

    private func rebuildPerformanceTiles() {
        let keys = enabledItems("perf_order", "perf_off", in: core.config)
        let volumes = keys.contains("disk") ? (core.engine.latest?.volumes ?? []) : []
        let signature = keys.joined(separator: ",") + "|" + volumes.map(\.mount).joined(separator: ",")
        guard signature != perfSignature else { return }
        perfSignature = signature
        perfTiles = [:]
        var views: [NSView] = []
        func add(_ key: String, _ title: String, target: String) {
            let tile = PerfTile(title: title, tip: "在性能监控中查看\(title)") { [weak self] in self?.windowController?.showMetric(target) }
            perfTiles[key] = tile
            views.append(tile)
        }
        for key in keys {
            guard let metric = Metric(rawValue: key) else { continue }
            if metric == .disk {
                add("disk", volumes.isEmpty ? "磁盘" : "磁盘 1", target: "disk")
                for (index, volume) in volumes.enumerated() { add("vol:" + volume.mount, "磁盘 \(index + 2)", target: "disk") }
            } else {
                add(key, metric.title, target: key)
            }
        }
        perfGrid.maximumColumns = max(1, min(7, views.count))
        perfGrid.setItems(views.isEmpty ? [emptyState("性能监控的项目均已关闭")] : views)
        if let latest = core.engine.latest { updatePerformance(latest) }
    }

    private func updatePerformance(_ sample: Sample) {
        if sample.volumes.map(\.mount).joined(separator: ",") != perfSignature.split(separator: "|", omittingEmptySubsequences: false).last.map(String.init) ?? "",
           perfTiles["disk"] != nil {
            rebuildPerformanceTiles()
        }
        if let cpu = sample.cpu, let tile = perfTiles["cpu"] {
            tile.set(formatPercent(cpu.total), "用户 \(formatPercent(cpu.user)) · 系统 \(formatPercent(cpu.system))", fraction: cpu.total, color: Theme.color(for: .cpu))
        }
        if let memory = sample.memory, let tile = perfTiles["mem"] {
            let tier = memory.pressureTier
            let pressure = memory.pressurePercent.map { formatPercent($0) } ?? "—"
            tile.set(formatBytes(memory.used), "已用 \(formatPercent(memory.usedPercent)) · 压力 \(pressure)\n交换区 \(formatBytes(memory.swapUsed)) · \(memory.swapTier.title)",
                     fraction: memory.usedPercent, color: Theme.color(for: .mem))
            tile.setBadge(tier.map { "压力 " + $0.title }, color: tier.map { Theme.color(for: $0) } ?? Theme.muted)
        }
        func space(_ tile: PerfTile, total: Double?, free: Double?, read: Double?, write: Double?) {
            guard let total = total, let free = free, total > 0 else { tile.set("—", " ", fraction: 0, color: Theme.color(for: .disk)); return }
            let low = free < core.alertFreeBytes
            tile.set("可用 " + formatBytes(free), read != nil ? "读 \(formatRate(read)) · 写 \(formatRate(write))" : "共 " + formatBytes(total),
                     fraction: (total - free) / total * 100, color: low ? Theme.critical : Theme.color(for: .disk))
        }
        if let disk = sample.disk, let tile = perfTiles["disk"] { space(tile, total: disk.total, free: disk.free, read: disk.read, write: disk.write) }
        for volume in sample.volumes {
            if let tile = perfTiles["vol:" + volume.mount] { space(tile, total: volume.total, free: volume.free, read: volume.read, write: volume.write) }
        }
        if let net = sample.network, let tile = perfTiles["net"] {
            // 进度条相对近期的最高速率（缓慢回落），避免一直贴满或贴底
            netTop = max(1e5, max(netTop * 0.98, max(net.rx, net.tx)))
            tile.set("↓ " + formatRate(net.rx), "↑ " + formatRate(net.tx), fraction: net.rx / netTop * 100, color: Theme.rateA)
        }
        if let gpu = sample.gpu, let tile = perfTiles["gpu"] {
            tile.set(formatPercent(gpu.utilization), gpu.name, fraction: gpu.utilization ?? 0, color: Theme.color(for: .gpu))
        }
        if let sensors = sample.sensors, let tile = perfTiles["sensors"] {
            let hottest = sensors.hottest
            tile.set(hottest.map { String(format: "%.0f°C", $0) } ?? "—", "\(sensors.fans.count) 个风扇", fraction: hottest ?? 0, color: Theme.color(for: .sensors))
        }
        if let battery = sample.battery, let tile = perfTiles["battery"] {
            let detail = battery.present ? "最大容量 · " + (battery.cycles.map { "\($0) 次循环" } ?? "循环次数未知") : "此设备没有电池"
            let health = battery.displayHealth
            tile.set(battery.present && health != nil ? formatPercent(health) : "—", detail, fraction: health ?? 0, color: Theme.color(for: .battery))
        }
    }

    // MARK: 工具入口

    private func toolCard(page: String, symbol: String, color: UInt32, name: String, value: String, meta: String) -> NSView {
        let card = TapCard()
        card.onTap = { [weak self] in self?.windowController?.showPage(page) }
        let iconBox = BoxView(fill: NSColor(hex: color), radius: 7)
        iconBox.constrain(width: 24, height: 24)
        let icon = NSImageView(image: .symbol(symbol, size: 12, weight: .semibold))
        icon.contentTintColor = .white
        icon.translatesAutoresizingMaskIntoConstraints = false
        iconBox.addSubview(icon)
        NSLayoutConstraint.activate([icon.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor), icon.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor)])
        let chevron = NSImageView(image: .symbol("chevron.right", size: 10, weight: .semibold))
        chevron.contentTintColor = Theme.muted
        let head = HStack(spacing: 8)
        head.add(iconBox).add(Label(name, size: 13, weight: .semibold, color: Theme.ink2)).addSpacer().add(chevron)
        let stack = VStack(spacing: 0)
        stack.add(head, spacingAfter: 12).add(Label(value, size: 22, weight: .semibold, digits: true), fill: false, spacingAfter: 3)
        stack.add(Label(meta, size: 12, color: Theme.muted))
        card.addSubview(stack)
        stack.pin(to: card, insets: NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16))
        card.toolTip = "\(name)：\(value) · \(meta)"
        card.setAccessibilityLabel("\(name)，\(value)，\(meta)")
        return card
    }

    private func refreshTools() {
        tools.removeAll()
        let data = self.data
        let hints = data?.hints ?? []
        let big = data?.nodes.reduce(0) { $0 + ($1.isFile && $1.bytes >= cleanupMinimumBytes ? 1 : 0) } ?? 0
        let period = periods?.label ?? ""
        let changed = data.flatMap { periods?.period(in: $0) != nil ? periods?.culprits(in: $0) : nil } ?? []
        // 变化来源里增加和减少都有：卡片上的数值只算增加的部分
        let grown = changed.filter { $0.delta > 0 }, shrunk = changed.filter { $0.delta < 0 }
        let grownTotal = grown.reduce(0) { $0 + $1.delta * 1024 }
        let changeMeta = [grown.isEmpty ? nil : "\(grown.count) 项变大", shrunk.isEmpty ? nil : "\(shrunk.count) 项变小", period]
            .compactMap { $0 }.joined(separator: " · ")
        let top = data?.largestHomeChild
        tools.add(toolCard(page: "cleanup", symbol: "sparkles", color: 0x20bf6b, name: "存储清理",
                           value: hints.isEmpty ? "—" : formatBytes(data?.hintsTotalBytes ?? 0),
                           meta: [hints.isEmpty ? "暂无可清理项" : "\(hints.count) 项可清理", big > 0 ? "\(big) 个大文件" : ""].filter { !$0.isEmpty }.joined(separator: " · ")))
        tools.add(toolCard(page: "growth", symbol: "chart.bar.fill", color: 0xff8a3d, name: "增长排行",
                           value: grown.isEmpty ? "—" : "+" + formatBytes(grownTotal),
                           meta: changed.isEmpty ? "\(period)内无明显变化" : changeMeta))
        tools.add(toolCard(page: "browse", symbol: "folder.fill", color: 0x6c5ce7, name: "存储感知",
                           value: top.map { formatBytes($0.bytes) } ?? "—",
                           meta: top.map { "最大目录：" + $0.name } ?? "逐层查看占用"))
    }

    // MARK: 指标

    private func kpiCard(_ title: String, _ value: String, _ note: String, color: NSColor = Theme.ink) -> NSView {
        let card = CardView()
        card.content.spacing = 6
        card.content.add(Label(title, size: 13, color: Theme.ink2), fill: false)
        card.content.add(Label(value, size: 28, weight: .semibold, color: color, digits: true), fill: false)
        card.content.add(Label(note, size: 12.5, color: Theme.ink2, lines: 2))
        return card
    }

    /// 用最近 14 天的已用空间做线性回归，估算用满时间。
    static func fullForecast(_ disk: [(ts: Double, total: Double, free: Double)]) -> (value: String, note: String) {
        guard let last = disk.last else { return ("数据积累中", "需要 1 天以上的记录") }
        let recent = disk.filter { $0.ts >= last.ts - 14 * 86_400 }
        let span = (recent.last?.ts ?? 0) - (recent.first?.ts ?? 0)
        guard recent.count >= 3, span >= 86_400 else { return ("数据积累中", "需要 1 天以上的记录") }
        let n = Double(recent.count)
        let meanX = recent.reduce(0) { $0 + $1.ts } / n, meanY = recent.reduce(0) { $0 + ($1.total - $1.free) } / n
        var numerator = 0.0, denominator = 0.0
        for point in recent {
            numerator += (point.ts - meanX) * ((point.total - point.free) - meanY)
            denominator += (point.ts - meanX) * (point.ts - meanX)
        }
        let perDay = denominator != 0 ? numerator / denominator * 86_400 : 0
        if perDay <= 1e7 { return ("暂无风险", "近 \(formatSpan(span))无持续增长") }
        let days = last.free / perDay
        return (days > 365 ? "一年以上" : days < 1 ? "不到 1 天" : "约 \(Int(days.rounded())) 天后", "按近 \(formatSpan(span))日均 +\(formatBytes(perDay)) 估算")
    }

    private func refreshKPIs() {
        kpis.removeAll()
        guard let data = data, hasScans else { kpis.isHidden = true; return }
        kpis.isHidden = false
        let now = data.diskNow
        let used = now.total - now.free
        if let periods = periods, let base = periods.diskBaseline(in: data) {
            let change = used - (base.total - base.free)
            let delta = formatDelta(bytes: change)
            kpis.add(kpiCard("已用空间变化 · \(periods.label)", abs(change) < 1e6 ? "无变化" : delta.text, "对比 \(formatDateTime(base.ts))（\(formatSpan(now.ts - base.ts))前）",
                             color: abs(change) < 1e6 ? Theme.ink : delta.color))
        } else {
            kpis.add(kpiCard("已用空间变化", "—", "记录不足"))
        }
        let forecast = OverviewPage.fullForecast(data.disk)
        kpis.add(kpiCard("预计用满", forecast.value, forecast.note))
        let note = data.systemBytes.map { "系统与虚拟内存 \(formatBytes($0)) · 未统计 \(formatBytes(data.unscannedBytes))" }
            ?? "系统及无权限读取的部分 \(formatBytes(data.unscannedBytes))"
        kpis.add(kpiCard("已统计的目录", formatBytes(data.rootsBytes), note))
    }

    // MARK: 空间去向

    static func breakdown(_ data: ReportData) -> [SegmentBarView.Part] {
        let total = data.latest.total
        var parts: [SegmentBarView.Part] = [], smallNames: [String] = []
        var small = 0.0
        for root in data.roots {
            guard let node = data.node(root), node.bytes > 0 else { continue }
            if total <= 0 || node.bytes / total < 0.01 || parts.count >= 7 {
                small += node.bytes
                smallNames.append("\(data.rootLabel(root)) \(formatBytes(node.bytes))")
            } else {
                let index = parts.count
                parts.append(.init(name: data.rootLabel(root), bytes: node.bytes, color: Theme.series[index],
                                   ink: index == 3 ? NSColor.dynamic(0x0b0b0b, 0xffffff) : .white, description: data.rootDescription(root), path: root))
            }
        }
        if small > 0 {
            parts.append(.init(name: "其他已统计目录", bytes: small, color: Theme.muted, ink: .white,
                               description: "已扫描的较小目录及其余目录合计：" + smallNames.joined(separator: "、") + "。这些内容已计入扫描总量。"))
        }
        let system = data.systemBytes
        if let system = system {
            let detail = data.systemDetail
            parts.append(.init(name: "macOS 系统与虚拟内存", bytes: system, color: NSColor(hex: 0x898781), ink: NSColor(hex: 0x0b0b0b),
                               description: "来自 APFS 卷信息：\(detail.isEmpty ? "系统、虚拟内存、启动与恢复卷" : detail)。由 macOS 管理，请勿直接删除。", path: "/System"))
        }
        let denied = data.latest.denied.count
        parts.append(.init(name: system != nil ? "未统计" : "未统计（含系统）", bytes: data.unscannedBytes, color: Theme.track, ink: Theme.ink,
                           description: (system == nil ? "当前没有 APFS 卷信息，此处也包含 macOS 系统和虚拟内存。" : "磁盘占用与可读取目录统计之间的差额。")
                               + (denied > 0 ? "最近扫描有 \(denied) 处无法读取；可授予完全磁盘访问权限后重新完整扫描，部分系统目录仍需管理员权限。" : "")
                               + "还可能包含扫描范围外的文件、已删除但仍被程序占用的文件、快照及文件系统元数据。大小为估算值，可能受 APFS 共享块和采样时间差影响。",
                           hatched: true))
        parts.append(.init(name: "可用", bytes: data.latest.free, color: Theme.free, ink: Theme.ink2,
                           description: "扫描时可立即使用的磁盘空间，不含 macOS 可自动清除的空间。"))
        return parts
    }

    private func refreshBreakdown() {
        breakdownCard.content.removeAll()
        guard let data = data, hasScans else { breakdownCard.isHidden = true; return }
        breakdownCard.isHidden = false
        let total = data.latest.total
        breakdownCard.addHeader("空间去向", caption: "总容量 " + formatBytes(total))
        let parts = OverviewPage.breakdown(data)
        let bar = SegmentBarView()
        bar.total = total
        bar.parts = parts
        bar.onSelect = { [weak self] path in self?.windowController?.showPage("browse", route: path) }
        breakdownCard.content.add(bar)
        let legend = AdaptiveGrid(minimumColumnWidth: 150, maximumColumns: 6)
        legend.spacing = 6
        legend.setItems(parts.map { part in
            let swatch = BoxView(fill: part.color, stroke: part.hatched ? Theme.axis : nil, radius: 2).constrain(width: 10, height: 10)
            let row = HStack(spacing: 6)
            let button = ActionButton(part.name, style: .link) { [weak self] in self?.windowController?.showPage("browse", route: part.path) }
            row.add(swatch).add(button).addSpacer()
            row.toolTip = part.name + " · " + formatBytes(part.bytes) + "\n" + part.description
            return row
        })
        breakdownCard.content.add(legend)
        let table = VStack(spacing: 0)
        table.isHidden = !tableShown
        func row(_ name: String, _ size: String, _ share: String, header: Bool = false) -> NSView {
            let color = header ? Theme.muted : Theme.ink
            let line = HStack(spacing: 12, insets: NSEdgeInsets(top: 5, left: 0, bottom: 5, right: 0))
            let sizeLabel = Label(size, size: 12.5, color: color, digits: true), shareLabel = Label(share, size: 12.5, color: color, digits: true)
            sizeLabel.alignment = .right
            shareLabel.alignment = .right
            sizeLabel.constrain(width: 110)
            shareLabel.constrain(width: 70)
            line.add(Label(name, size: 12.5, color: color)).addSpacer().add(sizeLabel).add(shareLabel)
            return line
        }
        table.add(row("类别", "大小", "占比", header: true))
        for part in parts {
            table.add(Divider())
            table.add(row(part.name, formatBytes(part.bytes), total > 0 ? String(format: "%.1f%%", part.bytes / total * 100) : "—"))
        }
        let toggle = ActionButton(tableShown ? "收起数据表" : "查看数据表", style: .link) {}
        toggle.target = self
        toggle.action = #selector(toggleTable(_:))
        breakdownCard.content.add(toggle, fill: false)
        breakdownCard.content.add(table)
        breakdownTable = table
    }

    private weak var breakdownTable: NSView?

    @objc private func toggleTable(_ sender: NSButton) {
        tableShown.toggle()
        breakdownTable?.isHidden = !tableShown
        sender.attributedTitle = NSAttributedString(string: tableShown ? "收起数据表" : "查看数据表",
                                                    attributes: [.foregroundColor: Theme.accent, .font: Theme.font(12.5)])
    }

    // MARK: 空间趋势

    static func trendBars(_ disk: [(ts: Double, total: Double, free: Double)]) -> (bars: [DeltaBarsView.Bar], hourly: Bool)? {
        guard disk.count >= 3, let first = disk.first, let last = disk.last else { return nil }
        let hourly = last.ts - first.ts <= 3 * 86_400
        let calendar = Calendar.current
        func key(_ t: Double) -> Double {
            hourly ? floor(t / 3600) * 3600 : calendar.startOfDay(for: Date(timeIntervalSince1970: t)).timeIntervalSince1970
        }
        var ends: [Double: Double] = [:]       // 每个时间段内最后一次记录的已用空间
        for point in disk { ends[key(point.ts)] = point.total - point.free }
        let keys = ends.keys.sorted()
        var bars: [DeltaBarsView.Bar] = []
        for i in 1..<max(1, keys.count) {
            bars.append(.init(start: keys[i], end: keys[i] + (hourly ? 3600 : 86_400), value: ends[keys[i]]! - ends[keys[i - 1]]!))
        }
        return (Array(bars.suffix(hourly ? 48 : 30)), hourly)
    }

    private func trendStats(_ disk: [(ts: Double, total: Double, free: Double)]) -> NSView {
        let windows: [(Double?, String)] = [(3600, "1 小时"), (86_400, "24 小时"), (7 * 86_400, "7 天"), (30 * 86_400, "30 天"), (nil, "全部记录")]
        let row = HStack(spacing: 12, alignment: .top)
        row.distribution = .fillEqually
        for (window, label) in windows {
            var base: (ts: Double, total: Double, free: Double)?
            if disk.count >= 2, let last = disk.last {
                if let window = window {
                    for point in disk { if point.ts <= last.ts - 0.9 * window { base = point } else { break } }
                } else {
                    base = disk.first
                }
            }
            let key = Label(window == nil ? label : "最近 " + label, size: 11.5, color: Theme.muted)
            let value = Label("—", size: 13, weight: .medium, color: Theme.muted, digits: true)
            let cell = VStack(spacing: 1)
            cell.add(key, fill: false).add(value, fill: false)
            if let base = base, let last = disk.last, base.ts != last.ts {
                let span = last.ts - base.ts, change = (last.total - last.free) - (base.total - base.free)
                let delta = formatDelta(bytes: change)
                value.set(abs(change) < 1e6 ? "无变化" : delta.text, color: abs(change) < 1e6 ? Theme.ink : delta.color)
                cell.toolTip = "对比 \(formatDateTime(base.ts))（\(formatSpan(span))前）\n平均每天 \(formatBytesSigned(change / span * 86_400))"
            } else {
                cell.toolTip = "记录不足"
            }
            row.add(cell)
        }
        return row
    }

    private func refreshTrend() {
        trendCard.content.removeAll()
        guard let data = data, hasScans || !data.disk.isEmpty else { trendCard.isHidden = true; return }
        trendCard.isHidden = false
        let view = trendView
        let bars = view == "delta" ? OverviewPage.trendBars(data.disk) : nil
        let caption = view == "used" ? "已用 \(formatBytes(data.usedBytes)) · 共 \(formatBytes(data.latest.total)) · 每小时记录一次"
            : bars.map { $0.hourly ? "每小时变化 · 最近 48 小时" : "每日变化 · 最近 30 天" } ?? ""
        var trailing: [NSView] = []
        if view == "used" {
            trailing.append(SegmentedTabs([("cap", "对照总容量"), ("zoom", "放大变化")], selected: trendZoom ? "zoom" : "cap") { [weak self] key in
                self?.trendZoom = key == "zoom"
                self?.refreshTrend()
            })
        }
        trailing.append(SegmentedTabs([("used", "已用空间"), ("delta", "空间变化")], selected: view) { [weak self] key in
            self?.trendView = key
            self?.refreshTrend()
        })
        for case let control as NSSegmentedControl in trailing { control.controlSize = .small }
        trendCard.addHeader("空间趋势", caption: caption, tip: view == "delta" ? "Mac 睡眠期间的变化计入醒来后的那一格。" : nil, trailing: trailing)
        if view == "used" {
            let lastTs = data.disk.last?.ts ?? data.latest.ts
            let start = periods?.start(reference: lastTs, in: data) ?? lastTs - 7 * 86_400
            let points = data.disk.filter { $0.ts >= start }.map { (t: $0.ts, value: $0.total - $0.free) }
            let chart = TrendChartView(height: 220)
            chart.cap = trendZoom ? nil : data.latest.total
            chart.tipLabel = "已用"
            chart.points = points
            chart.setAccessibilityLabel("已用空间随时间的变化")
            trendCard.content.add(chart)
            if points.count < 2 { trendCard.content.add(Label("记录不足（每小时记录一次）", size: 12.5, color: Theme.muted), fill: false) }
        } else if let bars = bars, !bars.bars.isEmpty {
            let chart = DeltaBarsView()
            chart.hourly = bars.hourly
            chart.bars = bars.bars
            trendCard.content.add(chart)
        } else {
            trendCard.content.add(emptyState("记录不足"))
        }
        if !data.disk.isEmpty {
            trendCard.content.add(Divider())
            trendCard.content.add(trendStats(data.disk))
        }
    }

    // MARK: 增长最多与可以清理的地方

    private func refreshLists() {
        growthCard.content.removeAll()
        hintsCard.content.removeAll()
        guard let data = data, hasScans else {
            growthCard.isHidden = true
            hintsCard.isHidden = true
            return
        }
        growthCard.isHidden = false
        hintsCard.isHidden = false
        let context = fileContext
        func row(_ path: String, title: String? = nil, right: String, color: NSColor = Theme.ink) -> MiniRow {
            MiniRow(path: path, title: title, isFile: data.node(path)?.isFile ?? false, right: right, rightColor: color,
                    gone: context.gone(path) != nil) { [weak self] in self?.windowController?.showPage("browse", route: path) }
        }
        func fill(_ card: CardView, _ rows: [NSView]) {
            let list = VStack(spacing: 0)
            for (index, item) in rows.enumerated() {
                if index > 0 { list.add(Divider()) }
                list.add(item)
            }
            card.content.add(list)
        }
        let more = { (page: String, route: String?) -> [NSView] in
            [ActionButton("查看全部 →", style: .link) { [weak self] in
                if let route = route { self?.windowController?.showPage(page, route: route) } else { self?.windowController?.showPage(page) }
            }]
        }
        let period = periods?.period(in: data)
        let culprits = period != nil ? periods?.culprits(in: data) : nil
        let minimum = Int(number("min_growth_mb", 50))
        growthCard.addHeader("变化最大", caption: period.map { "最近 \(formatSpan($0.span)) · 增加或减少 ≥ \(minimum) MB" }, trailing: more("growth", nil))
        if let culprits = culprits {
            if culprits.isEmpty { growthCard.content.add(emptyState("无明显变化")) }
            else {
                // 增加和减少放在一起，按变化量的绝对值取前 5 项
                fill(growthCard, culprits.sorted { abs($0.delta) > abs($1.delta) }.prefix(5).map { item in
                    let delta = formatDelta(bytes: item.delta * 1024)
                    return row(item.path, right: delta.text, color: delta.color)
                })
            }
        } else {
            growthCard.content.add(emptyState(periods?.customPending == true ? "正在读取所选时间范围…" : "至少需要 2 次扫描才能比较增长"))
        }
        hintsCard.addHeader("可以清理的地方", trailing: more("cleanup", "hints"))
        if data.hints.isEmpty {
            hintsCard.content.add(emptyState("未发现大于 \(Int(number("cleanup_min_mb", 100))) MB 的常见可清理项"))
        } else {
            fill(hintsCard, data.hints.prefix(5).map { row($0.path, title: $0.title, right: formatBytes($0.kb * 1024)) })
        }
    }
}
