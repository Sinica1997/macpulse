import Foundation

struct AppGrowthPart {
    let path: String
    let kind: String
    let bytes: Double?
    let delta: Double?
    let partial: Bool
    let evidence: [String]
    let owners: [String]
    init?(_ json: [String: Any]) {
        guard let path = json["path"] as? String, path.hasPrefix("/") else { return nil }
        self.path = path
        kind = json["kind"] as? String ?? "关联文件"
        bytes = (json["bytes"] as? NSNumber)?.doubleValue
        delta = (json["delta"] as? NSNumber)?.doubleValue
        partial = json["partial"] as? Bool ?? true
        evidence = json["evidence"] as? [String] ?? []
        owners = json["owner_names"] as? [String] ?? []
    }
}

struct AppGrowthItem {
    let path: String
    let name: String
    let bundleID: String
    let bytes: Double?
    let delta: Double?
    let rate: Double?
    let partial: Bool
    let shared: Bool
    let sharedCount: Int
    let parts: [AppGrowthPart]
    let history: [(t: Double, bytes: Double?)]
    var system: Bool { path.hasPrefix("/System/") }
    init?(_ json: [String: Any]) {
        guard let path = json["path"] as? String, path.hasPrefix("/") else { return nil }
        self.path = path
        name = json["name"] as? String ?? (path as NSString).lastPathComponent
        bundleID = json["bundle_id"] as? String ?? ""
        bytes = (json["bytes"] as? NSNumber)?.doubleValue
        delta = (json["delta"] as? NSNumber)?.doubleValue
        rate = (json["rate"] as? NSNumber)?.doubleValue
        partial = json["partial"] as? Bool ?? true
        shared = json["shared"] as? Bool ?? false
        sharedCount = json["shared_count"] as? Int ?? 0
        parts = (json["parts"] as? [[String: Any]] ?? []).compactMap(AppGrowthPart.init)
        history = (json["history"] as? [[Any]] ?? []).compactMap {
            guard $0.count >= 2, let t = $0[0] as? NSNumber else { return nil }
            return (t.doubleValue, ($0[1] as? NSNumber)?.doubleValue)
        }
    }
}

struct AppGrowthSnapshot {
    let items: [AppGrowthItem]
    let latest: Double
    let base: Double?
    let span: Double?
    let warnings: [String]
    let message: String
    init(_ json: [String: Any]) {
        items = (json["apps"] as? [[String: Any]] ?? []).compactMap(AppGrowthItem.init)
        latest = (json["latest_ts"] as? NSNumber)?.doubleValue ?? 0
        base = (json["base_ts"] as? NSNumber)?.doubleValue
        span = (json["span"] as? NSNumber)?.doubleValue
        warnings = json["warnings"] as? [String] ?? []
        message = json["message"] as? String ?? ""
    }
}
