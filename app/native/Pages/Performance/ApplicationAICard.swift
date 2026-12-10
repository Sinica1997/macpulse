import AppKit

/// 热门应用与进程使用同一份排行快照，应用路径留在本机。
enum ApplicationAISnapshot {
    static func single(_ sample: Sample?, appKey: String, name: String) -> [String: Any] {
        let rows = sample?.processes?.rows.filter { $0.appKey == appKey } ?? []
        let cpu = rows.compactMap(\.cpu)
        var seen = Set<String>()
        let selected = (rows.sorted { ($0.cpu ?? 0) > ($1.cpu ?? 0) }.prefix(8)
                        + rows.sorted { $0.memory > $1.memory }.prefix(8)).filter { seen.insert($0.key).inserted }
        return ["scope": "application_history", "time": formatDateTime(sample?.t ?? Date().timeIntervalSince1970),
                "units": "CPU 以整机全部核心为 100%，内存为 GB。历史为应用及其辅助进程合计。",
                "application": ["name": String(name.prefix(80)), "running": !rows.isEmpty, "processes": rows.count,
                    "cpu_percent": cpu.isEmpty ? NSNull() as Any : cpu.reduce(0, +),
                    "memory_gb": rows.isEmpty ? NSNull() as Any : rows.map(\.memory).reduce(0, +) / 1e9],
                "processes": selected.map { row -> [String: Any] in
                    ["id": row.key, "name": String(row.name.prefix(80)), "system": row.system,
                     "cpu_percent": row.cpu.map { $0 as Any } ?? NSNull(), "memory_gb": row.memory / 1e9]
                }]
    }

    static func build(_ sample: Sample, recent: [ApplicationMetricSnapshot]) -> [String: Any]? {
        guard let processes = sample.processes, !processes.rows.isEmpty else { return nil }
        let snapshot = PerformanceAISnapshot.build(sample, recent: [], machine: MachineInfo(), applications: recent)
        let fields: Set<String> = ["time", "units", "processes_total", "top_apps", "top_processes_by_cpu",
                                   "top_processes_by_memory", "top_processes_by_disk", "top_processes_by_network"]
        var payload = snapshot.filter { fields.contains($0.key) }
        payload["scope"] = "hot_processes"
        return payload
    }
}

final class ApplicationAICard: CardView {
    private static var last: [String: Any]?
    private static var lastPeriod: PerformanceAnalysisPeriod?
    private let context: PerformanceContext
    private var button: ActionButton!
    private let usage = Label("等待进程读数…", size: 12, color: Theme.ink2, lines: 2)
    private let status = Label("", size: 12, color: Theme.muted, lines: 2)
    private let output = VStack(spacing: 0)
    private let details = VStack(spacing: 8)
    private let collapse = AICollapseButton()
    private let rangeNotice = Label("时间范围已更改，请重新分析。", size: 11.5, color: Theme.warning, lines: 2)
    private var renderedPeriod: PerformanceAnalysisPeriod?
    private var requestPeriod: PerformanceAnalysisPeriod?
    private var settingsButton: ActionButton!
    private var running = false
    private var usageSnapshotAt = -Double.infinity
    private(set) var wantsProcesses = false
    private var freshSnapshots = 0
    private var lastSnapshotAt = -Double.infinity
    private var timeout: DispatchWorkItem?
    var onAttentionChange: (() -> Void)?

