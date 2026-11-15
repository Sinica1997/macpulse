// 旧版性能数据的迁移：samples / application_samples 两张旧表与 resource-history.json 并入新的紧凑结构。
// 旧结构按旧版 Python 记录器的建表语句和落盘格式在临时目录里重建（每 10 秒一行，读数拆成 sums / weights / peaks 三段 JSON）；
// 自身占用历史的格式取自旧版界面保存的 resource-history.json。时间都取“现在”附近，迁移按真实时间决定哪些数据还保留 10 秒精度。

import Foundation

/// 旧版记录器的表结构。events 表是更早的样子（还没有 app_key 列），打开数据库时应自动补上。
private let legacySchema = """
    CREATE TABLE samples (
        bucket INTEGER PRIMARY KEY, first REAL NOT NULL, last REAL NOT NULL,
        payload TEXT NOT NULL, sums TEXT NOT NULL, weights TEXT NOT NULL,
        peaks TEXT NOT NULL, count INTEGER NOT NULL);
    CREATE INDEX sample_time ON samples(last);
    CREATE TABLE events (
        id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL,
        kind TEXT NOT NULL, title TEXT NOT NULL, message TEXT NOT NULL,
        value REAL, threshold REAL, processes TEXT NOT NULL, path TEXT);
    CREATE INDEX event_time ON events(ts);
    CREATE TABLE alert_state (
        key TEXT PRIMARY KEY, active INTEGER NOT NULL DEFAULT 0,
        last_event REAL NOT NULL DEFAULT 0);
    CREATE TABLE application_samples (
        app_key TEXT NOT NULL, bucket INTEGER NOT NULL,
        first REAL NOT NULL, last REAL NOT NULL, name TEXT NOT NULL, app_path TEXT,
        cpu_sum REAL NOT NULL, cpu_weight REAL NOT NULL, cpu_peak REAL,
        mem_sum REAL NOT NULL, mem_weight REAL NOT NULL, mem_peak REAL,
        PRIMARY KEY(app_key,bucket));
    CREATE INDEX application_sample_time ON application_samples(last);
    """

private func jsonText(_ object: Any) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
}

/// 用旧版的方式往数据库里写数据。
private final class LegacyDatabase {
    let db: SQLiteDatabase

    init(_ directory: URL, schema: String = legacySchema) throws {
        db = try SQLiteDatabase(path: directory.appendingPathComponent("performance.db").path)
        try db.exec("PRAGMA journal_mode=WAL")
        try db.exec(schema)
    }

    /// 一个 10 秒的时间桶：readings 是“读数路径 → (均值, 峰值)”，按旧记录器的方式拆成加权和、权重与峰值。
    /// padding 模拟旧结构里随每一行保存的整份样本（进程名、卷列表等），它们是旧数据库体积的主要来源。
    func addSample(_ bucket: Double, _ readings: [String: (average: Double, peak: Double)], weight: Double = 3, gap: Bool = false,
                   padding: String = "") throws {
        var sums: [String: Double] = [:], weights: [String: Double] = [:], peaks: [String: Double] = [:]
        for (path, value) in readings {
            sums[path] = value.average * weight
            weights[path] = weight
            peaks[path] = value.peak
        }
        // 与 Python 的 json.dumps 一样，冒号后面带一个空格
        let payload = "{\"t\": \(bucket + 8), \"cpu\": {\"total\": 0}, \"info\": \"\(padding)\", \"gap\": \(gap)}"
        try db.prepare("INSERT INTO samples(bucket,first,last,payload,sums,weights,peaks,count) VALUES(?,?,?,?,?,?,?,?)")
            .bind(1, Int64(bucket)).bind(2, bucket).bind(3, bucket + 8).bind(4, payload)
            .bind(5, try jsonText(sums)).bind(6, try jsonText(weights)).bind(7, try jsonText(peaks)).bind(8, 3).run()
    }

