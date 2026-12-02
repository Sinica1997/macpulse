// MacPulse 原生 App：运行环境、存储位置与通用格式化。
//
// 持久数据使用用户域 Application Support；App 包只放程序和资源。
// 项目搬家或更换 Python 都不需要重新构建 App，完全磁盘访问权限也不会因此失效。

import Darwin
import Foundation

let bundleInfo = Bundle.main.infoDictionary ?? [:]
let processEnvironment = ProcessInfo.processInfo.environment

func storageURL(_ path: String) -> URL {
    URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
}

let customDataPath = processEnvironment["MACPULSE_DIR"] ?? bundleInfo["MacPulseDataDirectory"] as? String
let dataDir = customDataPath.map(storageURL)
    ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacPulse", isDirectory: true)
let cacheDir = (processEnvironment["MACPULSE_CACHE_DIR"] ?? bundleInfo["MacPulseCacheDirectory"] as? String).map(storageURL)
    ?? (customDataPath != nil ? dataDir.appendingPathComponent("Caches", isDirectory: true)
        : FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("MacPulse", isDirectory: true))
let logDir = (processEnvironment["MACPULSE_LOG_DIR"] ?? bundleInfo["MacPulseLogDirectory"] as? String).map(storageURL)
    ?? (customDataPath != nil ? dataDir.appendingPathComponent("Logs", isDirectory: true)
        : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MacPulse", isDirectory: true))
/// 原生界面读取的扫描结果缓存。
let reportDataURL = cacheDir.appendingPathComponent("report-data.json")
let configURL = dataDir.appendingPathComponent("config.json")

func pythonEnvironment() -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env["MACPULSE_DIR"] = dataDir.path
    env["MACPULSE_CACHE_DIR"] = cacheDir.path
    env["MACPULSE_LOG_DIR"] = logDir.path
    if bundledBackendPaths() != nil {
        // A user's Python installation can otherwise change stdlib resolution,
        // suppress script-directory imports, or start an interactive session.
        for key in Array(env.keys) where key.hasPrefix("PYTHON") { env.removeValue(forKey: key) }
    }
    env["PYTHONIOENCODING"] = "utf-8"
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    if let bundled = bundledBackendPaths() {
        env["PYTHONHOME"] = URL(fileURLWithPath: bundled.python).deletingLastPathComponent().deletingLastPathComponent().path
        env["PYTHONNOUSERSITE"] = "1"
    }
    return env
}

/// Downloaded releases carry their own interpreter and backend. Prefer them
/// over paths saved by a previous source installation or another app version.
func bundledBackendPaths() -> (python: String, script: String)? {
    guard bundleInfo["MacPulseBundledBackend"] as? Bool == true,
          let resources = Bundle.main.resourceURL else { return nil }
    let script = resources.appendingPathComponent("backend/macpulse.py").path
    let python = resources.appendingPathComponent("python/bin/python3").path
    // A damaged release must report a launch error, never execute stale paths
    // left behind by an unrelated source checkout in app.json.
    return (python, script)
}

/// install 写入的脚本与解释器位置。
func loadBackendPaths() -> (python: String, script: String) {
    if let bundled = bundledBackendPaths() { return bundled }
    let cfg = dataDir.appendingPathComponent("app.json")
    if let data = try? Data(contentsOf: cfg),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let py = obj["python"] as? String, let script = obj["script"] as? String {
        return (py, script)
    }
    let script = bundleInfo["MacPulseScript"] as? String ?? NSHomeDirectory() + "/macpulse/macpulse.py"
    return (bundleInfo["MacPulsePython"] as? String ?? "/usr/bin/python3", script)
}

let backendPaths = loadBackendPaths()
var pythonPath: String { backendPaths.python }
var scriptPath: String { backendPaths.script }
var projectDirectory: String { (scriptPath as NSString).deletingLastPathComponent }

/// Only the installed release registers its scheduled task. Opening a DMG or
/// a development build never leaves a background job pointing at that path.
func registerBundledScanningIfInstalled() {
    guard bundledBackendPaths() != nil else { return }
    let parent = Bundle.main.bundleURL.deletingLastPathComponent().standardizedFileURL.path
    let userApplications = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").standardizedFileURL.path
    guard parent == "/Applications" || parent == userApplications else { return }
    DispatchQueue.global(qos: .utility).async {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: pythonPath)
        process.arguments = [scriptPath, "install"]
        process.environment = pythonEnvironment()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus != 0 { NSLog("MacPulse: 后台扫描任务注册失败，可重新打开应用后重试。") }
        } catch { NSLog("MacPulse: 无法注册后台扫描任务：\(error)") }
    }
}

