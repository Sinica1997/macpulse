// 性能历史存储（performance.db）。
//
// 写入量是这里的首要设计目标：
//   · 样本先在内存里按 10 秒、1 分钟汇总，每分钟只提交一次事务；
//   · 每个时间桶是一行紧凑的二进制（指标编号 + 均值 + 峰值），不重复存键名；
//   · 所有应用的一分钟读数压成一行，而不是每个应用一行；
//   · 10 秒精度只保留最近几小时，更早的时段使用 1 分钟汇总。
// events / alert_state 两张表沿用原结构，扫描端（Python）的磁盘告警仍写入其中。

import Compression
import Foundation

/// 写入历史的指标。编号一经使用不得更改；新增指标使用新的编号。
enum PerfMetric: UInt8, CaseIterable {
    case cpuTotal = 1, cpuUser = 2, cpuSystem = 3
    case memUsed = 10, memApp = 11, memWired = 12, memCompressed = 13, memCached = 14, memSwapUsed = 15, memPressure = 16
    case memPressurePercent = 17, memSwapIn = 18, memSwapOut = 19
    case netRx = 20, netTx = 21
    case diskRead = 30, diskWrite = 31, diskFree = 32
    case gpuUtil = 40, gpuRenderer = 41, gpuTiler = 42, gpuMemory = 43
    case tempCPU = 50, tempGPU = 51, tempSSD = 52, tempBattery = 53, tempMax = 54, fanRPM = 55
    case batteryPercent = 60, systemPower = 61
    case selfCPU = 70, selfMemory = 71

    static let count = allCases.count
    static let denseIndex: [UInt8: Int] = Dictionary(uniqueKeysWithValues: allCases.enumerated().map { ($1.rawValue, $0) })
    var index: Int { PerfMetric.denseIndex[rawValue]! }
    /// “峰值”取最小值的指标（可用空间越低越值得关注）。
    var peakIsMinimum: Bool { self == .diskFree }
    /// 分类读数：汇总时用峰值，不取平均（例如内存压力等级）。
    var isCategorical: Bool { self == .memPressure }

    static func temperature(_ group: String) -> PerfMetric? {
        switch group {
        case "cpu": return .tempCPU
        case "gpu": return .tempGPU
        case "ssd": return .tempSSD
        case "battery": return .tempBattery
        default: return nil
        }
    }
}

/// 一个时间点（可能合并了多个时间桶）的读数。
struct PerfPoint {
    var t: Double               // 覆盖时段的结束时间
    var firstT: Double          // 覆盖时段的开始时间
    var gap: Bool               // 与前一个点之间存在采集间断
    var avg: [Float]            // 按 PerfMetric.index；NaN 表示没有读数
    var peak: [Float]

    func value(_ metric: PerfMetric) -> Double? {
        let v = metric.isCategorical ? peak[metric.index] : avg[metric.index]
        return v.isNaN ? nil : Double(v)
    }
    func peakValue(_ metric: PerfMetric) -> Double? {
        let v = peak[metric.index]
        return v.isNaN ? nil : Double(v)
    }
}

struct AppHistoryPoint {
    var t: Double, firstT: Double
    var gap: Bool
    var cpu: Double?, cpuPeak: Double?
    var memory: Double?, memoryPeak: Double?
}

struct PerfEvent {
    var id: Int64
    var ts: Double
    var kind: String
    var title: String
    var message: String
    var value: Double?
    var threshold: Double?
    var processes: [[String: Any]]
    var path: String?
    var appKey: String?

    static let processNote = "关联进程仅表示异常发生时同时活跃，不能据此认定它们是原因。"
    static let applicationNote = "此处记录该应用及其子进程的实际合计占用。CPU 百分比以整机总算力为 100%。"
    var note: String { appKey == nil ? PerfEvent.processNote : PerfEvent.applicationNote }
}

struct PerfStorageInfo {
    var bytes: Int64
    var limitBytes: Int64
    var retentionDays: Int
    var earliest: Double?
    var latest: Double?
}

/// 样本里可以写入历史的读数。
func perfValues(of sample: Sample) -> [(PerfMetric, Double)] {
    var out: [(PerfMetric, Double)] = []
    out.reserveCapacity(PerfMetric.count)
    func add(_ metric: PerfMetric, _ value: Double?) {
        if let value = value, value.isFinite { out.append((metric, value)) }
    }
    if let c = sample.cpu { add(.cpuTotal, c.total); add(.cpuUser, c.user); add(.cpuSystem, c.system) }
    if let m = sample.memory {
        add(.memUsed, m.used); add(.memApp, m.app); add(.memWired, m.wired); add(.memCompressed, m.compressed)
        add(.memCached, m.cached); add(.memSwapUsed, m.swapUsed); add(.memPressure, Double(m.pressure))
        add(.memPressurePercent, m.pressurePercent); add(.memSwapIn, m.swapInRate); add(.memSwapOut, m.swapOutRate)
    }
    if let n = sample.network, !n.interface.isEmpty { add(.netRx, n.rx); add(.netTx, n.tx) }
    if let d = sample.disk { add(.diskRead, d.read); add(.diskWrite, d.write); add(.diskFree, d.free) }
    if let g = sample.gpu { add(.gpuUtil, g.utilization); add(.gpuRenderer, g.renderer); add(.gpuTiler, g.tiler); add(.gpuMemory, g.memory) }
    if let s = sample.sensors {
        add(.tempCPU, s.value("cpu")); add(.tempGPU, s.value("gpu")); add(.tempSSD, s.value("ssd")); add(.tempBattery, s.value("battery"))
        add(.tempMax, s.hottest); add(.fanRPM, s.fans.map(\.rpm).max())
    }
    if let b = sample.battery, b.present { add(.batteryPercent, b.percentage) }
    add(.systemPower, sample.systemPower)
    if let u = sample.selfUsage { add(.selfCPU, u.cpu); add(.selfMemory, u.memory) }
    return out
}

final class PerfStore {
    static let fineSeconds: Int64 = 10
    static let coarseSeconds: Int64 = 60
    /// 10 秒精度的保留时长：覆盖最长 3 小时的细粒度图表，留一小时余量。
    static let fineRetention: Double = 4 * 3600
    static let fineRange: Double = 3 * 3600
    private static let gapFlag: Int64 = 1
    /// 时钟回调不超过这个幅度（秒）时视为校时。
    private static let clockStepLimit: Int64 = 300

    let path: String
    private let writer: SQLiteDatabase
    private let reader: SQLiteDatabase
    private let lock = NSLock()         // 内存中的桶、待写入行与写连接
    private let readLock = NSLock()