    /// 一个应用在一个 10 秒时间桶里的读数；cpu 为 nil 表示这段时间没有 CPU 读数。
    func addApplication(_ bucket: Double, key: String, name: String, path: String?, cpu: Double?, cpuPeak: Double?,
                        memory: Double, memoryPeak: Double, weight: Double = 3) throws {
        try db.prepare("""
            INSERT INTO application_samples(app_key,bucket,first,last,name,app_path,cpu_sum,cpu_weight,cpu_peak,mem_sum,mem_weight,mem_peak)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
            """)
            .bind(1, key).bind(2, Int64(bucket)).bind(3, bucket).bind(4, bucket + 8).bind(5, name).bind(6, path)
            .bind(7, (cpu ?? 0) * weight).bind(8, cpu == nil ? 0 : weight).bind(9, cpuPeak)
            .bind(10, memory * weight).bind(11, weight).bind(12, memoryPeak).run()
    }

    func addEvent(_ ts: Double, kind: String, title: String, value: Double, threshold: Double, processes: String, path: String?) throws {
        try db.prepare("INSERT INTO events(ts,kind,title,message,value,threshold,processes,path) VALUES(?,?,?,?,?,?,?,?)")
            .bind(1, ts).bind(2, kind).bind(3, title).bind(4, title + "：旧版记录").bind(5, value).bind(6, threshold)
            .bind(7, processes).bind(8, path).run()
    }
}

/// 旧版界面保存的自身占用历史：每 10 秒一条。cpu 为 nil 时这个键不出现（与 JSONEncoder 的输出一致）。
private func writeUsageHistory(_ url: URL, _ records: [(t: Double, cpu: Double?, mem: Double, cpuPeak: Double?, memPeak: Double)]) throws {
    let rows: [[String: Any]] = records.map { record in
        var row: [String: Any] = ["t": record.t, "mem": record.mem, "memPeak": record.memPeak, "gap": false, "weight": 10,
                                  "cpuWeight": record.cpu == nil ? 0 : 10]
        if let cpu = record.cpu { row["cpu"] = cpu }
        if let peak = record.cpuPeak { row["cpuPeak"] = peak }
        return row
    }
    try JSONSerialization.data(withJSONObject: rows).write(to: url)
}

private func point(_ points: [PerfPoint], at start: Double) -> PerfPoint? { points.first { $0.firstT == start } }

/// 迁移失败时会用 NSLog 记一行。那是预期中的失败，不让它混进测试的输出里。
private func withoutStandardError(_ body: () -> Void) {
    fflush(stderr)
    let saved = dup(STDERR_FILENO), null = open("/dev/null", O_WRONLY)
    guard saved >= 0, null >= 0 else { body(); return }
    dup2(null, STDERR_FILENO)
    close(null)
    body()
    fflush(stderr)
    dup2(saved, STDERR_FILENO)
    close(saved)
}

private let editor = "/Applications/Editor.app"

