// 进程遍历：每个进程一次 proc_pid_rusage，名称与所属 App 只在进程首次出现时解析。
// 结果是类型化的行，不经过字典或 JSON；自身占用在同一次遍历中得到。

import Darwin
import Foundation
import IOKit

struct ProcessByteCounters { let incoming: UInt64; let outgoing: UInt64 }

/// 累计计数只在同一进程的两个有效样本间作差；首次、权限缺失、计数器重置均不冒充零速率。
func processByteRates(_ current: ProcessByteCounters?, previous: ProcessByteCounters?, seconds: Double) -> (Double?, Double?) {
    guard let current = current, let previous = previous, seconds > 0, seconds.isFinite else { return (nil, nil) }
    let incoming = current.incoming >= previous.incoming ? Double(current.incoming - previous.incoming) / seconds : nil
    let outgoing = current.outgoing >= previous.outgoing ? Double(current.outgoing - previous.outgoing) / seconds : nil
    return (incoming, outgoing)
}

func processCSVFields(_ line: String) -> [String] {
    var fields: [String] = [], field = "", quoted = false
    let chars = Array(line); var index = 0
    while index < chars.count {
        let char = chars[index]
        if char == "\"" {
            if quoted && index + 1 < chars.count && chars[index + 1] == "\"" { field.append("\""); index += 1 }
            else { quoted.toggle() }
        } else if char == "," && !quoted { fields.append(field); field = "" }
        else { field.append(char) }
        index += 1
    }
    fields.append(field)
    return fields
}

/// nettop 的 -P 汇总同一 PID 的 TCP/UDP；进程名可能含点、逗号，PID 始终取首列最后的点后缀。
func parseProcessNetworkCSV(_ csv: String) -> [pid_t: ProcessByteCounters]? {
    var incomingIndex: Int?, outgoingIndex: Int?, result: [pid_t: ProcessByteCounters] = [:]
    for line in csv.split(whereSeparator: \.isNewline) {
        let fields = processCSVFields(String(line))
        if fields.first == "" {
            incomingIndex = fields.firstIndex(of: "bytes_in"); outgoingIndex = fields.firstIndex(of: "bytes_out")
            continue
        }
        guard let incomingIndex = incomingIndex, let outgoingIndex = outgoingIndex,
              fields.count > max(incomingIndex, outgoingIndex), let label = fields.first,
              let suffix = label.split(separator: ".").last, let pid = pid_t(suffix), pid > 0,
              let incoming = UInt64(fields[incomingIndex]), let outgoing = UInt64(fields[outgoingIndex]) else { continue }
        result[pid] = ProcessByteCounters(incoming: incoming, outgoing: outgoing)
    }
    return incomingIndex != nil && outgoingIndex != nil ? result : nil
}

/// AppUsage 的 accumulatedGPUTime 为纳秒。按独立 client 的注册表 ID 作差，避免队列退出或重建产生尖峰。
struct GPUClientCounter { let pid: pid_t; let time: Double }

func gpuRates(current: [UInt64: GPUClientCounter], previous: [UInt64: GPUClientCounter], seconds: Double) -> [pid_t: Double] {
    var rates: [pid_t: Double] = [:]
    for (id, value) in current {
        guard seconds > 0, let old = previous[id], old.pid == value.pid, value.time >= old.time else { continue }
        // 毫秒 / 秒：并行队列可重叠，不能当作整块 GPU 的使用百分比。
        rates[value.pid, default: 0] += (value.time - old.time) / 1e6 / seconds
    }
    return rates
}

func applicationBundlePath(_ path: String) -> String? {
    guard let end = path.range(of: ".app/")?.upperBound else { return nil }
    return String(path[..<path.index(before: end)])
}

