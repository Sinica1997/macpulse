// 当前目录的趋势按需从已有扫描中读取，补齐摘要报告没有包含的单文件历史。
import Foundation

final class BrowseHistory {
    private struct Request: Equatable {
        let paths: [String]
        let latest: Double
        let generated: Double
    }

    private var request: Request?
    private var generation = 0
    private var history: [String: [(t: Double, value: Double)]] = [:]
    private(set) var error: String?
    var fetch: ([String: Any], @escaping ([String: Any]) -> Void) -> Void = { payload, completion in
        Backend.shared.call(["app", "browse-history-get"], payload, completion: completion)
    }

    func clear() {
        generation += 1
        request = nil
        history = [:]
        error = nil
    }

    func load(_ paths: [String], data: ReportData, changed: @escaping () -> Void) {
        let wanted = Request(paths: Array(paths.prefix(4)), latest: data.latest.ts, generated: data.generated)
        guard wanted != request else { return }
        generation += 1
        let token = generation
        request = wanted
        history = [:]
        error = nil
        guard !wanted.paths.isEmpty else { return }
        fetch(["paths": wanted.paths, "latest_ts": wanted.latest]) { [weak self] result in
            guard let self, self.generation == token else { return }
            if result["ok"] as? Bool == true {
                let times = (result["snap_ts"] as? [Any] ?? []).map { ($0 as? NSNumber)?.doubleValue }
                for (path, values) in result["history"] as? [String: [Any]] ?? [:] {
                    self.history[path] = zip(times, values).compactMap { time, raw in
                        guard let time, time.isFinite, let value = (raw as? NSNumber)?.doubleValue, value.isFinite else { return nil }
                        return (time, value * 1024)
                    }
                }
            } else {
                self.error = result["error"] as? String ?? "无法读取文件历史"
            }
            changed()
        }
    }

    func series(_ path: String, from start: Double) -> [(t: Double, value: Double)] {
        (history[path] ?? []).filter { $0.t >= start }
    }
}