func runPerfMigrationTests() {
    test("PerfMigration：旧版的整机历史、应用历史与事件迁入新结构，旧表与 JSON 被删除，再次运行是空操作") {
        try withTemporaryDirectory { directory in
            let now = floor(Date().timeIntervalSince1970 / 60) * 60
            let base = now - 1800                       // 半小时前的整分钟：还在 10 秒精度的保留范围内
            let old = now - 6 * 3600                    // 6 小时前：只保留 1 分钟精度
            let usageURL = directory.appendingPathComponent("resource-history.json")
            do {
                let legacy = try LegacyDatabase(directory)
                try legacy.addSample(base, [
                    "cpu.total": (40, 55), "cpu.user": (25, 30), "cpu.system": (15, 25), "cpu.cores.0": (33, 44),
                    "mem.used": (8e9, 8.5e9), "mem.pressure": (1, 2), "net.rx": (1000, 4000), "net.tx": (500, 900),
                    "disk.read": (2e6, 5e6), "disk.write": (1e6, 3e6), "disk.free": (300e9, 300e9), "gpu.0.util": (12, 30),
                    "sensors.cpu": (60, 71), "sensors.ssd": (40, 41),
                    "sensors.temperatures.0.celsius": (65, 78), "sensors.temperatures.1.celsius": (50, 52),
                    "sensors.fans.0.rpm": (1200, 1500), "sensors.fans.1.rpm": (1300, 1400), "sensors.fans.0.max_rpm": (6000, 6000),
                    "battery.percentage": (80, 81),
                ])
                try legacy.addSample(base + 10, ["cpu.total": (60, 90), "mem.used": (9e9, 9e9)])
                try legacy.addSample(base + 20, ["cpu.total": (20, 25)])
                try legacy.addSample(base + 120, ["cpu.total": (70, 70)], gap: true)     // 中间停了一分多钟
                try legacy.addSample(old, ["cpu.total": (11, 22)])

                try legacy.addApplication(base, key: editor, name: "Editor", path: editor, cpu: 10, cpuPeak: 12, memory: 1e9, memoryPeak: 1.1e9)
                try legacy.addApplication(base + 10, key: editor, name: "Editor", path: editor, cpu: 30, cpuPeak: 45, memory: 1.2e9, memoryPeak: 1.3e9)
                try legacy.addApplication(base + 120, key: editor, name: "Editor", path: editor, cpu: 50, cpuPeak: 50, memory: 2e9, memoryPeak: 2e9)
                try legacy.addApplication(old, key: editor, name: "Editor", path: editor, cpu: 5, cpuPeak: 6, memory: 5e8, memoryPeak: 5e8)
                try legacy.addApplication(base, key: "process:python3", name: "python3", path: nil, cpu: nil, cpuPeak: nil,
                                          memory: 5e7, memoryPeak: 6e7)

                try legacy.addEvent(base + 5, kind: "cpu", title: "CPU 持续高负载", value: 95, threshold: 90,
                                    processes: "[{\"pid\": 7, \"name\": \"busy\", \"cpu\": 88.5}]", path: nil)
                try legacy.addEvent(base + 30, kind: "directory_growth", title: "目录增长过快", value: 5, threshold: 2,
                                    processes: "[]", path: "/Users/u/Downloads")
                try legacy.db.exec("INSERT INTO alert_state(key,active,last_event) VALUES('cpu',1,\(base + 5))")
                legacy.db.close()
            }
            try writeUsageHistory(usageURL, [
                (old - 600, 0.5, 4e7, 0.5, 4e7),        // 比最早的整机样本还早
                (base, 1.5, 5e7, 3, 6e7),
                (base + 10, nil, 5.5e7, nil, 5.5e7),    // 这 10 秒没有 CPU 读数
                (base + 300, 2, 7e7, 2.5, 7.5e7),       // 这 10 秒没有整机样本
            ])

            let store = try PerfStore(directory: directory)
            PerfMigration.runIfNeeded(store: store, usageHistoryURL: usageURL)

            // 10 秒精度：每个旧时间桶一行
            let fine = store.history(seconds: 3600, maxPoints: 720, now: now)
            expectEqual(fine.map(\.firstT), [base, base + 10, base + 20, base + 120, base + 300])
            let first = try require(point(fine, at: base))
            expectClose(first.value(.cpuTotal), 40)
            expectClose(first.peakValue(.cpuTotal), 55)
            expectClose(first.value(.cpuUser), 25)
            expectClose(first.value(.cpuSystem), 15)
            expectClose(first.value(.memUsed), 8e9)
            expectClose(first.peakValue(.memUsed), 8.5e9)
            expectClose(first.value(.memPressure), 2, "内存压力是分级读数，取期间的最高等级")
            expectClose(first.value(.netRx), 1000)
            expectClose(first.peakValue(.netRx), 4000)
            expectClose(first.value(.netTx), 500)
            expectClose(first.value(.diskRead), 2e6)
            expectClose(first.value(.diskWrite), 1e6)
            expectClose(first.value(.diskFree), 300e9)
            expectClose(first.value(.gpuUtil), 12)
            expectClose(first.value(.tempCPU), 60)
            expectClose(first.value(.tempSSD), 40)
            expect(first.value(.tempGPU) == nil, "旧数据里没有的读数不应凭空出现")
            // 最高温度与风扇转速在旧结构里按传感器逐项记录：取其中最高的
            expectClose(first.value(.tempMax), 65)
            expectClose(first.peakValue(.tempMax), 78)
            expectClose(first.value(.fanRPM), 1300)
            expectClose(first.peakValue(.fanRPM), 1500)
            expectClose(first.value(.batteryPercent), 80)
            // 自身占用并入同一个时间桶
            expectClose(first.value(.selfCPU), 1.5)
            expectClose(first.peakValue(.selfCPU), 3)
            expectClose(first.value(.selfMemory), 5e7)
            expectClose(first.peakValue(.selfMemory), 6e7)
            let second = try require(point(fine, at: base + 10))
            expectClose(second.value(.cpuTotal), 60)
            expect(second.value(.selfCPU) == nil)
            expectClose(second.value(.selfMemory), 5.5e7)
            expect(!second.gap && point(fine, at: base + 20)?.gap == false, "相邻的时间桶是连续的")
            let resumed = try require(point(fine, at: base + 120))
            expect(resumed.gap, "旧数据里标出的采集间断要保留")
            expectClose(resumed.value(.cpuTotal), 70)
            let usageOnly = try require(point(fine, at: base + 300))
            expect(usageOnly.value(.cpuTotal) == nil)
            expectClose(usageOnly.value(.selfCPU), 2)
            expectClose(usageOnly.peakValue(.selfMemory), 7.5e7)

            // 1 分钟精度：同一分钟的时间桶合并，均值取平均、峰值取最大；更早的数据只在这里
            let coarse = store.history(seconds: 12 * 3600, maxPoints: 5000, now: now)
            expectEqual(coarse.map(\.firstT), [old - 600, old, base, base + 120, base + 300])
            let minute = try require(point(coarse, at: base))
            expectClose(minute.value(.cpuTotal), 40)                // (40 + 60 + 20) / 3
            expectClose(minute.peakValue(.cpuTotal), 90)
            expectClose(minute.value(.memUsed), 8.5e9)
            expectClose(minute.peakValue(.memUsed), 9e9)
            expectClose(minute.value(.selfMemory), 5.25e7)
            expectClose(minute.peakValue(.selfMemory), 6e7)
            expectClose(point(coarse, at: old)?.value(.cpuTotal), 11)
            expectClose(point(coarse, at: old)?.peakValue(.cpuTotal), 22)
            expectClose(point(coarse, at: old - 600)?.value(.selfMemory), 4e7)

            // 应用历史：每分钟一个点
            let apps = store.applicationHistory(appKey: editor, seconds: 12 * 3600, maxPoints: 5000, now: now)
            expectEqual(apps.map(\.firstT), [old, base, base + 120])
            let app = try require(apps.first { $0.firstT == base })
            expectClose(app.cpu, 20, tolerance: 0.01)               // 两个时间桶权重相同：(10 + 30) / 2
            expectClose(app.cpuPeak, 45, tolerance: 0.01)
            expectClose(app.memory, 1.1e9)
            expectClose(app.memoryPeak, 1.3e9)
            expectClose(apps.last?.cpu, 50, tolerance: 0.01)
            let tool = store.applicationHistory(appKey: "process:python3", seconds: 12 * 3600, maxPoints: 5000, now: now)
            expectEqual(tool.count, 1)
            expect(tool.first?.cpu == nil && tool.first?.cpuPeak == nil, "没有 CPU 读数的应用不应显示成 0%")
            expectClose(tool.first?.memory, 5e7)
            expectClose(tool.first?.memoryPeak, 6e7)

            // 事件与告警状态原样保留
            let events = store.events(seconds: 86_400, now: now)
            expectEqual(events.map(\.kind), ["directory_growth", "cpu"])
            let cpu = try require(events.last)
            expectEqual(cpu.title, "CPU 持续高负载")
            expectEqual(cpu.ts, base + 5)
            expectEqual(cpu.value, 95)
            expectEqual(cpu.threshold, 90)
            expectEqual(cpu.processes.first?["name"] as? String, "busy")
            expect(cpu.appKey == nil)
            expectEqual(events.first?.path, "/Users/u/Downloads")
            expectEqual(store.alertState("cpu")?.active, true)
            expectEqual(store.alertState("cpu")?.lastEvent, base + 5)

            // 旧表、旧索引与 JSON 都已删除；10 秒精度的表里没有超过保留期的数据
            let inspector = try SQLiteDatabase(path: store.path, readOnly: true)
            expect(!inspector.tableExists("samples") && !inspector.tableExists("application_samples"))
            expectEqual(inspector.scalarInt("SELECT count(*) FROM sqlite_master WHERE name IN ('sample_time','application_sample_time')"), 0)
            expect(inspector.columns(of: "events").contains("app_key"))
            expect(!FileManager.default.fileExists(atPath: usageURL.path))
            expectEqual(inspector.scalarInt("SELECT count(*) FROM perf_10s WHERE bucket<\(Int64(now - PerfStore.fineRetention))"), 0)
            expectEqual(inspector.scalarInt("SELECT count(*) FROM perf_10s"), 5)
            expectEqual(inspector.scalarInt("SELECT count(*) FROM perf_1m"), 5)
            expectEqual(inspector.scalarInt("SELECT count(*) FROM app_names"), 2)

            // 再次运行：没有可迁移的东西，数据库不应有任何改动
            let version = inspector.scalarInt("PRAGMA data_version")
            PerfMigration.runIfNeeded(store: store, usageHistoryURL: usageURL)
            expectEqual(inspector.scalarInt("PRAGMA data_version"), version, "第二次运行不应写数据库")
            expectEqual(store.history(seconds: 3600, maxPoints: 720, now: now).count, 5)
            expectEqual(store.applicationHistory(appKey: editor, seconds: 12 * 3600, maxPoints: 5000, now: now).count, 3)
            expectEqual(store.events(seconds: 86_400, now: now).count, 2)
        }
    }

    test("PerfMigration：迁移之后继续记录，新旧数据接在同一段历史里") {
        try withTemporaryDirectory { directory in
            let now = floor(Date().timeIntervalSince1970 / 60) * 60
            let base = now - 1200
            do {
                let legacy = try LegacyDatabase(directory)
                for step in 0..<6 { try legacy.addSample(base + Double(step * 10), ["cpu.total": (30, 35)]) }
                try legacy.addApplication(base, key: editor, name: "Editor", path: editor, cpu: 10, cpuPeak: 12, memory: 1e9, memoryPeak: 1e9)
                legacy.db.close()
            }
            let store = try PerfStore(directory: directory)
            PerfMigration.runIfNeeded(store: store, usageHistoryURL: directory.appendingPathComponent("resource-history.json"))
            // 新版本接着采样：紧跟在旧数据后面的一分钟
            for second in 60..<120 {
                var sample = Sample(t: base + Double(second))
                sample.cpu = CPUSample(total: 50, user: 30, system: 20)
                if second % 10 == 0 {
                    let row = ProcessRow(pid: 100, start: "1:0", name: "Editor", appPath: editor, appName: "Editor", cpu: 40, memory: 2e9)
                    sample.processes = ProcessSnapshot(sampledAt: sample.t, rows: [row], diskSupported: false, netSupported: false,
                                                       gpuSupported: false, netReason: "")
                    sample.processesFresh = true
                }
                store.ingest(sample)
            }
            store.flush(includingCurrent: true)
            let history = store.history(seconds: 3600, maxPoints: 720, now: now)
            expectEqual(history.count, 12)
            expectClose(history.first?.value(.cpuTotal), 30)
            expectClose(history.last?.value(.cpuTotal), 50)
            // 迁移写入的应用名称与之后的记录用的是同一个编号：两分钟都能查到
            let apps = store.applicationHistory(appKey: editor, seconds: 3600, now: now)
            expectEqual(apps.map(\.firstT), [base, base + 60])
            expectClose(apps.first?.cpu, 10, tolerance: 0.01)
            expectClose(apps.last?.cpu, 40, tolerance: 0.01)
            let inspector = try SQLiteDatabase(path: store.path, readOnly: true)
            expectEqual(inspector.scalarInt("SELECT count(*) FROM app_names"), 1, "同一个应用不应登记两次")
        }
    }

    test("PerfMigration：只有 resource-history.json、没有旧表时，自身占用同样并入历史") {
        try withTemporaryDirectory { directory in
            let now = floor(Date().timeIntervalSince1970 / 60) * 60
            let base = now - 900
            let usageURL = directory.appendingPathComponent("resource-history.json")
            try writeUsageHistory(usageURL, [(base, 1, 5e7, 2, 6e7), (base + 10, 3, 7e7, 4, 8e7), (base + 70, nil, 9e7, nil, 9e7)])
            let store = try PerfStore(directory: directory)
            PerfMigration.runIfNeeded(store: store, usageHistoryURL: usageURL)

            let fine = store.history(seconds: 3600, maxPoints: 720, now: now)
            expectEqual(fine.map(\.firstT), [base, base + 10, base + 70])
            expectClose(fine.first?.value(.selfCPU), 1)
            expectClose(fine.first?.peakValue(.selfMemory), 6e7)
            expect(fine.last?.value(.selfCPU) == nil)
            expectClose(fine.last?.value(.selfMemory), 9e7)
            expect(fine.allSatisfy { $0.value(.cpuTotal) == nil })
            let coarse = store.history(seconds: 12 * 3600, maxPoints: 5000, now: now)
            expectEqual(coarse.map(\.firstT), [base, base + 60])
            expectClose(coarse.first?.value(.selfCPU), 2)           // (1 + 3) / 2
            expectClose(coarse.first?.peakValue(.selfMemory), 8e7)
            expect(!FileManager.default.fileExists(atPath: usageURL.path), "并入之后旧文件删除")
        }
    }

    test("PerfMigration：没有旧数据时什么都不做") {
        try withTemporaryDirectory { directory in
            let store = try PerfStore(directory: directory)
            let now = floor(Date().timeIntervalSince1970 / 60) * 60
            for second in 0..<20 {
                var sample = Sample(t: now - 600 + Double(second))
                sample.cpu = CPUSample(total: 25, user: 15, system: 10)
                store.ingest(sample)
            }
            store.flush(includingCurrent: true)
            let inspector = try SQLiteDatabase(path: store.path, readOnly: true)
            let version = inspector.scalarInt("PRAGMA data_version")
            PerfMigration.runIfNeeded(store: store, usageHistoryURL: directory.appendingPathComponent("resource-history.json"))
            expectEqual(inspector.scalarInt("PRAGMA data_version"), version, "新安装的数据库不应被改动")
            expectClose(store.history(seconds: 3600, now: now).first?.value(.cpuTotal), 25)
        }
    }

    test("PerfMigration：新结构里已有的时间段不被旧数据覆盖") {
        try withTemporaryDirectory { directory in
            let now = floor(Date().timeIntervalSince1970 / 60) * 60
            let base = now - 1200
            do {
                let legacy = try LegacyDatabase(directory)
                try legacy.addSample(base - 60, ["cpu.total": (15, 18)])
                try legacy.addSample(base, ["cpu.total": (20, 25)])
                legacy.db.close()
            }
            let store = try PerfStore(directory: directory)
            // 迁移在启动几秒后才开始：这时新版本可能已经为同一段时间落过盘
            for second in 0..<10 {
                var sample = Sample(t: base + Double(second))
                sample.cpu = CPUSample(total: 70, user: 40, system: 30)
                store.ingest(sample)
            }
            store.flush(includingCurrent: true)
            PerfMigration.runIfNeeded(store: store, usageHistoryURL: directory.appendingPathComponent("resource-history.json"))
            let fine = store.history(seconds: 3600, maxPoints: 720, now: now)
            expectEqual(fine.map(\.firstT), [base - 60, base])
            expectClose(fine.first?.value(.cpuTotal), 15)
            expectClose(fine.last?.value(.cpuTotal), 70, "已经写入的新数据优先")
            let coarse = store.history(seconds: 12 * 3600, maxPoints: 5000, now: now)
            expectClose(coarse.last?.value(.cpuTotal), 70)
        }
    }

    test("PerfMigration：迁移中途失败时整体撤销，旧数据留待下次重试") {
        try withTemporaryDirectory { directory in
            let now = floor(Date().timeIntervalSince1970 / 60) * 60
            let usageURL = directory.appendingPathComponent("resource-history.json")
            do {
                // 整机样本是好的，应用历史表却缺少迁移要读的一列：整机部分已经写进事务之后才出错
                let broken = legacySchema.replacingOccurrences(of: "mem_sum REAL NOT NULL, mem_weight REAL NOT NULL, mem_peak REAL,",
                                                               with: "mem_sum REAL NOT NULL, mem_weight REAL NOT NULL,")
                expect(broken != legacySchema)
                let legacy = try LegacyDatabase(directory, schema: broken)
                try legacy.addSample(now - 600, ["cpu.total": (30, 40)])
                try legacy.db.exec("""
                    INSERT INTO application_samples(app_key,bucket,first,last,name,app_path,cpu_sum,cpu_weight,cpu_peak,mem_sum,mem_weight)
                    VALUES('\(editor)',\(Int64(now - 600)),0,0,'Editor','\(editor)',30,3,12,3e9,3)
                    """)
                legacy.db.close()
            }
            try writeUsageHistory(usageURL, [(now - 600, 1, 5e7, 2, 6e7)])
            let store = try PerfStore(directory: directory)
            withoutStandardError { PerfMigration.runIfNeeded(store: store, usageHistoryURL: usageURL) }

            let inspector = try SQLiteDatabase(path: store.path, readOnly: true)
            expect(inspector.tableExists("samples") && inspector.tableExists("application_samples"), "失败时不能删除旧表")
            expectEqual(inspector.scalarInt("SELECT count(*) FROM samples"), 1)
            expectEqual(inspector.scalarInt("SELECT count(*) FROM application_samples"), 1)
            expect(FileManager.default.fileExists(atPath: usageURL.path), "失败时不能删除自身占用历史")
            // 已经写了一半的新数据随事务一起撤销，下次重试时不会重复
            expectEqual(inspector.scalarInt("SELECT count(*) FROM perf_10s"), 0)
            expectEqual(inspector.scalarInt("SELECT count(*) FROM perf_1m"), 0)
            expectEqual(inspector.scalarInt("SELECT count(*) FROM app_1m"), 0)
            expect(store.history(seconds: 3600, now: now).isEmpty)
        }
    }

    test("PerfMigration：迁移后旧表占用的空间归还给文件系统") {
        try withTemporaryDirectory { directory in
            let now = floor(Date().timeIntervalSince1970 / 60) * 60
            let path = directory.appendingPathComponent("performance.db").path
            func allocated() -> Int {
                [path, path + "-wal"].reduce(0) { total, file in
                    total + (((try? FileManager.default.attributesOfItem(atPath: file))?[.size] as? NSNumber)?.intValue ?? 0)
                }
            }
            do {
                // 旧结构每 10 秒一行，每行带着整份样本的 JSON：一小时就有一两 MB
                let legacy = try LegacyDatabase(directory)
                let padding = String(repeating: "x", count: 4000)
                try legacy.db.transaction {
                    for step in 0..<360 {
                        try legacy.addSample(now - 3600 + Double(step * 10), ["cpu.total": (30, 35), "mem.used": (8e9, 8e9)], padding: padding)
                    }
                }
                legacy.db.close()
            }
            let before = allocated()
            expect(before > 1_000_000, "旧数据库只有 \(before) 字节")
            let store = try PerfStore(directory: directory)
            PerfMigration.runIfNeeded(store: store, usageHistoryURL: directory.appendingPathComponent("resource-history.json"))
            let after = allocated()
            expect(after < before / 5, "迁移前 \(before) 字节，迁移后 \(after) 字节")
            expectEqual(store.history(seconds: 3600, maxPoints: 720, now: now).count, 360, "同样的一小时历史，新结构只占很小的空间")
        }
    }

    test("PerfMigration：旧行里的读数按路径对应到新的指标") {
        let sums: [String: Double] = ["cpu.total": 120, "mem.swap_used": 6e9, "gpu.0.mem": 3e9, "gpu.1.util": 300, "sensors.battery": 90,
                                      "sensors.temperatures.3.celsius": 150, "sensors.fans.0.rpm": 3600, "net.rx": 50, "disk.write": 0,
                                      "volumes.0.free": 9e9]
        let weights: [String: Double] = ["cpu.total": 3, "mem.swap_used": 3, "gpu.0.mem": 3, "gpu.1.util": 3, "sensors.battery": 3,
                                         "sensors.temperatures.3.celsius": 3, "sensors.fans.0.rpm": 3, "net.rx": 0, "volumes.0.free": 3]
        let peaks: [String: Double] = ["cpu.total": 77, "sensors.temperatures.3.celsius": 61]
        let values = PerfMigration.legacyValues(sums: sums, weights: weights, peaks: peaks)
        let byMetric = Dictionary(values.map { ($0.0, (average: $0.1, peak: $0.2)) }, uniquingKeysWith: { first, _ in first })
        expectEqual(values.count, byMetric.count, "每个指标只出现一次")
        expectClose(byMetric[.cpuTotal]?.average, 40)
        expectClose(byMetric[.cpuTotal]?.peak, 77)
        expectClose(byMetric[.memSwapUsed]?.average, 2e9)
        expectClose(byMetric[.memSwapUsed]?.peak, 2e9, "没有记录峰值时用均值")
        expectClose(byMetric[.gpuMemory]?.average, 1e9)
        expectClose(byMetric[.tempBattery]?.average, 30)
        // 最高温度取各传感器里最高的：均值与峰值分别比较
        expectClose(byMetric[.tempMax]?.average, 50)
        expectClose(byMetric[.tempMax]?.peak, 61)
        expectClose(byMetric[.fanRPM]?.average, 1200)
        expect(byMetric[.netRx] == nil, "权重为 0 说明这段时间没有读数")
        expect(byMetric[.diskWrite] == nil, "缺少权重的读数跳过")
        expect(byMetric[.gpuUtil] == nil, "只迁移第一块 GPU")
        expectEqual(Set(byMetric.keys), [.cpuTotal, .memSwapUsed, .gpuMemory, .tempBattery, .tempMax, .fanRPM])
        expect(PerfMigration.legacyValues(sums: [:], weights: [:], peaks: [:]).isEmpty)
    }
}
