// 两个页面共用的自身存储快照；文件占用统一来自 app storage-get，按已分配空间统计。

import Darwin
import Foundation

struct SelfStorageSize: Codable {
    var bytes = 0.0
    var complete = true
}

struct SelfStorageHistoryPoint: Codable {
    let time: Double
    let sizes: [String: SelfStorageSize]
}

struct SelfStorageSnapshot {
    let time: Date
    let uptime: Double
    let writtenBytes: UInt64?
    let inventory: SettingsStorageInventory

    var historyPoint: SelfStorageHistoryPoint {
        var sizes: [String: SelfStorageSize] = [:]
        for group in inventory.groups {
            sizes["group." + group.id] = SelfStorageSize(bytes: group.bytes, complete: !group.items.contains { $0.partial })
            for item in group.items {
                sizes["item." + item.id] = SelfStorageSize(bytes: item.bytes, complete: !item.partial)
                for file in item.locations { sizes[file.path] = SelfStorageSize(bytes: file.bytes, complete: !file.partial) }
            }
        }
        return SelfStorageHistoryPoint(time: time.timeIntervalSince1970, sizes: sizes)
    }

    func growth(for key: String, from baseline: SelfStorageHistoryPoint?) -> Double? {
        guard let now = size(for: key), let before = baseline?.sizes[key], now.complete, before.complete else { return nil }
        return now.bytes - before.bytes
    }

    func writeRate(since previous: SelfStorageSnapshot?) -> Double? {
        guard let previous, uptime > previous.uptime,
              let writtenBytes, let before = previous.writtenBytes, writtenBytes >= before else { return nil }
        return Double(writtenBytes - before) / (uptime - previous.uptime)
    }

    func size(for key: String) -> SelfStorageSize? {
        for group in inventory.groups {
            if key == "group." + group.id {
                return SelfStorageSize(bytes: group.bytes, complete: !group.items.contains { $0.partial })
            }
            for item in group.items {
                if key == "item." + item.id { return SelfStorageSize(bytes: item.bytes, complete: !item.partial) }
                if let file = item.locations.first(where: { $0.path == key }) {
                    return SelfStorageSize(bytes: file.bytes, complete: !file.partial)
                }
            }
        }
        return nil
    }

    func growth(for key: String, since previous: SelfStorageSnapshot?) -> Double? {
        guard let now = size(for: key), let before = previous?.size(for: key), now.complete, before.complete else { return nil }
        return now.bytes - before.bytes
    }
}

enum SelfStorageProbe {
    static let startedAt: Date? = {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        guard proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6)
    }()

    static func writtenBytes() -> UInt64? {
        var usage = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return ok == 0 ? usage.ri_diskio_byteswritten : nil
    }
}

/// 主线程使用。合并并发读取，两个页面在十秒内直接复用同一份快照；手动刷新、清理后强制重取。
final class SelfStorageStore {
    static let shared = SelfStorageStore()
    typealias Reply = (SelfStorageSnapshot?, String?) -> Void
    private(set) var snapshot: SelfStorageSnapshot?
    private var waiters: [Reply] = []
    private var loading = false
    private var generation = 0
    private let request: (@escaping ([String: Any]) -> Void) -> Void
    private let clock: () -> Double
    private let writtenBytes: () -> UInt64?

    init(request: @escaping (@escaping ([String: Any]) -> Void) -> Void = { done in
        Backend.shared.call(["app", "storage-get"], completion: done)
    }, clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         writtenBytes: @escaping () -> UInt64? = SelfStorageProbe.writtenBytes) {
        self.request = request
        self.clock = clock
        self.writtenBytes = writtenBytes
    }

    func load(force: Bool = false, maxAge: Double = 10, completion: @escaping Reply) {
        if !force, !loading, let snapshot, clock() - snapshot.uptime < maxAge {
            completion(snapshot, nil)
            return
        }
        waiters.append(completion)
        guard !loading else { return }
        loading = true
        performRequest()
    }

    func invalidate() {
        snapshot = nil
        generation += 1
    }

    private func performRequest() {
        let current = generation
        request { [weak self] result in
            guard let self else { return }
            // 清理期间到达的旧清单不再发布，等待中的页面统一取得清理后的结果。
            guard current == self.generation else { self.performRequest(); return }
            self.loading = false
            let value: SelfStorageSnapshot?
            let error: String?
            if result["ok"] as? Bool == true {
                value = SelfStorageSnapshot(time: Date(), uptime: self.clock(), writtenBytes: self.writtenBytes(),
                                            inventory: SettingsStorageInventory(result: result))
                self.snapshot = value
                if let value { AppCore.shared.store?.recordStorage(value.historyPoint) }
                error = nil
            } else {
                value = nil
                error = result["error"] as? String ?? StorageSettingsText.loadFailed
            }
            let callbacks = self.waiters
            self.waiters.removeAll()
            callbacks.forEach { $0(value, error) }
        }
    }
}
