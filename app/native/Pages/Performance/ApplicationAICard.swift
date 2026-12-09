import AppKit

/// 热门应用与进程使用同一份排行快照，应用路径留在本机。
enum ApplicationAISnapshot {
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
    private let context: PerformanceContext
    private var button: ActionButton!
    private let usage = Label("等待进程读数…", size: 12, color: Theme.ink2, lines: 2)
    private let status = Label("", size: 12, color: Theme.muted, lines: 2)
    private let output = VStack(spacing: 0)
    private let details = VStack(spacing: 8)
    private let collapse = AICollapseButton()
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
        addHeader("AI 应用占用分析", tip: "默认分析 CPU、内存、磁盘和网络排行靠前的应用与进程，并参考已有的最近 5 分钟应用走势。发送内容由 AI 设置中的「程序与进程」「最近 5 分钟走势」控制。", trailing: [button, collapse])
        settingsButton = ActionButton("前往 AI 设置", style: .link) { [weak self] in
            self?.context.page?.windowController?.showPage("settings", route: "ai")
        }
        settingsButton.isHidden = true
        status.isHidden = true
        output.isHidden = true
        details.add(usage).add(status).add(settingsButton, fill: false).add(output)
        content.add(details)
        collapse.onToggle = { [weak self] collapsed in self?.details.isHidden = collapsed }
        if let last = Self.last { showResult(last) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { timeout?.cancel() }

    func activate() {
        if !running, let last = Self.last { showResult(last) }
        if let sample = context.latest ?? context.core.engine.latest { sampleArrived(sample) }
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
            if let sample = self.context.latest ?? self.context.core.engine.latest { self.send(sample) }
            else { self.finish(error: "暂无进程读数，请开启监控后重试。") }
        }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    private func send(_ sample: Sample) {
        timeout?.cancel()
        timeout = nil
        wantsProcesses = false
        onAttentionChange?()
        guard let snapshot = ApplicationAISnapshot.build(sample, recent: context.core.engine.recentApplications()) else {
            finish(error: "暂无进程读数，请开启监控后重试。")
            return
        }
        status.set("正在分析热门应用与进程…", color: Theme.muted)
        AIAdvisor.shared.beginRequest()
        Backend.shared.call(["ai", "app-perf-analyze"], ["snapshot": snapshot]) { [weak self] response in
            AIAdvisor.shared.endRequest()
            ProcessAIExplanations.shared.apply(response, sample: sample)
            if response["ok"] as? Bool == true, let result = response["result"] as? [String: Any] {
                Self.last = result
                self?.showResult(result)
                self?.finish(error: nil)
            } else {
                self?.finish(error: response["error"] as? String ?? "分析失败，请重试。")
            }
        }
    }

    func showResult(_ result: [String: Any]) {
        output.removeAll()
        let summary = result["summary"] as? String ?? ""
        let text = summary.isEmpty ? (result["headline"] as? String ?? "分析完成") : summary
        output.add(AIConclusionView(summary: text, recommendation: result["recommendation"] as? String ?? ""))
        output.isHidden = false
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
