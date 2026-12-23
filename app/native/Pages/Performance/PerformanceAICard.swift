// 性能监控 · AI 资源分析：采集当前读数与占用最高的程序，交给设置里配置的 AI 接口，
// 展示压力来源、最占资源的程序、建议操作和判断依据。
// 只发送数值和程序名称，不发送文件内容、窗口内容或路径以外的个人数据；结果只保留在内存中。

import AppKit

/// 一次分析的结果。
struct PerformanceAIResult {
    let level: String
    let headline: String
    let summary: String
    let recommendation: String
    let explanation: String
    let bottlenecks: [[String: String]]
    let hotspots: [[String: String]]
    let actions: [[String: String]]
    let model: String
    let seconds: Double
    let sampledAt: Double
    let sample: Sample
    let period: PerformanceAnalysisPeriod?
    let anomalies: [[String: String]]
    let historyEnabled: Bool

    init?(_ response: [String: Any], sample: Sample, period: PerformanceAnalysisPeriod? = nil) {
        guard response["ok"] as? Bool == true, let result = response["result"] as? [String: Any] else { return nil }
        func text(_ key: String) -> String { (result[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        func list(_ key: String) -> [[String: String]] {
            (result[key] as? [[String: Any]] ?? []).map { $0.compactMapValues { $0 as? String } }
        }
        level = text("level"); headline = text("headline"); summary = text("summary"); explanation = text("explanation")
        recommendation = text("recommendation")
        bottlenecks = list("bottlenecks"); hotspots = list("hotspots"); actions = list("actions")
        model = response["model"] as? String ?? ""
        seconds = ((response["elapsed_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000
        self.sampledAt = sample.t
        self.sample = sample
        self.period = period
        anomalies = list("anomalies")
        historyEnabled = result["history_enabled"] as? Bool ?? true
    }

    var levelTitle: String { ["good": "良好", "fair": "一般", "busy": "繁忙", "critical": "严重"][level] ?? "一般" }
    var levelColor: NSColor { ["good": Theme.good, "fair": Theme.calm, "busy": Theme.warning, "critical": Theme.critical][level] ?? Theme.calm }

    static func severityColor(_ value: String?) -> NSColor {
        value == "high" ? Theme.critical : value == "low" ? Theme.good : Theme.warning
    }
    static func priorityTitle(_ value: String?) -> String { value == "high" ? "优先" : value == "low" ? "可选" : "建议" }
}

/// 发给 AI 的读数快照。数值统一换算成易读单位并保留有限位数，缩短提示长度。
enum PerformanceAISnapshot {
    private static func r(_ value: Double?, _ digits: Double = 10) -> Any {
        guard let value = value, value.isFinite else { return NSNull() }
        return (value * digits).rounded() / digits
    }
    private static func gb(_ bytes: Double?) -> Any { r(bytes.map { $0 / 1e9 }, 100) }
    private static func mbps(_ bytes: Double?) -> Any { r(bytes.map { $0 / 1e6 }, 100) }

    private static func stats(_ values: [Double]) -> [String: Any]? {
        let finite = values.filter(\.isFinite)
        guard !finite.isEmpty else { return nil }
        return ["avg": r(finite.reduce(0, +) / Double(finite.count)), "max": r(finite.max())]
    }

    static func build(_ sample: Sample, recent: [Sample], machine: MachineInfo,
                      applications: [ApplicationMetricSnapshot] = []) -> [String: Any] {
        var now: [String: Any] = [:]
        if let c = sample.cpu {
            now["cpu"] = ["total_percent": r(c.total), "user_percent": r(c.user), "system_percent": r(c.system),
                          "load_1_5_15min": c.load.map { r($0, 100) }, "cores": c.cores.count]
        }
        if let m = sample.memory {
            now["memory"] = ["total_gb": gb(m.total), "used_gb": gb(m.used), "used_percent": r(m.usedPercent),
                             "app_gb": gb(m.app), "wired_gb": gb(m.wired), "compressed_gb": gb(m.compressed),
                             "cached_gb": gb(m.cached), "free_gb": gb(m.free),
                             "pressure_percent": r(m.pressurePercent), "pressure_tier": m.pressureTier?.title ?? "未知",
                             "macos_pressure_level": [1: "正常", 2: "警告", 4: "严重"][m.pressure] ?? "未知",
                             "swap_used_gb": gb(m.swapUsed), "swap_total_gb": gb(m.swapTotal),
                             "swap_in_mb_per_s": mbps(m.swapInRate), "swap_out_mb_per_s": mbps(m.swapOutRate),
                             "swap_tier": m.swapTier.title]
        }
        if let d = sample.disk {
            now["disk"] = ["read_mb_per_s": mbps(d.read), "write_mb_per_s": mbps(d.write), "free_gb": gb(d.free), "used_percent": r(d.usedPercent)]
        }
        if let n = sample.network, !n.interface.isEmpty {
            now["network"] = ["download_mb_per_s": mbps(n.rx), "upload_mb_per_s": mbps(n.tx)]
        }
        if let g = sample.gpu { now["gpu"] = ["utilization_percent": r(g.utilization), "memory_gb": gb(g.memory)] }
        if let s = sample.sensors {
            now["temperature_c"] = ["hottest": r(s.hottest), "cpu": r(s.value("cpu")), "gpu": r(s.value("gpu"))]
            if !s.fans.isEmpty { now["fans_rpm"] = s.fans.map { r($0.rpm, 1) } }
        }
        if let b = sample.battery, b.present {
            now["battery"] = ["percent": r(b.percentage), "charging": b.charging, "temperature_c": r(b.temperature)]
        }
        now["system_power_watts"] = r(sample.systemPower)

        // 最近 5 分钟：区分“一直很忙”和“刚好这一秒很忙”
        let window = recent.filter { $0.t >= sample.t - 300 }
        var trend: [String: Any] = ["seconds": Int((window.last?.t ?? sample.t) - (window.first?.t ?? sample.t))]
        trend["cpu_percent"] = stats(window.compactMap { $0.cpu?.total })
        trend["memory_pressure_percent"] = stats(window.compactMap { $0.memory?.pressurePercent })
        trend["swap_in_mb_per_s"] = stats(window.compactMap { $0.memory?.swapInRate.map { $0 / 1e6 } })
        trend["swap_out_mb_per_s"] = stats(window.compactMap { $0.memory?.swapOutRate.map { $0 / 1e6 } })
        trend["disk_write_mb_per_s"] = stats(window.compactMap { $0.disk?.write.map { $0 / 1e6 } })
        trend["disk_read_mb_per_s"] = stats(window.compactMap { $0.disk?.read.map { $0 / 1e6 } })
        trend["gpu_percent"] = stats(window.compactMap { $0.gpu?.utilization })
        trend["hottest_c"] = stats(window.compactMap { $0.sensors?.hottest })
        trend["system_power_watts"] = stats(window.compactMap { $0.systemPower })

        var out: [String: Any] = [
            "time": formatDateTime(sample.t),
            "machine": ["chip": machine.cpuName, "performance_cores": machine.performanceCores, "efficiency_cores": machine.efficiencyCores,
                        "macos": ProcessInfo.processInfo.operatingSystemVersionString],
            "units": "CPU 百分比以整机全部核心为 100%；内存为 GB；速率为 MB/s。",
            "now": now, "last_5_minutes": trend,
        ]
        if let snapshot = sample.processes {
            out["processes_total"] = snapshot.rows.count
            out["top_apps"] = topApps(snapshot, recent: applications)
            func row(_ p: ProcessRow) -> [String: Any] {
                ["id": p.key, "name": String(p.name.prefix(80)), "pid": Int(p.pid), "app": p.appName.map { String($0.prefix(80)) } ?? NSNull(),
                 "system": p.system,
                 "cpu_percent": r(p.cpu), "memory_gb": gb(p.memory), "disk_mb_per_s": mbps(p.diskTotal), "network_mb_per_s": mbps(p.netTotal)]
            }
            out["top_processes_by_cpu"] = snapshot.top({ $0.cpu }, limit: 10).map(row)
            out["top_processes_by_memory"] = snapshot.top({ $0.memory }, limit: 10).map(row)
            if snapshot.diskSupported { out["top_processes_by_disk"] = snapshot.top({ $0.diskTotal }, limit: 5).filter { ($0.diskTotal ?? 0) > 1e5 }.map(row) }
            if snapshot.netSupported { out["top_processes_by_network"] = snapshot.top({ $0.netTotal }, limit: 5).filter { ($0.netTotal ?? 0) > 0 }.map(row) }
        } else {
            out["processes_note"] = "暂时没有进程读数。"
        }
        return out
    }

    /// 按应用汇总（同一 App 的辅助进程合计）：CPU、内存、磁盘排名靠前的并集。
    private static func topApps(_ snapshot: ProcessSnapshot, recent: [ApplicationMetricSnapshot]) -> [[String: Any]] {
        let groups = Array(snapshot.groups.values)
        func best(_ value: (AppGroup) -> Double?, _ limit: Int) -> [AppGroup] {
            groups.filter { (value($0) ?? 0) > 0 }.sorted { (value($0) ?? 0) > (value($1) ?? 0) }.prefix(limit).map { $0 }
        }
        let history = recent.filter {
            $0.sampledAt >= snapshot.sampledAt - 300 && $0.sampledAt <= snapshot.sampledAt
        }.sorted { $0.sampledAt < $1.sampledAt }
        let growing = groups.compactMap { group -> (AppGroup, Double)? in
            let memory = history.compactMap { $0.value(for: group.key)?.memory }
            guard memory.count > 1, let first = memory.first, let last = memory.last, last > first else { return nil }
            return (group, last - first)
        }.sorted { $0.1 > $1.1 }.prefix(4).map(\.0)
        var seen = Set<String>(), out: [[String: Any]] = []
        for group in best({ $0.cpu }, 8) + best({ $0.memory }, 8) + best({ $0.disk }, 4) + best({ $0.network }, 4) + growing where seen.insert(group.key).inserted {
            let biggest = group.rows.sorted { $0.memory > $1.memory }.prefix(3).map { String($0.name.prefix(60)) }
            let points = history.compactMap { previous -> (Double, ApplicationMetricSnapshot.Values)? in
                previous.value(for: group.key).map { (previous.sampledAt, $0) }
            }
            let memory = points.compactMap { $0.1.memory }
            let observations = points.enumerated().filter { index, _ in
                index % max(1, Int(ceil(Double(points.count) / 8))) == 0 || index == points.count - 1
            }.map { _, point -> [String: Any] in
                ["seconds_from_start": Int(point.0 - (points.first?.0 ?? point.0)),
                 "memory_gb": gb(point.1.memory), "cpu_percent": r(point.1.cpu), "processes": point.1.processes]
            }
            var item: [String: Any] = ["name": String(group.name.prefix(80)), "processes": group.rows.count, "cpu_percent": r(group.cpu),
                        "memory_gb": gb(group.memory), "disk_mb_per_s": mbps(group.disk), "network_mb_per_s": mbps(group.network),
                        "largest_processes": biggest]
            item["last_5_minutes"] = ["samples": points.count,
                                      "seconds": Int((points.last?.0 ?? snapshot.sampledAt) - (points.first?.0 ?? snapshot.sampledAt)),
                                      "memory_first_gb": gb(memory.first), "memory_latest_gb": gb(memory.last),
                                      "memory_peak_gb": gb(memory.max()), "cpu_percent": stats(points.compactMap { $0.1.cpu }) ?? [:],
                                      "processes_first": points.first?.1.processes ?? 0, "processes_latest": points.last?.1.processes ?? 0,
                                      "observations": observations]
            out.append(item)
        }
        return out
    }
}

/// 多行文字：不报告自然宽度（只占父视图给的宽度），高度按当前宽度计算。
/// 普通多行标签会把整段文字排成一行作为自然宽度，长段落会把整页撑得比窗口还宽。
final class WrappingText: NSTextField {
    private var measuredWidth: CGFloat = 0

    convenience init(_ text: NSAttributedString) {
        self.init(frame: .zero)
        isEditable = false
        isSelectable = false
        isBordered = false
        drawsBackground = false
        lineBreakMode = .byWordWrapping
        cell?.wraps = true
        cell?.isScrollable = false
        maximumNumberOfLines = 0
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        attributedStringValue = text
    }

    override var intrinsicContentSize: NSSize {
        let width = bounds.width > 1 ? bounds.width : 360
        let height = cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height ?? 0
        return NSSize(width: NSView.noIntrinsicMetric, height: ceil(height))
    }

    override func layout() {
        super.layout()
        if abs(bounds.width - measuredWidth) > 0.5 {
            measuredWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
    }
}

final class PerformanceAICard: CardView {
    /// 最近一次结果：切换分栏或页面重建后仍然显示。
    private static var last: PerformanceAIResult?
    private let context: PerformanceContext
    private let readings = PerformanceAIReadingsView()
    private var renderedResult: PerformanceAIResult?
    private var button: ActionButton!
    private let status = Label("", size: 12, color: Theme.ink2, lines: 0)
    private let settingsButton: ActionButton
    private let results = VStack(spacing: 10)
    private let settingsRow = HStack(spacing: 8)
    private let body = VStack(spacing: 8)
    private let collapse = AICollapseButton()
    private let rangeNotice = Label("时间范围已更改，请重新分析。", size: 11.5, color: Theme.warning, lines: 2)
    private var requestPeriod: PerformanceAnalysisPeriod?
    private var running = false
    /// 等待采样器送来最新的进程读数（期间请求进程遍历）。
    private(set) var wantsProcesses = false
    private var freshSnapshots = 0
    /// 同一份快照可能随视图刷新被重复送来：只按不同的快照计数。
    private var lastSnapshotAt = -Double.infinity
    private var timeout: DispatchWorkItem?
    var onAttentionChange: (() -> Void)?

    static let help = """
    使用右上角的时间范围，结合整机历史、应用 CPU 与内存历史、异常事件及当前占用，分析周期内的性能瓶颈并给出建议。
    不发送文件内容或窗口内容。建议仅供参考，结束程序前请先保存工作。
    """

    init(context: PerformanceContext) {
        self.context = context
        var openSettings: (() -> Void)?
        settingsButton = ActionButton("前往 AI 设置", style: .link) { openSettings?() }
        super.init(frame: .zero)
        button = ActionButton("分析性能", symbol: "sparkles", style: .ai, tip: "分析右上角所选时段内的性能表现、瓶颈与异常") { [weak self] in self?.start() }
        openSettings = { [weak self] in self?.context.page?.windowController?.showPage("settings", route: "ai") }
        addHeader("AI 资源分析", tip: PerformanceAICard.help, trailing: [button, collapse])
        settingsRow.add(settingsButton).addSpacer()
        settingsRow.isHidden = true
        setPadding(NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
        content.spacing = 8
        rangeNotice.isHidden = true
        body.add(readings).add(status).add(settingsRow).add(rangeNotice).add(results)
        content.add(body)
        collapse.onToggle = { [weak self] collapsed in self?.body.isHidden = collapsed }
        if let last = PerformanceAICard.last { render(last) } else { status.isHidden = true }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: 流程

    private func start() {
        guard !running else { return }
        collapse.setCollapsed(false)
        running = true
        requestPeriod = PerformanceAnalysisPeriod(seconds: context.range, end: Date().timeIntervalSince1970)
        button.isEnabled = false
        button.tone = .subdued
        button.title = "正在分析…"
        settingsRow.isHidden = true
        status.isHidden = false
        status.set("正在读取当前的资源占用…", color: Theme.ink2)
        freshSnapshots = 0
        lastSnapshotAt = context.latest?.processes?.sampledAt ?? -Double.infinity
        wantsProcesses = true
        context.core.engine.requestSystemProcessMemory()
        onAttentionChange?()
        // 进程遍历按“查看进程”的间隔进行；最多等 10 秒，之后用已有读数继续
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.wantsProcesses else { return }
            let sample = self.context.latest ?? self.context.core.engine.latest ?? Sample(t: Date().timeIntervalSince1970)
            self.send(sample)
        }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    /// 监控分栏收到新样本时调用。
    func sampleArrived(_ sample: Sample) {
        readings.update(sample, history: context.history, recent: context.core.engine.recent(), range: context.range,
                        deferCharts: sample.processesFresh)
        if !running, let last = PerformanceAICard.last, last.sampledAt != renderedResult?.sampledAt { render(last) }
        guard wantsProcesses, sample.processesFresh, let snapshot = sample.processes, snapshot.sampledAt != lastSnapshotAt else { return }
        lastSnapshotAt = snapshot.sampledAt
        freshSnapshots += 1
        // 第一次遍历时新出现的进程还没有 CPU 读数：有读数的进程足够多，或已拿到第二份快照再发送
        let measured = snapshot.rows.filter { $0.cpu != nil }.count
        if freshSnapshots >= 2 || measured * 2 >= snapshot.rows.count { send(sample) }
    }

    private func send(_ sample: Sample) {
        timeout?.cancel()
        timeout = nil
        wantsProcesses = false
        onAttentionChange?()
        status.set("正在读取所选时段的历史记录…", color: Theme.ink2)
        let snapshot = PerformanceAISnapshot.build(sample, recent: context.core.engine.recent(), machine: context.core.engine.machine,
                                                   applications: context.core.engine.recentApplications())
        let period = requestPeriod ?? PerformanceAnalysisPeriod(seconds: context.range, end: Date().timeIntervalSince1970)
        let store = context.core.store
        AIAdvisor.shared.beginRequest()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let history = PerformanceAIHistory.load(store: store, period: period)
            let payload = history.merging(snapshot)
            DispatchQueue.main.async {
                self?.status.set("AI 正在分析，请稍候…", color: Theme.ink2)
                Backend.shared.call(["ai", "perf-analyze"], ["snapshot": payload]) { [weak self] response in
                    AIAdvisor.shared.endRequest()
                    ProcessAIExplanations.shared.apply(response, sample: sample)
                    let result = PerformanceAIResult(response, sample: sample, period: history.period)
                    if let result = result, result.sampledAt >= (PerformanceAICard.last?.sampledAt ?? 0) {
                        PerformanceAICard.last = result
                    }
                    guard let self = self else { return }
                    self.running = false
                    self.button.isEnabled = true
                    self.button.tone = .normal
                    self.button.title = "分析性能"
                    if let result = result {
                        self.render(result)
                    } else {
                        let error = response["error"] as? String ?? "分析失败，请重试"
                        self.status.isHidden = false
                        self.status.set(error, color: Theme.critical)
                        self.settingsRow.isHidden = !error.contains("AI 接口")
                    }
                }
            }
        }
    }

    // MARK: 结果
    // 与概览页同一套视觉：结论一行（状态标签 + 一句话）、资源小卡片、左右两栏（主要占用 / 建议）。
    // 正文用中性色，颜色只用于状态标签、细条和优先级圆点；长说明放进悬停提示，建议默认只显示标题。

    func render(_ result: PerformanceAIResult) {
        renderedResult = result
        results.removeAll()
        status.isHidden = true

        // 状态和分析时间之后，分开展示概括与建议。
        let head = HStack(spacing: 8)
        head.add(Pill.status(result.levelTitle, result.levelColor))
        let headline = Label(result.headline.isEmpty ? "分析完成" : result.headline, size: 13, weight: .medium, lines: 2)
        headline.toolTip = result.summary
        head.add(headline)
        if !result.explanation.isEmpty { head.add(InfoTip(result.explanation)) }
        head.addSpacer(minimum: 8)
        head.add(Label("\(formatClock(result.sampledAt, seconds: false)) 分析" + (result.model.isEmpty ? "" : "，\(result.model)"), size: 11.5, color: Theme.muted))
        results.add(head)
        if let period = result.period {
            results.add(Label(period.text, size: 11.5, color: Theme.ink2, lines: 2))
            results.add(Label(period.coverageText, size: 11, color: Theme.muted, lines: 2))
            if !result.historyEnabled {
                results.add(Label("历史走势发送已关闭，本次仅分析当前读数。", size: 11.5, color: Theme.warning, lines: 2))
            }
        }
        rangeChanged()
        if !result.summary.isEmpty || !result.recommendation.isEmpty {
            results.add(AIConclusionView(summary: result.summary, recommendation: result.recommendation))
        }

        // 资源小卡片：名称、程度、细条（与概览的性能小卡片同样式）
        let details = VStack(spacing: 10)
        PerformanceHistoryResultView.addAnomalies(["anomalies": result.anomalies], to: details)
        if !result.bottlenecks.isEmpty {
            // 列数与卡片数一致，三张卡片时不在右侧留空位
            let grid = AdaptiveGrid(minimumColumnWidth: 150, maximumColumns: min(4, result.bottlenecks.count))
            grid.spacing = 10
            grid.setItems(result.bottlenecks.prefix(4).map { AIResourceTile($0, sample: result.sample, historical: result.period != nil) })
            details.add(grid)
        }

        // 左右两栏：主要占用 / 建议
        let columns = HStack(spacing: 18, alignment: .top)
        columns.distribution = .fillEqually
        let hotspots = VStack(spacing: 2)
        hotspots.add(Label("主要占用", size: 12, weight: .semibold, color: Theme.ink2), spacingAfter: 6)
        for item in result.hotspots.prefix(4) {
            let rows = PerformanceAIProcesses.match(item["name"] ?? "", in: result.sample.processes)
            hotspots.add(AIHotspotRow(item, rows: rows, context: context))
        }
        if result.hotspots.isEmpty { hotspots.add(Label("没有明显占用过高的程序", size: 12, color: Theme.muted)) }
        let advice = VStack(spacing: 2)
        advice.add(Label("建议", size: 12, weight: .semibold, color: Theme.ink2), spacingAfter: 6)
        for item in result.actions.prefix(5) {
            let row = AIAdviceRow(item)
            row.onToggle = { [weak self] in self?.needsLayout = true }
            advice.add(row)
        }
        if result.actions.isEmpty { advice.add(Label("暂无需要处理的事项", size: 12, color: Theme.muted)) }
        columns.add(hotspots).add(advice)
        details.add(columns)
        let disclosure = AIResultDisclosure(title: "瓶颈、异常与处理建议", summary: "", detail: details)
        results.add(Divider()).add(disclosure)
    }

    func activate() {
        if let last = PerformanceAICard.last, last.sampledAt != renderedResult?.sampledAt { render(last) }
        if let sample = context.latest ?? context.core.engine.latest {
            readings.update(sample, history: context.history, recent: context.core.engine.recent(), range: context.range, force: true)
        }
        rangeChanged()
    }

    func rangeChanged() {
        rangeNotice.isHidden = renderedResult?.period.map { $0.seconds == context.range } ?? true
        if let sample = context.latest ?? context.core.engine.latest {
            readings.update(sample, history: context.history, recent: context.core.engine.recent(), range: context.range, force: true)
        }
    }
}

/// 资源小卡片：与概览页的性能小卡片同样式（描边圆角、标题、程度、细条）。
final class AIResourceTile: BoxView {
    init(_ item: [String: String], sample: Sample, historical: Bool = false) {
        super.init(frame: .zero)
        stroke = Theme.border
        radius = 9
        let severity = item["severity"]
        let color = PerformanceAIResult.severityColor(severity)
        let fallback: Double = severity == "high" ? 85 : severity == "low" ? 25 : 55
        let score = min(100, max(0, Double(item["score"] ?? "") ?? fallback))
        let word = severity == "high" ? "紧张" : severity == "low" ? "正常" : "偏高"
        let meter = MeterView(height: 4, color: color)
        meter.fraction = score / 100
        meter.toolTip = "AI 评估的紧张程度 \(Int(score)) / 100"
        let stack = VStack(spacing: 3)
        stack.add(Label(item["resource"] ?? "资源", size: 12, weight: .medium, color: Theme.ink2), fill: false)
        stack.add(Label(word, size: 17, weight: .semibold), fill: false)
        if historical, let detail = item["detail"], !detail.isEmpty {
            stack.add(Label(detail, size: 11.5, color: Theme.ink2, lines: 3), fill: false)
        } else if !historical, let reading = PerformanceAIReadingsView.reading(for: item["resource"] ?? "", sample: sample) {
            stack.add(Label(reading, size: 12, color: Theme.ink2, digits: true), fill: false)
        }
        stack.add(meter, spacingAfter: 2)
        addSubview(stack)
        stack.pin(to: self, insets: NSEdgeInsets(top: 9, left: 12, bottom: 11, right: 12))
        toolTip = item["detail"]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 主要占用的一行：图标、名称、占用量；原因放在悬停提示里。
final class AIHotspotRow: NSView {
    init(_ item: [String: String], rows: [ProcessRow], context: PerformanceContext) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let icon = AppIconCache.shared.imageView(forApp: rows.first?.appPath, size: 18)
        icon.constrain(width: 18, height: 18)
        let name = Label(item["name"] ?? "", size: 12.5, weight: .medium)
        let usage = Label(item["usage"] ?? "", size: 12, color: Theme.ink2, digits: true)
        usage.alignment = .right
        usage.setContentCompressionResistancePriority(.init(300), for: .horizontal)
        name.setContentCompressionResistancePriority(.init(350), for: .horizontal)
        let actionSlot = NSView()
        actionSlot.constrain(width: 84, height: 22)
        var action: ActionButton?
        let row = HStack(spacing: 8)
        row.add(icon).add(name).addSpacer(minimum: 8).add(usage).add(actionSlot)
        if rows.count == 1, let process = rows.first, PerformanceAIProcesses.canEnd(process) {
            action = ActionButton("结束进程", style: .link) { context.kill(process) }
        } else if !rows.isEmpty {
            let popover = NSPopover()
            popover.behavior = .transient
            popover.animates = false
            let table = ProcessTableView(columns: [
                .init(title: "CPU", width: 65, text: { formatPercent($0.cpu) }),
                .init(title: "内存", width: 85, text: { formatBytes($0.memory) }),
            ], maximumHeight: 260)
            table.setRows(rows)
            table.onKill = { [weak popover] process in
                popover?.performClose(nil)
                context.kill(process)
            }
            let body = VStack(spacing: 8)
            body.add(Label("分析时的进程", size: 13, weight: .semibold)).add(table)
            body.widthAnchor.constraint(equalToConstant: 440).isActive = true
            let controller = NSViewController()
            controller.view = body
            popover.contentViewController = controller
            weak var anchor: ActionButton?
            let button = ActionButton(rows.contains(where: PerformanceAIProcesses.canEnd) ? "结束进程…" : "查看进程", style: .link) {
                guard let button = anchor else { return }
                body.layoutSubtreeIfNeeded()
                popover.contentSize = body.fittingSize
                popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
            }
            anchor = button
            action = button
        }
        if let action = action {
            actionSlot.addSubview(action)
            NSLayoutConstraint.activate([
                action.leadingAnchor.constraint(equalTo: actionSlot.leadingAnchor),
                action.trailingAnchor.constraint(lessThanOrEqualTo: actionSlot.trailingAnchor),
                action.centerYAnchor.constraint(equalTo: actionSlot.centerYAnchor),
            ])
        }
        addSubview(row)
        row.pin(to: self, insets: NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0))
        toolTip = [item["resource"], item["reason"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 建议的一行：优先级圆点 + 标题；点击展开具体做法和注意事项。
final class AIAdviceRow: NSView {
    private let chevron = NSImageView(image: .symbol("chevron.right", size: 10, weight: .semibold))
    private let body: WrappingText?
    private var open = false
    var onToggle: (() -> Void)?

    init(_ item: [String: String]) {
        let detail = [item["detail"], item["effect"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        if detail.isEmpty {
            body = nil
        } else {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 3
            body = WrappingText(NSAttributedString(string: detail, attributes: [.font: Theme.font(12), .foregroundColor: Theme.ink2, .paragraphStyle: style]))
        }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let color = PerformanceAIResult.severityColor(item["priority"])
        let dot = BoxView(fill: color, radius: 3.5).constrain(width: 7, height: 7)
        dot.toolTip = PerformanceAIResult.priorityTitle(item["priority"])
        let title = Label(item["title"] ?? "", size: 12.5)
        chevron.contentTintColor = Theme.muted
        chevron.constrain(width: 10)
        let row = HStack(spacing: 8)
        row.add(dot).add(title).addSpacer(minimum: 6)
        if body != nil { row.add(chevron) }
        let stack = VStack(spacing: 4)
        stack.add(row)
        if let body = body {
            body.isHidden = true
            let indent = HStack(spacing: 0, insets: NSEdgeInsets(top: 0, left: 15, bottom: 2, right: 0))
            indent.add(body)
            stack.add(indent)
        }
        addSubview(stack)
        stack.pin(to: self, insets: NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0))
        if body != nil { addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(toggle))) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func toggle() {
        open.toggle()
        body?.isHidden = !open
        chevron.image = .symbol(open ? "chevron.down" : "chevron.right", size: 10, weight: .semibold)
        onToggle?()
    }

    override func resetCursorRects() { if body != nil { addCursorRect(bounds, cursor: .pointingHand) } }
}

/// 限高滚动区：内容不超过上限时完全展开；超过时固定为上限高度并在内部滚动。
/// 上限约为窗口内容高度的 1/3（220–420 点）。内容没超出时滚轮交给外层页面。
final class CappedScrollArea: NSView {
    private final class PassThroughScroll: NSScrollView {
        override func scrollWheel(with event: NSEvent) {
            let docHeight = documentView?.frame.height ?? 0
            if docHeight <= contentView.bounds.height + 1 || abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) { nextResponder?.scrollWheel(with: event) }
            else { super.scrollWheel(with: event) }
        }
    }

    let stack = VStack(spacing: 10)
    private let scroll = PassThroughScroll()
    private let document = FlippedView()
    private var height: NSLayoutConstraint!
    var fraction: CGFloat = 1.0 / 3, minimum: CGFloat = 220, maximum: CGFloat = 420

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .none
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        addSubview(scroll)
        scroll.pin(to: self)
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -2),
        ])
        height = heightAnchor.constraint(equalToConstant: 120)
        height.isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 内容变化（切换分区、展开建议）后调用。
    func contentChanged() {
        needsLayout = true
        scroll.contentView.scroll(to: .zero)
    }

    override func layout() {
        super.layout()
        let windowHeight = window?.contentLayoutRect.height ?? 900
        let cap = min(maximum, max(minimum, windowHeight * fraction))
        document.layoutSubtreeIfNeeded()
        let wanted = min(cap, ceil(stack.frame.height) + 2)
        if abs(height.constant - wanted) > 0.5 {
            height.constant = wanted
            DispatchQueue.main.async { [weak self] in self?.needsLayout = true }
        }
    }
}
