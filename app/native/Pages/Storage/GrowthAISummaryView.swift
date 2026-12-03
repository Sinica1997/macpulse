import AppKit

enum GrowthAISnapshot {
    static func build(data: ReportData, periods: PeriodSelection, displayed: [GrowthItem]) -> [String: Any]? {
        guard let period = periods.period(in: data), period.span > 0 else { return nil }
        let sources = GrowthRanking.items(type: "all", minimumMB: 0, thresholdMB: 0, sort: "abs", ascending: false,
                                          culprits: periods.culprits(in: data), nodes: data.nodes,
                                          delta: { periods.delta($0, in: data) }, isFile: { data.node($0)?.isFile ?? false })
        let files = GrowthRanking.items(type: "file", minimumMB: 0, thresholdMB: 0, sort: "abs", ascending: false,
                                        culprits: nil, nodes: data.nodes, delta: { periods.delta($0, in: data) }, isFile: { _ in true })
        let growing = sources.filter { $0.delta > 0 }
        let growingFiles = files.filter { $0.delta > 0 }
        let sourcePaths = Set(growing.prefix(40).map(\.path))
        let filePaths = Set(growingFiles.prefix(20).map(\.path))
        let visiblePaths = Set(displayed.prefix(80).map(\.path))
        let hints = Dictionary(data.hints.map { ($0.path, $0.title) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        let candidates: [[String: Any]] = (Array(growing.prefix(40)) + Array(growingFiles.prefix(20)) + Array(displayed.prefix(80))).filter {
            seen.insert($0.path).inserted
        }.enumerated().map { index, item in
            ["id": index + 1, "path": displayPath(item.path), "kind": item.isFile ? "file" : "directory",
             "current_mb": item.kb * 1024 / 1e6, "baseline_mb": max(0, item.kb - item.delta) * 1024 / 1e6,
             "growth_mb": item.delta * 1024 / 1e6, "growth_mb_per_hour": item.delta * 1024 / 1e6 / period.span * 3600,
             "growth_source": sourcePaths.contains(item.path), "fast_growing_file": filePaths.contains(item.path),
             "displayed": visiblePaths.contains(item.path), "known_use": hints[item.path] ?? "",
             "currently_recorded": data.node(item.path) != nil]
        }
        let date = DateFormatter()
        date.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let periodInfo: [String: Any] = [
            "requested": periods.label, "from": date.string(from: Date(timeIntervalSince1970: period.baseTs)),
            "to": date.string(from: Date(timeIntervalSince1970: data.latest.ts)), "seconds": period.span,
        ]
        let growthMB = growing.reduce(0.0) { $0 + $1.delta } * 1024 / 1e6
        let shrinkMB = sources.filter { $0.delta < 0 }.reduce(0.0) { $0 - $1.delta } * 1024 / 1e6
        let coverage: [String: Any] = [
            "limited": data.limited, "restricted_locations": data.latest.denied.count,
            "growing_sources": growing.count, "growing_files": growingFiles.count,
            "source_growth_mb": growthMB, "source_shrink_mb": shrinkMB,
            "source_candidates": min(40, growing.count), "file_candidates": min(20, growingFiles.count),
            "displayed_candidates": min(80, displayed.count),
        ]
        return [
            "period": periodInfo, "coverage": coverage, "candidates": candidates,
        ]
    }

    static func formatGrowth(megabytes: Double) -> String {
        let sign = megabytes > 0 ? "+" : megabytes < 0 ? "−" : ""
        let magnitude = abs(megabytes)
        let size: String
        if magnitude >= 1 { size = formatBytes(magnitude * 1e6) }
        else if magnitude > 0 && magnitude < 0.01 { size = "<0.01 MB" }
        else { size = String(format: "%.2f MB", magnitude) }
        return sign + size
    }
}

final class GrowthAISummaryView: BoxView {
    static var request: (_ action: String, _ payload: [String: Any], _ cancellation: BackendCancellation,
                         _ completion: @escaping ([String: Any]) -> Void) -> Void = { action, payload, cancellation, completion in
        let input = try? JSONSerialization.data(withJSONObject: payload)
        Backend.shared.run(["ai", action], input: input, cancellation: cancellation) { completion($0.json) }
    }
    private let status = Label("", size: 12, color: Theme.ink, lines: 2)
    private let output = CappedScrollArea()
    private var button: ActionButton!
    private var snapshot: (() -> [String: Any]?)?
    private var identity = ""
    private var generation = 0
    private var cancellation: BackendCancellation?
    private(set) var running = false
    private(set) var completed = false
    var action = "growth-analyze"
    var onChange: (() -> Void)?
    var onOpen: ((String) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = Theme.alpha(Theme.series[6], 0.08)
        stroke = Theme.alpha(Theme.series[6], 0.22)
        radius = 8
        let icon = NSImageView(image: .symbol("sparkles", size: 13))
        icon.contentTintColor = Theme.series[6]
        icon.constrain(width: 16, height: 16)
        button = ActionButton("重新分析", symbol: "sparkles", style: .ai) { [weak self] in self?.start() }
        let heading = HStack(spacing: 8)
        heading.add(icon).add(Label("AI 增长总结", size: 12, weight: .semibold)).addSpacer().add(button)
        output.maximum = 260
        output.minimum = 80
        output.fraction = 0.25
        let content = VStack(spacing: 8)
        content.add(heading).add(status).add(output)
        addSubview(content)
        content.pin(to: self, insets: NSEdgeInsets(top: 9, left: 12, bottom: 9, right: 12))
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { cancellation?.cancel() }

    func configure(identity: String, snapshot: @escaping () -> [String: Any]?) {
        self.snapshot = snapshot
        guard identity != self.identity else { return }
        self.identity = identity
        stop()
        completed = false
        isHidden = true
    }

    func stop() {
        generation += 1
        cancellation?.cancel()
        cancellation = nil
        running = false
        button.isEnabled = true
        status.set("分析已停止，可重新分析当前时段。")
    }

    func start() {
        guard !running, let snapshot = snapshot?() else { return }
        generation += 1
        let token = generation
        let cancellation = BackendCancellation()
        self.cancellation = cancellation
        running = true
        completed = false
        button.isEnabled = false
        isHidden = false
        output.isHidden = true
        let period = snapshot["period"] as? [String: Any] ?? [:]
        status.isHidden = false
        status.set("正在分析 \(period["from"] as? String ?? "") 至 \(period["to"] as? String ?? "") 的增长来源…", color: Theme.ink2)
        AIAdvisor.shared.beginRequest()
        onChange?()
        GrowthAISummaryView.request(action, ["snapshot": snapshot], cancellation) { [weak self] response in
            AIAdvisor.shared.endRequest()
            guard let self = self, token == self.generation else { return }
            self.cancellation = nil
            self.running = false
            self.button.isEnabled = true
            defer { self.onChange?() }
            guard response["ok"] as? Bool == true, let result = response["result"] as? [String: Any] else {
                self.status.set(response["error"] as? String ?? "增长分析失败，请重试。", color: Theme.critical)
                return
            }
            self.completed = true
            self.render(result, snapshot: snapshot)
        }
    }

    private func render(_ result: [String: Any], snapshot: [String: Any]) {
        status.isHidden = true
        output.isHidden = false
        output.stack.removeAll()
        func paragraph(_ text: String) -> WrappingText {
            WrappingText(NSAttributedString(string: text, attributes: [.font: Theme.font(12), .foregroundColor: Theme.ink]))
        }
        let summary = result["summary"] as? String ?? ""
        let conclusion = summary.isEmpty ? (result["headline"] as? String ?? "时段增长分析") : summary
        output.stack.add(paragraph(conclusion))
        let candidates = snapshot["candidates"] as? [[String: Any]] ?? []
        for item in result["leaders"] as? [[String: Any]] ?? [] {
            guard let id = item["id"] as? Int, let candidate = candidates.first(where: { $0["id"] as? Int == id }),
                  let path = candidate["path"] as? String else { continue }
            let delta = (candidate["growth_mb"] as? NSNumber)?.doubleValue
                ?? (candidate["growth_kb"] as? NSNumber).map { $0.doubleValue * 1024 / 1e6 }
            let title = HStack(spacing: 8)
            let name = candidate["name"] as? String ?? SpaceText.baseName(path)
            let change = delta.map { GrowthAISnapshot.formatGrowth(megabytes: $0) } ?? "暂无可比数据"
            let color = delta.map { $0 < 0 ? Theme.good : Theme.upText } ?? Theme.ink2
            title.add(Label(name, size: 12.5, weight: .semibold)).add(Label(change, size: 12, color: color, digits: true)).addSpacer()
            title.add(ActionButton("查看", style: .link) { [weak self] in self?.onOpen?(NSString(string: path).expandingTildeInPath) })
            title.toolTip = path
            output.stack.add(Divider()).add(title)
            let text = item["summary"] as? String
                ?? ["what", "why", "action", "risk"].compactMap { item[$0] as? String }.filter { !$0.isEmpty }.joined(separator: " ")
            if !text.isEmpty { output.stack.add(paragraph(text)) }
        }
        output.contentChanged()
    }
}