// MARK: - 启动器模式

/// 带子命令运行（launchd 定时调用，如 `MacPulse scan --auto`）：只启动 Python，不加载界面。
/// 子进程继承本程序的“责任进程”身份，所以只需给 MacPulse.app 授予完全磁盘访问权限。
/// 用 posix_spawn + waitpid 阻塞等待，等待期间没有任何定时唤醒。
func runAsLauncherIfRequested() {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let first = args.first, !first.hasPrefix("-") else { return }
    var environment = pythonEnvironment()
    environment["PYTHONIOENCODING"] = "utf-8"
    let argv = [pythonPath, scriptPath] + args
    var cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
    var cEnv: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, pythonPath, nil, nil, &cArgs, &cEnv)
    guard rc == 0 else {
        FileHandle.standardError.write("MacPulse: 无法启动 \(pythonPath): \(String(cString: strerror(rc)))\n".data(using: .utf8)!)
        exit(1)
    }
    // 终止信号转给 Python，避免留下继续持锁的孤儿进程。
    for sig in [SIGTERM, SIGINT, SIGHUP] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
        source.setEventHandler { kill(pid, sig) }
        source.resume()
        launcherSignalSources.append(source)
    }
    var status: Int32 = 0
    while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
    let exited = (status & 0x7f) == 0
    exit(exited ? (status >> 8) & 0xff : 1)
}
private var launcherSignalSources: [DispatchSourceSignal] = []

// MARK: - 格式化

func formatBytes(_ b: Double) -> String {
    let a = abs(b)
    let units: [(String, Double)] = [("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("KB", 1e3)]
    for (u, d) in units where a >= d {
        let v = a / d
        return (v >= 100 ? String(format: "%.0f", v) : v >= 10 ? String(format: "%.1f", v) : String(format: "%.2f", v)) + " " + u
    }
    return String(format: "%.0f B", a)
}

func formatBytesSigned(_ b: Double) -> String {
    (b > 0 ? "+" : b < 0 ? "−" : "") + formatBytes(b)
}

func formatRate(_ b: Double?) -> String {
    guard let b = b, b.isFinite else { return "—" }
    return formatBytes(b) + "/s"
}

func formatPercent(_ v: Double?, digits: Int = 0) -> String {
    guard let v = v, v.isFinite else { return "—" }
    return String(format: "%.\(digits)f%%", v)
}

/// 菜单栏中的速率：位数固定，便于等宽对齐
func barRate(_ b: Double) -> String {
    if b < 1e6 { return String(format: "%.0f KB/s", b / 1e3) }
    if b < 1e9 { return String(format: b < 1e7 ? "%.1f MB/s" : "%.0f MB/s", b / 1e6) }
    return String(format: "%.1f GB/s", b / 1e9)
}

func formatSpan(_ seconds: Double) -> String {
    if seconds < 5400 { return "\(max(1, Int((seconds / 60).rounded()))) 分钟" }
    if seconds < 1.5 * 86400 { return "\(Int((seconds / 3600).rounded())) 小时" }
    return "\(Int((seconds / 86400).rounded())) 天"
}

func formatClock(_ t: Double, seconds: Bool = false) -> String {
    let f = DateFormatter()
    f.dateFormat = seconds ? "HH:mm:ss" : "HH:mm"
    return f.string(from: Date(timeIntervalSince1970: t))
}

func formatDateTime(_ t: Double) -> String {
    let d = Date(timeIntervalSince1970: t)
    let f = DateFormatter()
    f.dateFormat = Calendar.current.isDateInToday(d) ? "今天 HH:mm" : "M月d日 HH:mm"
    return f.string(from: d)
}

func displayPath(_ p: String) -> String {
    var p = p
    if p.hasPrefix("/System/Volumes/Data/") { p = String(p.dropFirst("/System/Volumes/Data".count)) }  // firmlink：同一位置
    let home = NSHomeDirectory()
    return p == home ? "~" : p.hasPrefix(home + "/") ? "~" + p.dropFirst(home.count) : p
}

// MARK: - 磁盘空间

let dataVolumePath = FileManager.default.fileExists(atPath: "/System/Volumes/Data") ? "/System/Volumes/Data" : "/"

/// 与 Python 端一致：数据卷的总容量与可用空间（不含可清除空间）
func diskSpace() -> (total: Double, free: Double)? {
    var s = statvfs()
    guard statvfs(dataVolumePath, &s) == 0 else { return nil }
    return (Double(s.f_blocks) * Double(s.f_frsize), Double(s.f_bavail) * Double(s.f_frsize))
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
