// 按需启动的 Python 后端：扫描、分析、清理和 AI 这些不需要常驻的功能都通过它完成。
// 每次调用是一个短命进程，结束即退出；常驻部分不依赖 Python。

import AppKit

struct BackendResult {
    var status: Int32
    var output: Data

    /// 解析为 JSON 对象；失败时给出与界面一致的错误说明。
    var json: [String: Any] {
        if let object = try? JSONSerialization.jsonObject(with: output) as? [String: Any] { return object }
        let text = String(data: output, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ["ok": false, "error": text.isEmpty ? "命令执行失败（退出码 \(status)）" : String(text.suffix(400))]
    }
    var ok: Bool { json["ok"] as? Bool == true }
    /// 后端进程没能启动（解释器不存在或不可执行）时的状态码，区别于后端自己返回的失败。
    static let launchFailed: Int32 = -1
    var launchFailed: Bool { status == BackendResult.launchFailed }
}

/// 规则生成逐行报告进度，最终结果沿用普通 JSON 对象。
struct BackendJSONLines {
    private var pending = Data()
    private(set) var output = Data()

    mutating func append(_ data: Data) -> [[String: Any]] {
        pending.append(data)
        var events: [[String: Any]] = []
        while let newline = pending.firstIndex(of: 10) {
            let line = Data(pending[..<newline])
            pending.removeSubrange(...newline)
            if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], object["event"] as? String == "progress" {
                events.append(object)
            } else if !line.isEmpty { output = line }
        }
        return events
    }

    mutating func finish() -> [[String: Any]] {
        guard !pending.isEmpty else { return [] }
        return append(Data([10]))
    }
}

/// 取消与进程启动共用锁，关闭弹窗也能取消尚未启动的后台调用。
final class BackendCancellation {
    private let lock = NSLock()
    private var cancelled = false
    private var process: Process?

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func launch(_ process: Process) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        try process.run()
        self.process = process
        return true
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if let process = process, process.isRunning { process.terminate() }
    }
}

/// 逐个执行的任务队列（只在主线程使用）：前一项调用 `done` 之后才开始下一项。
final class SerialJobQueue {
    private var jobs: [(_ done: @escaping () -> Void) -> Void] = []
    private var running = false

    /// `job` 结束时必须调用一次 `done`，下一项才会开始。
    func enqueue(_ job: @escaping (_ done: @escaping () -> Void) -> Void) {
        jobs.append(job)
        runNext()
    }

    private func runNext() {
        guard !running, !jobs.isEmpty else { return }
        running = true
        let job = jobs.removeFirst()
        job {
            self.running = false
            self.runNext()
        }
    }
}

final class Backend {
    static let shared = Backend()
    private let pythonExecutable: String
    private let backendScript: String