/// 应用的本地化显示名称。直接读取应用包内的名称文件：
/// 不经过 LaunchServices（它会把约 4 MB 的系统数据库映射进本进程），也不创建会被长期缓存的 Bundle 对象。
enum ApplicationName {
    /// 依次尝试的本地化目录 / 语言键，按用户的首选语言排列。
    static let languages: [String] = {
        var out: [String] = []
        func add(_ value: String) { if !value.isEmpty, !out.contains(value) { out.append(value) } }
        for preferred in Locale.preferredLanguages.prefix(3) {
            let parts = preferred.split(separator: "-").map(String.init)
            add(preferred)
            add(preferred.replacingOccurrences(of: "-", with: "_"))
            if parts.count >= 2 {
                add(parts[0] + "-" + parts[1]); add(parts[0] + "_" + parts[1])
                if parts[0] == "zh" {
                    // 应用包里常见的中文目录名
                    let simplified = parts.contains("Hans") || (parts.count == 2 && ["CN", "SG"].contains(parts[1]))
                    add(simplified ? "zh-Hans" : "zh-Hant"); add(simplified ? "zh_CN" : "zh_TW")
                    if !simplified { add("zh_HK") }
                }
                if let region = parts.last, region.count == 2 { add(parts[0] + "_" + region) }
            }
            add(parts[0])
        }
        return out
    }()

