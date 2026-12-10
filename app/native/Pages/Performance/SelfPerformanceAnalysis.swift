import AppKit

enum SelfPerformanceSnapshot {
    private static func number(_ value: Double?) -> Any {
        guard let value, value.isFinite else { return NSNull() }
        return (value * 100).rounded() / 100
    }

    static func build(_ sample: Sample, recent: [Sample], config: [String: Any],
                      diagnostics: [String: Any], at now: Double) -> [String: Any]? {
        guard let usage = sample.selfUsage else { return nil }
        let sampledAt = usage.sampledAt > 0 ? usage.sampledAt : sample.t
        guard now - sampledAt <= 60, sampledAt <= now else { return nil }
        func parts(_ value: SelfUsage) -> [[String: Any]] {
            value.parts.map { part in
                ["task": part.name, "cpu_percent": number(value.cpu == nil ? nil : part.cpu), "memory_mb": number(part.memory / 1e6),
                 "cpu_share_percent": number(value.cpu.flatMap { total in total > 0 ? part.cpu / total * 100 : nil }),
                 "memory_share_percent": number(value.memory > 0 ? part.memory / value.memory * 100 : nil)]
            }
        }
        func processes(_ value: SelfUsage) -> [[String: Any]] {
            value.processes.sorted { $0.memory > $1.memory }.prefix(64).map {
                ["pid": Int($0.pid), "id": $0.key, "task": $0.name, "cpu_percent": number($0.cpu),
                 "memory_mb": number($0.memory / 1e6), "disk_read_mb_per_s": number($0.diskRead.map { $0 / 1e6 }),
                 "disk_write_mb_per_s": number($0.diskWrite.map { $0 / 1e6 }),
                 "network_mb_per_s": number($0.netTotal.map { $0 / 1e6 })]
            }
        }
        var seen: Set<Double> = []
        let window: [(time: Double, usage: SelfUsage)] = (recent + [sample]).compactMap {
            guard let value = $0.selfUsage else { return nil }
            let t = value.sampledAt > 0 ? value.sampledAt : $0.t
            guard t >= now - 300, t <= now, seen.insert(t).inserted else { return nil }
            return (t, value)
        }.sorted { $0.time < $1.time }
        let selected = window.count <= 61 ? window : (0...60).map { window[$0 * (window.count - 1) / 60] }
        let readings: [[String: Any]] = selected.map {
            ["time": $0.time, "cpu_percent": number($0.usage.cpu), "memory_mb": number($0.usage.memory / 1e6), "parts": parts($0.usage)]
        }
        let backendResources: [[String: Any]] = (diagnostics["backend_tasks"] as? [[String: Any]] ?? []).map { job in
            let pid = (job["pid"] as? NSNumber)?.int32Value
            let started = (job["started_at"] as? NSNumber)?.doubleValue ?? now
            let ended = (job["ended_at"] as? NSNumber)?.doubleValue ?? now
            let rows = window.filter { $0.time >= started && $0.time <= ended }.flatMap { point in
                point.usage.processes.filter { $0.pid == pid }
            }
            return ["task": job["task"] ?? "", "started_at": started, "ended_at": job["ended_at"] ?? NSNull(),
                    "samples": rows.count, "cpu_peak_percent": number(rows.compactMap(\.cpu).max()),
                    "memory_peak_mb": number(rows.map { $0.memory / 1e6 }.max()),
                    "disk_peak_mb_per_s": number(rows.compactMap { $0.diskTotal.map { $0 / 1e6 } }.max()),
                    "network_peak_mb_per_s": number(rows.compactMap { $0.netTotal.map { $0 / 1e6 } }.max())]
        }
        let settings = SamplingSettings(config)
        let sampling = Dictionary(uniqueKeysWithValues: SamplingSettings.fields.map { ($0.key, settings[$0.key]) })
        let preferences = MonitorPreferences(config)
        var payload: [String: Any] = [
            "scope": "macpulse", "time": now, "sampled_at": sampledAt, "reading_age_seconds": now - sampledAt,
            "units": "CPU 按整机全部核心为 100%，份额为该任务占 MacPulse 合计的百分比，内存为 MB。",
            "current": ["cpu_percent": number(usage.cpu), "memory_mb": number(usage.memory / 1e6), "parts": parts(usage), "processes": processes(usage)],
            "last_5_minutes": readings, "diagnostics": diagnostics,
            "backend_resources": backendResources,
            "sampling": sampling, "enabled_metrics": preferences.monitoredMetrics.map(\.rawValue).sorted(),
            "scan_settings": ["workers": config["scan_workers"] ?? 3, "interval_hours": config["scan_interval_hours"] ?? 6,
                              "incremental": config["incremental_scan"] ?? true],
        ]
        if let memory = sample.memory {
            payload["system_memory"] = ["pressure_percent": number(memory.pressurePercent), "swap_used_mb": number(memory.swapUsed / 1e6)]
        }
        return payload
    }
}

