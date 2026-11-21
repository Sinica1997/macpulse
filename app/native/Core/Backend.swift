// 按需启动的 Python 后端：扫描、分析、清理和 AI 这些不需要常驻的功能都通过它完成。
// 每次调用是一个短命进程，结束即退出；常驻部分不依赖 Python。

import Foundation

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
    /// 写设置的调用排队执行：`config` 命令是“读出、改几项、写回”，两个同时进行会丢掉其中一个的修改。
    private let configQueue = SerialJobQueue()
    private let queue = DispatchQueue(label: "local.macpulse.backend", qos: .userInitiated, attributes: .concurrent)
    /// 两类分析都会展开快照；避免打开自定义时段时同时驻留两套 Python 分析结果。
    private let analysisQueue = DispatchQueue(label: "local.macpulse.backend.analysis", qos: .userInitiated)
    /// 图形界面只允许调用这些子命令。
    static let allowed: Set<String> = ["app", "ai", "config", "status", "growth", "top", "report", "scan"]

    /// 在后台线程运行，完成后回到主线程。
    @discardableResult
    func run(_ args: [String], input: Data? = nil, captureErrors: Bool = false,
             completion: @escaping (BackendResult) -> Void) -> Process? {
        guard let sub = args.first, Backend.allowed.contains(sub) else {
            completion(BackendResult(status: 2, output: Data("{\"ok\":false,\"error\":\"不支持的操作\"}".utf8)))
            return nil
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: pythonPath)
        process.arguments = [scriptPath] + args
        var env = pythonEnvironment()
        env["PYTHONUNBUFFERED"] = "1"
        process.environment = env
        let inPipe = Pipe(), outPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = captureErrors ? outPipe : FileHandle.nullDevice
        let execution = args.first == "app" && ["report-data", "period-get", "app-growth-get"].contains(args.dropFirst().first ?? "") ? analysisQueue : queue
        execution.async {
            do { try process.run() } catch {
                DispatchQueue.main.async {
                    completion(BackendResult(status: BackendResult.launchFailed, output: Data("{\"ok\":false,\"error\":\"无法启动 Python\"}".utf8)))
                }
                return
            }
            if let input = input, !input.isEmpty { inPipe.fileHandleForWriting.write(input) }
            try? inPipe.fileHandleForWriting.close()
            let output = outPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let result = BackendResult(status: process.terminationStatus, output: output)
            DispatchQueue.main.async { completion(result) }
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
        process.executableURL = URL(fileURLWithPath: pythonPath)
        process.arguments = [scriptPath] + args
        process.environment = pythonEnvironment()
        let inPipe = Pipe(), outPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return BackendResult(status: BackendResult.launchFailed, output: Data("{\"ok\":false,\"error\":\"无法启动 Python\"}".utf8)) }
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
