// MacPulse —— Mac 系统监控的图形界面（磁盘空间、性能监控）
//
// 同一个程序有两种运行方式：
//   1. 带参数运行（由 launchd 定时调用，如 `MacPulse scan --auto`）：只启动 Python 扫描脚本，不显示界面。
//      子进程会继承本程序的“责任进程”身份，所以只要给 MacPulse.app 授予完全磁盘访问权限即可。
//   2. 双击打开：显示报告窗口，并在菜单栏常驻显示性能数据（点按图标打开面板）。

import AppKit
import Foundation
import WebKit
import ServiceManagement
import UserNotifications
import Darwin

/// Read executable paths as well as GUI applications: XPC and command-line
/// helpers can outlive the application's window and still use its data.
func readableProcessExecutablePaths() -> [String] {
    let count = proc_listallpids(nil, 0)
    guard count > 0 else { return [] }
    let capacity = min(65_536, Int(count) + 128)
    var pids = [pid_t](repeating: 0, count: capacity)
    let copied = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
    guard copied > 0 else { return [] }
    var paths = Set<String>()
    for pid in pids.prefix(min(copied, capacity)) where pid > 0 {
        var buffer = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
            let path = String(cString: buffer)
            if path.hasPrefix("/") { paths.insert((path as NSString).standardizingPath) }
        }
    }
    return Array(paths)
}

// 持久数据使用用户域 Application Support；App 包只放程序和资源。
// 这样项目搬家或更换 Python 都不需要重新构建 App，完全磁盘访问权限也不会因此失效。
let bundleInfo = Bundle.main.infoDictionary ?? [:]
let environment = ProcessInfo.processInfo.environment
func storageURL(_ path: String) -> URL {
    URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
}
let customDataPath = environment["MACPULSE_DIR"] ?? bundleInfo["MacPulseDataDirectory"] as? String
let dataDir = customDataPath.map(storageURL) ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacPulse", isDirectory: true)
let cacheDir = (environment["MACPULSE_CACHE_DIR"] ?? bundleInfo["MacPulseCacheDirectory"] as? String).map(storageURL)
    ?? (customDataPath != nil ? dataDir.appendingPathComponent("Caches", isDirectory: true)
        : FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("MacPulse", isDirectory: true))
let logDir = (environment["MACPULSE_LOG_DIR"] ?? bundleInfo["MacPulseLogDirectory"] as? String).map(storageURL)
    ?? (customDataPath != nil ? dataDir.appendingPathComponent("Logs", isDirectory: true)
        : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MacPulse", isDirectory: true))
let reportURL = cacheDir.appendingPathComponent("report.html")
func pythonEnvironment() -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env["MACPULSE_DIR"] = dataDir.path
    env["MACPULSE_CACHE_DIR"] = cacheDir.path
    env["MACPULSE_LOG_DIR"] = logDir.path
    env["PYTHONIOENCODING"] = "utf-8"
    return env
}
func loadPaths() -> (String, String, String) {
    let cfg = dataDir.appendingPathComponent("app.json")
    if let data = try? Data(contentsOf: cfg),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let py = obj["python"] as? String, let script = obj["script"] as? String {
        let monitor = obj["monitor"] as? String ?? ((script as NSString).deletingLastPathComponent + "/bin/mpmon")
        return (py, script, monitor)
    }
    let script = bundleInfo["MacPulseScript"] as? String ?? NSHomeDirectory() + "/macpulse/macpulse.py"
    return (bundleInfo["MacPulsePython"] as? String ?? "/usr/bin/python3", script,
            (script as NSString).deletingLastPathComponent + "/bin/mpmon")
}
let (pythonPath, scriptPath, monitorPath) = loadPaths()

let cliArgs = Array(CommandLine.arguments.dropFirst())
if let first = cliArgs.first, !first.hasPrefix("-") {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: pythonPath)
    p.arguments = [scriptPath] + cliArgs
    p.environment = pythonEnvironment()
    do { try p.run() } catch {
        FileHandle.standardError.write("MacPulse: 无法启动 \(pythonPath): \(error)\n".data(using: .utf8)!)
        exit(1)
    }
    p.waitUntilExit()
    exit(p.terminationStatus)
}

let fdaURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

func formatBytes(_ b: Double) -> String {
    let units: [(String, Double)] = [("TB", 1e12), ("GB", 1e9), ("MB", 1e6)]
    for (u, d) in units where b >= d {
        let v = b / d
        return (v >= 100 ? String(format: "%.0f", v) : String(format: "%.1f", v)) + " " + u
    }
    return String(format: "%.0f KB", b / 1e3)
}

/// 与 Python 端一致：数据卷的总容量与可用空间（不含可清除空间）
func diskSpace() -> (total: Double, free: Double)? {
    var s = statvfs()
    let path = FileManager.default.fileExists(atPath: "/System/Volumes/Data") ? "/System/Volumes/Data" : "/"
    guard statvfs(path, &s) == 0 else { return nil }
    return (Double(s.f_blocks) * Double(s.f_frsize), Double(s.f_bavail) * Double(s.f_frsize))
}

func readConfig() -> [String: Any] {
    guard let data = try? Data(contentsOf: dataDir.appendingPathComponent("config.json")),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
    return obj
}

/// 性能监控卡片（与监控组件的采集项同名），默认顺序
let perfCardIDs = ["cpu", "mem", "disk", "net", "gpu", "sensors", "battery"]

/// 按设置中的顺序列出开启的项目（缺少的项目按默认顺序补在末尾）
func enabledItems(_ orderKey: String, _ offKey: String, in cfg: [String: Any] = readConfig()) -> [String] {
    var order: [String] = []
    for id in ((cfg[orderKey] as? [String]) ?? []) + perfCardIDs where perfCardIDs.contains(id) && !order.contains(id) {
        order.append(id)
    }
    let off = Set((cfg[offKey] as? [String]) ?? [])
    return order.filter { !off.contains($0) }
}
/// 监控开关控制采集；菜单栏位置与总显示开关只控制显示。
struct MonitorPreferences {
    let monitored: [String]
    let menubar: [String]
    let cycling: [String]
    let cycleEnabled: Bool
    let cycleSeconds: TimeInterval
    let menubarVisible: Bool
    let lightweightMode: Bool
    let recordProcesses: Bool
    let monitorApplications: Bool

    init(_ cfg: [String: Any]) {
        monitored = enabledItems("perf_order", "perf_off", in: cfg)
        let enabled = Set(monitored)
        let visible = enabledItems("menubar_order", "menubar_off", in: cfg).filter { enabled.contains($0) }
        let cycleItems = Set(cfg["menubar_cycle_items"] as? [String] ?? [])
        menubar = visible.filter { !cycleItems.contains($0) }
        cycling = visible.filter { cycleItems.contains($0) }
        cycleEnabled = cfg["menubar_cycle"] as? Bool ?? false
        let seconds = cfg["menubar_cycle_seconds"] as? Double ?? 5
        cycleSeconds = seconds.isFinite ? min(120, max(1, seconds)) : 5
        menubarVisible = cfg["menubar_visible"] as? Bool ?? true
        // 隐藏菜单栏时保留程序坞入口，包括手动编辑旧设置文件的情况。
        lightweightMode = menubarVisible && (cfg["lightweight_mode"] as? Bool ?? false)
        recordProcesses = cfg["alerts_enabled"] as? Bool ?? true
        monitorApplications = cfg["app_alerts_enabled"] as? Bool ?? true
    }

    var menubarGroups: [[String]] {
        (cycleEnabled ? [menubar, cycling] : [menubar]).filter { !$0.isEmpty }
    }

    func monitorArguments(pageVisible: Bool, panelVisible: Bool) -> [String] {
        guard !monitored.isEmpty else { return [] }
        var args = ["--interval", (pageVisible || panelVisible) ? "1" : "2",
                    "--metrics", monitored.sorted().joined(separator: ",")]
        if pageVisible || monitorApplications { args.append("--apps") }
        if !pageVisible && !panelVisible && !recordProcesses && !monitorApplications { args.append("--no-top") }
        return args
    }
}

/// 注入报告页面：卡片顺序与开关以设置文件为准（页面修改后不重新生成报告）
func perfConfigScript() -> String {
    let cfg = readConfig()
    let obj: [String: Any] = ["order": cfg["perf_order"] as? [String] ?? [], "off": cfg["perf_off"] as? [String] ?? [],
                              "barOrder": cfg["menubar_order"] as? [String] ?? [], "barOff": cfg["menubar_off"] as? [String] ?? [],
                              "menubarVisible": cfg["menubar_visible"] as? Bool ?? true,
                              "lightweightMode": cfg["lightweight_mode"] as? Bool ?? false,
                              "cycleEnabled": cfg["menubar_cycle"] as? Bool ?? false,
                              "cycleItems": cfg["menubar_cycle_items"] as? [String] ?? [],
                              "cycleSeconds": cfg["menubar_cycle_seconds"] as? Double ?? 5]
    guard let data = try? JSONSerialization.data(withJSONObject: obj), let json = String(data: data, encoding: .utf8) else { return "" }
    let configData = (try? JSONSerialization.data(withJSONObject: cfg)) ?? Data("{}".utf8)
    let configJSON = String(data: configData, encoding: .utf8) ?? "{}"
    return "window.__mpPerfCfg = \(json);window.__mpSystemCfg = \(configJSON);"
}

/// 菜单栏中的速率：位数固定，便于等宽对齐
func barRate(_ b: Double) -> String {
    if b < 1e6 { return String(format: "%.0f KB/s", b / 1e3) }
    if b < 1e9 { return String(format: b < 1e7 ? "%.1f MB/s" : "%.0f MB/s", b / 1e6) }
    return String(format: "%.1f GB/s", b / 1e9)
}

func alertFreeBytes() -> Double {
    let cfg = dataDir.appendingPathComponent("config.json")
    if let d = try? Data(contentsOf: cfg),
       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
       let gb = obj["alert_free_gb"] as? Double {
        return gb * 1e9
    }
    return 20e9
}

/// 是否已获得“完全磁盘访问权限”。这类位置不会弹窗询问，没有权限时读取会直接失败，所以可以安全地探测。
func hasFullDiskAccess() -> Bool {
    let home = NSHomeDirectory()
    let tccDB = home + "/Library/Application Support/com.apple.TCC/TCC.db"
    if let fh = FileHandle(forReadingAtPath: tccDB) {
        fh.closeFile()
        return true
    }
    for p in ["/Library/Safari", "/Library/Mail", "/Library/Messages"]
    where FileManager.default.fileExists(atPath: home + p) {
        return (try? FileManager.default.contentsOfDirectory(atPath: home + p)) != nil
    }
    return false
}

/// 统计 MacPulse 自身占用的 CPU 和内存。采样器返回单核 CPU 百分比，显示和历史记录按全部核心归一化；内存为 phys_footprint。
/// 除主程序外，还包括由它负责的进程：网页界面的 WebKit 进程、性能监控组件、扫描用的 Python 和 du；
/// 以及 launchd 定时启动的另一个 MacPulse 实例（后台扫描）和它的子进程。
final class UsageSampler {
    struct Part { var cpu = 0.0, mem = 0.0 }
    struct Sample { var cpu: Double?; var mem: Double; var parts: [(String, Part)] }

    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    /// 系统私有函数：返回某个进程的“责任进程”（活动监视器也用它把 WebKit 进程归到对应的 App 下）。取不到时只统计主程序。
    private let responsible: ResponsibleFn? = dlsym(dlopen(nil, RTLD_NOW), "responsibility_get_pid_responsible_for_pid")
        .map { unsafeBitCast($0, to: ResponsibleFn.self) }
    private let me = getpid()
    private let exePath = Bundle.main.executableURL?.resolvingSymlinksInPath().path ?? ""
    private let monitorExe = URL(fileURLWithPath: monitorPath).resolvingSymlinksInPath().path
    private var prevCPU: [pid_t: UInt64] = [:]   // 上次采样时各进程累计的 CPU 时间（Mach 时钟单位）
    private var prevAbs: UInt64 = 0
    private var paths: [pid_t: String] = [:]

    func reset() { prevCPU = [:]; prevAbs = 0 }

    private func path(_ pid: pid_t) -> String {
        if let p = paths[pid] { return p }
        var buf = [CChar](repeating: 0, count: 4096)
        let p = proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
        paths[pid] = p
        return p
    }

    private func category(_ pid: pid_t) -> String {
        if pid == me { return "主程序" }
        let p = path(pid)
        if p == monitorExe { return "性能监控组件" }
        if p.contains("/WebKit.framework/") || p.contains("/XPCServices/") { return "网页界面" }
        return "扫描与后台任务"
    }

    func sample() -> Sample {
        var pids: [pid_t] = [me]
        if let responsible = responsible {
            let n = proc_listallpids(nil, 0)
            var all = [pid_t](repeating: 0, count: Int(max(0, n)) + 64)
            let got = Int(proc_listallpids(&all, Int32(all.count * MemoryLayout<pid_t>.size)))
            var owner: [pid_t: pid_t] = [:]
            var owners: Set<pid_t> = [me]
            for pid in all.prefix(max(0, got)) where pid > 0 {
                let r = responsible(pid)
                owner[pid] = r
                if r == pid && pid != me && path(pid) == exePath { owners.insert(pid) }
            }
            paths = paths.filter { owner[$0.key] != nil }   // 进程退出后清掉缓存，避免 pid 被复用时认错
            pids = owner.compactMap { pid, r in pid != me && owners.contains(r) ? pid : nil } + [me]
        }
        let nowAbs = mach_absolute_time()
        var cur: [pid_t: UInt64] = [:]
        var parts: [String: Part] = [:]
        var mem = 0.0, cpuTicks: UInt64 = 0
        for pid in pids {
            var ri = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &ri) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            guard ok == 0 else { continue }
            let t = ri.ri_user_time + ri.ri_system_time
            cur[pid] = t
            // 上次采样之后才启动的进程，全部 CPU 时间都算在这段时间里
            let d: UInt64 = prevCPU[pid].map { t > $0 ? t - $0 : 0 }
                ?? (prevAbs > 0 && ri.ri_proc_start_abstime >= prevAbs ? t : 0)
            cpuTicks += d
            mem += Double(ri.ri_phys_footprint)
            let c = category(pid)
            parts[c, default: Part()].mem += Double(ri.ri_phys_footprint)
            parts[c, default: Part()].cpu += Double(d)
        }
        // rusage 的 CPU 时间和 mach_absolute_time 用同一种时钟单位，直接相除即可
        let span = prevAbs > 0 && nowAbs > prevAbs ? Double(nowAbs - prevAbs) : 0
        prevCPU = cur
        prevAbs = nowAbs
        let order = ["主程序", "网页界面", "性能监控组件", "扫描与后台任务"]
        let list = order.compactMap { name in parts[name].map { p in
            (name, Part(cpu: span > 0 ? p.cpu / span * 100 : 0, mem: p.mem)) } }
        return Sample(cpu: span > 0 ? Double(cpuTicks) / span * 100 : nil, mem: mem, parts: list)
    }
}