/// 由页面持有，重建监控卡片和隐藏页面后仍可接收分析结果。
final class SelfPerformanceAnalysis: NSView {
    private let context: PerformanceContext
    private let output = VStack(spacing: 8)
    private let status = Label("", size: 12, color: Theme.muted, lines: 3)
    private var button: ActionButton!
    private var settingsButton: ActionButton!
    private var running = false
    var backend: ([String], [String: Any]?, @escaping ([String: Any]) -> Void) -> Void = { args, input, done in
        Backend.shared.call(args, input, completion: done)
    }

    init(context: PerformanceContext) {
        self.context = context
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = VStack(spacing: 8)
        button = ActionButton("分析 MacPulse 占用", symbol: "sparkles", style: .ai) { [weak self] in self?.start() }
        button.toolTip = "将 MacPulse 近期 CPU、内存、任务诊断记录及扫描日志摘要发送给已配置的 AI 接口，解释占用原因与任务开销。"
        settingsButton = ActionButton("前往 AI 设置", style: .link) { [weak self] in
            self?.context.page?.windowController?.showPage("settings", route: "ai")
        }
        status.isHidden = true
        output.isHidden = true
        settingsButton.isHidden = true
        stack.add(Divider()).add(button, fill: false).add(status).add(settingsButton, fill: false).add(output)
        addSubview(stack)
        stack.pin(to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func start() {
        guard !running else { return }
        let now = Date().timeIntervalSince1970
        guard let sample = context.core.engine.latest ?? context.latest,
              let snapshot = SelfPerformanceSnapshot.build(sample, recent: context.core.engine.recent(), config: context.core.config,
                  diagnostics: SelfDiagnostics.shared.snapshot(at: now), at: now) else {
            status.set("暂无近期 MacPulse 占用读数，请开启监控后重试。", color: Theme.warning)
            status.isHidden = false
            return
        }
        running = true
        button.isEnabled = false
        button.title = "正在分析…"
        status.set("正在结合任务记录与扫描日志分析…", color: Theme.muted)
        status.isHidden = false
        settingsButton.isHidden = true
        output.isHidden = true
        AIAdvisor.shared.beginRequest()
        backend(["ai", "self-perf-analyze"], ["snapshot": snapshot]) { [weak self] response in
            AIAdvisor.shared.endRequest()
            guard let self else { return }
            self.running = false
            self.button.isEnabled = true
            self.button.title = "分析 MacPulse 占用"
            if response["ok"] as? Bool == true, let result = response["result"] as? [String: Any] {
                self.render(result, at: now)
                self.status.isHidden = true
            } else {
                let error = response["error"] as? String ?? "分析失败，请重试。"
                self.status.set(error, color: Theme.critical)
                self.settingsButton.isHidden = !error.contains("AI 接口") && !error.contains("程序与进程")
            }
        }
    }

    func render(_ result: [String: Any], at time: Double) {
        output.removeAll()
        output.add(Label("\(formatClock(time, seconds: false)) 分析", size: 11.5, color: Theme.muted))
        let summary = result["summary"] as? String ?? ""
        output.add(AIConclusionView(summary: summary.isEmpty ? result["headline"] as? String ?? "" : summary,
                                    recommendation: result["recommendation"] as? String ?? ""))
        let details = VStack(spacing: 10)
        for item in result["tasks"] as? [[String: String]] ?? [] {
            let row = VStack(spacing: 4)
            row.add(Label(item["task"] ?? "任务", size: 12.5, weight: .semibold))
            for key in ["activity", "resources", "evidence"] {
                if let value = item[key], !value.isEmpty {
                    row.add(WrappingText(NSAttributedString(string: value, attributes: [
                        .font: NSFont.systemFont(ofSize: 12), .foregroundColor: Theme.ink2,
                    ])))
                }
            }
            details.add(row)
        }
        if let limitations = result["limitations"] as? String, !limitations.isEmpty {
            details.add(WrappingText(NSAttributedString(string: limitations, attributes: [
                .font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: Theme.muted,
            ])))
        }
        if !details.arrangedSubviews.isEmpty {
            output.add(AIResultDisclosure(title: "任务与资源开销", summary: "", detail: details))
        }
        output.isHidden = false
    }
}