    private static func title(_ table: [String: Any]?) -> String? {
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            if let value = table?[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    static func localized(forApp appPath: String, languages: [String] = languages) -> String {
        autoreleasepool {
            let contents = appPath + "/Contents", resources = contents + "/Resources"
            let english = Set(["en", "English", "en_US", "en-US", "en_GB", "en-GB"])
            for language in languages {
                if let strings = NSDictionary(contentsOfFile: "\(resources)/\(language).lproj/InfoPlist.strings") as? [String: Any],
                   let name = title(strings) { return name }
                // 首选语言轮到英文时不再向后找其他语言，直接使用包内的默认名称
                if english.contains(language) { break }
            }
            // 系统应用把所有语言的名称放在一个表里
            if let table = NSDictionary(contentsOfFile: resources + "/InfoPlist.loctable") as? [String: Any] {
                for language in languages {
                    if let name = title(table[language] as? [String: Any]) { return name }
                    if english.contains(language) { break }
                }
            }
            if let name = title(NSDictionary(contentsOfFile: contents + "/Info.plist") as? [String: Any]) { return name }
            return URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
        }
    }
}

struct ProcessWalkOptions {
    var disk = true
    var network = false
    var gpu = false
    /// 读不到的系统进程至少隔多久才用 top 刷新一次真实内存（秒）。
    var footprintInterval = 120.0
    /// 常驻内存和整机压缩 / 交换内存都没有明显变化时，最长隔多久刷新一次（见 FootprintSchedule）。
    var footprintMaxInterval = 120.0
    /// 整机压缩 + 交换内存（字节）；内存被压缩或换出时，进程的常驻内存看不出真实内存在涨。
    var memoryBacklog: Double?
    /// 读不到的系统进程靠 ps 读取（每次约 25–40 毫秒 CPU），至少隔这么久运行一次；其间的遍历沿用上次的读数。
    var privilegedInterval = 0.0
}

final class ProcessProbe {
    private struct Identity {
        let startAbs: UInt64
        let start: String
        let name: String
        let appPath: String?
        let appName: String?
        let responsible: pid_t
        let executable: String
    }
    private struct Counters {
        let startAbs: UInt64
        let cpuNs: Double
        let memory: Double
        let disk: ProcessByteCounters?
        let network: ProcessByteCounters?
    }

    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    /// 系统私有函数：返回某个进程的“责任进程”（活动监视器也用它把辅助进程归到对应的 App 下）。
    private let responsible: ResponsibleFn? = dlsym(dlopen(nil, RTLD_NOW), "responsibility_get_pid_responsible_for_pid")
        .map { unsafeBitCast($0, to: ResponsibleFn.self) }
    private let me = getpid()
    private let myExecutable = Bundle.main.executableURL?.resolvingSymlinksInPath().path ?? ""
    private let cpuCount = Double(max(1, ProcessInfo.processInfo.activeProcessorCount))
    private var timebase = mach_timebase_info_data_t()

    private var pidBuffer = [pid_t](repeating: 0, count: 2048)
    private var identities: [pid_t: Identity] = [:]
    private var appNames: [String: String] = [:]
    private var previous: [pid_t: Counters] = [:]
    private var previousTime = 0.0
    private var previousNetworkTime = 0.0
    private var previousNetwork: [pid_t: (startAbs: UInt64, bytes: ProcessByteCounters)] = [:]
    private var previousGPU: [UInt64: GPUClientCounter] = [:]
    private var previousGPUTime = 0.0
    private var selfPrevious: [pid_t: (startAbs: UInt64, cpu: UInt64, disk: ProcessByteCounters)] = [:]
    private var selfPreviousAbs: UInt64 = 0
    /// 轻量路径用：launchd 定时启动的其他 MacPulse 实例（后台扫描），每 30 秒重新查找一次。
    private var instancePids: Set<pid_t> = []
    private var instancesCheckedAt = 0.0
    /// 子进程属于哪个任务（按 pid + 启动时间缓存，命令行只读一次）。
    private var childTasks: [pid_t: (startAbs: UInt64, task: String)] = [:]
    /// 普通权限读不到的系统进程，借助 ps / top 读取。
    let privileged = PrivilegedProcessReader()
    /// 上次运行 ps 时得到的系统进程行与计数，两次 ps 之间的遍历沿用。
    private var restrictedRows: [pid_t: ProcessRow] = [:]
    private var restrictedCounters: [pid_t: Counters] = [:]
    private var restrictedTime = 0.0

    init() { mach_timebase_info(&timebase) }

    private func machToNs(_ t: UInt64) -> Double { Double(t) * Double(timebase.numer) / Double(timebase.denom) }

    private func executablePath(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
    }

    /// Finder 中显示的本地化名称；只缓存字符串。
    private func appName(_ appPath: String) -> String {
        if let cached = appNames[appPath] { return cached }
        let name = ApplicationName.localized(forApp: appPath)
        appNames[appPath] = name
        return name
    }

    private func identity(_ pid: pid_t, startAbs: UInt64) -> Identity? {
        if let cached = identities[pid], cached.startAbs == startAbs { return cached }
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size else { return nil }
        let path = executablePath(pid)
        var buffer = [CChar](repeating: 0, count: 256)
        proc_name(pid, &buffer, UInt32(buffer.count))
        var name = String(cString: buffer)
        // proc_name 最长 32 字节，过长时用可执行文件名
        if name.isEmpty || name.utf8.count >= 31 {
            let full = (path as NSString).lastPathComponent
            if full.count >= name.count { name = full }
        }
        if name.isEmpty { name = "进程 \(pid)" }
        let owner = responsible?(pid) ?? 0
        // 启动者可能是另一个 App；只有共享系统服务等无直接归属的进程才继承责任进程。
        let app = applicationBundlePath(path) ?? (owner > 0 && owner != pid ? applicationBundlePath(executablePath(owner)) : nil)
        let value = Identity(startAbs: startAbs, start: "\(bsd.pbi_start_tvsec):\(bsd.pbi_start_tvusec)", name: name,
                             appPath: app, appName: app.map(appName), responsible: owner, executable: path)
        identities[pid] = value
        return value
    }

    /// 读不到 bsdinfo 的进程：名称与路径仍可读取，启动时间改用 ps 给出的秒数。
    private func restrictedIdentity(_ pid: pid_t, startAbs: UInt64) -> Identity? {
        if let cached = identities[pid], cached.startAbs == startAbs { return cached }
        let path = executablePath(pid)
        var buffer = [CChar](repeating: 0, count: 256)
        proc_name(pid, &buffer, UInt32(buffer.count))
        var name = String(cString: buffer)
        if name.isEmpty || name.utf8.count >= 31 {
            let full = (path as NSString).lastPathComponent
            if full.count >= name.count { name = full }
        }
        guard !name.isEmpty else { return nil }
        let app = applicationBundlePath(path)
        let value = Identity(startAbs: startAbs, start: "\(startAbs):0", name: name, appPath: app, appName: app.map(appName),
                             responsible: pid, executable: path)
        identities[pid] = value
        return value
    }

    private func networkCounters() -> [pid_t: ProcessByteCounters]? {
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        task.arguments = ["-P", "-L", "1", "-n", "-x", "-J", "bytes_in,bytes_out"]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1, execute: timeout)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        timeout.cancel()
        guard task.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return nil }
        return parseProcessNetworkCSV(text)
    }

