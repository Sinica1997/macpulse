// 旧版性能数据库的一次性迁移。
//
// 旧结构：samples（每 10 秒一行，含四段 JSON）与 application_samples（每个应用每 10 秒一行）。
// 新结构：perf_10s / perf_1m 的二进制行，以及每分钟一行的 app_1m。
// 迁移保留已有历史，随后删除旧表并回收空间；自身占用历史（resource-history.json）并入同一数据库。

import Foundation

enum PerfMigration {
    private static let pathMetrics: [String: PerfMetric] = [
        "cpu.total": .cpuTotal, "cpu.user": .cpuUser, "cpu.system": .cpuSystem,
        "mem.used": .memUsed, "mem.app": .memApp, "mem.wired": .memWired, "mem.compressed": .memCompressed,
        "mem.cached": .memCached, "mem.swap_used": .memSwapUsed, "mem.pressure": .memPressure,
        "net.rx": .netRx, "net.tx": .netTx,
        "disk.read": .diskRead, "disk.write": .diskWrite, "disk.free": .diskFree,
        "gpu.0.util": .gpuUtil, "gpu.0.renderer": .gpuRenderer, "gpu.0.tiler": .gpuTiler, "gpu.0.mem": .gpuMemory,
        "sensors.cpu": .tempCPU, "sensors.gpu": .tempGPU, "sensors.ssd": .tempSSD, "sensors.battery": .tempBattery,
        "battery.percentage": .batteryPercent,
    ]

    private struct Aggregate {
        var sum = [Double](repeating: 0, count: PerfMetric.count)
        var count = [Int](repeating: 0, count: PerfMetric.count)
        var peak = [Double](repeating: .nan, count: PerfMetric.count)
        var gap = false

        mutating func add(_ metric: PerfMetric, average: Double, extreme: Double) {
            let i = metric.index
            sum[i] += average; count[i] += 1
            peak[i] = peak[i].isNaN ? extreme : (metric.peakIsMinimum ? min(peak[i], extreme) : max(peak[i], extreme))
        }

        var values: [(PerfMetric, Double, Double)] {
            PerfMetric.allCases.compactMap { metric in
                let i = metric.index
                return count[i] > 0 ? (metric, sum[i] / Double(count[i]), peak[i].isNaN ? sum[i] / Double(count[i]) : peak[i]) : nil
            }
        }
    }

    private static func numbers(_ text: String?) -> [String: Double] {
        guard let data = text?.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var out: [String: Double] = [:]
        for (key, value) in object {
            if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite { out[key] = number.doubleValue }
        }
        return out
    }

    /// 旧行里的读数：路径 → (均值, 峰值)。
    static func legacyValues(sums: [String: Double], weights: [String: Double], peaks: [String: Double]) -> [(PerfMetric, Double, Double)] {
        var out: [(PerfMetric, Double, Double)] = []
        for (path, metric) in pathMetrics {
            guard let sum = sums[path], let weight = weights[path], weight > 0 else { continue }
            out.append((metric, sum / weight, peaks[path] ?? sum / weight))
        }
        // 最高温度与风扇转速：旧结构按传感器逐项记录
        var hottest: (Double, Double)?, fan: (Double, Double)?
        for (path, sum) in sums {
            guard let weight = weights[path], weight > 0 else { continue }
            let average = sum / weight, extreme = peaks[path] ?? average
            let isTemperature = ["sensors.cpu", "sensors.gpu", "sensors.ssd", "sensors.battery"].contains(path)
                || (path.hasPrefix("sensors.temperatures.") && path.hasSuffix(".celsius"))
            if isTemperature { hottest = hottest.map { (max($0.0, average), max($0.1, extreme)) } ?? (average, extreme) }
            if path.hasPrefix("sensors.fans."), path.hasSuffix(".rpm") { fan = fan.map { (max($0.0, average), max($0.1, extreme)) } ?? (average, extreme) }
        }
        if let h = hottest { out.append((.tempMax, h.0, h.1)) }
        if let f = fan { out.append((.fanRPM, f.0, f.1)) }
        return out
    }

    private struct UsageRecord: Decodable { var t: Double; var cpu: Double?; var mem: Double; var cpuPeak: Double?; var memPeak: Double }

