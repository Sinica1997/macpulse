import Foundation

/// Shared with the sandboxed WidgetKit extension. Contains only aggregate readings.
struct WidgetSnapshot: Codable {
    static let kind = "MacPulsePerformance"
    static let freshness: TimeInterval = 1200
    static let refreshInterval: TimeInterval = 900
    static let performanceURL = URL(string: "macpulse://performance")!

    var version = 1
    var sampledAt: Date
    var running = true
    var cpu: Double?
    var memoryPressure: Double?
    var memoryTier: Int?
    var memoryUsed: Double?
    var memoryTotal: Double?
    var diskRead: Double?
    var diskWrite: Double?
    var networkIn: Double?
    var networkOut: Double?

    func isStale(at date: Date) -> Bool {
        !running || date.timeIntervalSince(sampledAt) > Self.freshness || sampledAt.timeIntervalSince(date) > 60
    }

    static func fileURL(bundle: Bundle = .main) -> URL? {
        guard let group = bundle.object(forInfoDictionaryKey: "MacPulseWidgetGroup") as? String,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        return container.appendingPathComponent("performance-widget.json")
    }

    static func read(from url: URL?) -> WidgetSnapshot? {
        guard let url, let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(Self.self, from: data), snapshot.version == 1 else { return nil }
        return snapshot
    }

    func write(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    static func valid(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        return value
    }
}
