// 普通权限读不到的进程（root 拥有的系统服务，例如 PerfPowerServicesSignpostReader、WindowServer）。
//
// proc_pid_rusage / PROC_PIDTASKINFO 对其他用户的进程返回“无权限”，原先的遍历会直接跳过它们，
// 于是占用几十 GB 的系统服务在列表里根本看不到。系统自带的 /bin/ps 和 /usr/bin/top 带有读取权限
// （setuid / 系统授权），活动监视器和 Stats 等工具也是这样取得全部进程的。
//
//   · ps：每次进程遍历调用一次（实测约 0.01 秒 CPU），给出累计 CPU 时间、常驻内存（RSS）和启动时间；
//   · top：开销大得多（2026-12 实测 700 多个进程时约 1 秒 CPU），只在后台线程按需调用，取与活动监视器“内存”一致的读数
//     （phys footprint，包括被压缩和写入交换的部分——这正是撑满交换空间的那部分，RSS 看不到）。
//     调用时机见 FootprintSchedule：进程列表可见时 1～2 分钟一次，后台只在内存明显变化时运行，最长 30 分钟一次。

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
    private static let months: [Substring: Int32] = [
        "Jan": 0, "Feb": 1, "Mar": 2, "Apr": 3, "May": 4, "Jun": 5, "Jul": 6, "Aug": 7, "Sep": 8, "Oct": 9, "Nov": 10, "Dec": 11,
    ]

    /// ps 的 lstart：`Tue Nov 17 00:07:14 2026`（固定英文，调用 ps 时指定 LC_ALL=C）。
    /// 原先每行调用一次 DateFormatter（实测 600 行约 31 毫秒），这里直接拆字段换算（约 1 毫秒）；
    /// 与本机全部进程的 DateFormatter 结果逐行比对一致。月和日之间的空格两种写法都接受。
    static func startTime(_ fields: ArraySlice<Substring>) -> Double? {
        guard fields.count == 5 else { return nil }
        let i = fields.startIndex
        guard let month = months[fields[i + 1]], let day = Int32(fields[i + 2]), let year = Int32(fields[i + 4]) else { return nil }
        let clock = fields[i + 3].split(separator: ":")
        guard clock.count == 3, let hour = Int32(clock[0]), let minute = Int32(clock[1]), let second = Int32(clock[2]) else { return nil }
        var parts = tm()
        parts.tm_year = year - 1900
        parts.tm_mon = month
        parts.tm_mday = day
        parts.tm_hour = hour
        parts.tm_min = minute
        parts.tm_sec = second
        parts.tm_isdst = -1                 // 由系统按启动时间所在时区判断夏令时
        let value = mktime(&parts)
        return value == -1 ? nil : Double(value)
    }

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
                  let started = startTime(fields[1...5]),
                  let cpu = cpuSeconds(fields[6]), let rss = Double(fields[7]) else { continue }
            out[pid] = PrivilegedProcessRecord(pid: pid, started: started, cpuSeconds: cpu, resident: rss * 1024)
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

/// 什么时候需要再运行一次 top。
///
/// top 每次都要采样全部进程（实测 700 多个进程时约 1 秒 CPU，加 -F / -R、限定 -pid 或 -n 0 都不会变少），
/// 按固定 2 分钟运行时占后台总开销的一大半。读不到的系统进程的常驻内存（RSS）每次遍历都能从 ps 免费得到，
/// 所以在最短间隔之后，只有出现以下变化才重新读取真实内存，否则最长间隔到了才刷新：
///   · 某个进程的常驻内存变化超过 128 MB 且超过原值的 25%；
///   · 出现常驻内存超过 128 MB 的新进程；
///   · 整机“压缩 + 交换”内存变化超过 512 MB（内存被压缩或换出时 RSS 会变小，真实内存却在涨）。
enum FootprintSchedule {
    static let residentChange = 128.0 * 1024 * 1024
    static let backlogChange = 512.0 * 1024 * 1024

    typealias Resident = (started: Double, bytes: Double)