    private struct Accumulator { var sum = 0.0, weight = 0.0, peak = 0.0, has = false }
    private struct Bucket {
        var start: Int64
        var gap: Bool
        var values = [Accumulator](repeating: Accumulator(), count: PerfMetric.count)
        var touched = false
    }
    private struct AppAccumulator {
        var name: String, path: String?
        var cpuSum = 0.0, cpuWeight = 0.0, cpuPeak = -1.0
        var memSum = 0.0, memWeight = 0.0, memPeak = -1.0
    }
    private struct Row { var bucket: Int64; var flags: Int64; var data: Data }

    private var fine: Bucket?
    private var coarse: Bucket?
    private var pendingFine: [Row] = []
    private var pendingCoarse: [Row] = []
    private var appMinute: Int64 = 0
    private var appAccumulators: [String: AppAccumulator] = [:]
    private var pendingApps: [(minute: Int64, apps: [String: AppAccumulator])] = []
    private var pendingStorage: [Int64: SelfStorageHistoryPoint] = [:]
    private var appIDs: [String: Int64] = [:]
    private var appSeenDay: [String: Int64] = [:]
    private var lastSampleT: Double?
    private var lastSystemT: Double?
    private var lastSelfT: Double?
    private var lastAppT: Double?
    private var lastFlush = 0.0
    private var lastMaintenance = 0.0
    private(set) var retentionDays = 1
    private(set) var maxBytes: Int64 = 1_000_000_000
    private typealias ApplicationValues = (cpu: Double?, cpuPeak: Double?, memory: Double?, memoryPeak: Double?)
    private struct CachedApplicationHistory {
        let from: Int64
        let values: [Int64: ApplicationValues]
        var used: UInt64
    }
    // 仅在 readLock 内访问。缓存已解码的单应用读数，实时内存桶仍在每次查询时覆盖。
    private var applicationCache: [Int64: CachedApplicationHistory] = [:]
    private var applicationCacheVersion: Int64?
    private var applicationCacheUse: UInt64 = 0
    private static let applicationCacheRowLimit = 40_320
    private static let applicationCacheAppLimit = 4
    /// 两次落盘之间的间隔（秒）。
    /// 每次落盘 SQLite 至少要改写各表末尾的整页和文件头（实测一次约 36 KB），与写入的行数关系不大；
    /// 所以攒 5 分钟写一次，写盘量约为每分钟一次的五分之一。未落盘的部分查询时从内存合并，图表不受影响；
    /// 退出、睡眠前会立即落盘，只有被强制结束时才会丢失最近几分钟。
    var flushInterval = 300.0