    private func gpuClientCounters() -> (counters: [UInt64: GPUClientCounter], supported: Bool) {
        var counters: [UInt64: GPUClientCounter] = [:], supported = false
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == KERN_SUCCESS else { return (counters, false) }
        defer { IOObjectRelease(iter) }
        while true {
            let service = IOIteratorNext(iter)
            if service == 0 { break }
            defer { IOObjectRelease(service) }
            var iterator: io_iterator_t = 0
            guard IORegistryEntryCreateIterator(service, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iterator) }
            while true {
                let client = IOIteratorNext(iterator)
                if client == 0 { break }
                defer { IOObjectRelease(client) }
                guard let usage = IORegistryEntryCreateCFProperty(client, "AppUsage" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [[String: Any]],
                      let creator = IORegistryEntryCreateCFProperty(client, "IOUserClientCreator" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
                      let token = creator.split(separator: " ").dropFirst().first,
                      let pid = pid_t(token.trimmingCharacters(in: CharacterSet(charactersIn: ","))), pid > 0 else { continue }
                supported = true
                let values = usage.compactMap { ($0["accumulatedGPUTime"] as? NSNumber)?.doubleValue }
                guard !values.isEmpty else { continue }
                var id: UInt64 = 0
                guard IORegistryEntryGetRegistryEntryID(client, &id) == KERN_SUCCESS else { continue }
                counters[id] = GPUClientCounter(pid: pid, time: values.reduce(0, +))
            }
        }
        return (counters, supported)
    }

    private func listPids() -> ArraySlice<pid_t> {
        var got = Int(proc_listallpids(&pidBuffer, Int32(pidBuffer.count * MemoryLayout<pid_t>.size)))
        // 常规遍历复用缓冲区，一次调用即可；只有装不下时才查询所需容量并重试。
        if got >= pidBuffer.count {
            let needed = Int(proc_listallpids(nil, 0))
            pidBuffer = [pid_t](repeating: 0, count: max(pidBuffer.count + 256, needed + 256))
            got = Int(proc_listallpids(&pidBuffer, Int32(pidBuffer.count * MemoryLayout<pid_t>.size)))
        }
        return pidBuffer.prefix(max(0, min(got, pidBuffer.count)))
    }

    /// 一次完整遍历。返回全部可读取的进程，以及 MacPulse 自身（含后台扫描实例及其子进程）的占用。
    /// `now` 是快照的时间戳（墙上时钟）；`elapsed` 是用来计算两次遍历间隔的单调时钟读数，不给时用 `now`。
    /// 间隔不为正（时钟被往回调、或同一时刻重复调用）时，速率按“未知”处理，不能把它当成极短的间隔去折算。
    func walk(now: Double, options: ProcessWalkOptions, elapsed: Double? = nil) -> (ProcessSnapshot, SelfUsage) {
        let clock = elapsed ?? now
        let seconds = previousTime > 0 && clock > previousTime ? clock - previousTime : 0
        var network: [pid_t: ProcessByteCounters]?
        var networkSeconds = 0.0
        if options.network {
            network = networkCounters()
            networkSeconds = previousNetworkTime > 0 && clock > previousNetworkTime ? clock - previousNetworkTime : 0
        }
        var gpuByPid: [pid_t: Double] = [:], gpuSupported = false
        if options.gpu {
            let counters = gpuClientCounters()
            gpuSupported = counters.supported
            if previousGPUTime > 0 { gpuByPid = gpuRates(current: counters.counters, previous: previousGPU, seconds: clock - previousGPUTime) }
            previousGPU = counters.counters
            previousGPUTime = clock
        } else { previousGPUTime = 0 }

        var rows: [ProcessRow] = []
        rows.reserveCapacity(previous.count + 32)
        var current: [pid_t: Counters] = [:]
        current.reserveCapacity(previous.count + 32)
        var diskSupported = false
        var owners: Set<pid_t> = [me]
        var restricted: Set<pid_t> = []
        // 两次 ps 之间沿用系统进程读数时，已知的系统进程（约 400 个）不再逐个调用必然被拒绝（EPERM）的 proc_pid_rusage
        let reuseRestricted = restrictedTime > 0 && clock - restrictedTime < options.privilegedInterval - 0.05 && !restrictedRows.isEmpty
        for pid in listPids() where pid > 0 {
            if reuseRestricted, restrictedRows[pid] != nil { restricted.insert(pid); continue }
            var ri = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &ri) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            if ok != 0 && errno == EPERM { restricted.insert(pid); continue }
            guard ok == 0, let id = identity(pid, startAbs: ri.ri_proc_start_abstime) else { continue }
            let cpuNs = machToNs(ri.ri_user_time + ri.ri_system_time)
            let old = previous[pid].flatMap { $0.startAbs == id.startAbs ? $0 : nil }
            let cpuDelta = old.map { max(0, cpuNs - $0.cpuNs) }
            let cpu: Double? = (cpuDelta != nil && seconds > 0) ? min(100, cpuDelta! / (seconds * 1e9) * 100 / cpuCount) : nil
            let disk = options.disk ? ProcessByteCounters(incoming: ri.ri_diskio_bytesread, outgoing: ri.ri_diskio_byteswritten) : nil
            diskSupported = diskSupported || disk != nil
            let diskRates = processByteRates(disk, previous: old?.disk, seconds: seconds)
            let net = network?[pid]
            let oldNetwork = previousNetwork[pid].flatMap { $0.startAbs == id.startAbs ? $0.bytes : nil }
            let netRates = processByteRates(net, previous: oldNetwork, seconds: networkSeconds)
            let memory = Double(ri.ri_phys_footprint)
            current[pid] = Counters(startAbs: id.startAbs, cpuNs: cpuNs, memory: memory, disk: disk, network: net)
            var row = ProcessRow(pid: pid, start: id.start, name: id.name, appPath: id.appPath, appName: id.appName,
                                 cpu: cpu, memory: memory, diskRead: diskRates.0, diskWrite: diskRates.1,
                                 netIn: netRates.0, netOut: netRates.1, gpuMs: gpuByPid[pid])
            // 同一次读取里已有累计值，读写量排行直接使用，不增加任何采集
            row.diskReadBytes = disk.map { Double($0.incoming) }
            row.diskWriteBytes = disk.map { Double($0.outgoing) }
            rows.append(row)
            // launchd 定时启动的另一个 MacPulse 实例（后台扫描）和它的子进程也计入自身占用。
            if pid != me, id.responsible == pid, id.executable == myExecutable, !myExecutable.isEmpty { owners.insert(pid) }
        }
        // 其他用户（root）的进程：CPU 时间与常驻内存来自 ps，真实内存来自定期运行的 top。
        // ps 至少隔 privilegedInterval 秒运行一次；其间沿用上次的读数，网络计数照常按本次结果更新基线。
        if !restricted.isEmpty, reuseRestricted {
            for pid in restricted {
                guard var row = restrictedRows[pid], let counters = restrictedCounters[pid] else { continue }
                var bytes = counters.network
                if let sampled = network {
                    bytes = sampled[pid]
                    let oldNetwork = previousNetwork[pid].flatMap { $0.startAbs == counters.startAbs ? $0.bytes : nil }
                    let rates = processByteRates(bytes, previous: oldNetwork, seconds: networkSeconds)
                    row.netIn = rates.0
                    row.netOut = rates.1
                } else {
                    row.netIn = nil
                    row.netOut = nil
                }
                row.gpuMs = gpuByPid[pid]
                current[pid] = Counters(startAbs: counters.startAbs, cpuNs: counters.cpuNs, memory: counters.memory, disk: nil, network: bytes)
                rows.append(row)
            }
        } else if !restricted.isEmpty {
            let records = privileged.records(for: restricted)
            let restrictedSeconds = restrictedTime > 0 && clock > restrictedTime ? clock - restrictedTime : seconds
            restrictedRows.removeAll(keepingCapacity: true)
            restrictedCounters.removeAll(keepingCapacity: true)
            restrictedTime = clock
            var targets: [pid_t: FootprintSchedule.Resident] = [:]
            for (pid, record) in records {
                let startAbs = UInt64(max(0, record.started))
                guard let id = restrictedIdentity(pid, startAbs: startAbs) else { continue }
                targets[pid] = (record.started, record.resident)
                let cpuNs = record.cpuSeconds * 1e9
                let old = previous[pid].flatMap { $0.startAbs == startAbs ? $0 : nil }
                let cpuDelta = old.map { max(0, cpuNs - $0.cpuNs) }
                let cpu: Double? = (cpuDelta != nil && restrictedSeconds > 0) ? min(100, cpuDelta! / (restrictedSeconds * 1e9) * 100 / cpuCount) : nil
                let memory = privileged.footprint(pid, started: record.started) ?? record.resident
                let net = network?[pid]
                let oldNetwork = previousNetwork[pid].flatMap { $0.startAbs == startAbs ? $0.bytes : nil }
                let netRates = processByteRates(net, previous: oldNetwork, seconds: networkSeconds)
                let counters = Counters(startAbs: startAbs, cpuNs: cpuNs, memory: memory, disk: nil, network: net)
                current[pid] = counters
                var row = ProcessRow(pid: pid, start: id.start, name: id.name, appPath: id.appPath, appName: id.appName,
                                     cpu: cpu, memory: memory, diskRead: nil, diskWrite: nil,
                                     netIn: netRates.0, netOut: netRates.1, gpuMs: gpuByPid[pid])
                row.system = true
                rows.append(row)
                restrictedRows[pid] = row
                restrictedCounters[pid] = counters
            }
            privileged.refreshFootprintsIfNeeded(targets, now: clock, interval: options.footprintInterval,
                                                 maxInterval: options.footprintMaxInterval, memoryBacklog: options.memoryBacklog)
        }
        // 按任务拆分自身占用：主程序、定时启动的后台实例（定时扫描），以及主程序启动的子进程
        var tasks: [String: (cpu: Double, memory: Double)] = [:]
        var selfRows: [ProcessRow] = []
        instancePids = owners.subtracting([me])
        instancesCheckedAt = Date().timeIntervalSince1970
        for (pid, counters) in current {
            guard let id = identities[pid] else { continue }
            let task: String
            if pid == me { task = SelfUsage.mainTask }
            else if id.responsible == me { task = childTask(pid, name: id.name, startAbs: counters.startAbs) }
            else if owners.contains(id.responsible) { task = SelfUsage.scheduledScan }
            else { continue }
            let old = previous[pid].flatMap { $0.startAbs == counters.startAbs ? $0 : nil }
            // 上次遍历之后才启动的进程，全部 CPU 时间都算在这段时间里
            let delta = old.map { max(0, counters.cpuNs - $0.cpuNs) } ?? (previousTime > 0 ? counters.cpuNs : 0)
            let share = seconds > 0 ? delta / (seconds * 1e9) * 100 / cpuCount : 0
            let sum = tasks[task] ?? (0, 0)
            tasks[task] = (sum.cpu + share, sum.memory + counters.memory)
            let disk = processByteRates(counters.disk, previous: old?.disk, seconds: seconds)
            let oldNetwork = previousNetwork[pid].flatMap { $0.startAbs == counters.startAbs ? $0.bytes : nil }
            let net = processByteRates(counters.network, previous: oldNetwork, seconds: networkSeconds)
            selfRows.append(ProcessRow(pid: pid, start: id.start, name: task, cpu: seconds > 0 ? share : nil,
                                       memory: counters.memory, diskRead: disk.0, diskWrite: disk.1, netIn: net.0, netOut: net.1))
        }
        previous = current
        childTasks = childTasks.filter { current[$0.key] != nil }
        previousTime = clock
        if let network = network {
            previousNetwork = current.reduce(into: [:]) { baselines, entry in
                if let bytes = network[entry.key] { baselines[entry.key] = (entry.value.startAbs, bytes) }
            }
            previousNetworkTime = clock
        }
        // 网络统计比普通进程遍历慢，期间保留同一进程的网络基线，下一次按实际间隔作差。
        identities = identities.filter { current[$0.key] != nil }   // 进程退出后清掉缓存，避免 pid 被复用时认错
        if appNames.count > 512 { appNames.removeAll(keepingCapacity: true) }

        var usage = SelfUsage(cpu: seconds > 0 ? 0 : nil, memory: 0)
        usage.sampledAt = now
        usage.processes = selfRows
        usage.memory = tasks.values.reduce(0) { $0 + $1.memory }
        if seconds > 0 { usage.cpu = tasks.values.reduce(0) { $0 + $1.cpu } }
        // 主程序在最前，其余按内存从大到小
        usage.parts = tasks.map { (name: $0.key, cpu: $0.value.cpu, memory: $0.value.memory) }
            .sorted { ($0.name == SelfUsage.mainTask ? 1 : 0, $0.memory) > ($1.name == SelfUsage.mainTask ? 1 : 0, $1.memory) }
        let snapshot = ProcessSnapshot(sampledAt: now, rows: rows, diskSupported: diskSupported,
                                       netSupported: network != nil, gpuSupported: gpuSupported,
                                       netReason: network != nil ? "" : (options.network ? "无法读取按进程网络计数，系统服务不可用或权限受限" : "未采集按进程网络流量"))
        snapshot.networkSampled = options.network
        return (snapshot, usage)
    }