    init(context: PerformanceContext) {
        self.context = context
        super.init(frame: .zero)
        setPadding(NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
        content.spacing = 8
        button = ActionButton("分析热门进程", symbol: "sparkles", style: .ai) { [weak self] in self?.start() }
        addHeader("AI 应用占用分析", tip: "使用右上角的时间范围，分析周期内 CPU、内存占用靠前的应用，包括当前已退出的应用，并结合当前 CPU、内存、磁盘和网络排行。发送内容由 AI 设置中的「程序与进程」「所选时段历史走势」控制。", trailing: [button, collapse])
        settingsButton = ActionButton("前往 AI 设置", style: .link) { [weak self] in
            self?.context.page?.windowController?.showPage("settings", route: "ai")
        }
        settingsButton.isHidden = true
        status.isHidden = true
        output.isHidden = true
        rangeNotice.isHidden = true
        details.add(usage).add(status).add(settingsButton, fill: false).add(rangeNotice).add(output)
        content.add(details)
        collapse.onToggle = { [weak self] collapsed in self?.details.isHidden = collapsed }
        if let last = Self.last { showResult(last, period: Self.lastPeriod) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { timeout?.cancel() }

    func activate() {
        if !running, let last = Self.last { showResult(last, period: Self.lastPeriod) }
        if let sample = context.latest ?? context.core.engine.latest { sampleArrived(sample) }
        rangeChanged()
    }

    func sampleArrived(_ sample: Sample) {
        if let snapshot = sample.processes, snapshot.sampledAt != usageSnapshotAt {
            usageSnapshotAt = snapshot.sampledAt
            usage.set("\(snapshot.rows.count) 个进程")
        }
        guard wantsProcesses, sample.processesFresh, let snapshot = sample.processes,
              snapshot.sampledAt != lastSnapshotAt else { return }
        lastSnapshotAt = snapshot.sampledAt
        freshSnapshots += 1
        let measured = snapshot.rows.filter { $0.cpu != nil }.count
        if !snapshot.rows.isEmpty && (freshSnapshots >= 2 || measured * 2 >= snapshot.rows.count) { send(sample) }
    }

    private func start() {
        guard !running else { return }
        collapse.setCollapsed(false)
        running = true
        requestPeriod = PerformanceAnalysisPeriod(seconds: context.range, end: Date().timeIntervalSince1970)
        button.isEnabled = false
        button.title = "正在分析…"
        wantsProcesses = true
        freshSnapshots = 0
        lastSnapshotAt = context.latest?.processes?.sampledAt ?? -Double.infinity
        settingsButton.isHidden = true
        status.isHidden = false
        status.set("正在更新热门进程读数…", color: Theme.muted)
        context.core.engine.requestSystemProcessMemory()
        onAttentionChange?()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.wantsProcesses else { return }
            self.send(self.context.latest ?? self.context.core.engine.latest ?? Sample(t: Date().timeIntervalSince1970))
        }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    private func send(_ sample: Sample) {
        timeout?.cancel()
        timeout = nil
        wantsProcesses = false
        onAttentionChange?()
        let snapshot = ApplicationAISnapshot.build(sample, recent: context.core.engine.recentApplications()) ?? ["scope": "hot_processes"]
        let period = requestPeriod ?? PerformanceAnalysisPeriod(seconds: context.range, end: Date().timeIntervalSince1970)
        let store = context.core.store
        status.set("正在读取所选时段的应用历史…", color: Theme.muted)
        AIAdvisor.shared.beginRequest()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let history = PerformanceAIHistory.load(store: store, period: period, system: false)
            let payload = history.merging(snapshot)
            DispatchQueue.main.async {
                self?.status.set("正在分析热门应用与进程…", color: Theme.muted)
                Backend.shared.call(["ai", "app-perf-analyze"], ["snapshot": payload]) { [weak self] response in
                    AIAdvisor.shared.endRequest()
                    ProcessAIExplanations.shared.apply(response, sample: sample)
                    if response["ok"] as? Bool == true, let result = response["result"] as? [String: Any] {
                        Self.last = result
                        Self.lastPeriod = history.period
                        self?.showResult(result, period: history.period)
                        self?.finish(error: nil)
                    } else {
                        self?.finish(error: response["error"] as? String ?? "分析失败，请重试。")
                    }
                }
            }
        }
    }

    func showResult(_ result: [String: Any], period: PerformanceAnalysisPeriod? = nil) {
        renderedPeriod = period
        output.removeAll()
        output.add(PerformanceHistoryResultView(result, period: period))
        output.isHidden = false
        rangeChanged()
    }

    func rangeChanged() {
        rangeNotice.isHidden = renderedPeriod.map { $0.seconds == context.range } ?? true
    }

    private func finish(error: String?) {
        running = false
        wantsProcesses = false
        timeout?.cancel()
        timeout = nil
        button.isEnabled = true
        button.title = "分析热门进程"
        onAttentionChange?()
        status.isHidden = error == nil
        if let error = error {
            status.set(error, color: Theme.critical)
            settingsButton.isHidden = !error.contains("AI 接口") && !error.contains("程序与进程")
        }
    }
}
