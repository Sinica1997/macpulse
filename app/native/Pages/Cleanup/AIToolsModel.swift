import Foundation

struct AIManagedTool: Codable, Equatable {
    let id: String
    let name: String
    let note: String
    let appPath: String
    let bundleID: String
    let roots: [String]

    init?(json: [String: Any], home: String = NSHomeDirectory()) {
        guard let id = json["id"] as? String, !id.isEmpty,
              let name = json["name"] as? String, !name.isEmpty,
              let paths = json["roots"] as? [String] else { return nil }
        let roots = paths.filter { path in
            guard path.hasPrefix(home + "/"), !path.contains("//"),
                  !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return false }
            let relative = String(path.dropFirst(home.count + 1))
            let forbidden = [".ssh", ".aws", ".gnupg", ".Trash", ".git"]
            if relative.split(separator: "/").contains(where: { forbidden.contains(String($0)) }) { return false }
            return relative.hasPrefix(".") || ["Library/Application Support/", "Library/Caches/", "Library/Logs/",
                                               "Library/Containers/", "Library/Group Containers/"].contains(where: relative.hasPrefix)
        }
        guard !roots.isEmpty else { return nil }
        self.id = id
        self.name = name
        note = json["note"] as? String ?? ""
        appPath = json["app_path"] as? String ?? ""
        bundleID = json["bundle_id"] as? String ?? ""
        self.roots = Array(Set(roots)).sorted()
    }

    var json: [String: Any] {
        ["id": id, "name": name, "note": note, "app_path": appPath, "bundle_id": bundleID, "roots": roots]
    }
}

extension AIStorageItem {
    var analysisStamp: String {
        guard let identity else { return "unreadable" }
        return "\(identity.device):\(identity.inode):\(identity.mode):\(identity.modifiedSeconds):\(identity.modifiedNanos):\(bytes):\(complete)"
    }
}

struct AIStorageAssessment: Codable {
    let stamp: String
    let category: String
    let label: String
    let verdict: String
    let reason: String
    let impact: String
    let action: String

    init(json: [String: Any], item: AIStorageItem) {
        stamp = item.analysisStamp
        category = json["category"] as? String ?? "other"
        label = json["label"] as? String ?? ""
        verdict = json["verdict"] as? String ?? "review"
        reason = json["reason"] as? String ?? ""
        impact = json["impact"] as? String ?? ""
        action = json["action"] as? String ?? ""
    }

    var kind: AIStorageCategory { AIStorageCategory(rawValue: category) ?? .other }
    var allowsCleanup: Bool { verdict == "clean" && kind.cleanable }
    var verdictText: String {
        switch verdict {
        case "clean": return "建议清理"
        case "keep": return "建议保留"
        default: return "需要核对"
        }
    }
}

struct AIManagedEntry {
    let toolID: String
    let toolName: String
    let originalGroup: AICacheGroup
    let item: AIStorageItem
    let running: Bool
    let assessment: AIStorageAssessment?

    var category: AIStorageCategory { assessment?.kind ?? originalGroup.category }
    var label: String {
        guard let label = assessment?.label, !label.isEmpty else { return category.title }
        return label
    }
    var selectable: Bool {
        originalGroup.category.cleanable && item.cleanable && !(originalGroup.needsQuit && running)
            && (assessment?.allowsCleanup ?? true)
    }
}

struct AIManagedGroup {
    let key: String
    let title: String
    let category: AIStorageCategory
    var entries: [AIManagedEntry]
    var bytes: Double { entries.reduce(0) { $0 + $1.item.bytes } }
    var complete: Bool { entries.allSatisfy { $0.item.complete } }
}

struct AIManagedCollection {
    let id: String
    let title: String
    var reports: [AIToolReport]
    var bytes: Double { reports.reduce(0) { $0 + $1.bytes } }
    var complete: Bool { reports.allSatisfy(\.complete) }
    var appPath: String? { reports.compactMap(\.appPath).first }
    var reportIDs: Set<String> { Set(reports.map(\.id)) }
}