    static func runIfNeeded(store: PerfStore, usageHistoryURL: URL = dataDir.appendingPathComponent("resource-history.json")) {
        guard let db = try? SQLiteDatabase(path: store.path, busyTimeoutMs: 30_000) else { return }
        let hasSamples = db.tableExists("samples"), hasApps = db.tableExists("application_samples")
        let hasUsage = FileManager.default.fileExists(atPath: usageHistoryURL.path)
        guard hasSamples || hasApps || hasUsage else { return }
        let now = Date().timeIntervalSince1970
        let fineFrom = Int64(now - PerfStore.fineRetention)
        var usage: [Int64: UsageRecord] = [:]
        if hasUsage, let data = try? Data(contentsOf: usageHistoryURL), let records = try? JSONDecoder().decode([UsageRecord].self, from: data) {
            for record in records where record.t.isFinite && record.mem.isFinite { usage[Int64(record.t) / 10 * 10] = record }
        }
        do {
            try db.transaction {
                let insertFine = try db.prepare("INSERT OR IGNORE INTO perf_10s(bucket,flags,data) VALUES(?,?,?)")
                let insertCoarse = try db.prepare("INSERT OR IGNORE INTO perf_1m(bucket,flags,data) VALUES(?,?,?)")
                var minute: Int64 = -1
                var aggregate = Aggregate()
                func closeMinute() throws {
                    guard minute >= 0, let data = PerfStore.encodeRow(aggregate.values) else { return }
                    try insertCoarse.bind(1, minute).bind(2, aggregate.gap ? 1 : 0).bind(3, data).run()
                }
                func ingest(bucket: Int64, values: [(PerfMetric, Double, Double)], gap: Bool) throws {
                    var values = values
                    if let record = usage.removeValue(forKey: bucket) {
                        if let cpu = record.cpu { values.append((.selfCPU, cpu, record.cpuPeak ?? cpu)) }
                        values.append((.selfMemory, record.mem, record.memPeak))
                    }
                    guard !values.isEmpty else { return }
                    if bucket >= fineFrom, let data = PerfStore.encodeRow(values) {
                        try insertFine.bind(1, bucket).bind(2, gap ? 1 : 0).bind(3, data).run()
                    }
                    let key = bucket / 60 * 60
                    if key != minute {
                        try closeMinute()
                        minute = key
                        aggregate = Aggregate()
                        aggregate.gap = gap
                    }
                    for (metric, average, extreme) in values { aggregate.add(metric, average: average, extreme: extreme) }
                }
                if hasSamples {
                    let rows = try db.prepare("SELECT bucket,payload,sums,weights,peaks FROM samples ORDER BY bucket")
                    while try rows.step() {
                        let bucket = rows.int64(0)
                        // 没有系统样本、只有自身占用的时间桶：先把更早的补上，保持时间顺序
                        for key in usage.keys.filter({ $0 < bucket }).sorted() { try ingest(bucket: key, values: [], gap: true) }
                        let gap = (rows.text(1) ?? "").contains("\"gap\": true") || (rows.text(1) ?? "").contains("\"gap\":true")
                        try ingest(bucket: bucket, values: legacyValues(sums: numbers(rows.text(2)), weights: numbers(rows.text(3)),
                                                                        peaks: numbers(rows.text(4))), gap: gap)
                    }
                }
                for key in usage.keys.sorted() { try ingest(bucket: key, values: [], gap: true) }
                try closeMinute()

                if hasApps {
                    let insertName = try db.prepare("INSERT OR IGNORE INTO app_names(key,name,path,seen) VALUES(?,?,?,?)")
                    let lookup = try db.prepare("SELECT id FROM app_names WHERE key=?")
                    let insertApps = try db.prepare("INSERT OR IGNORE INTO app_1m(minute,data) VALUES(?,?)")
                    var ids: [String: Int64] = [:]
                    let rows = try db.prepare("""
                        SELECT bucket/60*60 AS minute, app_key, max(name), max(app_path),
                               sum(cpu_sum), sum(cpu_weight), max(cpu_peak), sum(mem_sum), sum(mem_weight), max(mem_peak)
                        FROM application_samples GROUP BY minute, app_key ORDER BY minute
                        """)
                    var current: Int64 = -1
                    var entries: [PerfStore.AppMinuteEntry] = []
                    func closeApps() throws {
                        guard current >= 0, let data = PerfStore.encodeAppMinute(entries) else { return }
                        try insertApps.bind(1, current).bind(2, data).run()
                    }
                    while try rows.step() {
                        let key = rows.text(1) ?? ""
                        guard !key.isEmpty else { continue }
                        let minuteKey = rows.int64(0)
                        if minuteKey != current {
                            try closeApps()
                            current = minuteKey
                            entries.removeAll(keepingCapacity: true)
                        }
                        if ids[key] == nil {
                            try insertName.bind(1, key).bind(2, rows.text(2) ?? key).bind(3, rows.text(3)).bind(4, minuteKey / 86_400).run()
                            lookup.bind(1, key)
                            if try lookup.step() { ids[key] = lookup.int64(0) }
                            lookup.reset()
                        }
                        guard let id = ids[key] else { continue }
                        let cpuWeight = rows.double(5), memWeight = rows.double(8)
                        entries.append(PerfStore.AppMinuteEntry(id: id, cpu: cpuWeight > 0 ? rows.double(4) / cpuWeight : nil,
                                                                cpuPeak: rows.optionalDouble(6),
                                                                memory: memWeight > 0 ? rows.double(7) / memWeight : nil,
                                                                memoryPeak: rows.optionalDouble(9)))
                    }
                    try closeApps()
                    try db.exec("UPDATE app_names SET seen=\(Int64(now) / 86_400)")
                }
                try db.exec("DROP INDEX IF EXISTS sample_time; DROP INDEX IF EXISTS application_sample_time;")
                try db.exec("DROP TABLE IF EXISTS samples; DROP TABLE IF EXISTS application_samples;")
            }
        } catch {
            NSLog("MacPulse: 性能历史迁移未完成，将在下次启动时重试：\(error)")
            return
        }
        // 旧表占用的空间在这里归还给文件系统
        try? db.exec("VACUUM")
        try? db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        db.close()
        if hasUsage { try? FileManager.default.removeItem(at: usageHistoryURL) }
        store.reloadApplicationNames()
    }
}
