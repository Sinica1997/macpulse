import AppKit

/// 应用分析只提供选中应用及其辅助进程，应用路径只用于本机查找。
enum ApplicationAISnapshot {
    static func build(_ sample: Sample, appKey: String, recent: [ApplicationMetricSnapshot]) -> [String: Any]? {
        guard let group = sample.processes?.groups[appKey] else { return nil }
        func number(_ value: Double?, scale: Double = 1) -> Any {
            guard let value = value, value.isFinite, value >= 0 else { return NSNull() }
            return (value / scale * 100).rounded() / 100
        }
        func stats(_ values: [Double]) -> [String: Any] {
            let finite = values.filter { $0.isFinite && $0 >= 0 }
            guard let first = finite.first, let last = finite.last else { return [:] }
            return ["first": number(first), "latest": number(last),
                    "average": number(finite.reduce(0, +) / Double(finite.count)), "peak": number(finite.max())]
        }
        let history = recent.filter {
            $0.sampledAt >= sample.t - 300 && $0.sampledAt <= sample.t && $0.groups[appKey] != nil
        }.sorted { $0.sampledAt < $1.sampledAt }
        let groups = history.compactMap { $0.groups[appKey] }
        let observations = history.enumerated().filter { index, _ in
            index % max(1, Int(ceil(Double(history.count) / 8))) == 0 || index == history.count - 1
        }.compactMap { _, snapshot -> [String: Any]? in
            guard let previous = snapshot.groups[appKey] else { return nil }
            return ["seconds_from_start": Int(snapshot.sampledAt - (history.first?.sampledAt ?? snapshot.sampledAt)),
                    "memory_gb": number(previous.memory, scale: 1e9), "cpu_percent": number(previous.cpu),
                    "processes": previous.processes]
        }
        let cpuRanked = group.rows.sorted { ($0.cpu ?? -1) > ($1.cpu ?? -1) }.prefix(8)
        let memoryRanked = group.rows.sorted { $0.memory > $1.memory }.prefix(8)
        var identities = Set<String>()
        let processes: [[String: Any]] = (Array(cpuRanked) + Array(memoryRanked)).filter {
            identities.insert($0.key).inserted
        }.map { row in
            ["name": String(row.name.prefix(80)), "system": row.system,
             "cpu_percent": number(row.cpu), "memory_gb": number(row.memory, scale: 1e9),
             "disk_mb_per_s": number(row.diskTotal, scale: 1e6), "network_mb_per_s": number(row.netTotal, scale: 1e6)]
        }
        return [
            "time": formatDateTime(sample.processes?.sampledAt ?? sample.t),
            "units": "CPU 以整机全部核心为 100%；内存为 GB；速率为 MB/s；null 表示未取得读数。",
            "application": ["name": String(group.name.prefix(80)), "process_count": group.rows.count,
                            "cpu_percent": number(group.cpu), "memory_gb": number(group.memory, scale: 1e9),
                            "disk_mb_per_s": number(group.disk, scale: 1e6), "network_mb_per_s": number(group.network, scale: 1e6)],
            "processes": processes,
            "last_5_minutes": ["samples": groups.count,
                               "seconds": Int((history.last?.sampledAt ?? sample.t) - (history.first?.sampledAt ?? sample.t)),
                               "cpu_percent": stats(groups.compactMap(\.cpu)),
                               "memory_gb": stats(groups.compactMap { $0.memory.map { $0 / 1e9 } }),
                               "process_count": stats(groups.map { Double($0.processes) }), "observations": observations],
        ]
    }
}

/// 按应用分别保存结果，切换目标和异步回复都不会串用其他应用的建议。
final class ApplicationAICard: CardView {
    private struct Analysis {
        let result: [String: Any]
        let sampledAt: Double
        let model: String
    }