    init(python: String = pythonPath, script: String = scriptPath) {
        pythonExecutable = python
        backendScript = script
    }
    /// 写设置的调用排队执行：`config` 命令是“读出、改几项、写回”，两个同时进行会丢掉其中一个的修改。
    private let configQueue = SerialJobQueue()
    private let queue = DispatchQueue(label: "local.macpulse.backend", qos: .userInitiated, attributes: .concurrent)
    /// 两类分析都会展开快照；避免打开自定义时段时同时驻留两套 Python 分析结果。
    private let analysisQueue = DispatchQueue(label: "local.macpulse.backend.analysis", qos: .userInitiated)
    /// 网络等待期间只保留两个 Python 进程，其余请求在启动和展开证据前排队。
    let aiQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "local.macpulse.backend.ai"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .utility
        return queue
    }()
    private static let aiRequests: Set<String> = ["explain", "explain-batch", "suggest-rules", "app-residue",
        "perf-analyze", "app-perf-analyze", "self-perf-analyze", "growth-analyze", "app-growth-analyze", "tools-discover", "tools-analyze", "test", "models"]
    /// 图形界面只允许调用这些子命令。
    static let allowed: Set<String> = ["app", "ai", "config", "status", "growth", "top", "scan"]

    static func aiFailureMessage(_ args: [String], result: [String: Any]) -> String? {
        let requests: Set<String> = ["test", "explain", "explain-batch", "suggest-rules", "tools-discover", "tools-analyze",
                                     "app-residue", "perf-analyze", "app-perf-analyze", "self-perf-analyze", "app-growth-analyze", "growth-analyze"]
        guard args.first == "ai", args.count > 1, requests.contains(args[1]), result["error"] as? String != "已取消" else { return nil }
        let errors = result["errors"] as? [String: String] ?? [:]
        let failed = result["ok"] as? Bool != true
        let partial = result["partial"] as? Bool == true || !errors.isEmpty
        let fallback = result["fallback_errors"] as? [String] ?? []
        if !failed && !partial && !fallback.isEmpty {
            return "AI 接口调用失败后已自动切换，分析已完成\n可在「设置 → AI 模型 → 调用记录」查看日志"
        }
        guard failed || partial else { return nil }
        let reasons = [result["error"] as? String ?? ""] + errors.values.sorted()
        let reason = reasons.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? "请重试"
        let summary = reason.components(separatedBy: .newlines).filter { !$0.isEmpty }.prefix(2).joined(separator: " · ")
        return (failed ? "AI 调用失败" : "部分 AI 分析失败") + "，" + String(summary.prefix(180)) + "\n可在「设置 → AI 模型 → 调用记录」查看日志"
    }

    /// 在后台线程运行，完成后回到主线程。
    @discardableResult
    func run(_ args: [String], input: Data? = nil, captureErrors: Bool = false,
             progress: (([String: Any]) -> Void)? = nil, cancellation: BackendCancellation? = nil,
             completion: @escaping (BackendResult) -> Void) -> Process? {
        guard let sub = args.first, Backend.allowed.contains(sub) else {
            completion(BackendResult(status: 2, output: Data("{\"ok\":false,\"error\":\"不支持的操作\"}".utf8)))
            return nil
        }
        let requestingWindow = NSApp?.keyWindow
        let finish: (BackendResult) -> Void = { [weak requestingWindow] result in
            if cancellation?.isCancelled != true, let message = Backend.aiFailureMessage(args, result: result.json) {
                let window = requestingWindow?.isVisible == true ? requestingWindow : NSApp?.mainWindow
                ToastView.show(message, in: window?.contentView, seconds: 8)
            }
            completion(result)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: pythonExecutable)
        process.arguments = [backendScript] + args
        var env = pythonEnvironment()
        env["PYTHONUNBUFFERED"] = "1"
        process.environment = env
        let inPipe = Pipe(), outPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = captureErrors ? outPipe : FileHandle.nullDevice
        let execution = args.first == "app" && ["report-data", "period-get", "app-growth-get"].contains(args.dropFirst().first ?? "") ? analysisQueue : queue
        let execute = {
            do {
                if let cancellation = cancellation {
                    guard try cancellation.launch(process) else {
                        DispatchQueue.main.async { finish(BackendResult(status: 1, output: Data("{\"ok\":false,\"error\":\"已取消\"}".utf8))) }
                        return
                    }
                } else { try process.run() }
            } catch {
                DispatchQueue.main.async {
                    finish(BackendResult(status: BackendResult.launchFailed, output: Data("{\"ok\":false,\"error\":\"无法启动 Python\"}".utf8)))
                }
                return
            }
            let diagnosticJob = SelfDiagnostics.shared.beginBackend(args, pid: process.processIdentifier)
            defer { SelfDiagnostics.shared.endBackend(diagnosticJob, status: process.terminationStatus) }
            var inputFailed = false
            if let input = input, !input.isEmpty {
                do { try inPipe.fileHandleForWriting.write(contentsOf: input) }
                catch {
                    inputFailed = true
                    if process.isRunning { process.terminate() }
                }
            }
            try? inPipe.fileHandleForWriting.close()
            let output: Data
            if let progress = progress {
                var lines = BackendJSONLines()
                while true {
                    let data = outPipe.fileHandleForReading.availableData
                    if data.isEmpty { break }
                    for event in lines.append(data) { DispatchQueue.main.async { progress(event) } }
                }
                for event in lines.finish() { DispatchQueue.main.async { progress(event) } }
                output = lines.output
            } else { output = outPipe.fileHandleForReading.readDataToEndOfFile() }
            process.waitUntilExit()
            let result = inputFailed
                ? BackendResult(status: 1, output: Data("{\"ok\":false,\"error\":\"请求已取消或无法发送分析数据\"}".utf8))
                : BackendResult(status: process.terminationStatus, output: output)
            DispatchQueue.main.async { finish(result) }
        }
        if sub == "ai", Backend.aiRequests.contains(args.dropFirst().first ?? "") {
            aiQueue.addOperation(execute)
        } else {
            execution.async(execute: execute)
        }
        return process
    }

    /// 以 JSON 传参并取回 JSON 结果。
    @discardableResult
    func call(_ args: [String], _ payload: [String: Any]? = nil, completion: @escaping ([String: Any]) -> Void) -> Process? {
        let input = payload.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        return run(args, input: input) { completion($0.json) }
    }

    /// 同步调用，只能在后台线程使用（例如删除前的校验）。
    func runSync(_ args: [String], input: Data? = nil) -> BackendResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: pythonExecutable)
        process.arguments = [backendScript] + args
        process.environment = pythonEnvironment()
        let inPipe = Pipe(), outPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return BackendResult(status: BackendResult.launchFailed, output: Data("{\"ok\":false,\"error\":\"无法启动 Python\"}".utf8)) }
        let diagnosticJob = SelfDiagnostics.shared.beginBackend(args, pid: process.processIdentifier)
        defer { SelfDiagnostics.shared.endBackend(diagnosticJob, status: process.terminationStatus) }
        if let input = input, !input.isEmpty { inPipe.fileHandleForWriting.write(input) }
        try? inPipe.fileHandleForWriting.close()
        let output = outPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return BackendResult(status: process.terminationStatus, output: output)
    }

    /// 保存设置（由 Python 端统一校验取值范围）。`items` 形如 ["notify=on"]。在主线程调用；多次保存逐个执行。
    /// `regenerate` 为 true 时同时更新扫描数据文件（影响增长排行、清理建议等的设置）。
    func saveConfig(_ items: [String], regenerate: Bool = false,
                    completion: @escaping (_ ok: Bool, _ message: String, _ config: [String: Any]) -> Void) {
        configQueue.enqueue { done in
            self.call(["config", "--json"] + (regenerate ? [] : ["--no-report"]) + items) { result in
                completion(result["ok"] as? Bool == true, result["error"] as? String ?? "", result["config"] as? [String: Any] ?? [:])
                done()
            }
        }
    }
}