enum AIToolsModel {
    static func collections(_ reports: [AIToolReport]) -> [AIManagedCollection] {
        var result: [String: AIManagedCollection] = [:]
        for report in reports {
            let id: String
            let title: String
            switch report.id {
            case "chatgpt", "codex-desktop", "codex":
                id = "chatgpt"
                title = "ChatGPT"
            case let value where value.hasPrefix("vscode-insiders/"):
                id = "vscode-insiders"
                title = "VS Code Insiders · AI 插件"
            case let value where value.hasPrefix("vscode/"):
                id = "vscode"
                title = "VS Code · AI 插件"
            default:
                id = report.id
                title = report.name
            }
            if result[id] == nil { result[id] = AIManagedCollection(id: id, title: title, reports: []) }
            result[id]?.reports.append(report)
        }
        return result.values.sorted { first, second in
            first.bytes == second.bytes ? first.title.localizedStandardCompare(second.title) == .orderedAscending : first.bytes > second.bytes
        }
    }

    static func source(_ entry: AIManagedEntry) -> String {
        switch entry.toolID {
        case "chatgpt": return "桌面版 · ChatGPT"
        case "codex-desktop": return "桌面版 · Codex"
        case "codex": return "CLI 与共享数据"
        default: return entry.toolName
        }
    }

    static func entries(_ reports: [AIToolReport], assessments: [String: AIStorageAssessment]) -> [AIManagedEntry] {
        reports.flatMap { report in
            report.groups.flatMap { group in
                group.items.map { item in
                    let saved = assessments[item.path]
                    let current = saved?.stamp == item.analysisStamp ? saved : nil
                    return AIManagedEntry(toolID: report.id, toolName: report.name, originalGroup: group,
                                          item: item, running: report.running, assessment: current)
                }
            }
        }
    }

    static func groups(_ entries: [AIManagedEntry]) -> [AIManagedGroup] {
        var groups: [String: AIManagedGroup] = [:]
        for entry in entries {
            let key = entry.toolID + "/" + entry.category.rawValue + "/" + entry.label
            if groups[key] == nil {
                groups[key] = AIManagedGroup(key: key, title: entry.label, category: entry.category, entries: [])
            }
            groups[key]?.entries.append(entry)
        }
        return groups.values.sorted { a, b in
            let first = AIStorageCategory.allCases.firstIndex(of: a.category) ?? 0
            let second = AIStorageCategory.allCases.firstIndex(of: b.category) ?? 0
            return first == second ? a.key < b.key : first < second
        }
    }

    static func payload(_ entries: [AIManagedEntry]) -> (json: [String: Any], items: [String: AIStorageItem]) {
        var items: [String: AIStorageItem] = [:]
        let rows: [[String: Any]] = entries.enumerated().map { index, entry in
            let id = String(index + 1)
            items[id] = entry.item
            return ["id": id, "tool": entry.toolName, "path": entry.item.path, "bytes": entry.item.bytes,
                    "complete": entry.item.complete, "local_category": entry.originalGroup.category.rawValue,
                    "local_cleanable": entry.originalGroup.category.cleanable && entry.item.cleanable,
                    "tool_running": entry.running, "needs_quit": entry.originalGroup.needsQuit,
                    "note": entry.item.note, "children": entry.item.children]
        }
        return (["items": rows], items)
    }
}

struct AIToolsSavedState: Codable {
    var tools: [AIManagedTool] = []
    var assessments: [String: AIStorageAssessment] = [:]
    var model = ""
    var analyzedAt: Double = 0
}

final class AIToolsStore {
    let url: URL
    init(url: URL = cacheDir.appendingPathComponent("ai-tools-analysis.json")) { self.url = url }

    func load(home: String = NSHomeDirectory()) -> AIToolsSavedState {
        guard let data = try? Data(contentsOf: url), var value = try? JSONDecoder().decode(AIToolsSavedState.self, from: data) else {
            return AIToolsSavedState()
        }
        value.tools = value.tools.compactMap { AIManagedTool(json: $0.json, home: home) }
        return value
    }

    func save(_ state: AIToolsSavedState) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
    }
}