    static func due(elapsed: Double, interval: Double, maxInterval: Double, forced: Bool,
                    targets: [pid_t: Resident], baseline: [pid_t: Resident],
                    backlog: Double?, baselineBacklog: Double?) -> Bool {
        if forced { return true }
        guard elapsed >= interval else { return false }
        if elapsed >= maxInterval { return true }
        if let backlog, let baselineBacklog, abs(backlog - baselineBacklog) >= backlogChange { return true }
        for (pid, current) in targets {
            guard let old = baseline[pid], abs(old.started - current.started) < 1.5 else {
                if current.bytes >= residentChange { return true }
                continue
            }
            let change = abs(current.bytes - old.bytes)
            if change >= residentChange && change >= old.bytes * 0.25 { return true }
        }
        return false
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
    /// 上次运行 top 时各进程的常驻内存与整机压缩 + 交换内存，用来判断是否值得再运行一次。
    private var residentAtTop: [pid_t: FootprintSchedule.Resident] = [:]
    private var backlogAtTop: Double?

    /// 下次遍历时立即刷新内存读数（例如开始 AI 分析前）。
    func requestFootprints() {
        lock.lock(); forceNext = true; lock.unlock()
    }

    private static func run(_ path: String, _ arguments: [String], timeout: Double, environment: [String: String]? = nil) -> String? {
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        if let environment { task.environment = environment }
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
    /// ps 的 lstart 随语言变化（中文环境下是“二 11月/17 00:07:14 2026”），固定用英文输出才能解析。
    func records(for pids: Set<pid_t>) -> [pid_t: PrivilegedProcessRecord] {
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        guard let text = PrivilegedProcessReader.run("/bin/ps", ["-axo", "pid=,lstart=,time=,rss="], timeout: 2,
                                                     environment: environment) else { return [:] }
        return PrivilegedProcessParsing.parsePS(text, only: pids)
    }

    /// 某个进程最近一次由 top 读到的内存；启动时间不符（PID 被复用）时不用。
    func footprint(_ pid: pid_t, started: Double) -> Double? {
        lock.lock(); defer { lock.unlock() }
        guard let value = footprints[pid], abs(value.started - started) < 1.5 else { return nil }
        return value.bytes
    }

    /// 被要求立即刷新，或距上次刷新已超过 `interval` 秒且 `FootprintSchedule` 判断值得刷新时，在后台线程运行一次 top。
    /// `targets` 是当前读不到的进程（启动时间与 ps 给出的常驻内存）；`maxInterval` 是没有明显变化时的最长间隔；
    /// `memoryBacklog` 是整机压缩 + 交换内存（字节），读不到时为 nil。
    func refreshFootprintsIfNeeded(_ targets: [pid_t: FootprintSchedule.Resident], now: Double, interval: Double,
                                   maxInterval: Double? = nil, memoryBacklog: Double? = nil) {
        lock.lock()
        let due = FootprintSchedule.due(elapsed: now - lastTopRequest, interval: interval, maxInterval: max(interval, maxInterval ?? interval),
                                        forced: forceNext, targets: targets, baseline: residentAtTop,
                                        backlog: memoryBacklog, baselineBacklog: backlogAtTop)
        guard due, !topRunning, !targets.isEmpty else { lock.unlock(); return }
        forceNext = false
        topRunning = true
        lastTopRequest = now
        residentAtTop = targets
        backlogAtTop = memoryBacklog
        lock.unlock()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let parsed = PrivilegedProcessReader.run("/usr/bin/top", ["-l", "1", "-stats", "pid,mem"], timeout: 5)
                .map(PrivilegedProcessParsing.parseTop) ?? [:]
            guard let self = self else { return }
            self.lock.lock()
            self.topRunning = false
            if !parsed.isEmpty {
                var next: [pid_t: (started: Double, bytes: Double)] = [:]
                for (pid, target) in targets { if let bytes = parsed[pid] { next[pid] = (target.started, bytes) } }
                self.footprints = next
            }
            self.lock.unlock()
        }
    }
}
