// 普通权限读不到的进程（root 拥有的系统服务，例如 PerfPowerServicesSignpostReader、WindowServer）。
//
// proc_pid_rusage / PROC_PIDTASKINFO 对其他用户的进程返回“无权限”，原先的遍历会直接跳过它们，
// 于是占用几十 GB 的系统服务在列表里根本看不到。系统自带的 /bin/ps 和 /usr/bin/top 带有读取权限
// （setuid / 系统授权），活动监视器和 Stats 等工具也是这样取得全部进程的。
//
//   · ps：每次进程遍历调用一次（实测约 0.01 秒 CPU），给出累计 CPU 时间、常驻内存（RSS）和启动时间；
//   · top：开销大得多（实测约 0.4 秒 CPU），只在后台线程定期调用，取与活动监视器“内存”一致的读数
//     （phys footprint，包括被压缩和写入交换的部分——这正是撑满交换空间的那部分，RSS 看不到）。

import Foundation

/// ps 的一行。
struct PrivilegedProcessRecord: Equatable {
    let pid: pid_t
    /// 启动时间（秒），用来识别 PID 复用。
    let started: Double
    /// 累计 CPU 时间（秒，用户 + 系统）。
    let cpuSeconds: Double
    /// 常驻内存（字节）。
    let resident: Double
}

enum PrivilegedProcessParsing {
    private static let startFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        return formatter
    }()

    /// ps 的 time 字段：[dd-][hh:]mm:ss.cc，分钟可以超过 60（例如 661:30.23）。
    static func cpuSeconds(_ text: Substring) -> Double? {
        var days = 0.0, rest = text
        if let dash = text.firstIndex(of: "-") {
            guard let d = Double(text[..<dash]) else { return nil }
            days = d
            rest = text[text.index(after: dash)...]
        }
        var total = 0.0
        for part in rest.split(separator: ":") {
            guard let value = Double(part) else { return nil }
            total = total * 60 + value
        }
        return days * 86_400 + total
    }

    /// `ps -axo pid=,lstart=,time=,rss=` 的输出。lstart 固定为 5 个字段（星期 月 日 时间 年）。
    static func parsePS(_ text: String, only: Set<pid_t>? = nil) -> [pid_t: PrivilegedProcessRecord] {
        var out: [pid_t: PrivilegedProcessRecord] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 8, let pid = pid_t(fields[0]), pid > 0, only?.contains(pid) ?? true,
                  let date = startFormatter.date(from: fields[1...5].joined(separator: " ")),
                  let cpu = cpuSeconds(fields[6]), let rss = Double(fields[7]) else { continue }
            out[pid] = PrivilegedProcessRecord(pid: pid, started: date.timeIntervalSince1970, cpuSeconds: cpu, resident: rss * 1024)
        }
        return out
    }

    /// `top -l 1 -stats pid,mem` 的输出，例如 “7523   46G”“50182  14M+”。
    static func parseTop(_ text: String) -> [pid_t: Double] {
        var out: [pid_t: Double] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count == 2, let pid = pid_t(fields[0].trimmingCharacters(in: CharacterSet(charactersIn: "*"))), pid > 0 else { continue }
            var value = String(fields[1])
            while let last = value.last, "+-".contains(last) { value.removeLast() }
            guard let unit = value.last else { continue }
            let scale: Double
            switch unit {
            case "B": scale = 1
            case "K": scale = 1024
            case "M": scale = 1024 * 1024
            case "G": scale = 1024 * 1024 * 1024
            case "T": scale = 1024 * 1024 * 1024 * 1024
            default: scale = 0
            }
            if scale > 0 { value.removeLast() } else { continue }
            if let number = Double(value) { out[pid] = number * scale }
        }
        return out
    }
}

/// 在进程遍历所在的队列上使用；top 在后台线程运行，结果加锁后写回。
final class PrivilegedProcessReader {
    private let lock = NSLock()
    /// pid → (启动时间, 内存字节)；只在启动时间一致时使用。
    private var footprints: [pid_t: (started: Double, bytes: Double)] = [:]
    private var topRunning = false
    private var lastTopRequest = -Double.infinity
    private var forceNext = false

    /// 下次遍历时立即刷新内存读数（例如开始 AI 分析前）。
    func requestFootprints() {
        lock.lock(); forceNext = true; lock.unlock()
    }

    private static func run(_ path: String, _ arguments: [String], timeout: Double) -> String? {
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        let killer = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        killer.cancel()
        guard task.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// 全部进程的 ps 读数（只在有读不到的进程时调用）。
    func records(for pids: Set<pid_t>) -> [pid_t: PrivilegedProcessRecord] {
        guard let text = PrivilegedProcessReader.run("/bin/ps", ["-axo", "pid=,lstart=,time=,rss="], timeout: 2) else { return [:] }
        return PrivilegedProcessParsing.parsePS(text, only: pids)
    }

    /// 某个进程最近一次由 top 读到的内存；启动时间不符（PID 被复用）时不用。
    func footprint(_ pid: pid_t, started: Double) -> Double? {
        lock.lock(); defer { lock.unlock() }
        guard let value = footprints[pid], abs(value.started - started) < 1.5 else { return nil }
        return value.bytes
    }

    /// 距上次刷新超过 `interval` 秒（或被要求立即刷新）时，在后台线程运行一次 top。
    /// `targets` 是当前读不到的进程及其启动时间。
    func refreshFootprintsIfNeeded(_ targets: [pid_t: Double], now: Double, interval: Double) {
        lock.lock()
        let due = forceNext || now - lastTopRequest >= interval
        guard due, !topRunning, !targets.isEmpty else { lock.unlock(); return }
        forceNext = false
        topRunning = true
        lastTopRequest = now
        lock.unlock()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let parsed = PrivilegedProcessReader.run("/usr/bin/top", ["-l", "1", "-stats", "pid,mem"], timeout: 5)
                .map(PrivilegedProcessParsing.parseTop) ?? [:]
            guard let self = self else { return }
            self.lock.lock()
            self.topRunning = false
            if !parsed.isEmpty {
                var next: [pid_t: (started: Double, bytes: Double)] = [:]
                for (pid, started) in targets { if let bytes = parsed[pid] { next[pid] = (started, bytes) } }
                self.footprints = next
            }
            self.lock.unlock()
        }
    }
}