/// 串行队列管理采样和历史：10 秒一个桶，按设置保留，最长 7 天。
final class UsageHistory {
    struct Record: Codable {
        var t: Double
        var cpu: Double?
        var mem: Double
        var cpuPeak: Double?
        var memPeak: Double
        var gap: Bool
        var weight: Double
        var cpuWeight: Double

        var json: [String: Any] {
            ["t": t, "cpu": cpu.map { $0 as Any } ?? NSNull(), "mem": mem,
             "cpu_peak": cpuPeak.map { $0 as Any } ?? NSNull(), "mem_peak": memPeak, "gap": gap]
        }
    }

    private let url = dataDir.appendingPathComponent("resource-history.json")
    private var retention: TimeInterval = 24 * 3600
    private var maxRecords = 8641
    private var records: [Record] = []
    private var loaded = false
    private var lastSample: Date?
    private var lastSave = Date.distantPast
    private var dirty = false

    func configure(days: Double, maxBytes: Double) {
        retention = min(7, max(1, days.isFinite ? days : 1)) * 86400
        // 给自身占用历史分配总预算的 5%，为性能数据库和事件快照留出空间。
        // 先限制 Double 再转 Int，手工编辑配置中的极端有限值也不会溢出崩溃。
        let timeLimit = Int(retention / 10) + 1
        let budgetRecords = maxBytes.isFinite ? maxBytes * 0.05 / 512 : 1953
        maxRecords = Int(min(Double(timeLimit), max(1, budgetRecords)))
        load()
        let cutoff = Date().timeIntervalSince1970 - retention
        records.removeAll { $0.t < cutoff }
        if records.count > maxRecords { records.removeFirst(records.count - maxRecords) }
        dirty = true
        saveIfNeeded(force: true)
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        if let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([Record].self, from: data) {
            let cutoff = Date().timeIntervalSince1970 - retention
            records = saved.filter { $0.t.isFinite && $0.t >= cutoff && $0.t <= Date().timeIntervalSince1970
                && $0.mem.isFinite && $0.mem >= 0 && ($0.cpu?.isFinite ?? true)
                && $0.weight.isFinite && $0.cpuWeight.isFinite && $0.cpuWeight >= 0 }
                .sorted { $0.t < $1.t }
            if records.count > maxRecords { records.removeFirst(records.count - maxRecords) }
        }
    }

    func append(at date: Date, cpu: Double?, mem: Double) -> Record {
        load()
        let now = date.timeIntervalSince1970
        let elapsed = lastSample.map { date.timeIntervalSince($0) }
        // 新会话、睡眠、时钟跳变留下断点，不把未采集时段画成连续曲线。
        let gap = elapsed == nil || elapsed! <= 0 || elapsed! > 30
        let weight = gap ? 1 : min(10, max(0.01, elapsed!))
        let bucket = floor(now / 10) * 10
        let validCPU = cpu.flatMap { $0.isFinite ? max(0, min(100, $0)) : nil }
        let record = Record(t: bucket, cpu: validCPU, mem: mem, cpuPeak: validCPU,
                            memPeak: mem, gap: gap, weight: weight, cpuWeight: validCPU == nil ? 0 : weight)
        if let last = records.last, last.t == bucket, !gap {
            var merged = last
            if let value = validCPU {
                merged.cpu = ((last.cpu ?? 0) * last.cpuWeight + value * weight) / (last.cpuWeight + weight)
                merged.cpuWeight += weight
                merged.cpuPeak = max(last.cpuPeak ?? value, value)
            }
            merged.mem = mem
            merged.memPeak = max(last.memPeak, mem)
            merged.weight += weight
            records[records.count - 1] = merged
        } else {
            // 时钟回退时丢弃未来记录，同一桶重启时用新会话的记录替换旧桶。
            records.removeAll { $0.t >= bucket }
            records.append(record)
        }
        lastSample = date
        records.removeAll { $0.t < now - retention }
        if records.count > maxRecords { records.removeFirst(records.count - maxRecords) }
        dirty = true
        saveIfNeeded()
        return records.last!
    }

    func snapshot(since: TimeInterval? = nil) -> [[String: Any]] {
        load()
        let cutoff = max(Date().timeIntervalSince1970 - retention, since ?? -.greatestFiniteMagnitude)
        return records.filter { $0.t >= cutoff }.map { $0.json }
    }

    /// 与采样在同一串行队列执行，避免旧的内存记录在下一次保存时恢复。
    func clear(keepingDays: Int = 0) throws {
        load()
        let cutoff = Date().timeIntervalSince1970 - Double(keepingDays) * 86400
        records = keepingDays > 0 ? records.filter { $0.t >= cutoff } : []
        if records.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        } else {
            try JSONEncoder().encode(records).write(to: url, options: .atomic)
        }
        loaded = true
        lastSample = nil
        lastSave = .distantPast
        dirty = false
    }

    func saveIfNeeded(force: Bool = false) {
        guard dirty, force || Date().timeIntervalSince(lastSave) >= 60 else { return }
        do {
            try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
            try JSONEncoder().encode(records).write(to: url, options: .atomic)
            lastSave = Date()
            dirty = false
        } catch {
            // 历史写入失败不影响当前采样；下次采样时继续尝试。
        }
    }
}

/// 工具栏右上角的“当前程序占用”小卡片：标题在上，CPU 和内存在下。
/// macOS 26 上用系统玻璃材质，与工具栏按钮的底座一致；更早的系统用浅色圆角底。
final class UsageCard: NSView {
    let title = NSTextField(labelWithString: "当前程序占用")
    let value = NSTextField(labelWithString: "CPU –  内存 –")
    private let content = NSView()
    var onOpen: (() -> Void)?
    private let openButton = NSButton(title: "", target: nil, action: nil)

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 188, height: 36))
        title.font = .systemFont(ofSize: 10, weight: .medium)
        title.textColor = .secondaryLabelColor
        value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        value.textColor = .secondaryLabelColor
        value.lineBreakMode = .byClipping
        let stack = NSStackView(views: [title, value])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        content.autoresizingMask = [.width, .height]
        let host: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = 18
            glass.contentView = content
            host = glass
        } else {
            content.wantsLayer = true
            content.layer?.cornerRadius = 10
            host = content
        }
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor), host.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.topAnchor.constraint(equalTo: topAnchor), host.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: 188), heightAnchor.constraint(equalToConstant: 36),
        ])
        openButton.isBordered = false
        openButton.target = self
        openButton.action = #selector(openDetails)
        openButton.setAccessibilityLabel("打开 MacPulse 程序占用")
        openButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(openButton)
        NSLayoutConstraint.activate([
            openButton.leadingAnchor.constraint(equalTo: leadingAnchor), openButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            openButton.topAnchor.constraint(equalTo: topAnchor), openButton.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func openDetails() { onOpen?() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if #available(macOS 26.0, *) { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            content.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.12).cgColor
        }
    }

    func show(cpu: String?, mem: String) {
        openButton.setAccessibilityLabel("MacPulse 程序占用，CPU \(cpu ?? "未知")，内存 \(mem)。点击查看历史。")
        let dim: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.secondaryLabelColor, .font: value.font!]
        let strong: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.labelColor,
                                                     .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)]
        let text = NSMutableAttributedString(string: "CPU ", attributes: dim)
        text.append(NSAttributedString(string: cpu ?? "–", attributes: strong))
        text.append(NSAttributedString(string: "  内存 ", attributes: dim))
        text.append(NSAttributedString(string: mem, attributes: strong))
        value.attributedStringValue = text
    }
}

/// 可以直接拖进“系统设置 → 完全磁盘访问权限”列表的 App 图标
final class DragAppView: NSView, NSDraggingSource {
    let url: URL
    let icon: NSImage

    init(url: URL) {
        self.url = url
        icon = NSWorkspace.shared.icon(forFile: url.path)
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: 108))
        toolTip = "把这个图标拖进系统设置的「完全磁盘访问权限」列表"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { NSSize(width: 220, height: 108) }
    private var iconRect: NSRect { NSRect(x: (bounds.width - 64) / 2, y: 32, width: 64, height: 64) }

    override func draw(_ dirtyRect: NSRect) {
        let box = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 12, yRadius: 12)
        NSColor.controlAccentColor.withAlphaComponent(0.07).setFill()
        box.fill()
        box.setLineDash([5, 4], count: 2, phase: 0)
        box.lineWidth = 1.5
        NSColor.controlAccentColor.withAlphaComponent(0.55).setStroke()
        box.stroke()
        icon.draw(in: iconRect)
        let label = "拖动我 · MacPulse" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .medium),
                                                    .foregroundColor: NSColor.secondaryLabelColor]
        let size = label.size(withAttributes: attrs)
        label.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: 11), withAttributes: attrs)
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    override func mouseDown(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(iconRect, contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

/// 授权引导窗口：打开系统设置、拖入图标，并自动检测授权是否生效
final class PermissionGuide: NSObject, NSWindowDelegate {
    let window: NSWindow
    let statusLabel = NSTextField(labelWithString: "")
    let spinner = NSProgressIndicator()
    let primary = NSButton(title: "打开系统设置", target: nil, action: nil)
    var timer: Timer?
    var granted = false
    let onScan: () -> Void

    init(onScan: @escaping () -> Void) {
        self.onScan = onScan
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 480),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "完全磁盘访问权限"
        window.isReleasedWhenClosed = false
        window.delegate = self

        let width: CGFloat = 472
        func wrapping(_ text: String, size: CGFloat = 13, color: NSColor = .labelColor) -> NSTextField {
            let f = NSTextField(wrappingLabelWithString: text)
            f.font = .systemFont(ofSize: size)
            f.textColor = color
            f.isSelectable = false
            f.preferredMaxLayoutWidth = width
            f.widthAnchor.constraint(equalToConstant: width).isActive = true
            return f
        }
        let title = NSTextField(labelWithString: "让 MacPulse 统计所有文件夹")
        title.font = .systemFont(ofSize: 18, weight: .semibold)
        let body = wrapping("邮件、信息、Safari、废纸篓等位置受 macOS 保护，需要「完全磁盘访问权限」才能统计它们占用的空间。"
                            + "MacPulse 只读取文件大小，不读取文件内容，也不会修改或删除任何文件。",
                            color: .secondaryLabelColor)
        let steps = wrapping("1. 点下面的「打开系统设置」\n"
                             + "2. 把下方的 MacPulse 图标拖进系统设置右侧的列表\n"
                             + "    （也可以点列表下方的 +，在「应用程序」里选择 MacPulse）\n"
                             + "3. 确认 MacPulse 旁边的开关已打开")
        let note = wrapping("如果列表里已经有 MacPulse，开关也开着，这里却一直没有变化：选中它点 − 删除，再重新拖入一次。",
                            size: 12, color: .tertiaryLabelColor)

        let drag = DragAppView(url: Bundle.main.bundleURL)
        let dragRow = NSStackView(views: [drag])
        dragRow.widthAnchor.constraint(equalToConstant: width).isActive = true
        dragRow.alignment = .centerY
        dragRow.distribution = .gravityAreas

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        statusLabel.font = .systemFont(ofSize: 13, weight: .medium)
        let statusRow = NSStackView(views: [spinner, statusLabel])
        statusRow.spacing = 8

        let later = NSButton(title: "稍后", target: self, action: #selector(closeWindow))
        later.keyEquivalent = "\u{1b}"
        primary.target = self
        primary.action = #selector(primaryClicked)
        primary.keyEquivalent = "\r"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [spacer, later, primary])
        buttons.widthAnchor.constraint(equalToConstant: width).isActive = true

        let stack = NSStackView(views: [title, body, steps, dragRow, note, statusRow, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.setCustomSpacing(6, after: title)
        stack.setCustomSpacing(18, after: note)
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 20, right: 24)
        window.contentView = stack
        window.center()
    }

    func show() {
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        timer?.invalidate()
        if !granted {
            timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.refresh() }
        }
    }

    func refresh() {
        granted = hasFullDiskAccess()
        if granted {
            timer?.invalidate()
            spinner.stopAnimation(nil)
            statusLabel.stringValue = "✅ 已获得完全磁盘访问权限，可以开始完整扫描了"
            statusLabel.textColor = .systemGreen
            primary.title = "立即扫描"
        } else {
            spinner.startAnimation(nil)
            statusLabel.stringValue = "正在等待授权…授权后这里会自动更新"
            statusLabel.textColor = .secondaryLabelColor
            primary.title = "打开系统设置"
        }
    }

    @objc func primaryClicked() {
        if granted {
            window.close()
            onScan()
        } else {
            NSWorkspace.shared.open(fdaURL)
        }
    }

    @objc func closeWindow() { window.close() }

    func windowWillClose(_ note: Notification) { timer?.invalidate() }
}

/// 菜单栏面板中的网页：本程序未激活时第一次点按也能直接响应
final class PanelWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 常驻写入器在后台串行队列接收样本，避免每秒启动 Python 或在主线程写磁盘。
final class PerformanceRecorder {
    private let queue = DispatchQueue(label: "local.macpulse.performance-history", qos: .utility)
    private var process: Process?
    private var input: FileHandle?
    private var retiringProcesses: [Process] = []
    private var retryAfter = Date.distantPast
    private var pausedForMaintenance = false
    private let onEvent: ([String: Any]) -> Void

    init(onEvent: @escaping ([String: Any]) -> Void) { self.onEvent = onEvent }

    func record(_ json: String) {
        queue.async { [self] in
            guard !pausedForMaintenance, ensureRunning(), let bytes = (json + "\n").data(using: .utf8) else { return }
            if !writeSample(bytes) { stop(); retryAfter = Date().addingTimeInterval(10) }
        }
    }

    /// 完整进程快照可能超过管道容量；记录偏移，避免短写截断一行 JSON。
    /// 仅在后台队列等待，并给数据库繁忙或停止读取的子进程设置明确上限。
    private func writeSample(_ bytes: Data) -> Bool {
        guard let input = input else { return false }
        let fd = input.fileDescriptor
        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        return bytes.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                if DispatchTime.now().uptimeNanoseconds >= deadline { return false }
                let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if written > 0 { offset += written; continue }
                if written == 0 { return false }
                if errno == EINTR { continue }
                guard errno == EAGAIN || errno == EWOULDBLOCK else { return false }
                var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&descriptor, 1, 20)
                if ready < 0 && errno != EINTR { return false }
                if ready > 0 && descriptor.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { return false }
            }
            return true
        }
    }

    private func ensureRunning() -> Bool {
        if process?.isRunning == true { return true }
        guard Date() >= retryAfter else { return false }
        stop()
        let p = Process(), pipe = Pipe(), output = Pipe()
        p.executableURL = URL(fileURLWithPath: pythonPath)
        p.arguments = [scriptPath, "app", "perf-record"]
        p.environment = pythonEnvironment()
        p.standardInput = pipe
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { [weak self] ended in
            guard let self = self else { return }
            self.queue.async {
                guard self.process === ended else { return }
                self.stop()
                self.retryAfter = Date().addingTimeInterval(10)
            }
        }
        var buffer = Data()
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { handle.readabilityHandler = nil; return }
            buffer.append(chunk)
            while let end = buffer.firstIndex(of: 10) {
                let line = buffer.subdata(in: buffer.startIndex..<end)
                buffer.removeSubrange(buffer.startIndex...end)
                if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                   let event = obj["event"] as? [String: Any] { self?.onEvent(event) }
            }
        }
        do {
            try p.run()
            process = p
            input = pipe.fileHandleForWriting
            // 数据库短时繁忙或写入器异常时，满管道也不能卡住退出队列。
            let fd = pipe.fileHandleForWriting.fileDescriptor
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else {
                stop()
                retryAfter = Date().addingTimeInterval(10)
                return false
            }
            return true
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            retryAfter = Date().addingTimeInterval(30)
            return false
        }
    }

    private func stop(waitForExit: Bool = false) {
        let endingProcess = process
        try? input?.close()
        input = nil
        // EOF 使写入器提交最后一个时间桶，然后自行退出。
        retiringProcesses.removeAll { !$0.isRunning }
        if let endingProcess = endingProcess, endingProcess.isRunning { retiringProcesses.append(endingProcess) }
        if waitForExit {
            // 失败后仍在处理 EOF 的写入器也必须结束，避免清除历史后写回旧时间桶。
            let deadline = Date().addingTimeInterval(3)
            while retiringProcesses.contains(where: { $0.isRunning }) && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            for ending in retiringProcesses where ending.isRunning {
                // A stalled writer must not restore a buffered bucket after cleanup.
                _ = kill(ending.processIdentifier, SIGKILL)
                ending.waitUntilExit()
            }
            retiringProcesses.removeAll()
        } else if let endingProcess = endingProcess {
            // 失败的流只短暂等待 EOF 提交；之后强制回收，不能拖延维护或退出。
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                if endingProcess.isRunning { _ = kill(endingProcess.processIdentifier, SIGKILL) }
            }
        }
        process = nil
    }

    func shutdown() { queue.sync { stop(waitForExit: true) } }

    func pauseForMaintenance(completion: @escaping () -> Void) {
        queue.async { [self] in
            pausedForMaintenance = true
            stop(waitForExit: true)
            DispatchQueue.main.async(execute: completion)
        }
    }

    func resumeAfterMaintenance() {
        queue.async { [self] in pausedForMaintenance = false; retryAfter = .distantPast }
    }
}