    private let context: PerformanceContext
    private let icon = NSImageView()
    private var select: PopupSelect!
    private var button: ActionButton!
    private let usage = Label("", size: 12, color: Theme.ink2, digits: true, lines: 2)
    private let status = Label("选择应用后，分析它的 CPU、内存、读写和辅助进程占用。", size: 12, color: Theme.muted, lines: 2)
    private let output = CappedScrollArea()
    private var settingsButton: ActionButton!
    private var appKey = ""
    private var menuKeys: [String] = []
    private var menuSnapshotAt = -Double.infinity
    private var analyses: [String: Analysis] = [:]
    private var runningKey: String?
    private(set) var wantsProcesses = false
    private var freshSnapshots = 0
    private var lastSnapshotAt = -Double.infinity
    private var timeout: DispatchWorkItem?
    var onAttentionChange: (() -> Void)?

    init(context: PerformanceContext) {
        self.context = context
        super.init(frame: .zero)
        button = ActionButton("分析此应用", symbol: "sparkles", style: .ai) { [weak self] in self?.start() }
        addHeader("AI 应用占用分析", tip: "将选中应用及其辅助进程的名称、资源读数和最近 5 分钟走势发送给已配置的 AI 接口。可在 AI 设置中关闭程序与进程或走势的发送。", trailing: [button])
        select = PopupSelect([("", "选择应用")], selected: "", small: false) { [weak self] key in self?.selectApplication(key) }
        select.constrain(width: 260)
        select.setAccessibilityLabel("要分析的应用")
        icon.constrain(width: 22, height: 22)
        let target = HStack(spacing: 8)
        target.add(icon).add(select).addSpacer()
        settingsButton = ActionButton("前往 AI 设置", style: .link) { [weak self] in
            self?.context.page?.windowController?.showPage("settings", route: "ai")
        }
        settingsButton.isHidden = true
        output.isHidden = true
        content.add(target).add(usage).add(status).add(settingsButton, fill: false).add(output)
        updateControls()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { timeout?.cancel() }

    func selectApplication(_ key: String) {
        guard key != appKey else { return }
        appKey = key
        select.selectedValue = key
        settingsButton.isHidden = true
        render()
        updateUsage(context.latest ?? context.core.engine.latest)
    }

    func activate() {
        if let sample = context.latest ?? context.core.engine.latest { sampleArrived(sample) }
    }

    func sampleArrived(_ sample: Sample) {
        if let snapshot = sample.processes, snapshot.sampledAt != menuSnapshotAt {
            menuSnapshotAt = snapshot.sampledAt
            let groups = snapshot.groups.values.sorted {
                $0.name == $1.name ? $0.key < $1.key : $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            let keys = groups.map(\.key)
            if keys != menuKeys {
                menuKeys = keys
                var names = Set<String>()
                var items: [(value: String, title: String)] = [("", "选择应用")]
                items += groups.map { group -> (value: String, title: String) in
                    let title = names.insert(group.name).inserted ? group.name : "\(group.name) · \(displayPath(group.key))"
                    return (group.key, title)
                }
                if !appKey.isEmpty, !keys.contains(appKey) {
                    let name = appKey.hasPrefix("process:") ? String(appKey.dropFirst(8)) : (appKey as NSString).lastPathComponent
                    items.append((appKey, name + "（未运行）"))
                }
                select.setItems(items, selected: appKey)
            }
        }
        updateUsage(sample)
        guard wantsProcesses, sample.processesFresh, let snapshot = sample.processes,
              snapshot.sampledAt != lastSnapshotAt else { return }
        lastSnapshotAt = snapshot.sampledAt
        freshSnapshots += 1
        let rows = snapshot.rows.filter { $0.appKey == runningKey }
        if freshSnapshots >= 2 || (!rows.isEmpty && rows.filter { $0.cpu != nil }.count * 2 >= rows.count) { send(sample) }
    }

    private func updateUsage(_ sample: Sample?) {
        let group = sample?.processes?.groups[appKey]
        icon.image = AppIconCache.shared.icon(forApp: group?.appPath, size: 22)
        usage.set(group.map {
            "CPU \(formatPercent($0.cpu))  ·  内存 \($0.memory.map { formatBytes($0) } ?? "—")  ·  \($0.rows.count) 个进程\n磁盘 \(formatRate($0.disk))  ·  网络 \(formatRate($0.network))"
        } ?? (appKey.isEmpty ? "从下拉列表或下方排行中选择应用" : "此应用当前未运行"))
        updateControls()
    }

    private func updateControls() {
        button.isEnabled = runningKey == nil && menuKeys.contains(appKey)
        button.title = runningKey == appKey && runningKey != nil ? "正在分析…" : "分析此应用"
    }

    private func start() {
        guard runningKey == nil, !appKey.isEmpty else { return }
        runningKey = appKey
        wantsProcesses = true
        freshSnapshots = 0
        lastSnapshotAt = context.latest?.processes?.sampledAt ?? -Double.infinity
        settingsButton.isHidden = true
        render()
        context.core.engine.requestSystemProcessMemory()
        onAttentionChange?()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.wantsProcesses else { return }
            if let sample = self.context.latest ?? self.context.core.engine.latest { self.send(sample) }
            else { self.finish(error: "暂无应用读数，请开启监控后重试。") }
        }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    private func send(_ sample: Sample) {
        timeout?.cancel()
        timeout = nil
        wantsProcesses = false
        onAttentionChange?()
        guard let key = runningKey, let snapshot = ApplicationAISnapshot.build(sample, appKey: key, recent: context.core.engine.recentApplications()) else {
            finish(error: "该应用已退出，请选择正在运行的应用。")
            return
        }
        AIAdvisor.shared.beginRequest()
        Backend.shared.call(["ai", "app-perf-analyze"], ["snapshot": snapshot]) { [weak self] response in
            AIAdvisor.shared.endRequest()
            guard let self = self else { return }
            if response["ok"] as? Bool == true, let result = response["result"] as? [String: Any] {
                if self.analyses.count >= 20, let oldest = self.analyses.min(by: { $0.value.sampledAt < $1.value.sampledAt })?.key {
                    self.analyses.removeValue(forKey: oldest)
                }
                self.analyses[key] = Analysis(result: result, sampledAt: sample.processes?.sampledAt ?? sample.t, model: response["model"] as? String ?? "")
                self.finish(error: nil)
            } else {
                self.finish(error: response["error"] as? String ?? "分析失败，请重试。")
            }
        }
    }

    private func finish(error: String?) {
        let key = runningKey
        runningKey = nil
        wantsProcesses = false
        timeout?.cancel()
        timeout = nil
        onAttentionChange?()
        render()
        if let error = error, key == appKey {
            status.isHidden = false
            status.set(error, color: Theme.critical)
            settingsButton.isHidden = !error.contains("AI 接口") && !error.contains("程序与进程")
        }
    }

    private func render() {
        updateControls()
        output.stack.removeAll()
        output.isHidden = true
        status.isHidden = false
        status.set(runningKey == appKey && runningKey != nil ? "正在分析此应用及其辅助进程的资源占用…" : "选择应用后，分析它的 CPU、内存、读写和辅助进程占用。", color: Theme.muted)
        guard let analysis = analyses[appKey] else { return }
        if runningKey != appKey { status.isHidden = true }
        output.isHidden = false
        let result = analysis.result
        output.stack.add(Label(result["headline"] as? String ?? "应用分析完成", size: 14, weight: .semibold))
        func paragraph(_ text: String) -> WrappingText {
            WrappingText(NSAttributedString(string: text, attributes: [.font: Theme.font(12), .foregroundColor: Theme.ink2]))
        }
        if let summary = result["summary"] as? String, !summary.isEmpty { output.stack.add(paragraph(summary)) }
        for item in result["resources"] as? [[String: String]] ?? [] {
            let text = [item["resource"], item["assessment"], item["evidence"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            output.stack.add(paragraph(text))
        }
        for item in result["actions"] as? [[String: String]] ?? [] {
            let row = AIAdviceRow(item)
            row.onToggle = { [weak self] in self?.output.contentChanged() }
            output.stack.add(row)
        }
        output.stack.add(Label("\(formatClock(analysis.sampledAt, seconds: false)) 分析 · \(analysis.model)", size: 11, color: Theme.muted))
        output.contentChanged()
    }
}
