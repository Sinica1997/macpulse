import Darwin
import Foundation

/// 有界的自身工作日志。原生任务只计执行线程的 CPU 时间，后端只记录操作名和生命周期。
final class SelfDiagnostics {
    static let shared = SelfDiagnostics()
    private let lock = NSLock()
    private let startedAt = Date().timeIntervalSince1970
    private struct Work {
        var task: String
        var first: Double
        var last: Double
        var count = 0
        var wallMS = 0.0
        var cpuMS = 0.0
    }
    private struct Job {
        let task: String
        let pid: Int32
        let started: Double
        var ended: Double?
        var status: Int32?
    }
    private var work: [String: Work] = [:]
    private var jobs: [UUID: Job] = [:]
    private var prunedAt = 0.0

    private static func threadCPU() -> Double {
        var value = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &value)
        return Double(value.tv_sec) + Double(value.tv_nsec) / 1e9
    }

    @discardableResult
    func measure<T>(_ task: String, _ body: () throws -> T) rethrows -> T {
        let started = Date().timeIntervalSince1970
        let uptime = ProcessInfo.processInfo.systemUptime, cpu = Self.threadCPU()
        defer {
            let cpuMS = max(0, Self.threadCPU() - cpu) * 1000
            let wallMS = max(0, ProcessInfo.processInfo.systemUptime - uptime) * 1000
            record(task, started: started, ended: Date().timeIntervalSince1970, wallMS: wallMS, cpuMS: cpuMS)
        }
        return try body()
    }

    private func record(_ task: String, started: Double, ended: Double, wallMS: Double, cpuMS: Double) {
        lock.lock()
        defer { lock.unlock() }
        // 同一任务按十秒合并，避免诊断日志本身随采样次数增长。
        if ended - prunedAt >= 10 {
            work = work.filter { $0.value.last >= ended - 300 }
            prunedAt = ended
        }
        let key = "\(Int(started / 10)):\(task)"
        var value = work[key] ?? Work(task: task, first: started, last: ended)
        value.last = ended
        value.count += 1
        value.wallMS += wallMS
        value.cpuMS += cpuMS
        work[key] = value
        if work.count > 1024, let oldest = work.min(by: { $0.value.last < $1.value.last })?.key { work.removeValue(forKey: oldest) }
    }

    func beginBackend(_ args: [String], pid: Int32) -> UUID {
        let now = Date().timeIntervalSince1970, id = UUID()
        // 仅保留程序内定义的操作标识，路径、提示词、请求体均不进入日志。
        let command = args.first ?? "backend"
        let action = ["app", "ai"].contains(command) ? (args.dropFirst().first ?? "") : ""
        let task = command + (action.isEmpty ? "" : " " + action)
        lock.lock()
        defer { lock.unlock() }
        jobs = jobs.filter { $0.value.ended == nil || ($0.value.ended ?? 0) >= now - 300 }
        jobs[id] = Job(task: task, pid: pid, started: now)
        if jobs.count > 128, let oldest = jobs.min(by: { $0.value.started < $1.value.started })?.key {
            jobs.removeValue(forKey: oldest)
        }
        return id
    }

    func endBackend(_ id: UUID, status: Int32) {
        lock.lock()
        defer { lock.unlock() }
        jobs[id]?.ended = Date().timeIntervalSince1970
        jobs[id]?.status = status
    }

    func snapshot(at now: Double) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let from = max(startedAt, now - 300)
        var totals: [String: Work] = [:]
        for item in work.values where item.last >= from && item.last <= now {
            var sum = totals[item.task] ?? Work(task: item.task, first: item.first, last: item.last)
            sum.first = min(sum.first, item.first)
            sum.last = max(sum.last, item.last)
            sum.count += item.count
            sum.cpuMS += item.cpuMS
            sum.wallMS += item.wallMS
            totals[item.task] = sum
        }
        let native: [[String: Any]] = totals.values.sorted { $0.cpuMS > $1.cpuMS }.map {
            ["task": $0.task, "first_at": $0.first, "last_at": $0.last, "calls": $0.count,
             "thread_cpu_ms": $0.cpuMS, "elapsed_ms": $0.wallMS]
        }
        let backend: [[String: Any]] = jobs.values.filter { $0.started <= now && ($0.ended ?? now) >= from }
            .sorted { $0.started > $1.started }.prefix(80).map {
                ["task": $0.task, "pid": Int($0.pid), "started_at": $0.started,
                 "ended_at": $0.ended.map { $0 as Any } ?? NSNull(), "status": $0.status.map { $0 as Any } ?? NSNull(),
                 "running": $0.ended == nil, "elapsed_ms": max(0, ($0.ended ?? now) - $0.started) * 1000]
            }
        return ["from": from, "to": now, "native_tasks": native, "backend_tasks": backend,
                "coverage": "原生任务为已完成调用的线程 CPU 时间与耗时。后端仅记录生命周期，耗时包含排队外的等待。未覆盖的绘制、系统框架、其他线程及子进程 CPU 不能按此日志分配。"]
    }
}