/// 旧异常快照没有 app_path；只按已安装应用的明确别名找图标，不用可能已复用的 PID。
final class ProcessApplicationIndex {
    private let roots: [URL]
    private var aliases: [String: Set<String>] = [:]
    private var applications: [URL] = []
    private var helperAliases: [String: Set<String>]?
    private var indexedAt = Date.distantPast

    init(roots: [URL] = [URL(fileURLWithPath: "/Applications"),
                         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
                         URL(fileURLWithPath: "/System/Applications"),
                         URL(fileURLWithPath: "/System/Library/CoreServices")]) {
        self.roots = roots
    }

    private func key(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private func names(of url: URL) -> [String] {
        let bundle = Bundle(url: url)
        var names = [url.deletingPathExtension().lastPathComponent]
        for info in [bundle?.infoDictionary, bundle?.localizedInfoDictionary] {
            for field in ["CFBundleDisplayName", "CFBundleName", "CFBundleExecutable"] {
                if let name = info?[field] as? String { names.append(name) }
            }
        }
        return names.map(key).filter { !$0.isEmpty }
    }

    private func skipChildren(of url: URL, in entries: FileManager.DirectoryEnumerator) {
        let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        // Enumerator 不跟随符号链接；对它调用 skipDescendants 会跳过后续的真实目录。
        if info?.isDirectory == true && info?.isSymbolicLink != true { entries.skipDescendants() }
    }

    private func refresh(at now: Date) {
        guard now.timeIntervalSince(indexedAt) >= 60 else { return }
        indexedAt = now
        aliases.removeAll(keepingCapacity: true)
        applications.removeAll(keepingCapacity: true)
        helperAliases = nil
        for root in roots {
            guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                                                               options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in entries where url.pathExtension.lowercased() == "app" {
                // 辅助进程归属外层应用，避免把包内 Helper 当作单独安装的 App。
                skipChildren(of: url, in: entries)
                applications.append(url)
                for name in names(of: url) { aliases[name, default: []].insert(url.path) }
            }
        }
    }

    private func helperPaths(for name: String) -> Set<String>? {
        if helperAliases == nil {
            var index: [String: Set<String>] = [:]
            for app in applications {
                for directory in ["Contents/Frameworks", "Contents/Helpers"] {
                    guard let entries = FileManager.default.enumerator(at: app.appendingPathComponent(directory),
                        includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
                    for case let url as URL in entries {
                        if url.pathExtension.lowercased() == "app" {
                            skipChildren(of: url, in: entries)
                            // 如 ChatGPT 包内的 Codex (Renderer)，别名仍指向外层应用。
                            for alias in names(of: url) { index[alias, default: []].insert(app.path) }
                        } else if ["Resources", "Libraries", "Headers", "Modules"].contains(url.lastPathComponent)
                            || ["lproj", "bundle", "xpc", "dSYM"].contains(url.pathExtension) {
                            skipChildren(of: url, in: entries)
                        }
                    }
                }
            }
            helperAliases = index
        }
        return helperAliases?[name]
    }

    func applicationPath(for name: String, at now: Date = Date()) -> String? {
        guard !name.isEmpty, name.count <= 256 else { return nil }
        refresh(at: now)
        let exact = key(name)
        if let matches = aliases[exact] { return matches.count == 1 ? matches.first : nil }
        if let matches = helperPaths(for: exact) { return matches.count == 1 ? matches.first : nil }
        var base = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Chromium/Electron 角色后缀，如 “Lark Helper (Renderer)” 和 “Codex (Renderer)”。
        while let role = base.range(of: #"\s+\([^()]*\)$"#, options: .regularExpression) {
            base.removeSubrange(role)
        }
        if let helper = base.range(of: #"\s+Helper$"#, options: [.regularExpression, .caseInsensitive]) {
            base.removeSubrange(helper)
        }
        guard let matches = aliases[key(base)], matches.count == 1 else { return nil }
        return matches.first
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSToolbarDelegate,
                         WKNavigationDelegate, WKScriptMessageHandler, NSMenuDelegate, NSPopoverDelegate, UNUserNotificationCenterDelegate {
    var window: NSWindow!
    var web: WKWebView!
    var statusItem: NSStatusItem!
    var busyText: String?                    // 临时状态（如“正在删除…”），优先显示在窗口副标题里
    var processIconCache: [String: String] = [:]
    let processApplicationIndex = ProcessApplicationIndex()
    let usageCard = UsageCard()
    let usage = UsageSampler()
    let usageHistory = UsageHistory()
    let usageQueue = DispatchQueue(label: "local.macpulse.usage", qos: .utility)
    lazy var performanceRecorder = PerformanceRecorder { [weak self] event in self?.notifyPerformanceEvent(event) }
    var usageTimer: Timer?
    var usageSampling = false
    var usageLastSample = Date.distantPast
    var usageHistoryOn = false
    var latestUsage: [String: Any]?
    var scanItem: NSToolbarItem?
    var scanProcess: Process?
    var scanStarted = Date()
    var lastReportMTime: Date?
    var tickTimer: Timer?
    var freeMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    var scanMenuItem = NSMenuItem(title: "立即扫描", action: #selector(startScan), keyEquivalent: "")
    var guide: PermissionGuide?
    var deletedPaths: [[String: Any]] = []  // 本次运行中删除过的项目，刷新报告后继续标记
    var perfProc: Process?                   // 性能监控组件
    var perfArgs: [String] = []              // 当前运行参数，参数变化时才重启组件
    var monitoringActivity: NSObjectProtocol?
    var pageOn = false                       // “性能监控”页面是否可见
    var mainWebReady = false
    var pendingPerformanceAppKey: String?
    var preferences = MonitorPreferences(readConfig())
    var barPhase = 0
    var barCycleTimer: Timer?
    var barCards: [String] {
        let groups = preferences.menubarGroups
        return groups.isEmpty ? [] : groups[barPhase % groups.count]
    }
    var panelCards: [String] { preferences.monitored }
    var mainWindowOpen = false
    var alertFree = alertFreeBytes()
    var latest: [String: Any] = [:]          // 最近一次性能采样
    var history: [String] = []               // 最近的采样（JSON），打开面板时用于绘制小图
    let contextMenu = NSMenu()               // 右键菜单
    var popover: NSPopover?                  // 点按菜单栏图标弹出的面板
    var panelWeb: PanelWebView?
    var panelReady = false
    var panelOpen = false
    var panelHeight: CGFloat = 480
    var panelMonitors: [Any] = []
    var panelRelease: Timer?
    var restoreScript = ""                   // 重新载入报告时恢复浏览位置
    var rebuildingReport = false
    var storageCleaning = false
    var activeAppCleanerScans = 0
    var activeAIRequests = 0

    // MARK: 启动

    func applicationDidFinishLaunching(_ note: Notification) {
        signal(SIGPIPE, SIG_IGN)
        UNUserNotificationCenter.current().delegate = self
        buildMainMenu()
        buildWindow()
        buildStatusItem()
        configureUsageHistory(readConfig())
        loadReport()
        lastReportMTime = reportMTime()
        updateStatusLine()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.tick() }
        usageTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.updateUsage() }
        usageTimer?.tolerance = 0.5
        showWindow()
        updateUsage()
        // 没有完全磁盘访问权限（或命令行要求）时，打开授权引导
        if CommandLine.arguments.contains("--permission") || !hasFullDiskAccess() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.openPermission() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow()
        return true
    }

    // MARK: 窗口

    func buildWindow() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(self, name: "macpulse")
        web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = self

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 860),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "MacPulse"
        window.subtitle = ""   // 显示报告更新时间、扫描进度（见 updateStatusLine）
        window.minSize = NSSize(width: 720, height: 520)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = web
        window.setFrameAutosaveName("MacPulseMain")
        if !window.setFrameUsingName("MacPulseMain") { window.center() }

        let toolbar = NSToolbar(identifier: "MacPulseToolbar")
        toolbar.delegate = self
        // 与 macOS 自带应用一致：只显示图标（悬停显示说明）；右键工具栏可以改成“图标和文本”，选择会被记住
        toolbar.displayMode = .iconOnly
        toolbar.autosavesConfiguration = true
        window.toolbar = toolbar
        usageCard.onOpen = { [weak self] in self?.openUsagePage() }
        if !toolbar.items.contains(where: { $0.itemIdentifier == usageID }) { toolbar.insertItem(withItemIdentifier: usageID, at: toolbar.items.count) }
        window.toolbarStyle = .unified

    }

    @objc func showWindow() {
        mainWindowOpen = true
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if mainWebReady { sendJS("mpWindowShown", []) }
    }

    func windowWillClose(_ note: Notification) {
        guard note.object as? NSWindow === window else { return }
        mainWindowOpen = false
        updateActivationPolicy()
        stopPerf()
    }

    func updateActivationPolicy() {
        NSApp.setActivationPolicy(preferences.lightweightMode && !mainWindowOpen ? .accessory : .regular)
    }

    func applicationWillTerminate(_ note: Notification) {
        killMonitor()
        performanceRecorder.shutdown()
        barCycleTimer?.invalidate()
        usageTimer?.invalidate()
        usageQueue.sync { usageHistory.saveIfNeeded(force: true) }
    }

    // MARK: 工具栏

    let scanID = NSToolbarItem.Identifier("scan")
    let usageID = NSToolbarItem.Identifier("usage")
    let refreshID = NSToolbarItem.Identifier("refresh")
    let browserID = NSToolbarItem.Identifier("browser")
    let folderID = NSToolbarItem.Identifier("folder")

    func toolbarDefaultItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, scanID, refreshID, folderID, browserID, .space, usageID]
    }

    func toolbarAllowedItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(t) + [.space]
    }

    func toolbar(_ t: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        func button(_ label: String, _ symbol: String, _ action: Selector, _ tip: String) {
            item.label = label
            item.paletteLabel = label
            item.toolTip = tip
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            item.target = self
            item.action = action
            item.isBordered = true
        }
        switch id {
        case scanID:
            button("立即扫描", "arrow.triangle.2.circlepath", #selector(startScan), "重新统计各目录的大小（需要几分钟）")
            scanItem = item
        case refreshID:
            button("刷新", "arrow.clockwise", #selector(refreshReport), "重新载入报告")
        case folderID:
            button("数据目录", "folder", #selector(openDataFolder), "在 Finder 中打开 MacPulse 的应用支持目录")
        case browserID:
            button("浏览器", "safari", #selector(openInBrowser), "在浏览器中打开报告")
        case usageID:
            item.view = usageCard
            item.label = "程序占用"
            item.paletteLabel = "MacPulse 程序占用"
        default:
            return nil
        }
        return item
    }

    // MARK: 菜单栏常驻

    func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem.button else { return }
        button.imagePosition = .imageOnly
        button.target = self
        button.action = #selector(statusClicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        // 点按打开面板；右键（或按住 Control 点按）显示菜单
        contextMenu.delegate = self
        freeMenuItem.isEnabled = false
        contextMenu.addItem(freeMenuItem)
        contextMenu.addItem(.separator())
        contextMenu.addItem(withTitle: "打开 MacPulse 窗口", action: #selector(showWindow), keyEquivalent: "").target = self
        contextMenu.addItem(withTitle: "打开性能监控", action: #selector(openPerfPage), keyEquivalent: "").target = self
        scanMenuItem.target = self
        contextMenu.addItem(scanMenuItem)
        contextMenu.addItem(.separator())
        contextMenu.addItem(withTitle: "退出 MacPulse", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        configureBarCycle()
        updateFreeSpace()
        refreshMonitor()
    }

    func configureBarCycle() {
        barCycleTimer?.invalidate()
        barCycleTimer = nil
        barPhase = 0
        guard preferences.menubarVisible, preferences.menubarGroups.count > 1 else { return }
        let timer = Timer(timeInterval: preferences.cycleSeconds, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.barPhase = (self.barPhase + 1) % self.preferences.menubarGroups.count
            self.updateStatusTitle()
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        barCycleTimer = timer
    }

    @objc func statusClicked(_ sender: NSStatusBarButton) {
        let e = NSApp.currentEvent
        if e?.type == .rightMouseUp || e?.modifierFlags.contains(.control) == true {
            popover?.performClose(nil)
            updateFreeSpace()
            statusItem.menu = contextMenu
            sender.performClick(nil)
            statusItem.menu = nil
        } else {
            togglePanel()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === contextMenu { statusItem.menu = nil }
    }

    @objc func openPerfPage() {
        showWindow()
        web.evaluateJavaScript("window.mpShowPage && window.mpShowPage('perf')")
    }

    @objc func openUsagePage() {
        showWindow()
        web.evaluateJavaScript("window.mpShowUsage && window.mpShowUsage()")
    }

    func updateFreeSpace() {
        if let d = diskSpace() {
            let low = d.free < alertFree
            let pct = Int(((d.total - d.free) / d.total * 100).rounded())
            freeMenuItem.title = "可用 \(formatBytes(d.free))，共 \(formatBytes(d.total))（已用 \(pct)%）" + (low ? " · 空间不足" : "")
        } else {
            freeMenuItem.title = "磁盘空间暂不可用"
        }
        statusItem.button?.toolTip = "MacPulse · 点击打开监控面板，右键打开菜单"
        updateStatusTitle()
    }

    /// 菜单栏：小标题在上、数值在下；网络为上传 / 下载两行。
    /// 小标题与上行速率、数值与下行速率分别共用同一条基线；每项按最大可能宽度固定占位，数值变化时不会左右移动。
    func updateStatusTitle() {
        guard let button = statusItem.button else { return }
        statusItem.isVisible = preferences.menubarVisible
        if barCards.isEmpty {
            // 单色脉搏标志，表示系统监控，与存储设备图标区分。
            let image = NSImage(size: NSSize(width: 20, height: 18), flipped: false) { _ in
                NSColor.black.setStroke()
                let pulse = NSBezierPath()
                pulse.lineWidth = 1.8
                pulse.lineCapStyle = .round
                pulse.lineJoinStyle = .round
                pulse.move(to: NSPoint(x: 1, y: 9))
                for point in [NSPoint(x: 5, y: 9), NSPoint(x: 8, y: 15), NSPoint(x: 11, y: 3),
                              NSPoint(x: 14, y: 9), NSPoint(x: 19, y: 9)] { pulse.line(to: point) }
                pulse.stroke()
                return true
            }
            image.isTemplate = true
            image.accessibilityDescription = "MacPulse 系统监控"
            button.image = image
            return
        }
        let dark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let ink: NSColor = dark ? .white : .black
        let capAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 7, weight: .regular), .foregroundColor: ink]
        let valAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                                                       .foregroundColor: ink]
        let rateAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular),
                                                        .foregroundColor: ink]
        let upColor = NSColor(srgbRed: 0.92, green: 0.41, blue: 0.20, alpha: 1)    // 与页面中“上传”同色
        let downColor = NSColor(srgbRed: 0.16, green: 0.47, blue: 0.84, alpha: 1)  // 与页面中“下载”同色
        // 各行文字的基线与圆点位置：下行速率与数值同一基线，圆点与所在行的文字垂直居中
        let capBase: CGFloat = 14, valBase: CGFloat = 3, rateHigh: CGFloat = 12, rateLow: CGFloat = 3
        let dotHigh: CGFloat = 12.7, dotLow: CGFloat = 3.7
        func num(_ g: String, _ k: String) -> Double? { (latest[g] as? [String: Any])?[k] as? Double }
        func pct(_ v: Double?) -> String { v.map { String(format: "%.0f%%", min(100, max(0, $0))) } ?? "--" }
        enum Seg { case stat(String, String, Bool), rates(Double?, Double?) }
        var segs: [Seg] = []
        for id in barCards {
            switch id {
            case "cpu": segs.append(.stat("CPU", pct(num("cpu", "total")), false))
            case "mem":
                let u = num("mem", "used"), t = num("mem", "total") ?? 0
                segs.append(.stat("RAM", pct(u.map { t > 0 ? $0 / t * 100 : 0 }), false))
            case "disk":
                let d = diskSpace()
                segs.append(.stat("SSD", pct(d.map { ($0.total - $0.free) / $0.total * 100 }), d.map { $0.free < alertFree } ?? false))
            case "net": segs.append(.rates(num("net", "tx"), num("net", "rx")))
            case "gpu": segs.append(.stat("GPU", pct((latest["gpu"] as? [[String: Any]])?.first?["util"] as? Double), false))
            case "sensors":
                let temps = (latest["sensors"] as? [String: Any])?["temperatures"] as? [[String: Any]] ?? []
                let highest = temps.compactMap { $0["celsius"] as? Double }.max()
                segs.append(.stat("TEMP", highest.map { String(format: "%.0f°", $0) } ?? "--", (highest ?? 0) >= 90))
            case "battery": segs.append(.stat("BAT", pct(num("battery", "percentage")), false))
            default: break
            }
        }
        func width(_ s: String, _ a: [NSAttributedString.Key: Any]) -> CGFloat { ceil((s as NSString).size(withAttributes: a).width) }
        let dot: CGFloat = 5, dotGap: CGFloat = 4, gap: CGFloat = 10, height: CGFloat = 22
        // 按两位数占位（与 Stats 相同的紧凑间距），出现 100% 时才加宽
        let pctW = width("99%", valAttrs), rateW = width("999 MB/s", rateAttrs)
        let widths: [CGFloat] = segs.map {
            switch $0 {
            case let .stat(cap, val, _): return max(width(cap, capAttrs), pctW, width(val, valAttrs))
            case .rates: return dot + dotGap + rateW
            }
        }
        let total = widths.reduce(0, +) + gap * CGFloat(max(0, segs.count - 1))
        let image = NSImage(size: NSSize(width: total, height: height), flipped: false) { _ in
            var x: CGFloat = 0
            for (i, seg) in segs.enumerated() {
                switch seg {
                case let .stat(cap, val, alert):
                    // 不带 .usesLineFragmentOrigin 时，矩形原点即文字基线
                    (cap as NSString).draw(with: NSRect(x: x, y: capBase, width: widths[i], height: 9), options: [], attributes: capAttrs)
                    var a = valAttrs
                    if alert { a[.foregroundColor] = NSColor.systemRed }
                    (val as NSString).draw(with: NSRect(x: x, y: valBase, width: widths[i], height: 13), options: [], attributes: a)
                case let .rates(up, down):
                    for (base, dy, item) in [(rateHigh, dotHigh, (up, upColor)), (rateLow, dotLow, (down, downColor))] {
                        ((item.0 ?? 0) >= 1000 ? item.1 : ink.withAlphaComponent(0.35)).setFill()
                        NSBezierPath(ovalIn: NSRect(x: x, y: dy, width: dot, height: dot)).fill()
                        let t = item.0.map(barRate) ?? "--"
                        let tw = width(t, rateAttrs)
                        (t as NSString).draw(with: NSRect(x: x + widths[i] - tw, y: base, width: tw, height: 11), options: [], attributes: rateAttrs)
                    }
                }
                x += widths[i] + gap
            }
            return true
        }
        image.isTemplate = false
        button.image = image
    }

    // MARK: 菜单栏面板

    var panelURL: URL {
        URL(fileURLWithPath: (scriptPath as NSString).deletingLastPathComponent).appendingPathComponent("app/panel.html")
    }

    func togglePanel() {
        if let p = popover, p.isShown { p.performClose(nil); return }
        guard let button = statusItem.button else { return }
        panelRelease?.invalidate()
        panelRelease = nil
        if popover == nil {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.userContentController.add(self, name: "macpulse")
            let w = PanelWebView(frame: NSRect(x: 0, y: 0, width: 360, height: panelHeight), configuration: config)
            w.setValue(false, forKey: "drawsBackground")
            let vc = NSViewController()
            vc.view = w
            let p = NSPopover()
            p.contentViewController = vc
            p.contentSize = NSSize(width: 360, height: panelHeight)
            p.behavior = .applicationDefined
            p.animates = true
            p.delegate = self
            popover = p
            panelWeb = w
            panelReady = false
            w.loadFileURL(panelURL, allowingReadAccessTo: panelURL.deletingLastPathComponent())
        }
        panelOpen = true
        refreshMonitor()
        popover?.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if panelReady { sendPanelInit() }
        // 点按面板以外的位置时关闭（不激活本程序，以免把主窗口带到最前）
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            self?.popover?.performClose(nil)
        }) { panelMonitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] e in
            guard let self = self else { return e }
            if e.window !== self.popover?.contentViewController?.view.window && e.window !== self.statusItem.button?.window {
                self.popover?.performClose(nil)
            }
            return e
        }) { panelMonitors.append(l) }
    }

    func popoverDidClose(_ note: Notification) {
        panelOpen = false
        panelMonitors.forEach { NSEvent.removeMonitor($0) }
        panelMonitors = []
        refreshMonitor()
        // 一分钟内没有再次打开就释放面板的网页进程，节省内存
        panelRelease = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in
            guard let self = self, !self.panelOpen else { return }
            self.popover = nil
            self.panelWeb = nil
            self.panelReady = false
        }
    }

    func sendPanelInit() {
        let cfg: [String: Any] = ["cards": panelCards, "alertFree": alertFree, "lightweightMode": preferences.lightweightMode]
        guard let w = panelWeb, let data = try? JSONSerialization.data(withJSONObject: cfg),
              let json = String(data: data, encoding: .utf8) else { return }
        w.evaluateJavaScript("window.mpPanelInit && window.mpPanelInit(\(json), [\(history.joined(separator: ","))])")
        sendPanelUsageHistory()
        updateUsage(force: true)
    }

    func sendPanelUsageHistory() {
        guard panelOpen, panelReady, let target = panelWeb else { return }
        usageQueue.async { [weak self] in
            guard let self = self else { return }
            let rows = self.usageHistory.snapshot(since: Date().timeIntervalSince1970 - 600)
            DispatchQueue.main.async {
                guard self.panelOpen, self.panelReady, self.panelWeb === target else { return }
                self.sendJS("mpPanelUsageHistory", [rows, self.latestUsage as Any? ?? NSNull()], to: target)
            }
        }
    }

    func resizePanel(_ h: Double) {
        guard let p = popover else { return }
        let maxH = ((statusItem.button?.window?.screen ?? NSScreen.main)?.visibleFrame.height ?? 800) - 24
        panelHeight = min(max(120, CGFloat(h)), maxH)
        if abs(p.contentSize.height - panelHeight) > 0.5 { p.contentSize = NSSize(width: 360, height: panelHeight) }
    }

    // MARK: 结束进程

    /// 与性能监控组件相同的取名方式（proc_name 最长 32 字节，过长时用可执行文件名）
    func processName(_ pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: 256)
        proc_name(pid, &buf, UInt32(buf.count))
        var name = String(cString: buf)
        if name.isEmpty || name.utf8.count >= 31 {
            var path = [CChar](repeating: 0, count: 4096)
            if proc_pidpath(pid, &path, UInt32(path.count)) > 0 {
                let full = (String(cString: path) as NSString).lastPathComponent
                if full.count >= name.count { name = full }
            }
        }
        return name
    }

    func processStart(_ pid: pid_t) -> String? {
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size else { return nil }
        return "\(bsd.pbi_start_tvsec):\(bsd.pbi_start_tvusec)"
    }

    func sendKillResult(_ name: String, _ ok: Bool, _ error: String) {
        let result: [Any] = [name, ok, error]
        sendJS("mpKillResult", result)
        if let panel = panelWeb { sendJS("mpKillResult", result, to: panel) }
    }

    func presentProcessConfirmation(_ alert: NSAlert, fromPanel: Bool,
                                    completion: @escaping (NSApplication.ModalResponse) -> Void) {
        // 菜单栏可以在主窗口关闭时使用，因此不依赖主窗口的 sheet。
        if fromPanel { completion(alert.runModal()) }
        else { alert.beginSheetModal(for: window, completionHandler: completion) }
    }

    func requestKill(pid: pid_t, name: String, start: String?, fromPanel: Bool = false) {
        let critical: Set<String> = ["kernel_task", "launchd", "WindowServer", "loginwindow", "logd", "opendirectoryd",
                                     "configd", "securityd", "coreservicesd", "notifyd", "UserEventAgent", "powerd", "syslogd"]
        if pid <= 1 || pid == getpid() || critical.contains(name) {
            let reason = pid == getpid() ? "这是 MacPulse 本身。" : "这是 macOS 的核心进程，结束后可能导致系统异常或注销。"
            showAlert("不能结束「\(name)」", reason)
            sendKillResult(name, false, reason)
            return
        }
        let current = processName(pid)
        let identity = processStart(pid)
        guard let identity = identity, start == nil || start == identity else {
            sendKillResult(name, false, "进程已退出或发生变化，请等待列表刷新。")
            return
        }
        if critical.contains(current) {
            showAlert("不能结束「\(current)」", "这是 macOS 的核心进程。")
            sendKillResult(name, false, "这是 macOS 的核心进程。")
            return
        }
        guard !current.isEmpty, current == name || name.hasPrefix(current) || current.hasPrefix(name) else {
            sendKillResult(name, true, "")   // 进程已退出（或 PID 已被其他进程使用）
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "结束进程「\(name)」？"
        alert.informativeText = "PID \(pid)。该进程中未保存的内容将会丢失。"
        let ok = alert.addButton(withTitle: "结束进程")
        ok.hasDestructiveAction = true
        alert.addButton(withTitle: "取消")
        presentProcessConfirmation(alert, fromPanel: fromPanel) { [weak self] resp in
            guard resp == .alertFirstButtonReturn else { self?.sendKillResult(name, false, "已取消"); return }
            self?.sendSignal(pid: pid, name: current, label: name, start: identity, sig: SIGTERM, fromPanel: fromPanel)
        }
    }

    func sendSignal(pid: pid_t, name: String, label: String, start: String, sig: Int32, fromPanel: Bool = false) {
        guard processStart(pid) == start, processName(pid) == name else {
            sendKillResult(label, false, "进程已退出或发生变化，请等待列表刷新。")
            return
        }
        if kill(pid, sig) != 0 {
            let err = errno
            if err == ESRCH { sendKillResult(label, true, ""); return }
            let reason = err == EPERM ? "该进程属于系统或其他用户，没有权限结束。" : String(cString: strerror(err))
            showAlert("无法结束「\(label)」", reason)
            sendKillResult(label, false, reason)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self = self else { return }
            let alive = kill(pid, 0) == 0 && self.processStart(pid) == start && self.processName(pid) == name
            guard alive && sig == SIGTERM else {
                self.sendKillResult(label, !alive, alive ? "未能结束「\(label)」" : "")
                return
            }
            let a = NSAlert()
            a.alertStyle = .warning
            a.messageText = "「\(label)」未响应"
            a.informativeText = "是否强制结束？进程将立即终止。"
            let force = a.addButton(withTitle: "强制结束")
            force.hasDestructiveAction = true
            a.addButton(withTitle: "取消")
            self.presentProcessConfirmation(a, fromPanel: fromPanel) { resp in
                if resp == .alertFirstButtonReturn { self.sendSignal(pid: pid, name: name, label: label, start: start, sig: SIGKILL, fromPanel: fromPanel) }
                else { self.sendKillResult(label, false, "已取消强制结束") }
            }
        }
    }

    // MARK: 主菜单

    func buildMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 MacPulse", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 MacPulse", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 MacPulse", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let fileItem = NSMenuItem()
        main.addItem(fileItem)
        let fileMenu = NSMenu(title: "文件")
        fileMenu.addItem(withTitle: "立即扫描", action: #selector(startScan), keyEquivalent: "r").target = self
        fileMenu.addItem(withTitle: "刷新报告", action: #selector(refreshReport), keyEquivalent: "R").target = self
        fileMenu.addItem(withTitle: "在浏览器中打开报告", action: #selector(openInBrowser), keyEquivalent: "").target = self
        fileMenu.addItem(withTitle: "授予完全磁盘访问权限…", action: #selector(openPermission), keyEquivalent: "").target = self
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        // 标准编辑菜单：没有这些菜单项时，⌘V 等快捷键不会传给网页中的输入框
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        let plain = editMenu.addItem(withTitle: "粘贴并匹配样式", action: #selector(NSTextView.pasteAsPlainText(_:)), keyEquivalent: "V")
        plain.keyEquivalentModifierMask = [.command, .option, .shift]
        editMenu.addItem(withTitle: "删除", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        let winItem = NSMenuItem()
        main.addItem(winItem)
        let winMenu = NSMenu(title: "窗口")
        winMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: "显示主窗口", action: #selector(showWindow), keyEquivalent: "1").target = self
        winItem.submenu = winMenu
        NSApp.mainMenu = main
    }

    // MARK: 报告

    func reportMTime() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: reportURL.path))?[.modificationDate] as? Date
    }

    func loadReport() {
        mainWebReady = false
        let ucc = web.configuration.userContentController
        ucc.removeAllUserScripts()
        let prefs = UserDefaults.standard.dictionary(forKey: "MacPulseWebPreferences") as? [String: String] ?? [:]
        let encoded = (try? JSONSerialization.data(withJSONObject: prefs)) ?? Data("{}".utf8)
        let uiScript = "window.__mpUI = " + (String(data: encoded, encoding: .utf8) ?? "{}") + ";"
        ucc.addUserScript(WKUserScript(source: uiScript + perfConfigScript() + restoreScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if FileManager.default.fileExists(atPath: reportURL.path) {
            web.loadFileURL(reportURL, allowingReadAccessTo: cacheDir)
        } else {
            rebuildReportIfNeeded()
            web.loadHTMLString("""
            <html><body style="font:15px -apple-system,'PingFang SC',sans-serif;color:#52514e;display:flex;
            align-items:center;justify-content:center;height:90vh;text-align:center">
            <div><h2 style="color:#0b0b0b;font-weight:600">还没有扫描数据</h2>
            <p>点击窗口左上角的「立即扫描」，几分钟后就能看到各目录的占用情况。</p></div></body></html>
            """, baseURL: nil)
        }
    }

    /// 缓存可随时删除；从历史数据库重建报告，无需重新遍历磁盘。
    func rebuildReportIfNeeded() {
        guard !rebuildingReport, FileManager.default.fileExists(atPath: dataDir.appendingPathComponent("history.db").path) else { return }
        rebuildingReport = true
        let p = Process()
        p.executableURL = URL(fileURLWithPath: pythonPath)
        p.arguments = [scriptPath, "report", "--no-open"]
        p.environment = pythonEnvironment()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                self?.rebuildingReport = false
                if proc.terminationStatus == 0 { self?.refreshReport() }
            }
        }
        do { try p.run() } catch { rebuildingReport = false }
    }

    /// 重新载入报告，同时保留当前浏览位置（滚动位置、正在查看的目录）
    @objc func refreshReport() {
        guard !storageCleaning, activeAppCleanerScans == 0 else { return }
        web.evaluateJavaScript("window.mpGetState ? window.mpGetState() : null") { [weak self] result, _ in
            guard let self = self else { return }
            var source = ""
            if let json = result as? String { source += "window.__mpRestore = \(json);" }
            if let data = try? JSONSerialization.data(withJSONObject: self.deletedPaths),
               let json = String(data: data, encoding: .utf8) {
                source += "window.__mpDeletedList = \(json);"
            }
            self.restoreScript = source
            self.loadReport()
        }
    }

    func tick() {
        updateStatusLine()
        if perfProc == nil && !preferences.monitored.isEmpty { refreshMonitor() }
        if Int(Date().timeIntervalSince1970) % 60 < 3 { updateFreeSpace() }
        let m = reportMTime()
        if !storageCleaning, activeAppCleanerScans == 0, scanProcess == nil, m != nil, m != lastReportMTime {
            lastReportMTime = m
            refreshReport()  // 后台任务更新了报告
        }
    }

    func updateStatusLine() {
        var text = "还没有扫描数据"
        if let busy = busyText {
            text = busy
        } else if scanProcess != nil {
            text = "正在扫描…（已进行 \(Int(Date().timeIntervalSince(scanStarted))) 秒）"
        } else if let m = reportMTime() {
            let f = DateFormatter()
            f.dateFormat = Calendar.current.isDateInToday(m) ? "今天 HH:mm" : "M月d日 HH:mm"
            text = "报告更新于 " + f.string(from: m)
        }
        if window.subtitle != text { window.subtitle = text }
    }

    // MARK: 本程序占用（主窗口与菜单栏面板）

    func updateUsage(force: Bool = false) {
        let visible = panelOpen || (window.isVisible && window.occlusionState.contains(.visible))
        guard !usageSampling, force || Date().timeIntervalSince(usageLastSample) >= (visible ? 1.5 : 9.5) else { return }
        usageSampling = true
        usageLastSample = Date()
        usageQueue.async { [weak self] in
            guard let self = self else { return }
            let s = self.usage.sample()
            let now = Date(), cores = Double(max(1, ProcessInfo.processInfo.activeProcessorCount))
            let cpu = s.cpu.map { $0 / cores }
            let record = self.usageHistory.append(at: now, cpu: cpu, mem: s.mem)
            func pct(_ v: Double) -> String { let x = v / cores; return x < 9.95 ? String(format: "%.1f%%", x) : String(format: "%.0f%%", x) }
            var tip = ["MacPulse 当前占用（CPU：整机全部核心占满为 100%；内存：实际占用）"]
            for (name, p) in s.parts {
                tip.append("\(name)：" + (s.cpu == nil ? "" : "CPU \(pct(p.cpu)) · ") + "内存 \(formatBytes(p.mem))")
            }
            let current: [String: Any] = ["t": now.timeIntervalSince1970, "details": tip.joined(separator: "\n"),
                                          "cpu": cpu.map { $0 as Any } ?? NSNull(), "mem": s.mem]
            DispatchQueue.main.async {
                self.usageSampling = false
                self.latestUsage = current
                self.usageCard.show(cpu: s.cpu.map(pct), mem: formatBytes(s.mem))
                self.usageCard.toolTip = tip.joined(separator: "\n") + "\n点击查看 MacPulse 程序占用历史"
                if self.usageHistoryOn {
                    self.sendJS("mpUsageSample", [current, record.json])
                }
                if self.panelOpen, self.panelReady, let target = self.panelWeb {
                    self.sendJS("mpPanelUsageSample", [current], to: target)
                }
            }
        }
    }

    // MARK: 扫描

    @objc func startScan() {
        guard scanProcess == nil, !storageCleaning, activeAppCleanerScans == 0 else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: pythonPath)
        p.arguments = [scriptPath, "scan"]
        var env = pythonEnvironment()
        env["PYTHONIOENCODING"] = "utf-8"
        env["PYTHONUNBUFFERED"] = "1"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        var output = ""
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if let s = String(data: d, encoding: .utf8), !s.isEmpty {
                DispatchQueue.main.async { output += s }
            }
        }
        p.terminationHandler = { proc in
            DispatchQueue.main.async {
                pipe.fileHandleForReading.readabilityHandler = nil
                self.scanFinished(status: proc.terminationStatus, output: output)
            }
        }
        do {
            try p.run()
        } catch {
            showAlert("无法开始扫描", "\(error.localizedDescription)\n\nPython：\(pythonPath)\n脚本：\(scriptPath)")
            return
        }
        scanProcess = p
        scanStarted = Date()
        scanItem?.isEnabled = false
        scanMenuItem.isEnabled = false
        scanMenuItem.title = "正在扫描…"
        updateStatusLine()
    }

    func scanFinished(status: Int32, output: String) {
        scanProcess = nil
        scanItem?.isEnabled = true
        scanMenuItem.isEnabled = true
        scanMenuItem.title = "立即扫描"
        lastReportMTime = reportMTime()
        updateStatusLine()
        updateFreeSpace()
        if status != 0 {
            showAlert("扫描没有完成", String(output.suffix(1500)))
            return
        }
        refreshReport()
    }

    func showAlert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.alertStyle = .warning
        a.runModal()
    }

    // MARK: 其他操作

    @objc func openInBrowser() {
        if FileManager.default.fileExists(atPath: reportURL.path) { NSWorkspace.shared.open(reportURL) }
    }

    @objc func openDataFolder() {
        NSWorkspace.shared.open(dataDir)
    }

    @objc func openPermission() {
        if guide == nil {
            guide = PermissionGuide(onScan: { [weak self] in self?.startScan() })
        }
        guide?.show()
    }

    // 报告页面发来的请求：在 Finder 中显示、拷贝路径、扫描、授权
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let action = body["action"] as? String else { return }
        let path = body["path"] as? String ?? ""
        switch action {
        case "uiPreference":
            guard message.webView === web, let key = body["key"] as? String, key.hasPrefix("mp-"), key.count < 80,
                  let value = body["value"] as? String, value.count < 256 else { break }
            var prefs = UserDefaults.standard.dictionary(forKey: "MacPulseWebPreferences") as? [String: String] ?? [:]
            guard prefs[key] != nil || prefs.count < 64 else { break }
            prefs[key] = value
            UserDefaults.standard.set(prefs, forKey: "MacPulseWebPreferences")
        case "reveal":
            var url = URL(fileURLWithPath: path)
            // 路径可能已被删除：退而求其次显示还存在的上级目录
            while !FileManager.default.fileExists(atPath: url.path) && url.path != "/" {
                url.deleteLastPathComponent()
            }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case "openFolder":
            guard message.webView === web, path.hasPrefix("/") else { break }
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
            }
        case "refreshReport":
            guard message.webView === web else { break }
            refreshReport()
        case "copy":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
        case "scan":
            if message.webView === panelWeb { popover?.performClose(nil) }
            startScan()
        case "permission":
            openPermission()
        case "delete":
            requestDelete(path: path, size: (body["size"] as? Double) ?? 0)
        case "saveConfig":
            saveConfig(body["settings"] as? [String: Any] ?? [:])
        case "list":
            listDirectory(path, requestID: body["requestId"] as? String)
        case "cancelList":
            cancelDirectoryListing()
        case "perf":
            if body["on"] as? Bool == true { startPerf() } else { stopPerf() }
        case "usageHistory":
            guard message.webView === web else { break }
            usageHistoryOn = body["on"] as? Bool == true
            if usageHistoryOn {
                usageQueue.async { [weak self] in
                    guard let self = self else { return }
                    let rows = self.usageHistory.snapshot()
                    self.sendJS("mpUsageHistory", [rows])
                }
            }
        case "reloadConfig":
            reloadPreferences()
        case "loginItemStatus":
            guard message.webView === web else { break }
            sendLoginItemStatus()
        case "setLoginItem":
            guard message.webView === web, let on = body["on"] as? Bool else { break }
            setLoginItem(on)
        case "notificationPermission":
            guard message.webView === web else { break }
            requestNotificationPermission()
        case "openKeychain":
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.keychainaccess") {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }
        case "setLightweightMode":
            guard message.webView === panelWeb, let on = body["on"] as? Bool else { break }
            saveConfig(["lightweight_mode": on, "menubar_visible": true])
        case "killProcess":
            guard message.webView === web || message.webView === panelWeb else { break }
            let fromPanel = message.webView === panelWeb
            if fromPanel {
                guard let start = body["start"] as? String, !start.isEmpty else { break }
                popover?.performClose(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
            requestKill(pid: pid_t((body["pid"] as? Int) ?? 0), name: body["name"] as? String ?? "", start: body["start"] as? String, fromPanel: fromPanel)
        case "processIcons":
            guard message.webView === web || message.webView === panelWeb else { break }
            let paths = body["paths"] as? [String] ?? []
            let names = body["names"] as? [String] ?? []
            guard paths.count + names.count <= 64 else { break }
            var icons: [String: String] = [:]
            func loadIcon(_ path: String) -> String {
                guard path.hasPrefix("/"), path.hasSuffix(".app"),
                      FileManager.default.fileExists(atPath: path) else { return "" }
                if let cached = processIconCache[path] { return cached }
                let source = NSWorkspace.shared.icon(forFile: path)
                let thumbnail = NSImage(size: NSSize(width: 64, height: 64))
                thumbnail.lockFocus()
                source.draw(in: NSRect(x: 0, y: 0, width: 64, height: 64))
                thumbnail.unlockFocus()
                if let tiff = thumbnail.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
                   let png = bitmap.representation(using: .png, properties: [:]) {
                    let encoded = "data:image/png;base64," + png.base64EncodedString()
                    if processIconCache.count >= 256 { processIconCache.removeAll() }
                    processIconCache[path] = encoded
                    return encoded
                }
                return ""
            }
            for path in paths { icons[path] = loadIcon(path) }
            for name in names {
                icons["name:" + name] = processApplicationIndex.applicationPath(for: name).map(loadIcon) ?? ""
            }
            sendJS("mpProcessIcons", [icons], to: message.webView)
        case "panelReady":
            guard message.webView === panelWeb else { break }
            panelReady = true
            if panelOpen { sendPanelInit() }
        case "panelSize":
            resizePanel((body["h"] as? Double) ?? 480)
        case "openWindow":
            popover?.performClose(nil)
            showWindow()
        case "openPerf":
            popover?.performClose(nil)
            if let metric = body["metric"] as? String, ["cpu", "mem", "disk", "net", "gpu"].contains(metric) {
                showWindow()
                sendJS("mpShowMetric", [metric])
            } else {
                openPerfPage()
            }
        case "closePanel":
            popover?.performClose(nil)
        case "quit":
            NSApp.terminate(nil)
        case "cli":
            runCli(id: body["id"] as? String ?? "", args: body["args"] as? [String] ?? [],
                   input: body["input"] as? String ?? "")
        default:
            break
        }
    }

    // MARK: 删除

    func displayPath(_ p: String) -> String {
        let home = NSHomeDirectory()
        return p == home ? "~" : p.hasPrefix(home + "/") ? "~" + p.dropFirst(home.count) : p
    }

    /// 不允许删除的位置（与报告页面的规则一致；这里是最终把关，不依赖页面）
    func protectedReason(_ path: String) -> String? {
        let home = NSHomeDirectory()
        let p = (path as NSString).standardizingPath
        var exact: Set<String> = ["/", home, "/Users", "/Applications", "/Library", "/System", "/private", "/opt", "/usr",
                                  "/usr/local", "/Users/Shared", "/opt/homebrew"]
        for sub in ["/Library", "/Library/Containers", "/Library/Group Containers", "/Library/Application Support",
                    "/Library/Caches", "/Library/Preferences", "/Documents", "/Desktop", "/Downloads", "/Pictures",
                    "/Movies", "/Music", "/Applications", "/.Trash"] {
            exact.insert(home + sub)
        }
        if exact.contains(p) { return "基础目录，不可删除。可删除其中的具体子项。" }
        for prefix in ["/System/", "/private/", "/usr/", "/bin/", "/sbin/"] where p.hasPrefix(prefix) && !p.hasPrefix("/usr/local/") {
            return "由 macOS 管理的系统目录，不可手动删除。"
        }
        if p.hasPrefix("/opt/homebrew/") { return "由 Homebrew 管理，请使用 brew cleanup 或 brew uninstall。" }
        if p.contains(".app/") { return "应用内部文件。如需卸载，请删除整个应用。" }
        if p.hasPrefix(home + "/.Trash/") { return "已在废纸篓中，清倒废纸篓即可释放。" }
        let own = [dataDir.path, cacheDir.path, logDir.path, FileManager.default.temporaryDirectory.appendingPathComponent("MacPulse").path,
                   (scriptPath as NSString).deletingLastPathComponent, Bundle.main.bundlePath]
        if own.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) { return "MacPulse 自身的文件。" }
        return nil
    }

    func requestDelete(path: String, size: Double) {
        guard !path.isEmpty else { return }
        if let reason = protectedReason(path) {
            showAlert("不能删除这个项目", reason + "\n\n" + displayPath(path))
            return
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
            markDeleted(path, mode: "missing")
            return
        }
        let url = URL(fileURLWithPath: path)
        let kind = path.hasSuffix(".app") ? "应用" : (isDir.boolValue ? "文件夹" : "文件")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "删除\(kind)「\(url.lastPathComponent)」？"
        alert.informativeText = "\(displayPath(path))\n大小约 \(formatBytes(size))\n\n"
            + "移到废纸篓后还可以恢复；清倒废纸篓后才会真正释放空间。"
        alert.addButton(withTitle: "移到废纸篓")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        let forever = alert.addButton(withTitle: "永久删除…")
        forever.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            switch response {
            case .alertFirstButtonReturn:
                do {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    self.markDeleted(path, mode: "trash")
                } catch {
                    self.showAlert("移到废纸篓失败", error.localizedDescription)
                }
            case .alertThirdButtonReturn:
                self.confirmPermanentDelete(url, size: size)
            default:
                break
            }
        }
    }

    func confirmPermanentDelete(_ url: URL, size: Double) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "永久删除「\(url.lastPathComponent)」？"
        alert.informativeText = "此操作无法撤销，不会经过废纸篓。\n\(displayPath(url.path))\n大小约 \(formatBytes(size))"
        let cancel = alert.addButton(withTitle: "取消")        // 默认按钮是“取消”，防止误按回车
        cancel.keyEquivalent = "\r"
        let del = alert.addButton(withTitle: "永久删除")
        del.hasDestructiveAction = true
        del.keyEquivalent = ""
        alert.beginSheetModal(for: window) { response in
            guard response == .alertSecondButtonReturn else { return }
            self.busyText = "正在删除 \(url.lastPathComponent)…"
            self.updateStatusLine()
            DispatchQueue.global(qos: .userInitiated).async {
                var failure: Error?
                do { try FileManager.default.removeItem(at: url) } catch { failure = error }
                DispatchQueue.main.async {
                    self.busyText = nil
                    self.updateStatusLine()
                    if let e = failure {
                        // 可能删掉了一部分：如果已不存在也标记出来
                        if !FileManager.default.fileExists(atPath: url.path) { self.markDeleted(url.path, mode: "deleted") }
                        self.showAlert("删除没有全部完成", e.localizedDescription)
                    } else {
                        self.markDeleted(url.path, mode: "deleted")
                    }
                }
            }
        }
    }

    func markDeleted(_ path: String, mode: String) {
        let item: [String: Any] = ["path": path, "mode": mode, "time": Date().timeIntervalSince1970]
        deletedPaths.append(item)
        if let data = try? JSONSerialization.data(withJSONObject: item), let json = String(data: data, encoding: .utf8) {
            web.evaluateJavaScript("window.mpDeleted && window.mpDeleted(\(json))")
        }
        updateFreeSpace()
    }

    // MARK: 性能监控

    /// 页面打开（或切换开启的卡片）
    func startPerf() {
        pageOn = true
        refreshMonitor()
    }

    /// 页面关闭或不可见；已勾选的监控仍在后台运行
    func stopPerf() {
        pageOn = false
        refreshMonitor()
    }

    /// 采集项仅由监控开关决定，隐藏菜单栏或拖入不显示区都不会停止采集。
    /// 页面或面板可见时每秒采样，后台每 2 秒；应用异常监控开启时后台也采集完整应用列表。
    func refreshMonitor() {
        let args = preferences.monitorArguments(pageVisible: pageOn, panelVisible: panelOpen)
        if args == perfArgs && (perfProc != nil || args.isEmpty) { return }
        killMonitor()
        perfArgs = args
        if !args.isEmpty { startMonitor(args) }
    }

    func startMonitor(_ args: [String]) {
        guard FileManager.default.isExecutableFile(atPath: monitorPath) else {
            sendJS("mpPerfError", ["未找到性能监控组件（\(monitorPath)），请重新运行 macpulse install。"])
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: monitorPath)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        var buffer = Data()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            if chunk.isEmpty { h.readabilityHandler = nil; return }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 10) {
                let line = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                guard let json = String(data: line, encoding: .utf8), json.hasPrefix("{"),
                      let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                DispatchQueue.main.async { self?.handleSample(obj, json: json) }
            }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self = self, self.perfProc === proc else { return }
                self.perfProc = nil
                self.syncMonitoringActivity()
            }
        }
        do { try p.run(); perfProc = p; syncMonitoringActivity() } catch {
            sendJS("mpPerfError", ["无法启动性能监控组件：\(error.localizedDescription)"])
        }
    }

    func handleSample(_ obj: [String: Any], json: String) {
        latest = obj
        // 写入器汇总应用历史；面板的 90 份会话历史仍不重复保留完整列表。
        var compact = obj
        if var top = compact["top"] as? [String: Any] { top.removeValue(forKey: "processes"); compact["top"] = top }
        let compactJSON = (try? JSONSerialization.data(withJSONObject: compact)).flatMap { String(data: $0, encoding: .utf8) } ?? json
        performanceRecorder.record(json)
        history.append(compactJSON)
        if history.count > 90 { history.removeFirst(history.count - 90) }
        if pageOn { web.evaluateJavaScript("window.mpPerf && window.mpPerf(\(json))") }
        updateStatusTitle()
        if panelOpen && panelReady { panelWeb?.evaluateJavaScript("window.mpPanelSample && window.mpPanelSample(\(compactJSON))") }
    }

    func killMonitor() {
        perfProc?.terminate()
        perfProc = nil
        perfArgs = []
        syncMonitoringActivity()
    }

    /// 隐藏窗口后继续及时采集与告警；允许电脑正常进入系统睡眠。
    func syncMonitoringActivity() {
        if perfProc?.isRunning == true {
            if monitoringActivity == nil {
                monitoringActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep],
                    reason: "持续采集性能并检测应用异常")
            }
        } else if let activity = monitoringActivity {
            ProcessInfo.processInfo.endActivity(activity)
            monitoringActivity = nil
        }
    }

    // MARK: 通用通道

    /// 网页通过它调用 macpulse.py 的部分子命令（只允许白名单里的），返回命令输出的 JSON。
    /// 以后新增这类功能只需改 Python 和网页，不必改 App 本身——改 App 会让完全磁盘访问权限失效。
    func runCli(id: String, args: [String], input: String) {
        // “app” 是图形界面专用的通用入口，以后新增的后台功能都放在它下面，不必再改这里
        let allowed: Set<String> = ["app", "ai", "config", "status", "growth", "top"]
        guard let sub = args.first, allowed.contains(sub) else {
            sendJS("mpCliResult", [id, 2, "{\"ok\":false,\"error\":\"不支持的操作\"}"])
            return
        }
        let cleanerRead = sub == "app" && args.count == 2 && ["apps-list", "apps-scan", "apps-validate"].contains(args[1])
        if storageCleaning && (sub == "ai" || cleanerRead) {
            sendJS("mpCliResult", [id, 1, "{\"ok\":false,\"error\":\"正在清理文件，请稍后重试。\"}"])
            return
        }
        if args == ["app", "apps-trash"] {
            requestApplicationTrash(id: id, input: input)
            return
        }
        if args == ["app", "storage-clear"] {
            requestStorageCleanup(id: id, input: input)
            return
        }
        executeCli(id: id, args: args, input: input)
    }

    // Application removal always uses a backend snapshot and native confirmation. The
    // page supplies item IDs only; paths are obtained again from the local scanner.
    private func cleanerError(_ message: String) -> NSError {
        NSError(domain: "MacPulse.ApplicationCleaner", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func finishApplicationTrash(id: String, result: [String: Any]) {
        storageCleaning = false
        let encoded = (try? JSONSerialization.data(withJSONObject: result)) ?? Data("{}".utf8)
        sendJS("mpCliResult", [id, result["ok"] as? Bool == true ? 0 : 1, String(data: encoded, encoding: .utf8) ?? "{}"])
    }

    /// Runs only a read-only validator. Call from a worker queue, never from the UI.
    private func validateApplicationTrash(input: String) throws -> [String: Any] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: pythonPath)
        process.arguments = [scriptPath, "app", "apps-validate"]
        process.environment = pythonEnvironment()
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw cleanerError("无法启动应用清理校验，请检查 Python 设置。") }
        if let body = input.data(using: .utf8) { stdin.fileHandleForWriting.write(body) }
        try? stdin.fileHandleForWriting.close()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let result = try? JSONSerialization.jsonObject(with: output) as? [String: Any] else {
            throw cleanerError("无法读取应用清理校验结果，请重新扫描。")
        }
        guard process.terminationStatus == 0, result["ok"] as? Bool == true,
              let items = result["items"] as? [[String: Any]], !items.isEmpty, items.count <= 2000 else {
            throw cleanerError(result["error"] as? String ?? "没有可清理项目，请重新扫描并选择。")
        }
        return result
    }

    private func applicationTrashIdentity(_ item: [String: Any]) throws -> String {
        guard let id = item["id"] as? String, let path = item["path"] as? String,
              let identity = item["identity"] as? [String: Any],
              let dev = identity["dev"] as? NSNumber, let ino = identity["ino"] as? NSNumber,
              let mode = identity["mode"] as? NSNumber, let modified = identity["mtime_ns"] as? NSNumber else {
            throw cleanerError("清理快照缺少文件身份，请重新扫描。")
        }
        return "\(id)\n\(path)\n\(dev.stringValue):\(ino.stringValue):\(mode.stringValue):\(modified.stringValue)"
    }

    /// Check the target and every ancestor without following symbolic links. The
    /// scanner performs the same checks; native code repeats them before trashing.
    private func checkApplicationTrashItem(_ item: [String: Any], runningPaths: [String]) throws {
        guard let path = item["path"] as? String, path.hasPrefix("/"),
              path == (path as NSString).standardizingPath,
              let identity = item["identity"] as? [String: Any],
              let dev = identity["dev"] as? NSNumber, let ino = identity["ino"] as? NSNumber,
              let mode = identity["mode"] as? NSNumber, let modified = identity["mtime_ns"] as? NSNumber else {
            throw cleanerError("清理文件身份无效，请重新扫描。")
        }
        if let reason = protectedReason(path) { throw cleanerError(reason + "\n" + displayPath(path)) }
        let own = [dataDir.path, cacheDir.path, logDir.path, Bundle.main.bundlePath,
                   (scriptPath as NSString).deletingLastPathComponent]
        if own.contains(where: { $0 == path || $0.hasPrefix(path + "/") }) {
            throw cleanerError("此项目包含 MacPulse 自身文件，不能清理。")
        }
        if runningPaths.contains(where: { $0 == path || $0.hasPrefix(path + "/") || path.hasPrefix($0 + "/") }) {
            throw cleanerError("应用仍在运行，请先退出后重新操作：" + displayPath(path))
        }
        var cursor = path
        while true {
            var info = stat()
            guard lstat(cursor, &info) == 0 else { throw cleanerError("文件已变化或无法访问，请重新扫描：" + displayPath(cursor)) }
            guard (info.st_mode & S_IFMT) != S_IFLNK else { throw cleanerError("路径包含符号链接，请重新扫描：" + displayPath(cursor)) }
            if cursor == path {
                let mtime = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
                guard Int64(info.st_dev) == dev.int64Value, UInt64(info.st_ino) == ino.uint64Value,
                      UInt64(info.st_mode) == mode.uint64Value, mtime == modified.int64Value else {
                    throw cleanerError("扫描后文件已变化，请重新扫描：" + displayPath(path))
                }
            }
            if cursor == "/" { break }
            cursor = (cursor as NSString).deletingLastPathComponent
        }
    }

    private func checkApplicationTrashOwner(_ plan: [String: Any], runningPaths: [String]) throws {
        if let app = plan["app"] as? [String: Any], let path = app["path"] as? String,
           !path.isEmpty, path.hasPrefix("/"),
           runningPaths.contains(where: { $0 == path || $0.hasPrefix(path + "/") }) {
            throw cleanerError("应用仍在运行，请先退出后再清理其关联文件：" + displayPath(path))
        }
    }

    private func runningApplicationPaths() -> [String] {
        let applications = NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.standardizedFileURL.path }
        return Array(Set(applications + readableProcessExecutablePaths()))
    }

    func requestApplicationTrash(id: String, input: String) {
        guard !storageCleaning, scanProcess == nil, !rebuildingReport, activeAppCleanerScans == 0 else {
            finishApplicationTrashReply(id: id, message: "正在扫描或执行维护，请稍后重试。")
            return
        }
        guard let data = input.data(using: .utf8), data.count <= 256_000,
              let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let scanID = request["scan_id"] as? String, !scanID.isEmpty,
              let selected = request["selected_ids"] as? [String], !selected.isEmpty,
              selected.count <= 2000, selected.count == Set(selected).count else {
            finishApplicationTrashReply(id: id, message: "请选择扫描结果中的具体文件。")
            return
        }
        // Discard all page-supplied fields other than the snapshot and item IDs.
        guard let encoded = try? JSONSerialization.data(withJSONObject: ["scan_id": scanID, "selected_ids": selected]),
              let safeInput = String(data: encoded, encoding: .utf8) else { return }
        storageCleaning = true
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let plan = try self.validateApplicationTrash(input: safeInput)
                DispatchQueue.main.async { self.confirmApplicationTrash(id: id, input: safeInput, plan: plan) }
            } catch {
                DispatchQueue.main.async { self.finishApplicationTrash(id: id, result: ["ok": false, "error": error.localizedDescription]) }
            }
        }
    }

    // A rejection must never release the lock owned by another maintenance task.
    private func finishApplicationTrashReply(id: String, message: String) {
        let result: [String: Any] = ["ok": false, "error": message]
        let data = (try? JSONSerialization.data(withJSONObject: result)) ?? Data("{}".utf8)
        sendJS("mpCliResult", [id, 1, String(data: data, encoding: .utf8) ?? "{}"])
    }

    private func confirmApplicationTrash(id: String, input: String, plan: [String: Any]) {
        guard let items = plan["items"] as? [[String: Any]] else {
            finishApplicationTrash(id: id, result: ["ok": false, "error": "无效的清理快照。"])
            return
        }
        do {
            let running = runningApplicationPaths()
            try checkApplicationTrashOwner(plan, runningPaths: running)
            for item in items { try checkApplicationTrashItem(item, runningPaths: running) }
        } catch {
            finishApplicationTrash(id: id, result: ["ok": false, "error": error.localizedDescription])
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "将所选 \(items.count) 项移到废纸篓？"
        let bytes = (plan["total_bytes"] as? NSNumber)?.doubleValue ?? 0
        let partialSize = items.contains { $0["size_partial"] as? Bool == true }
        let sizeDescription = partialSize ? "至少 \(formatBytes(bytes))（部分目录大小未统计完）" : "约 \(formatBytes(bytes))"
        alert.informativeText = "所选项目\(sizeDescription)。应用数据和偏好设置也可能包含在内。\n移到废纸篓后可以恢复；清倒废纸篓后才会释放空间。"
        let list = NSTextView(frame: NSRect(x: 0, y: 0, width: 490, height: 180))
        list.isEditable = false
        list.isSelectable = true
        list.font = .systemFont(ofSize: 11)
        list.string = items.compactMap { $0["path"] as? String }.map { displayPath($0) }.joined(separator: "\n")
        list.textContainer?.widthTracksTextView = true
        list.isVerticallyResizable = true
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 490, height: 180))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = list
        alert.accessoryView = scroll
        alert.addButton(withTitle: "取消")
        let confirm = alert.addButton(withTitle: "移到废纸篓")
        confirm.hasDestructiveAction = true
        confirm.keyEquivalent = ""
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self = self else { return }
            guard response == .alertSecondButtonReturn else {
                self.finishApplicationTrash(id: id, result: ["ok": false, "cancelled": true, "removed": [], "errors": []])
                return
            }
            self.performApplicationTrash(id: id, input: input, approvedItems: items)
        }
    }

    private func performApplicationTrash(id: String, input: String, approvedItems: [[String: Any]]) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let fresh = try self.validateApplicationTrash(input: input)
                guard let items = fresh["items"] as? [[String: Any]],
                      try items.map(self.applicationTrashIdentity).sorted() == approvedItems.map(self.applicationTrashIdentity).sorted() else {
                    throw self.cleanerError("确认期间文件清单已变化，请重新扫描。")
                }
                // NSWorkspace state is read on the main queue immediately before
                // removal, so an application launched during confirmation is caught.
                var running: [String] = []
                DispatchQueue.main.sync { running = self.runningApplicationPaths() }
                try self.checkApplicationTrashOwner(fresh, runningPaths: running)
                for item in items { try self.checkApplicationTrashItem(item, runningPaths: running) }
                var removed: [String] = [], errors: [[String: String]] = []
                // Remove associated files first and the app bundle last. If a
                // permission check fails, retain the app and report partial success.
                let ordered = items.sorted { lhs, rhs in
                    let left = (lhs["path"] as? String ?? "").hasSuffix(".app")
                    let right = (rhs["path"] as? String ?? "").hasSuffix(".app")
                    return !left && right
                }
                for item in ordered {
                    let path = item["path"] as? String ?? ""
                    if path.hasSuffix(".app") && !errors.isEmpty {
                        errors.append(["path": path, "error": "部分关联文件未能移除，已保留应用。"])
                        continue
                    }
                    do {
                        DispatchQueue.main.sync { running = self.runningApplicationPaths() }
                        try self.checkApplicationTrashOwner(fresh, runningPaths: running)
                        try self.checkApplicationTrashItem(item, runningPaths: running)
                        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
                        removed.append(path)
                    } catch { errors.append(["path": path, "error": error.localizedDescription]) }
                }
                let result: [String: Any] = ["ok": errors.isEmpty, "removed": removed, "errors": errors,
                    "message": errors.isEmpty ? "所选项目已移到废纸篓。" : "部分项目未能移到废纸篓，请检查错误后重试。"]
                DispatchQueue.main.async {
                    for path in removed { self.markDeleted(path, mode: "trash") }
                    self.finishApplicationTrash(id: id, result: result)
                }
            } catch {
                DispatchQueue.main.async { self.finishApplicationTrash(id: id, result: ["ok": false, "error": error.localizedDescription, "removed": [], "errors": []]) }
            }
        }
    }

    func finishStorageCleanup(id: String, result: [String: Any]) {
        storageCleaning = false
        performanceRecorder.resumeAfterMaintenance()
        let encoded = (try? JSONSerialization.data(withJSONObject: result)) ?? Data("{}".utf8)
        sendJS("mpCliResult", [id, result["ok"] as? Bool == true ? 0 : 1, String(data: encoded, encoding: .utf8) ?? "{}"])
    }

    /// 清理只接受固定分类，确认内容由原生端决定，不信任页面提供的路径或说明。
    func requestStorageCleanup(id: String, input: String) {
        let descriptions: [String: (String, String)] = [
            "report": ("清理报告缓存", "报告将在下次打开或后台更新时从已有历史重新生成。"),
            "logs": ("清空运行日志", "已记录的日志将永久清空，后台任务会继续写入新的日志。"),
            "temporary": ("清理临时文件残留", "只清理超过 24 小时且没有存活创建进程的 MacPulse 临时文件。"),
            "build": ("清理本项目编译缓存", "下一次安装或构建会重新生成缓存，可能需要更长时间。"),
            "build-manifest": ("清理更新构建缓存", "清除可再生的更新构建清单，下次更新会重新验证和构建。"),
            "bytecode": ("清理 Python 缓存", "只清理本项目及其测试目录的字节码缓存。"),
            "crashes": ("清理 MacPulse 崩溃报告", "只清理已通过程序路径确认属于本 App 的诊断文件。"),
            "database": ("清除较早扫描历史", "保留最新一次扫描和当前目录大小，永久删除更早的扫描与空间趋势；AI 分析记录保留。"),
            "ai-cache": ("清除 AI 分析记录", "已保存的 AI 分析结果将永久删除。下次分析会重新请求所配置的 AI 接口；第三方服务商可能按其规则计费，MacPulse 不收取费用。"),
            "usage": ("清除资源占用历史", "清除已保存及内存中的 CPU、内存历史。清理后从当前时间重新记录。"),
            "preferences": ("重置界面偏好", "重置窗口、工具栏和页面偏好。重开 App 后恢复默认布局；扫描设置和 AI 接口保留。"),
            "web-data": ("清理网页存储", "通过 WebKit 清除本 App 的持久网页数据和网络缓存。已保存的界面偏好保留。"),
            "all-cache": ("清空所有缓存", "清理 MacPulse 的报告、运行日志、网页和编译缓存及可清理的临时残留。扫描、AI 分析、性能与异常事件历史全部保留；使用中的临时文件保留。"),
            "all-history": ("清除所有历史数据", "永久清除扫描和空间趋势、应用与整机性能、异常事件、MacPulse 自身占用历史、AI 分析及调用记录。设置、清理规则和 API Key 保留。"),
        ]
        guard let data = input.data(using: .utf8), let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let category = body["id"] as? String, let info = descriptions[category] else {
            sendJS("mpCliResult", [id, 1, "{\"ok\":false,\"error\":\"不支持清理此项目。\"}"])
            return
        }
        let keepDays: Int
        if category == "all-history" {
            guard let value = body["keep_days"] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  value.doubleValue.isFinite, value.doubleValue.rounded() == value.doubleValue,
                  value.doubleValue >= 0, value.doubleValue <= 365 else {
                sendJS("mpCliResult", [id, 1, "{\"ok\":false,\"error\":\"保留天数必须为 0 到 365 的整数。\"}"])
                return
            }
            keepDays = value.intValue
        } else { keepDays = 0 }
        if ["ai-cache", "all-history"].contains(category) && activeAIRequests > 0 {
            sendJS("mpCliResult", [id, 1, "{\"ok\":false,\"error\":\"AI 分析仍在进行，请完成后再清除记录。\"}"])
            return
        }
        guard !storageCleaning, scanProcess == nil, !rebuildingReport, activeAppCleanerScans == 0 else {
            sendJS("mpCliResult", [id, 1, "{\"ok\":false,\"error\":\"正在扫描或执行维护，请稍后重试。\"}"])
            return
        }
        storageCleaning = true
        let alert = NSAlert()
        alert.messageText = info.0 + "？"
        alert.informativeText = info.1 + (category == "all-history"
            ? (keepDays == 0 ? "\n\n保留 0 天：全部历史都会删除，无法撤销。清理后从当前时间重新记录，目录占用需要重新扫描。"
                : "\n\n保留最近 \(keepDays) 天的数据，永久删除更早的历史。无法撤销。") : "")
        let irreversible = ["database", "ai-cache", "usage", "preferences", "logs", "crashes", "all-history"].contains(category)
        alert.alertStyle = irreversible ? .warning : .informational
        alert.addButton(withTitle: "取消")
        let confirm = alert.addButton(withTitle: info.0)
        confirm.hasDestructiveAction = irreversible
        confirm.keyEquivalent = ""  // Return keeps the default Cancel action.
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self = self else { return }
            guard response == .alertSecondButtonReturn else {
                self.finishStorageCleanup(id: id, result: ["ok": false, "cancelled": true])
                return
            }
            if category == "usage" {
                self.usageQueue.async {
                    do {
                        try self.usageHistory.clear()
                        self.sendJS("mpUsageHistory", [[]])
                        DispatchQueue.main.async {
                            self.latestUsage = nil
                            self.sendPanelUsageHistory()
                            self.finishStorageCleanup(id: id, result: ["ok": true, "id": category, "message": "资源占用历史已清除，将从现在重新记录。"] )
                        }
                    } catch {
                        DispatchQueue.main.async { self.finishStorageCleanup(id: id, result: ["ok": false, "error": error.localizedDescription]) }
                    }
                }
            } else if category == "preferences" {
                if let domain = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: domain) }
                self.window.setFrameAutosaveName("")
                self.window.toolbar?.autosavesConfiguration = false
                self.sendJS("mpStoragePreferencesReset", [])
                self.finishStorageCleanup(id: id, result: ["ok": true, "id": category, "message": "界面偏好已重置。重开 App 后恢复默认布局。"])
            } else if category == "web-data" {
                URLCache.shared.removeAllCachedResponses()
                WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {
                    DispatchQueue.main.async {
                        self.finishStorageCleanup(id: id, result: ["ok": true, "id": category, "message": "网页数据已清理。系统可能保留目录与少量元数据。"])
                    }
                }
            } else {
                let encoded = try? JSONSerialization.data(withJSONObject: ["id": category, "confirmed": true, "keep_days": keepDays] as [String: Any])
                let execute = {
                    self.executeCli(id: id, args: ["app", "storage-clear"], input: encoded.flatMap { String(data: $0, encoding: .utf8) } ?? "{}")
                }
                if category == "all-history" { self.performanceRecorder.pauseForMaintenance(completion: execute) }
                else { execute() }
            }
        }
    }

    private func executeCli(id: String, args: [String], input: String) {
        let aiRequest = args.first == "ai"
        let cleanerScan = args.first == "app" && args.count == 2 && ["apps-list", "apps-scan", "apps-validate"].contains(args[1])
        if aiRequest { activeAIRequests += 1 }
        if cleanerScan { activeAppCleanerScans += 1 }
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: pythonPath)
            p.arguments = [scriptPath] + args
            var env = pythonEnvironment()
            env["PYTHONIOENCODING"] = "utf-8"
            p.environment = env
            let inPipe = Pipe(), outPipe = Pipe()
            p.standardInput = inPipe
            p.standardOutput = outPipe
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch {
                DispatchQueue.main.async {
                    if aiRequest { self.activeAIRequests -= 1 }
                    if cleanerScan { self.activeAppCleanerScans -= 1 }
                    if args == ["app", "storage-clear"] {
                        self.storageCleaning = false
                        self.performanceRecorder.resumeAfterMaintenance()
                    }
                    self.sendJS("mpCliResult", [id, 1, "{\"ok\":false,\"error\":\"无法启动 Python\"}"])
                }
                return
            }
            if let data = input.data(using: .utf8), !data.isEmpty { inPipe.fileHandleForWriting.write(data) }
            try? inPipe.fileHandleForWriting.close()
            let out = outPipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            DispatchQueue.main.async {
                if aiRequest { self.activeAIRequests -= 1 }
                if cleanerScan { self.activeAppCleanerScans -= 1 }
                let clearing = args == ["app", "storage-clear"]
                if clearing {
                    self.completeStorageCli(id: id, input: input, status: Int(p.terminationStatus), output: String(data: out, encoding: .utf8) ?? "")
                } else { self.sendJS("mpCliResult", [id, Int(p.terminationStatus), String(data: out, encoding: .utf8) ?? ""]) }
            }
        }
    }

    private func completeStorageCli(id: String, input: String, status: Int, output: String) {
        let operation = input.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let category = operation["id"] as? String ?? ""
        let finish: (Int, String) -> Void = { code, result in
            self.storageCleaning = false
            self.performanceRecorder.resumeAfterMaintenance()
            self.sendJS("mpCliResult", [id, code, result])
            if code == 0 {
                self.sendJS("mpStorageCleaned", [input])
                self.rebuildReportIfNeeded()
            }
        }
        guard status == 0 else { finish(status, output); return }
        if category == "all-history" {
            let days = operation["keep_days"] as? Int ?? 0
            history = []
            usageQueue.async {
                do {
                    try self.usageHistory.clear(keepingDays: days)
                    let rows = self.usageHistory.snapshot()
                    self.sendJS("mpUsageHistory", [rows])
                    DispatchQueue.main.async {
                        self.latestUsage = nil
                        self.sendPanelUsageHistory()
                        finish(status, output)
                    }
                } catch {
                    let failure = (try? JSONSerialization.data(withJSONObject: ["ok": false,
                        "error": "其他历史已清理，但资源历史清理失败：\(error.localizedDescription)"])) ?? Data("{}".utf8)
                    DispatchQueue.main.async { finish(1, String(data: failure, encoding: .utf8) ?? "{}") }
                }
            }
        } else if category == "all-cache" {
            URLCache.shared.removeAllCachedResponses()
            WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {
                DispatchQueue.main.async { finish(status, output) }
            }
        } else { finish(status, output) }
    }

    // MARK: 现场读取文件夹内容

    func sendJS(_ function: String, _ args: [Any], to target: WKWebView? = nil) {
        guard let data = try? JSONSerialization.data(withJSONObject: args),
              let json = String(data: data, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            (target ?? self.web).evaluateJavaScript("window.\(function) && window.\(function)(...\(json))")
        }
    }

    private let directoryListingLock = NSLock()
    private var directoryListingVersions: [String: UUID] = [:]

    func cancelDirectoryListing() {
        directoryListingLock.lock()
        directoryListingVersions.removeAll()
        directoryListingLock.unlock()
    }

    /// 每次浏览都重新计算当前目录；历史扫描仅提供增长数据，不作为当前占用。
    func listDirectory(_ path: String, requestID: String? = nil) {
        let version = UUID()
        directoryListingLock.lock()
        directoryListingVersions.removeAll()
        directoryListingVersions[path] = version
        directoryListingLock.unlock()
        let current = {
            self.directoryListingLock.lock()
            defer { self.directoryListingLock.unlock() }
            return self.directoryListingVersions[path] == version
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .contentModificationDateKey]
            var entries: [[String: Any]] = []
            var pending: [URL] = []
            var countedLinks = Set<String>()
            do {
                let items = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys)
                for item in items {
                    let v = try? item.resourceValues(forKeys: Set(keys))
                    var status = stat()
                    let readable = lstat(item.path, &status) == 0
                    let kind = status.st_mode & mode_t(S_IFMT)
                    let isLink = readable ? kind == mode_t(S_IFLNK) : v?.isSymbolicLink ?? false
                    let isDir = (readable ? kind == mode_t(S_IFDIR) : v?.isDirectory ?? false) && !isLink
                    var e: [String: Any] = ["name": item.lastPathComponent, "dir": isDir, "link": isLink]
                    if let modified = v?.contentModificationDate { e["modified"] = modified.timeIntervalSince1970 }
                    if !isDir {
                        let allocated = v?.totalFileAllocatedSize ?? v?.fileAllocatedSize
                        if readable {
                            let linked = status.st_nlink > 1 && (status.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
                            let duplicate = linked && !countedLinks.insert("\(status.st_dev):\(status.st_ino)").inserted
                            e["size"] = duplicate ? 0 : Double(allocated ?? Int(status.st_blocks) * 512)
                        } else { e["size"] = 0; e["partial"] = true }
                    } else {
                        pending.append(item)
                    }
                    entries.append(e)
                }
            } catch {
                if current() { self.sendJS("mpListed", [path, [], error.localizedDescription, requestID as Any? ?? NSNull()]) }
                return
            }
            guard current() else { return }
            let own = try? url.resourceValues(forKeys: Set(keys))
            var ownStatus = stat()
            let ownFallback = lstat(url.path, &ownStatus) == 0 ? Int(ownStatus.st_blocks) * 512 : 0
            let ownBytes = Double(own?.totalFileAllocatedSize ?? own?.fileAllocatedSize ?? ownFallback)
            self.sendJS("mpListed", [path, entries, NSNull(), requestID as Any? ?? NSNull(), ownBytes])
            // 后台持续计算至完成；刷新同一路径后，旧任务停止且旧回调不会覆盖新数据。
            for dir in pending {
                guard current() else { return }
                let (bytes, complete) = self.directorySize(dir, countedLinks: &countedLinks, cancelled: { !current() })
                guard current() else { return }
                self.sendJS("mpListSize", [path, dir.lastPathComponent, bytes, complete, requestID as Any? ?? NSNull()])
            }
        }
    }

    func directorySize(_ url: URL, cancelled: () -> Bool = { false }) -> (Double, Bool) {
        var countedLinks = Set<String>()
        return directorySize(url, countedLinks: &countedLinks, cancelled: cancelled)
    }

    func directorySize(_ url: URL, countedLinks: inout Set<String>, cancelled: () -> Bool) -> (Double, Bool) {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        var complete = true
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [],
                                                          errorHandler: { _, _ in complete = false; return true }) else { return (0, false) }
        var total = 0.0
        var count = 0
        func allocated(_ file: URL) -> Double {
            var status = stat()
            guard lstat(file.path, &status) == 0 else { complete = false; return 0 }
            // 同一目录内的硬链接只计入一次，不跟随符号链接的目标。
            if status.st_nlink > 1 && (status.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) {
                guard countedLinks.insert("\(status.st_dev):\(status.st_ino)").inserted else { return 0 }
            }
            if let values = try? file.resourceValues(forKeys: Set(keys)),
               let bytes = values.totalFileAllocatedSize ?? values.fileAllocatedSize { return Double(bytes) }
            return Double(status.st_blocks) * 512
        }
        total += allocated(url)
        for case let file as URL in walker {
            total += allocated(file)
            count += 1
            if count % 400 == 0 && cancelled() { return (total, false) }
        }
        return (total, complete)
    }

    // MARK: 设置

    func sendLoginItemStatus(error: String? = nil) {
        let status = SMAppService.mainApp.status
        var result: [String: Any] = ["enabled": status == .enabled, "requiresApproval": status == .requiresApproval]
        if let error = error { result["error"] = error }
        sendJS("mpLoginItemStatus", [result])
    }

    func setLoginItem(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            sendLoginItemStatus()
        } catch {
            sendLoginItemStatus(error: "无法修改登录启动：\(error.localizedDescription)")
        }
    }

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, error in
            var result: [String: Any] = ["granted": granted]
            if let error = error { result["error"] = error.localizedDescription }
            self?.sendJS("mpNotificationPermission", [result])
        }
    }

    func notifyPerformanceEvent(_ event: [String: Any]) {
        let cfg = readConfig()
        sendJS("mpPerformanceEvent", [event])
        guard cfg["notify"] as? Bool != false else { return }
        let isApplication = (event["kind"] as? String ?? "").hasPrefix("application_")
        if isApplication && cfg["notify_app_alerts"] as? Bool == false { return }
        let center = UNUserNotificationCenter.current()
        let deliver = {
            let content = UNMutableNotificationContent()
            content.title = event["title"] as? String ?? "MacPulse 异常提醒"
            content.body = event["message"] as? String ?? "打开性能监控查看事件与关联进程。"
            content.sound = .default
            content.userInfo = ["event": event["id"] ?? "", "page": "perf", "app_key": event["app_key"] ?? ""]
            let request = UNNotificationRequest(identifier: "performance-\(event["id"] ?? UUID().uuidString)", content: content, trigger: nil)
            center.add(request)
        }
        center.getNotificationSettings { settings in
            if settings.authorizationStatus == .notDetermined {
                center.requestAuthorization(options: [.alert, .sound]) { allowed, _ in if allowed { deliver() } }
            } else if settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional {
                deliver()
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let appKey = response.notification.request.content.userInfo["app_key"] as? String ?? ""
        DispatchQueue.main.async {
            self.pendingPerformanceAppKey = appKey
            self.showWindow()
            self.deliverPendingPerformanceNotification()
        }
        completionHandler()
    }

    func deliverPendingPerformanceNotification() {
        guard mainWebReady, let appKey = pendingPerformanceAppKey else { return }
        pendingPerformanceAppKey = nil
        if appKey.isEmpty { sendJS("mpShowPage", ["perf"]) }
        else { sendJS("mpShowApplication", [appKey]) }
    }

    func reloadPreferences() {
        let cfg = readConfig()
        configureUsageHistory(cfg)
        preferences = MonitorPreferences(cfg)
        configureBarCycle()
        alertFree = alertFreeBytes()
        if !preferences.menubarVisible { popover?.performClose(nil) }
        refreshMonitor()
        updateFreeSpace()
        updateActivationPolicy()
        sendJS("mpPreferencesUpdated", [cfg])
        if panelOpen && panelReady { sendPanelInit() }
    }

    func configureUsageHistory(_ cfg: [String: Any]) {
        let days = cfg["performance_history_days"] as? Double ?? 1
        let bytes = (cfg["performance_history_max_gb"] as? Double ?? 1) * 1e9
        usageQueue.async { [weak self] in self?.usageHistory.configure(days: days, maxBytes: bytes) }
    }

    func saveConfig(_ settings: [String: Any]) {
        let allowed = ["scan_interval_hours", "alert_free_gb", "alert_growth_gb", "min_growth_mb", "notify",
                       "menubar_visible", "lightweight_mode"]
        var args = [scriptPath, "config", "--no-report"]
        for key in allowed {
            guard let v = settings[key] else { continue }
            args.append("\(key)=\(v)")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: pythonPath)
        p.arguments = args
        var env = pythonEnvironment()
        env["PYTHONIOENCODING"] = "utf-8"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.terminationHandler = { proc in
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                let ok = proc.terminationStatus == 0
                if ok { self.reloadPreferences() }
                self.panelWeb?.evaluateJavaScript("window.mpPanelSettingsSaved && window.mpPanelSettingsSaved(\(ok))")
                let msg = out.split(separator: "\n").last.map(String.init) ?? ""
                if let data = try? JSONSerialization.data(withJSONObject: [msg]), let json = String(data: data, encoding: .utf8) {
                    self.web.evaluateJavaScript("window.mpConfigSaved && window.mpConfigSaved(\(ok), \(json)[0])")
                }
            }
        }
        do { try p.run() } catch {
            web.evaluateJavaScript("window.mpConfigSaved && window.mpConfigSaved(false, '无法启动 Python')")
            panelWeb?.evaluateJavaScript("window.mpPanelSettingsSaved && window.mpPanelSettingsSaved(false)")
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === web else { return }
        mainWebReady = true
        if mainWindowOpen { sendJS("mpWindowShown", []) }
        deliverPendingPerformanceNotification()
    }

    // 报告里的外部链接用默认浏览器打开
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if webView === web, action.navigationType == .reload {
            decisionHandler(.cancel)
            refreshReport()
            return
        }
        if action.navigationType == .linkActivated, let url = action.request.url, !url.isFileURL {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
