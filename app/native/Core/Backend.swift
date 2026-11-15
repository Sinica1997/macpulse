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

final class Backend {
    static let shared = Backend()
    private let queue = DispatchQueue(label: "local.macpulse.backend", qos: .userInitiated, attributes: .concurrent)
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
        queue.async {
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

    /// 保存设置（由 Python 端统一校验取值范围）。`items` 形如 ["notify=on"]。
    func saveConfig(_ items: [String], completion: @escaping (_ ok: Bool, _ message: String, _ config: [String: Any]) -> Void) {
        call(["config", "--json", "--no-report"] + items) { result in
            completion(result["ok"] as? Bool == true, result["error"] as? String ?? "", result["config"] as? [String: Any] ?? [:])
        }
    }
}