    /// 不做完整遍历时的自身占用：本进程及其直接子进程，加上定时扫描实例及其子进程。
    func selfUsage() -> SelfUsage {
        func childrenOf(_ parent: pid_t) -> [pid_t] {
            var children = [pid_t](repeating: 0, count: 64)
            let got = Int(proc_listchildpids(parent, &children, Int32(children.count * MemoryLayout<pid_t>.size)))
            return got > 0 ? children.prefix(min(got, children.count)).filter { $0 > 0 } : []
        }
        // 定时扫描实例由 launchd 启动，不是本进程的子进程：每 30 秒按可执行文件路径找一次
        let wall = Date().timeIntervalSince1970
        if wall - instancesCheckedAt >= 30 {
            instancesCheckedAt = wall
            instancePids = findInstances()
        }
        var owner: [pid_t: String] = [me: SelfUsage.mainTask]
        for pid in childrenOf(me) { owner[pid] = "" }                  // 名称在下面按命令行归类
        for instance in instancePids {
            owner[instance] = SelfUsage.scheduledScan
            for pid in childrenOf(instance) { owner[pid] = SelfUsage.scheduledScan }
        }
        let nowAbs = mach_absolute_time()
        let span = selfPreviousAbs > 0 && nowAbs > selfPreviousAbs ? Double(nowAbs - selfPreviousAbs) : 0
        let seconds = machToNs(UInt64(span)) / 1e9
        var ticks: UInt64 = 0, memory = 0.0
        var current: [pid_t: (startAbs: UInt64, cpu: UInt64, disk: ProcessByteCounters)] = [:]
        var tasks: [String: (ticks: UInt64, memory: Double)] = [:]
        var selfRows: [ProcessRow] = []
        for (pid, assigned) in owner {
            var ri = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &ri) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            guard ok == 0 else { if instancePids.contains(pid) { instancePids.remove(pid) }; continue }
            let t = ri.ri_user_time + ri.ri_system_time
            let disk = ProcessByteCounters(incoming: ri.ri_diskio_bytesread, outgoing: ri.ri_diskio_byteswritten)
            current[pid] = (ri.ri_proc_start_abstime, t, disk)
            let old = selfPrevious[pid].flatMap { $0.startAbs == ri.ri_proc_start_abstime ? $0 : nil }
            var used: UInt64 = 0
            if let old = selfPrevious[pid], old.startAbs == ri.ri_proc_start_abstime { used = t > old.cpu ? t - old.cpu : 0 }
            else if selfPreviousAbs > 0, ri.ri_proc_start_abstime >= selfPreviousAbs { used = t }
            ticks += used
            memory += Double(ri.ri_phys_footprint)
            var task = assigned
            if task.isEmpty {
                var buffer = [CChar](repeating: 0, count: 256)
                proc_name(pid, &buffer, UInt32(buffer.count))
                task = childTask(pid, name: String(cString: buffer), startAbs: ri.ri_proc_start_abstime)
            }
            let sum = tasks[task] ?? (0, 0)
            tasks[task] = (sum.ticks + used, sum.memory + Double(ri.ri_phys_footprint))
            let rates = processByteRates(disk, previous: old?.disk, seconds: seconds)
            selfRows.append(ProcessRow(pid: pid, start: "\(ri.ri_proc_start_abstime):0", name: task,
                                       cpu: span > 0 ? Double(used) / span * 100 / cpuCount : nil,
                                       memory: Double(ri.ri_phys_footprint), diskRead: rates.0, diskWrite: rates.1))
        }
        // rusage 的 CPU 时间和 mach_absolute_time 用同一种时钟单位，直接相除即可
        selfPrevious = current
        selfPreviousAbs = nowAbs
        childTasks = childTasks.filter { current[$0.key] != nil }
        var usage = SelfUsage(cpu: span > 0 ? Double(ticks) / span * 100 / cpuCount : nil, memory: memory)
        usage.sampledAt = wall
        usage.processes = selfRows
        usage.parts = tasks.map { (name: $0.key, cpu: span > 0 ? Double($0.value.ticks) / span * 100 / cpuCount : 0, memory: $0.value.memory) }
            .sorted { ($0.name == SelfUsage.mainTask ? 1 : 0, $0.memory) > ($1.name == SelfUsage.mainTask ? 1 : 0, $1.memory) }
        return usage
    }

    /// 其他正在运行的 MacPulse 实例（同一个可执行文件，例如 launchd 定时启动的扫描）。
    private func findInstances() -> Set<pid_t> {
        guard !myExecutable.isEmpty else { return [] }
        var found: Set<pid_t> = []
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var name = [CChar](repeating: 0, count: 256)
        for pid in listPids() where pid > 0 && pid != me {
            // 先比较进程名（很便宜），名字对得上再读完整路径
            guard proc_name(pid, &name, UInt32(name.count)) > 0, String(cString: name) == (myExecutable as NSString).lastPathComponent else { continue }
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
            if URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath().path == myExecutable { found.insert(pid) }
        }
        return found
    }

    /// 主程序启动的子进程属于哪个任务：Python 后端按命令行区分手动扫描与其他脚本，其余按进程名。
    private func childTask(_ pid: pid_t, name: String, startAbs: UInt64) -> String {
        if let cached = childTasks[pid], cached.startAbs == startAbs { return cached.task }
        var task = SelfUsage.taskName(name)
        if task == SelfUsage.pythonTask, ProcessProbe.arguments(pid).contains("scan") { task = SelfUsage.manualScan }
        childTasks[pid] = (startAbs, task)
        return task
    }

    /// 进程的命令行参数（不含可执行文件本身）；读不到时为空。
    private static func arguments(_ pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = Int(buffer.withUnsafeBytes { $0.load(as: Int32.self) })
        // 布局：argc，可执行文件路径，若干个 \0 填充，然后是 argc 个以 \0 结尾的参数
        var index = 4
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var args: [String] = []
        while args.count < argc, index < size {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            args.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return Array(args.dropFirst())
    }
}