    init(directory: URL, fileName: String = "performance.db") throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        path = directory.appendingPathComponent(fileName).path
        writer = try SQLiteDatabase(path: path)
        try writer.exec("PRAGMA journal_mode=WAL")
        try writer.exec("PRAGMA synchronous=NORMAL")
        // 每分钟只有几页变化；检查点交给维护任务统一做，避免频繁改写主文件。
        try writer.exec("PRAGMA wal_autocheckpoint=2000")
        try writer.exec("""
            CREATE TABLE IF NOT EXISTS perf_10s (bucket INTEGER PRIMARY KEY, flags INTEGER NOT NULL DEFAULT 0, data BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS perf_1m (bucket INTEGER PRIMARY KEY, flags INTEGER NOT NULL DEFAULT 0, data BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS app_1m (minute INTEGER PRIMARY KEY, data BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS storage_1m (minute INTEGER PRIMARY KEY, data BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS app_names (id INTEGER PRIMARY KEY, key TEXT UNIQUE NOT NULL, name TEXT NOT NULL,
                path TEXT, seen INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS events (
                id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL,
                kind TEXT NOT NULL, title TEXT NOT NULL, message TEXT NOT NULL,
                value REAL, threshold REAL, processes TEXT NOT NULL, path TEXT, app_key TEXT);
            CREATE INDEX IF NOT EXISTS event_time ON events(ts);
            CREATE TABLE IF NOT EXISTS alert_state (
                key TEXT PRIMARY KEY, active INTEGER NOT NULL DEFAULT 0,
                last_event REAL NOT NULL DEFAULT 0);
            """)
        if !writer.columns(of: "events").contains("app_key") { try? writer.exec("ALTER TABLE events ADD COLUMN app_key TEXT") }
        reader = try SQLiteDatabase(path: path, readOnly: true, busyTimeoutMs: 3_000)
        loadAppIDs()
    }

    func configure(retentionDays days: Int, maxGB: Double) {
        lock.lock(); defer { lock.unlock() }
        retentionDays = min(7, max(1, days))
        let gb = maxGB.isFinite ? min(100, max(0.01, maxGB)) : 1
        maxBytes = Int64(gb * 1e9)
    }

    /// 外部（迁移）写入应用名称后重新载入编号表。
    func reloadApplicationNames() {
        lock.lock(); defer { lock.unlock() }
        appIDs.removeAll(keepingCapacity: true); appSeenDay.removeAll(keepingCapacity: true)
        loadAppIDs()
    }

    private func loadAppIDs() {
        guard let statement = try? writer.prepare("SELECT key,id,seen FROM app_names") else { return }
        while (try? statement.step()) == true {
            guard let key = statement.text(0) else { continue }
            appIDs[key] = statement.int64(1)
            appSeenDay[key] = statement.int64(2)
        }
    }

    // MARK: 编码

    private static func encode(_ bucket: Bucket) -> Data? {
        var values: [(PerfMetric, Double, Double)] = []
        values.reserveCapacity(PerfMetric.count)
        for metric in PerfMetric.allCases {
            let acc = bucket.values[metric.index]
            if acc.has, acc.weight > 0 { values.append((metric, acc.sum / acc.weight, acc.peak)) }
        }
        return encodeRow(values)
    }

    /// 一行的二进制格式：[版本 1][指标数][指标编号 + 均值 Float32 + 峰值 Float32]…
    static func encodeRow(_ values: [(PerfMetric, Double, Double)]) -> Data? {
        guard !values.isEmpty, values.count < 256 else { return nil }
        var data = Data(capacity: 2 + values.count * 9)
        data.append(1)
        data.append(UInt8(values.count))
        for (metric, average, extreme) in values {
            data.append(metric.rawValue)
            var avg = Float(average).bitPattern.littleEndian
            var peak = Float(extreme).bitPattern.littleEndian
            withUnsafeBytes(of: &avg) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &peak) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// 把一行数据累加进聚合数组；返回是否读到了任何指标。
    private static func decode(_ data: Data, avg: inout [Float], peak: inout [Float]) -> Bool {
        guard data.count >= 2, data[data.startIndex] == 1 else { return false }
        let count = Int(data[data.startIndex + 1])
        guard data.count >= 2 + count * 9 else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            var offset = 2
            for _ in 0..<count {
                let id = raw[offset]
                let a = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset + 1, as: UInt32.self)))
                let p = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset + 5, as: UInt32.self)))
                offset += 9
                guard let index = PerfMetric.denseIndex[id] else { continue }   // 未来版本新增的指标：忽略
                avg[index] = a
                peak[index] = p
            }
            return count > 0
        }
    }

    private static func compress(_ input: Data) -> Data? {
        guard !input.isEmpty else { return Data() }
        let capacity = input.count + 64
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { dst -> Int in
            input.withUnsafeBytes { src -> Int in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                          src.bindMemory(to: UInt8.self).baseAddress!, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        output.removeSubrange(written..<capacity)
        return output
    }

    private static func decompress(_ input: Data, size: Int) -> Data? {
        guard size > 0, size < 64_000_000 else { return size == 0 ? Data() : nil }
        var output = Data(count: size)
        let written = output.withUnsafeMutableBytes { dst -> Int in
            input.withUnsafeBytes { src -> Int in
                compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, size,
                                          src.bindMemory(to: UInt8.self).baseAddress!, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        return written == size ? output : nil
    }

    private static let appEntrySize = 16
    private static let missingCPU: UInt16 = 0xFFFF

    struct AppMinuteEntry { var id: Int64; var cpu: Double?; var cpuPeak: Double?; var memory: Double?; var memoryPeak: Double? }

    private func encodeApps(_ apps: [String: AppAccumulator]) -> Data? {
        var entries: [AppMinuteEntry] = []
        entries.reserveCapacity(apps.count)
        for (key, acc) in apps {
            guard let id = appIDs[key], acc.memWeight > 0 || acc.cpuWeight > 0 else { continue }
            entries.append(AppMinuteEntry(id: id, cpu: acc.cpuWeight > 0 ? acc.cpuSum / acc.cpuWeight : nil,
                                          cpuPeak: acc.cpuPeak >= 0 ? acc.cpuPeak : nil,
                                          memory: acc.memWeight > 0 ? acc.memSum / acc.memWeight : nil,
                                          memoryPeak: acc.memPeak >= 0 ? acc.memPeak : nil))
        }
        return PerfStore.encodeAppMinute(entries)
    }

    /// 一分钟内全部应用的读数：[版本][条数][压缩后的 16 字节定长记录]。
    static func encodeAppMinute(_ entries: [AppMinuteEntry]) -> Data? {
        var raw = Data(capacity: entries.count * PerfStore.appEntrySize)
        var count: UInt32 = 0
        for entry in entries {
            var appID = UInt32(truncatingIfNeeded: entry.id).littleEndian
            func scaled(_ v: Double) -> UInt16 { UInt16(max(0, min(65_534, (v * 100).rounded()))) }
            var cpuAvg = (entry.cpu.map(scaled) ?? PerfStore.missingCPU).littleEndian
            var cpuPeak = (entry.cpuPeak.map(scaled) ?? PerfStore.missingCPU).littleEndian
            var memAvg = Float(entry.memory ?? -1).bitPattern.littleEndian
            var memPeak = Float(entry.memoryPeak ?? -1).bitPattern.littleEndian
            withUnsafeBytes(of: &appID) { raw.append(contentsOf: $0) }
            withUnsafeBytes(of: &cpuAvg) { raw.append(contentsOf: $0) }
            withUnsafeBytes(of: &cpuPeak) { raw.append(contentsOf: $0) }
            withUnsafeBytes(of: &memAvg) { raw.append(contentsOf: $0) }
            withUnsafeBytes(of: &memPeak) { raw.append(contentsOf: $0) }
            count += 1
        }
        guard count > 0, let packed = PerfStore.compress(raw) else { return nil }
        var data = Data(capacity: packed.count + 5)
        data.append(1)
        var n = count.littleEndian
        withUnsafeBytes(of: &n) { data.append(contentsOf: $0) }
        data.append(packed)
        return data
    }

    private static func decodeApps(_ data: Data, id: Int64? = nil) -> [AppMinuteEntry] {
        guard data.count >= 5, data[data.startIndex] == 1 else { return [] }
        let count = data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self))) }
        guard let raw = decompress(data.subdata(in: (data.startIndex + 5)..<data.endIndex), size: count * appEntrySize) else { return [] }
        return raw.withUnsafeBytes { bytes -> [AppMinuteEntry] in
            var entries: [AppMinuteEntry] = []
            for i in 0..<count {
                let offset = i * appEntrySize
                let appID = Int64(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                if let id, appID != id { continue }
                let cpuAvg = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 4, as: UInt16.self))
                let cpuPeak = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 6, as: UInt16.self))
                let memAvg = Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 8, as: UInt32.self)))
                let memPeak = Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 12, as: UInt32.self)))
                entries.append(AppMinuteEntry(id: appID, cpu: cpuAvg == missingCPU ? nil : Double(cpuAvg) / 100,
                    cpuPeak: cpuPeak == missingCPU ? nil : Double(cpuPeak) / 100,
                    memory: memAvg < 0 ? nil : Double(memAvg), memoryPeak: memPeak < 0 ? nil : Double(memPeak)))
                if id != nil { break }
            }
            return entries
        }
    }

    private static func decodeApp(_ data: Data, id: Int64) -> ApplicationValues? {
        guard let entry = decodeApps(data, id: id).first else { return nil }
        return (entry.cpu, entry.cpuPeak, entry.memory, entry.memoryPeak)
    }

    // MARK: 写入

    /// 采样队列上调用。只更新内存中的汇总；到达落盘间隔时提交一次事务。
    func ingest(_ sample: Sample) {
        lock.lock(); defer { lock.unlock() }
        let t = sample.t
        guard t.isFinite, t > 0 else { return }
        // 时钟被往回调：已经记下的时段不重写。小幅回调（校时）时丢弃样本，等时间追上来再继续；
        // 大幅回调（手动改了时间）则结束当前的格子，按新的时间重新开始，否则会长时间没有记录。
        var restarted = false
        if let last = lastSampleT, t <= last {
            if last - t <= Double(PerfStore.clockStepLimit) { return }
            if let done = fine, let data = PerfStore.encode(done) {
                pendingFine.append(Row(bucket: done.start, flags: done.gap ? PerfStore.gapFlag : 0, data: data))
            }
            if let done = coarse, let data = PerfStore.encode(done) {
                pendingCoarse.append(Row(bucket: done.start, flags: done.gap ? PerfStore.gapFlag : 0, data: data))
            }
            fine = nil; coarse = nil
            restarted = true
        }
        let gap = restarted || lastSampleT == nil || t - lastSampleT! > 15
        if restarted { lastSystemT = nil; lastSelfT = nil }
        let systemFresh = sample.freshMetrics == nil || sample.freshMetrics?.isEmpty == false
        let selfFresh = sample.freshMetrics == nil || sample.selfUsageFresh
        func weight(since previous: Double?) -> Double {
            guard let previous, t > previous, t - previous <= 15 else { return 1 }
            return min(Double(PerfStore.fineSeconds), max(0.01, t - previous))
        }
        let systemWeight = weight(since: lastSystemT), selfWeight = weight(since: lastSelfT)
        lastSampleT = t
        if systemFresh { lastSystemT = t }
        if selfFresh { lastSelfT = t }
        let fineKey = Int64(t) / PerfStore.fineSeconds * PerfStore.fineSeconds
        let coarseKey = Int64(t) / PerfStore.coarseSeconds * PerfStore.coarseSeconds
        if fine?.start != fineKey {
            if let done = fine, let data = PerfStore.encode(done) {
                pendingFine.append(Row(bucket: done.start, flags: done.gap ? PerfStore.gapFlag : 0, data: data))
            }
            fine = Bucket(start: fineKey, gap: gap)
        } else if gap { fine?.gap = true }
        if coarse?.start != coarseKey {
            if let done = coarse, let data = PerfStore.encode(done) {
                pendingCoarse.append(Row(bucket: done.start, flags: done.gap ? PerfStore.gapFlag : 0, data: data))
            }
            coarse = Bucket(start: coarseKey, gap: gap)
        } else if gap { coarse?.gap = true }
        for (metric, value) in perfValues(of: sample) {
            let isSelf = metric == .selfCPU || metric == .selfMemory
            guard isSelf ? selfFresh : systemFresh else { continue }
            let weight = isSelf ? selfWeight : systemWeight
            let index = metric.index
            PerfStore.add(&fine!.values[index], value, weight, minimum: metric.peakIsMinimum)
            PerfStore.add(&coarse!.values[index], value, weight, minimum: metric.peakIsMinimum)
        }
        if sample.processesFresh, let snapshot = sample.processes { observeApplications(snapshot) }
        if lastFlush == 0 { lastFlush = t }
        if t - lastFlush >= flushInterval { flushLocked(now: t) }
    }

    private static func add(_ acc: inout Accumulator, _ value: Double, _ weight: Double, minimum: Bool) {
        acc.sum += value * weight
        acc.weight += weight
        acc.peak = acc.has ? (minimum ? min(acc.peak, value) : max(acc.peak, value)) : value
        acc.has = true
    }

    /// 记录哪些应用指标。关闭了 CPU 或内存监控时，对应的应用读数不进入历史。
    func setApplicationMetrics(cpu: Bool, memory: Bool) {
        lock.lock(); defer { lock.unlock() }
        recordsApplicationCPU = cpu
        recordsApplicationMemory = memory
    }
    private var recordsApplicationCPU = true, recordsApplicationMemory = true

    private func observeApplications(_ snapshot: ProcessSnapshot) {
        let t = snapshot.sampledAt
        if let last = lastAppT, t <= last {
            // 与整机历史一致：小幅回调等时间追上来，大幅回调按新的时间重新开始
            if last - t <= Double(PerfStore.clockStepLimit) { return }
            appAccumulators = [:]
            appMinute = 0
            lastAppT = nil
        }
        let gap = lastAppT == nil || t - lastAppT! > 30
        let weight = gap ? 1 : min(60, max(0.01, t - lastAppT!))
        lastAppT = t
        let minute = Int64(t) / 60 * 60
        if minute != appMinute {
            if !appAccumulators.isEmpty { pendingApps.append((appMinute, appAccumulators)) }
            appAccumulators = [:]
            appMinute = minute
        }
        for (key, group) in snapshot.groups {
            var acc = appAccumulators[key] ?? AppAccumulator(name: String(group.name.prefix(256)), path: group.appPath)
            if recordsApplicationCPU, let cpu = group.cpu, cpu.isFinite {
                acc.cpuSum += cpu * weight; acc.cpuWeight += weight; acc.cpuPeak = max(acc.cpuPeak, cpu)
            }
            if recordsApplicationMemory, let memory = group.memory, memory.isFinite {
                acc.memSum += memory * weight; acc.memWeight += weight; acc.memPeak = max(acc.memPeak, memory)
            }
            appAccumulators[key] = acc
        }
    }

    /// 把内存中已完成的桶写入数据库（退出、睡眠前以及清理历史前调用）。
    func flush(includingCurrent: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        if includingCurrent {
            if let done = fine, let data = PerfStore.encode(done) {
                pendingFine.append(Row(bucket: done.start, flags: done.gap ? PerfStore.gapFlag : 0, data: data))
            }
            if let done = coarse, let data = PerfStore.encode(done) {
                pendingCoarse.append(Row(bucket: done.start, flags: done.gap ? PerfStore.gapFlag : 0, data: data))
            }
            if !appAccumulators.isEmpty { pendingApps.append((appMinute, appAccumulators)) }
        }
        flushLocked(now: Date().timeIntervalSince1970)
    }

    private func flushLocked(now: Double) {
        lastFlush = now
        if !pendingFine.isEmpty || !pendingCoarse.isEmpty || !pendingApps.isEmpty || !pendingStorage.isEmpty {
            do {
                try writer.transaction {
                    let insertFine = try writer.prepare("INSERT OR REPLACE INTO perf_10s(bucket,flags,data) VALUES(?,?,?)")
                    for row in pendingFine { try insertFine.bind(1, row.bucket).bind(2, row.flags).bind(3, row.data).run() }
                    let insertCoarse = try writer.prepare("INSERT OR REPLACE INTO perf_1m(bucket,flags,data) VALUES(?,?,?)")
                    for row in pendingCoarse { try insertCoarse.bind(1, row.bucket).bind(2, row.flags).bind(3, row.data).run() }
                    let insertStorage = try writer.prepare("INSERT OR REPLACE INTO storage_1m(minute,data) VALUES(?,?)")
                    for (minute, point) in pendingStorage {
                        try insertStorage.bind(1, minute).bind(2, JSONEncoder().encode(point)).run()
                    }
                    if !pendingApps.isEmpty {
                        let insertName = try writer.prepare("INSERT OR IGNORE INTO app_names(key,name,path,seen) VALUES(?,?,?,?)")
                        let lookup = try writer.prepare("SELECT id FROM app_names WHERE key=?")
                        let touch = try writer.prepare("UPDATE app_names SET seen=?, name=? WHERE id=?")
                        let insertApps = try writer.prepare("INSERT OR REPLACE INTO app_1m(minute,data) VALUES(?,?)")
                        for (minute, apps) in pendingApps {
                            let day = minute / 86_400
                            for (key, acc) in apps {
                                if appIDs[key] == nil {
                                    try insertName.bind(1, key).bind(2, acc.name).bind(3, acc.path).bind(4, day).run()
                                    lookup.bind(1, key)
                                    if try lookup.step() { appIDs[key] = lookup.int64(0) }
                                    lookup.reset()
                                    appSeenDay[key] = day
                                } else if appSeenDay[key] != day, let id = appIDs[key] {
                                    // 每个应用每天只更新一次“最近出现”，用于清理不再出现的名称
                                    try touch.bind(1, day).bind(2, acc.name).bind(3, id).run()
                                    appSeenDay[key] = day
                                }
                            }
                            if let data = encodeApps(apps) { try insertApps.bind(1, minute).bind(2, data).run() }
                        }
                    }
                }
                pendingFine.removeAll(keepingCapacity: true)
                pendingCoarse.removeAll(keepingCapacity: true)
                pendingApps.removeAll(keepingCapacity: true)
                pendingStorage.removeAll(keepingCapacity: true)
            } catch {
                // 数据库短时繁忙：保留待写入的行，下一分钟再试；上限防止长期失败时内存无限增长。
                if pendingFine.count > 720 { pendingFine.removeFirst(pendingFine.count - 720) }
                if pendingCoarse.count > 240 { pendingCoarse.removeFirst(pendingCoarse.count - 240) }
                if pendingApps.count > 30 { pendingApps.removeFirst(pendingApps.count - 30) }
                if pendingStorage.count > 30 {
                    let oldest = pendingStorage.keys.sorted().prefix(pendingStorage.count - 30)
                    for key in oldest { pendingStorage.removeValue(forKey: key) }
                }
            }
        }
        if now - lastMaintenance >= 600 { maintainLocked(now: now) }
    }

    // MARK: 维护

    func maintain(now: Double = Date().timeIntervalSince1970) {
        lock.lock(); defer { lock.unlock() }
        maintainLocked(now: now)
    }

    private func allocatedBytes() -> Int64 {
        var total: Int64 = 0
        for suffix in ["", "-wal", "-shm"] {
            if let size = (try? FileManager.default.attributesOfItem(atPath: path + suffix))?[.size] as? NSNumber { total += size.int64Value }
        }
        return total
    }

    /// 保留期与容量上限各自生效，先到者为准。
    private func maintainLocked(now: Double) {
        lastMaintenance = now
        let cutoff = now - Double(retentionDays) * 86_400
        do {
            try writer.transaction {
                try writer.prepare("DELETE FROM perf_10s WHERE bucket<?").bind(1, Int64(now - PerfStore.fineRetention)).run()
                try writer.prepare("DELETE FROM perf_1m WHERE bucket<?").bind(1, Int64(cutoff)).run()
                try writer.prepare("DELETE FROM app_1m WHERE minute<?").bind(1, Int64(cutoff)).run()
                try writer.prepare("DELETE FROM storage_1m WHERE minute<?").bind(1, Int64(cutoff)).run()
                try writer.prepare("DELETE FROM events WHERE ts<?").bind(1, cutoff).run()
                try writer.prepare("DELETE FROM alert_state WHERE key LIKE 'directory_growth:%' AND last_event<?").bind(1, cutoff).run()
                try writer.prepare("DELETE FROM alert_state WHERE key LIKE 'application_%' AND last_event<?").bind(1, cutoff).run()
                try writer.prepare("DELETE FROM app_names WHERE seen<?").bind(1, Int64(cutoff) / 86_400 - 1).run()
            }
            if writer.changes > 0 {
                appIDs.removeAll(keepingCapacity: true); appSeenDay.removeAll(keepingCapacity: true)
                loadAppIDs()
            }
        } catch {}
        try? writer.exec("PRAGMA wal_checkpoint(PASSIVE)")
        var rounds = 0
        while allocatedBytes() > maxBytes && rounds < 16 {
            rounds += 1
            // 先回收空页和 WAL；仍超限时再删除最旧的四分之一记录。
            if rounds > 1 {
                let total = (writer.scalarInt("SELECT count(*) FROM perf_1m") ?? 0) + (writer.scalarInt("SELECT count(*) FROM app_1m") ?? 0)
                    + (writer.scalarInt("SELECT count(*) FROM perf_10s") ?? 0) + (writer.scalarInt("SELECT count(*) FROM events") ?? 0)
                    + (writer.scalarInt("SELECT count(*) FROM storage_1m") ?? 0)
                if total == 0 { break }
                for (table, column) in [("perf_1m", "bucket"), ("app_1m", "minute"), ("storage_1m", "minute"), ("perf_10s", "bucket"), ("events", "id")] {
                    try? writer.exec("DELETE FROM \(table) WHERE \(column) IN (SELECT \(column) FROM \(table) ORDER BY \(column) LIMIT (SELECT max(1, count(*)/4) FROM \(table)))")
                }
            }
            try? writer.exec("VACUUM")
            try? writer.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }

    func storageInfo() -> PerfStorageInfo {
        lock.lock(); defer { lock.unlock() }
        let earliest = writer.scalarInt("SELECT min(bucket) FROM perf_1m"), latest = writer.scalarInt("SELECT max(bucket) FROM perf_1m")
        return PerfStorageInfo(bytes: allocatedBytes(), limitBytes: maxBytes, retentionDays: retentionDays,
                               earliest: earliest.map(Double.init), latest: latest.map { Double($0 + PerfStore.coarseSeconds) })
    }

    /// 清除性能历史；`keepingDays` 大于 0 时保留最近若干天。事件与告警状态一并处理。
    func clear(keepingDays: Int = 0, includingEvents: Bool = true) throws {
        lock.lock(); defer { lock.unlock() }
        let cutoff = keepingDays > 0 ? Date().timeIntervalSince1970 - Double(keepingDays) * 86_400 : Double.greatestFiniteMagnitude
        if keepingDays <= 0 {
            fine = nil; coarse = nil; appAccumulators = [:]
            lastSampleT = nil; lastSystemT = nil; lastSelfT = nil; lastAppT = nil
        }
        pendingFine.removeAll { Double($0.bucket) < cutoff }
        pendingCoarse.removeAll { Double($0.bucket) < cutoff }
        pendingApps.removeAll { Double($0.minute) < cutoff }
        pendingStorage = pendingStorage.filter { Double($0.key) >= cutoff }
        try writer.transaction {
            if keepingDays > 0 {
                try writer.prepare("DELETE FROM perf_10s WHERE bucket<?").bind(1, Int64(cutoff)).run()
                try writer.prepare("DELETE FROM perf_1m WHERE bucket<?").bind(1, Int64(cutoff)).run()
                try writer.prepare("DELETE FROM app_1m WHERE minute<?").bind(1, Int64(cutoff)).run()
                try writer.prepare("DELETE FROM storage_1m WHERE minute<?").bind(1, Int64(cutoff)).run()
                if includingEvents { try writer.prepare("DELETE FROM events WHERE ts<?").bind(1, cutoff).run() }
            } else {
                try writer.exec("DELETE FROM perf_10s; DELETE FROM perf_1m; DELETE FROM app_1m; DELETE FROM storage_1m; DELETE FROM app_names;")
                if includingEvents { try writer.exec("DELETE FROM events; DELETE FROM alert_state;") }
            }
        }
        if keepingDays <= 0 { appIDs.removeAll(); appSeenDay.removeAll() }
        try? writer.exec("VACUUM")
        try? writer.exec("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    // MARK: 查询

    /// 复用性能历史的批量提交与清理策略，不额外每十秒触发一次数据库写入。
    func recordStorage(_ point: SelfStorageHistoryPoint) {
        guard point.time.isFinite, point.time > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        pendingStorage[Int64(point.time) / 60 * 60] = point
        if point.time - lastFlush >= flushInterval { flushLocked(now: point.time) }
    }

    /// 优先取时段起点之前最近的记录；历史不足时返回最早可比记录，由界面说明实际跨度。
    func storageBaseline(seconds: Double, now: Double) -> SelfStorageHistoryPoint? {
        lock.lock(); defer { lock.unlock() }
        let target = now - max(60, seconds)
        let cutoff = now - Double(retentionDays) * 86_400
        var candidates = pendingStorage.values.filter { $0.time >= cutoff && $0.time < now - 1 }
        let query = "SELECT data FROM storage_1m WHERE minute>=? AND minute<=? ORDER BY minute DESC LIMIT 2"
        if let statement = try? writer.prepare(query) {
            statement.bind(1, Int64(cutoff)).bind(2, Int64(target) / 60 * 60)
            while (try? statement.step()) == true {
                if let point = try? JSONDecoder().decode(SelfStorageHistoryPoint.self, from: statement.blob(0)), point.time <= target {
                    candidates.append(point)
                }
            }
        }
        if let statement = try? writer.prepare("SELECT data FROM storage_1m WHERE minute>=? AND minute<? ORDER BY minute LIMIT 1") {
            statement.bind(1, Int64(cutoff)).bind(2, Int64(now) / 60 * 60)
            if (try? statement.step()) == true, let point = try? JSONDecoder().decode(SelfStorageHistoryPoint.self, from: statement.blob(0)), point.time < now - 1 {
                candidates.append(point)
            }
        }
        return candidates.filter { $0.time <= target }.max { $0.time < $1.time }
            ?? candidates.min { $0.time < $1.time }
    }

    private func rows(table: String, column: String, from: Int64) -> [Row] {
        readLock.lock(); defer { readLock.unlock() }
        guard let statement = try? reader.prepare("SELECT \(column),flags,data FROM \(table) WHERE \(column)>=? ORDER BY \(column)") else { return [] }
        statement.bind(1, from)
        var out: [Row] = []
        while (try? statement.step()) == true {
            out.append(Row(bucket: statement.int64(0), flags: statement.int64(1), data: statement.blob(2)))
        }
        return out
    }

    /// 所选时段的整机历史，合并成不超过 maxPoints 个点；采集间断处不连接。
    func history(seconds: Double, maxPoints: Int = 720, now: Double = Date().timeIntervalSince1970) -> [PerfPoint] {
        return SelfDiagnostics.shared.measure("性能历史查询") {
            let span = min(Double(retentionDays) * 86_400, max(60, seconds))
            let useFine = span <= PerfStore.fineRange
            let base = useFine ? PerfStore.fineSeconds : PerfStore.coarseSeconds
            let from = Int64(now - span) / base * base
            var merged: [Int64: Row] = [:]
            for row in rows(table: useFine ? "perf_10s" : "perf_1m", column: "bucket", from: from) { merged[row.bucket] = row }
            lock.lock()
            for row in (useFine ? pendingFine : pendingCoarse) where row.bucket >= from { merged[row.bucket] = row }
            if let current = useFine ? fine : coarse, current.start >= from, let data = PerfStore.encode(current) {
                merged[current.start] = Row(bucket: current.start, flags: current.gap ? PerfStore.gapFlag : 0, data: data)
            }
            lock.unlock()
            let ordered = merged.values.sorted { $0.bucket < $1.bucket }
            let points = max(2, min(5000, maxPoints))
            let width = max(base, Int64((span / Double(points) / Double(base)).rounded(.up)) * base)
            var out: [PerfPoint] = []
            out.reserveCapacity(min(ordered.count, points + 8))
            let empty = [Float](repeating: .nan, count: PerfMetric.count)
            var sums = [Double](repeating: 0, count: PerfMetric.count), counts = [Int](repeating: 0, count: PerfMetric.count)
            var peaks = empty
            var groupKey: Int64 = .min, groupFirst: Int64 = 0, groupLast: Int64 = 0, groupGap = false, open = false
            var previousBucket: Int64?
            var avg = empty, peak = empty
            func close() {
                guard open else { return }
                var a = empty
                for i in 0..<PerfMetric.count where counts[i] > 0 { a[i] = Float(sums[i] / Double(counts[i])) }
                out.append(PerfPoint(t: Double(groupLast + base), firstT: Double(groupFirst), gap: groupGap, avg: a, peak: peaks))
                open = false
            }
            for row in ordered {
                avg = empty; peak = empty
                guard PerfStore.decode(row.data, avg: &avg, peak: &peak) else { continue }
                let discontinuous = previousBucket.map { row.bucket - $0 > base } ?? true
                let rowGap = discontinuous || row.flags & PerfStore.gapFlag != 0
                let key = row.bucket / width
                if !open || key != groupKey || rowGap {
                    close()
                    groupKey = key; groupFirst = row.bucket; groupGap = rowGap; open = true
                    sums = [Double](repeating: 0, count: PerfMetric.count); counts = [Int](repeating: 0, count: PerfMetric.count)
                    peaks = empty
                }
                groupLast = row.bucket
                for metric in PerfMetric.allCases {
                    let i = metric.index
                    if !avg[i].isNaN { sums[i] += Double(avg[i]); counts[i] += 1 }
                    if !peak[i].isNaN { peaks[i] = peaks[i].isNaN ? peak[i] : (metric.peakIsMinimum ? min(peaks[i], peak[i]) : max(peaks[i], peak[i])) }
                }
                previousBucket = row.bucket
            }
            close()
            return out
        }
    }

    /// 单个应用的 CPU / 内存历史（1 分钟精度）。
    func applicationHistory(appKey: String, seconds: Double, maxPoints: Int = 360, now: Double = Date().timeIntervalSince1970) -> [AppHistoryPoint] {
        let span = min(Double(retentionDays) * 86_400, max(60, seconds))
        let from = Int64(now - span) / 60 * 60
        lock.lock()
        let id = appIDs[appKey]
        var live: [(Int64, AppAccumulator)] = pendingApps.compactMap { entry in entry.apps[appKey].map { (entry.minute, $0) } }
        if let acc = appAccumulators[appKey] { live.append((appMinute, acc)) }
        lock.unlock()
        var samples: [Int64: ApplicationValues] = [:]
        if let id = id {
            samples = persistedApplicationHistory(id: id, from: from)
        }
        for (minute, acc) in live where minute >= from {
            samples[minute] = (acc.cpuWeight > 0 ? acc.cpuSum / acc.cpuWeight : nil, acc.cpuPeak >= 0 ? acc.cpuPeak : nil,
                               acc.memWeight > 0 ? acc.memSum / acc.memWeight : nil, acc.memPeak >= 0 ? acc.memPeak : nil)
        }
        let points = max(2, min(5000, maxPoints))
        let width = max(60, Int64((span / Double(points) / 60).rounded(.up)) * 60)
        var out: [AppHistoryPoint] = []
        var previous: Int64?
        var cpuSum = 0.0, cpuN = 0, memSum = 0.0, memN = 0
        for minute in samples.keys.sorted() {
            let value = samples[minute]!
            let gap = previous.map { minute - $0 > 60 } ?? true
            if let last = out.last, !gap, Int64(last.firstT) / width == minute / width {
                var merged = last
                merged.t = Double(minute + 60)
                if let cpu = value.cpu { cpuSum += cpu; cpuN += 1; merged.cpu = cpuSum / Double(cpuN) }
                if let memory = value.memory { memSum += memory; memN += 1; merged.memory = memSum / Double(memN) }
                merged.cpuPeak = [merged.cpuPeak, value.cpuPeak].compactMap { $0 }.max()
                merged.memoryPeak = [merged.memoryPeak, value.memoryPeak].compactMap { $0 }.max()
                out[out.count - 1] = merged
            } else {
                cpuSum = value.cpu ?? 0; cpuN = value.cpu == nil ? 0 : 1
                memSum = value.memory ?? 0; memN = value.memory == nil ? 0 : 1
                out.append(AppHistoryPoint(t: Double(minute + 60), firstT: Double(minute), gap: gap, cpu: value.cpu,
                                           cpuPeak: value.cpuPeak, memory: value.memory, memoryPeak: value.memoryPeak))
            }
            previous = minute
        }
        return out
    }

    private func persistedApplicationHistory(id: Int64, from: Int64) -> [Int64: ApplicationValues] {
        readLock.lock(); defer { readLock.unlock() }
        let version = reader.scalarInt("PRAGMA data_version")
        if version == nil || version != applicationCacheVersion {
            applicationCache.removeAll(keepingCapacity: true)
            applicationCacheVersion = version
        }
        applicationCacheUse &+= 1
        if var cached = applicationCache[id], cached.from <= from {
            cached.used = applicationCacheUse
            applicationCache[id] = cached
            return cached.values.filter { $0.key >= from }
        }
        var values: [Int64: ApplicationValues] = [:]
        guard let statement = try? reader.prepare("SELECT minute,data FROM app_1m WHERE minute>=? ORDER BY minute") else { return values }
        statement.bind(1, from)
        do {
            while try statement.step() {
                if let value = PerfStore.decodeApp(statement.blob(1), id: id) { values[statement.int64(0)] = value }
            }
        } catch { return values }
        // SQLite 的 data_version 同时覆盖本进程的写连接、迁移和外部写入。查询期间有提交时不缓存本次结果。
        guard let version, reader.scalarInt("PRAGMA data_version") == version,
              values.count <= Self.applicationCacheRowLimit else { return values }
        applicationCache[id] = CachedApplicationHistory(from: from, values: values, used: applicationCacheUse)
        while applicationCache.count > Self.applicationCacheAppLimit ||
                applicationCache.values.reduce(0, { $0 + $1.values.count }) > Self.applicationCacheRowLimit {
            guard let oldest = applicationCache.min(by: { $0.value.used < $1.value.used })?.key else { break }
            applicationCache.removeValue(forKey: oldest)
        }
        return values
    }

    // MARK: 事件与告警状态

    /// 按分钟遍历周期内全部应用，每个压缩行只解码一次，也包含尚未落盘的应用。
    /// 回调在读取队列中执行，不应再次访问存储。
    func forEachApplicationHistory(seconds: Double, now: Double, appKey: String? = nil,
                                   consume: (String, String, AppHistoryPoint) -> Void) {
        lock.lock()
        let span = min(Double(retentionDays) * 86_400, max(60, seconds))
        var live: [Int64: [String: AppAccumulator]] = [:]
        for entry in pendingApps { live[entry.minute] = entry.apps }
        if !appAccumulators.isEmpty { live[appMinute] = appAccumulators }
        lock.unlock()
        let from = Int64(now - span) / 60 * 60, to = Int64(now) / 60 * 60
        readLock.lock()
        var names: [Int64: (key: String, name: String)] = [:]
        if let statement = try? reader.prepare("SELECT id,key,name FROM app_names") {
            while (try? statement.step()) == true {
                guard let key = statement.text(1), appKey == nil || appKey == key else { continue }
                names[statement.int64(0)] = (key, statement.text(2) ?? key)
            }
        }
        if let statement = try? reader.prepare("SELECT minute,data FROM app_1m WHERE minute>=? AND minute<=? ORDER BY minute") {
            statement.bind(1, from).bind(2, to)
            while (try? statement.step()) == true {
                let minute = statement.int64(0)
                for entry in Self.decodeApps(statement.blob(1)) {
                    guard let app = names[entry.id] else { continue }
                    if live[minute]?[app.key] != nil { continue }
                    consume(app.key, app.name, AppHistoryPoint(t: Double(minute + 60), firstT: Double(minute), gap: false,
                        cpu: entry.cpu, cpuPeak: entry.cpuPeak, memory: entry.memory, memoryPeak: entry.memoryPeak))
                }
            }
        }
        readLock.unlock()
        for minute in live.keys.sorted() where minute >= from && minute <= to {
            for (key, acc) in live[minute]! where appKey == nil || appKey == key {
                consume(key, acc.name, AppHistoryPoint(t: Double(minute + 60), firstT: Double(minute), gap: false,
                    cpu: acc.cpuWeight > 0 ? acc.cpuSum / acc.cpuWeight : nil, cpuPeak: acc.cpuPeak >= 0 ? acc.cpuPeak : nil,
                    memory: acc.memWeight > 0 ? acc.memSum / acc.memWeight : nil, memoryPeak: acc.memPeak >= 0 ? acc.memPeak : nil))
            }
        }
    }

    private static func decodeProcesses(_ text: String?) -> [[String: Any]] {
        guard let data = text?.data(using: .utf8),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return rows
    }

    /// 读连接的版本也会感知外部写入与现有事件峰值更新，未变化时界面可跳过事件解码。
    func eventsDataVersion() -> Int64? {
        readLock.lock(); defer { readLock.unlock() }
        return reader.scalarInt("PRAGMA data_version")
    }

    func events(seconds: Double, limit: Int = 1000, now: Double = Date().timeIntervalSince1970, appKey: String? = nil) -> [PerfEvent] {
        readLock.lock(); defer { readLock.unlock() }
        let span = min(Double(retentionDays) * 86_400, max(60, seconds))
        let applicationFilter = appKey == nil ? "" : " AND app_key=?"
        guard let statement = try? reader.prepare(
            "SELECT id,ts,kind,title,message,value,threshold,processes,path,app_key FROM events WHERE ts>=? AND ts<=?\(applicationFilter) ORDER BY ts DESC,id DESC LIMIT ?") else { return [] }
        statement.bind(1, now - span).bind(2, now)
        if let appKey { statement.bind(3, appKey) }
        statement.bind(appKey == nil ? 3 : 4, max(1, min(1000, limit)))
        var out: [PerfEvent] = []
        while (try? statement.step()) == true {
            out.append(PerfEvent(id: statement.int64(0), ts: statement.double(1), kind: statement.text(2) ?? "",
                                 title: statement.text(3) ?? "", message: statement.text(4) ?? "",
                                 value: statement.optionalDouble(5), threshold: statement.optionalDouble(6),
                                 processes: PerfStore.decodeProcesses(statement.text(7)), path: statement.text(8), appKey: statement.text(9)))
        }
        return out
    }

    struct AlertState { var active: Bool; var lastEvent: Double }

    func alertState(_ key: String) -> AlertState? {
        lock.lock(); defer { lock.unlock() }
        guard let statement = try? writer.prepare("SELECT active,last_event FROM alert_state WHERE key=?") else { return nil }
        statement.bind(1, key)
        guard (try? statement.step()) == true else { return nil }
        return AlertState(active: statement.int64(0) != 0, lastEvent: statement.double(1))
    }

    func alertStates(prefix: String) -> [String: AlertState] {
        lock.lock(); defer { lock.unlock() }
        guard let statement = try? writer.prepare("SELECT key,active,last_event FROM alert_state WHERE key LIKE ?") else { return [:] }
        statement.bind(1, prefix + "%")
        var out: [String: AlertState] = [:]
        while (try? statement.step()) == true {
            if let key = statement.text(0) { out[key] = AlertState(active: statement.int64(1) != 0, lastEvent: statement.double(2)) }
        }
        return out
    }

    func deactivateAlert(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        try? writer.prepare("UPDATE alert_state SET active=0 WHERE key=? AND active<>0").bind(1, key).run()
    }

    func deactivateAlerts(matching pattern: String) {
        lock.lock(); defer { lock.unlock() }
        try? writer.prepare("UPDATE alert_state SET active=0 WHERE active<>0 AND key LIKE ?").bind(1, pattern).run()
    }

    func latestEvent(kind: String, appKey: String?) -> (id: Int64, value: Double?)? {
        lock.lock(); defer { lock.unlock() }
        let sql = appKey == nil ? "SELECT id,value FROM events WHERE kind=? ORDER BY id DESC LIMIT 1"
            : "SELECT id,value FROM events WHERE kind=? AND app_key=? ORDER BY id DESC LIMIT 1"
        guard let statement = try? writer.prepare(sql) else { return nil }
        statement.bind(1, kind)
        if let appKey = appKey { statement.bind(2, appKey) }
        guard (try? statement.step()) == true else { return nil }
        return (statement.int64(0), statement.optionalDouble(1))
    }

    func updateEvent(id: Int64, ts: Double, value: Double, message: String, processes: [[String: Any]]) {
        lock.lock(); defer { lock.unlock() }
        try? writer.prepare("UPDATE events SET ts=?,value=?,message=?,processes=? WHERE id=?")
            .bind(1, ts).bind(2, value).bind(3, message).bind(4, PerfStore.encodeProcesses(processes)).bind(5, id).run()
    }

    private static func encodeProcesses(_ processes: [[String: Any]]) -> String {
        (try? JSONSerialization.data(withJSONObject: processes)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    /// 事件与告警状态在同一事务内写入；冷却期内或已有活动事件时返回 nil。
    func recordEvent(key: String, ts: Double, now: Double, cooldown: Double, kind: String, title: String, message: String,
                     value: Double?, threshold: Double?, processes: [[String: Any]], path: String?, appKey: String?,
                     active: Bool) -> PerfEvent? {
        lock.lock(); defer { lock.unlock() }
        var event: PerfEvent?
        try? writer.transaction {
            let state = try writer.prepare("SELECT active,last_event FROM alert_state WHERE key=?")
            state.bind(1, key)
            if try state.step(), state.int64(0) != 0 || now - state.double(1) < cooldown { return }
            try writer.prepare("INSERT INTO events(ts,kind,title,message,value,threshold,processes,path,app_key) VALUES(?,?,?,?,?,?,?,?,?)")
                .bind(1, ts).bind(2, kind).bind(3, title).bind(4, message).bind(5, value).bind(6, threshold)
                .bind(7, PerfStore.encodeProcesses(processes)).bind(8, path).bind(9, appKey).run()
            let id = writer.lastInsertRowID
            try writer.prepare("INSERT OR REPLACE INTO alert_state(key,active,last_event) VALUES(?,?,?)")
                .bind(1, key).bind(2, active ? 1 : 0).bind(3, now).run()
            event = PerfEvent(id: id, ts: ts, kind: kind, title: title, message: message, value: value, threshold: threshold,
                              processes: processes, path: path, appKey: appKey)
        }
        return event
    }

    func close() {
        flush(includingCurrent: true)
        lock.lock()
        try? writer.exec("PRAGMA wal_checkpoint(PASSIVE)")
        lock.unlock()
    }
}
