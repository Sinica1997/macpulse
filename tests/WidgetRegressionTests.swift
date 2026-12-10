import Foundation

enum WidgetRegressionTests {
    static func run() {
        let now = Date()
        var sample = Sample(t: now.timeIntervalSince1970)
        sample.cpu = CPUSample(total: 36)
        sample.memory = MemorySample(total: 24e9, used: 12e9, pressure: 1, pressurePercent: 42)
        sample.disk = DiskSample(read: nil, write: 0)
        sample.network = NetworkSample(rx: 1000, tx: 0)
        let snapshot = WidgetPublisher.snapshot(sample, enabled: [.cpu, .mem, .disk, .net])
        precondition(snapshot.cpu == 36 && snapshot.memoryPressure == 42 && snapshot.memoryTier == 2)
        precondition(snapshot.diskRead == nil && snapshot.diskWrite == 0, "Unavailable IO must remain distinct from idle IO")
        precondition(!snapshot.isStale(at: now))
        precondition(snapshot.isStale(at: now.addingTimeInterval(WidgetSnapshot.freshness + 1)))
        precondition(snapshot.isStale(at: now.addingTimeInterval(-120)), "A clock rollback must not leave a future snapshot looking current")

        let disabled = WidgetPublisher.snapshot(sample, enabled: [])
        precondition(disabled.cpu == nil && disabled.memoryPressure == nil && disabled.memoryUsed == nil)
        precondition(disabled.diskWrite == nil && disabled.networkIn == nil, "Disabling a metric must remove carried readings")
        sample.cpu?.total = .nan
        sample.network?.rx = .infinity
        let invalid = WidgetPublisher.snapshot(sample, enabled: [.cpu, .net])
        precondition(invalid.cpu == nil && invalid.networkIn == nil)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = directory.appendingPathComponent("widget.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            precondition(WidgetSnapshot.read(from: file) == nil)
            try snapshot.write(to: file)
            precondition(WidgetSnapshot.read(from: file)?.cpu == 36)
            var stopped = snapshot
            stopped.running = false
            try stopped.write(to: file)
            precondition(WidgetSnapshot.read(from: file)?.isStale(at: now) == true)
            stopped.version = 2
            try stopped.write(to: file)
            precondition(WidgetSnapshot.read(from: file) == nil, "An unknown schema must use the empty state")
            try Data("{broken".utf8).write(to: file)
            precondition(WidgetSnapshot.read(from: file) == nil)
        } catch { preconditionFailure("Widget snapshot round trip failed: \(error)") }
    }
}
