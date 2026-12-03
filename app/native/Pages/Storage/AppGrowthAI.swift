import AppKit

enum AppGrowthAISnapshot {
    static func build(_ item: AppGrowthItem, data: AppGrowthSnapshot, requested: String) -> [String: Any] {
        build([item], data: data, requested: requested)
    }

    static func build(_ items: [AppGrowthItem], data: AppGrowthSnapshot, requested: String) -> [String: Any] {
        func date(_ timestamp: Double?) -> String {
            guard let timestamp = timestamp else { return "暂无可比快照" }
            return DateFormatter.localizedString(from: Date(timeIntervalSince1970: timestamp), dateStyle: .short, timeStyle: .short)
        }
        let candidates = items.enumerated().map { index, item in
            candidate(item, id: index + 1, span: data.span, detailed: items.count == 1)
        }
        return ["period": ["requested": requested, "from": date(data.base), "to": date(data.latest),
                           "seconds": data.span as Any? ?? NSNull()],
                "coverage": ["message": data.message, "warnings": data.warnings,
                             "displayed_applications": items.count,
                             "comparable_applications": items.filter { $0.delta != nil }.count,
                             "shared_entries": items.filter(\.shared).count],
                "candidates": candidates]
    }

    private static func candidate(_ item: AppGrowthItem, id: Int, span: Double?, detailed: Bool) -> [String: Any] {
        func megabytes(_ bytes: Double?) -> Any { bytes.map { $0 / 1e6 } as Any? ?? NSNull() }
        let parts: [[String: Any]] = item.parts.prefix(detailed ? 60 : 8).map { part in
            ["path": displayPath(part.path), "kind": part.kind, "current_mb": megabytes(part.bytes),
             "growth_mb": megabytes(part.delta), "partial": part.partial, "owners": part.owners,
             "evidence": part.evidence]
        }
        return [
            "id": id, "path": displayPath(item.path), "name": item.name, "bundle_id": item.bundleID,
            "current_mb": megabytes(item.bytes), "growth_mb": megabytes(item.delta),
            "growth_mb_per_hour": megabytes(item.delta.flatMap { delta in span.flatMap { $0 > 0 ? delta / $0 * 3600 : nil } }),
            "growth_fraction": item.rate as Any? ?? NSNull(), "partial": item.partial,
            "shared": item.shared, "shared_count": item.sharedCount, "parts": parts,
            "omitted_parts": max(0, item.parts.count - parts.count),
            "history": item.history.suffix(detailed ? 40 : 12).map { ["time": $0.t, "current_mb": megabytes($0.bytes)] },
        ]
    }
}

final class AppGrowthAIButton: NSView {
    var onOpen: (() -> Void)?
    private lazy var button = ActionButton("分析", symbol: "sparkles", style: .quiet) { [weak self] in self?.onOpen?() }

    override var intrinsicContentSize: NSSize { button.intrinsicContentSize }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        button.centerXAnchor.constraint(equalTo: centerXAnchor).isActive = true
        button.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ analysis: GrowthAISummaryView?, enabled: Bool) {
        button.title = analysis?.running == true ? "分析中" : analysis?.completed == true ? "查看" : "分析"
        button.isEnabled = enabled && analysis?.running != true
        button.toolTip = "分析此应用在所选时段的磁盘占用变化"
    }
}
