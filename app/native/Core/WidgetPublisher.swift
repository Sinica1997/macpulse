import Foundation
import WidgetKit

/// Accessed only on the sampling queue. Reuses existing samples and bounds disk writes and reload requests.
final class WidgetPublisher {
    private let url: URL?
    private var lastWrite = -Double.infinity
    private var lastReload = -Double.infinity
    private var lastEnabled: Set<Metric>?

    init(url: URL? = WidgetSnapshot.fileURL()) { self.url = url }

    static func snapshot(_ sample: Sample, enabled: Set<Metric>) -> WidgetSnapshot {
        let memory = enabled.contains(.mem) ? sample.memory : nil
        let disk = enabled.contains(.disk) ? sample.disk : nil
        let network = enabled.contains(.net) ? sample.network : nil
        return WidgetSnapshot(sampledAt: Date(timeIntervalSince1970: sample.t),
                              cpu: WidgetSnapshot.valid(enabled.contains(.cpu) ? sample.cpu?.total : nil),
                              memoryPressure: WidgetSnapshot.valid(memory?.pressurePercent), memoryTier: memory?.pressureTier?.rawValue,
                              memoryUsed: WidgetSnapshot.valid(memory?.used), memoryTotal: WidgetSnapshot.valid(memory?.total),
                              diskRead: WidgetSnapshot.valid(disk?.read), diskWrite: WidgetSnapshot.valid(disk?.write),
                              networkIn: WidgetSnapshot.valid(network?.rx), networkOut: WidgetSnapshot.valid(network?.tx))
    }

    func publish(_ sample: Sample, enabled: Set<Metric>, force: Bool = false) {
        guard let url else { return }
        guard force || sample.freshMetrics?.isEmpty != true else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let changed = lastEnabled != enabled
        guard force || changed || now - lastWrite >= 60 else { return }
        do {
            try Self.snapshot(sample, enabled: enabled).write(to: url)
            lastWrite = now
            lastEnabled = enabled
            if force || changed || now - lastReload >= WidgetSnapshot.refreshInterval {
                WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.kind)
                lastReload = now
            }
        } catch {
            // Retry on the next publishing interval without logging on every sample.
            lastWrite = now
            lastEnabled = enabled
            NSLog("MacPulse: 无法更新性能小组件：\(error)")
        }
    }

    func stop() {
        guard let url, var snapshot = WidgetSnapshot.read(from: url) else { return }
        snapshot.running = false
        do {
            try snapshot.write(to: url)
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.kind)
        } catch { NSLog("MacPulse: 无法保存小组件停止状态：\(error)") }
    }
}
