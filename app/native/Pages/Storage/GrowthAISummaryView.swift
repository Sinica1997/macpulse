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
             "current_kb": item.kb, "baseline_kb": max(0, item.kb - item.delta), "growth_kb": item.delta,
             "growth_kb_per_hour": item.delta / period.span * 3600,
             "growth_source": sourcePaths.contains(item.path), "fast_growing_file": filePaths.contains(item.path),
             "displayed": visiblePaths.contains(item.path), "known_use": hints[item.path] ?? "",
             "currently_recorded": data.node(item.path) != nil]
        }
        let date = DateFormatter()
        date.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return [
            "period": ["requested": periods.label, "from": date.string(from: Date(timeIntervalSince1970: period.baseTs)),
                       "to": date.string(from: Date(timeIntervalSince1970: data.latest.ts)), "seconds": period.span],
            "coverage": ["limited": data.limited, "restricted_locations": data.latest.denied.count,
                         "growing_sources": growing.count, "growing_files": growingFiles.count,
                         "source_growth_kb": growing.reduce(0) { $0 + $1.delta },
                         "source_shrink_kb": sources.filter { $0.delta < 0 }.reduce(0) { $0 - $1.delta },
                         "source_candidates": min(40, growing.count), "file_candidates": min(20, growingFiles.count),
                         "displayed_candidates": min(80, displayed.count)],
            "candidates": candidates,
        ]
    }
}

final class GrowthAISummaryView: CardView {
    private let status = Label("", size: 12, color: Theme.ink2, lines: 2)
    private let output = CappedScrollArea()
    private var button: ActionButton!
    private var snapshot: (() -> [String: Any]?)?
    private var identity = ""
    private var generation = 0
    private var running = false
    var onOpen: ((String) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        button = ActionButton("重新分析", symbol: "sparkles", style: .ai) { [weak self] in self?.start() }
        addHeader("AI 增长总结", tip: "按当前时间范围汇总完整扫描排行，结合主要增长来源、增长最快的文件及页面项目解释用途、可能原因和处理措施。", trailing: [button])
        output.maximum = 260
        output.minimum = 80
        output.fraction = 0.25
        content.add(status).add(output)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(identity: String, snapshot: @escaping () -> [String: Any]?) {
        self.snapshot = snapshot
        guard identity != self.identity else { return }
        self.identity = identity
        stop()
        isHidden = true
    }

    func stop() {
        generation += 1
        running = false
        button.isEnabled = true
        status.set("分析已停止，可重新分析当前时段。")
    }

    func start() {
        guard !running, let snapshot = snapshot?() else { return }
        generation += 1
        let token = generation
        running = true
        button.isEnabled = false
        isHidden = false
        output.isHidden = true
        let period = snapshot["period"] as? [String: Any] ?? [:]
        status.isHidden = false
        status.set("正在分析 \(period["from"] as? String ?? "") 至 \(period["to"] as? String ?? "") 的增长来源…", color: Theme.ink2)
        AIAdvisor.shared.beginRequest()
        Backend.shared.call(["ai", "growth-analyze"], ["snapshot": snapshot]) { [weak self] response in
            AIAdvisor.shared.endRequest()
            guard let self = self, token == self.generation else { return }
            self.running = false
            self.button.isEnabled = true
            guard response["ok"] as? Bool == true, let result = response["result"] as? [String: Any] else {
                self.status.set(response["error"] as? String ?? "增长分析失败，请重试。", color: Theme.critical)
                return
            }
            self.render(result, snapshot: snapshot)
        }
    }

    private func render(_ result: [String: Any], snapshot: [String: Any]) {
        status.isHidden = true
        output.isHidden = false
        output.stack.removeAll()
        func paragraph(_ text: String) -> WrappingText {
            WrappingText(NSAttributedString(string: text, attributes: [.font: Theme.font(12), .foregroundColor: Theme.ink2]))
        }
        output.stack.add(Label(result["headline"] as? String ?? "时段增长分析", size: 14, weight: .semibold))
        if let summary = result["summary"] as? String, !summary.isEmpty { output.stack.add(paragraph(summary)) }
        let candidates = snapshot["candidates"] as? [[String: Any]] ?? []
        for item in result["leaders"] as? [[String: Any]] ?? [] {
            guard let id = item["id"] as? Int, let candidate = candidates.first(where: { $0["id"] as? Int == id }),
                  let path = candidate["path"] as? String else { continue }
            let delta = (candidate["growth_kb"] as? NSNumber)?.doubleValue ?? 0
            let title = HStack(spacing: 8)
            title.add(Label(SpaceText.baseName(path), size: 12.5, weight: .semibold)).add(Label(formatDelta(bytes: delta * 1024).text, size: 12, color: Theme.upText, digits: true)).addSpacer()
            title.add(ActionButton("查看", style: .link) { [weak self] in self?.onOpen?(NSString(string: path).expandingTildeInPath) })
            title.toolTip = path
            output.stack.add(Divider()).add(title)
            for key in ["what", "why", "action", "risk"] {
                if let text = item[key] as? String, !text.isEmpty { output.stack.add(paragraph(text)) }
            }
        }
        output.contentChanged()
    }
}
