// 结束进程：身份校验、系统核心进程保护、确认与强制结束。
// 界面只提供 PID、名称和启动时间；真正结束之前在这里重新核对，防止 PID 被复用后误杀。

import Darwin
import Foundation

final class ProcessTerminator {
    /// 系统调用与界面交互都可以替换，便于在测试里驱动完整流程。
    struct Environment {
        var processName: (pid_t) -> String
        var processStart: (pid_t) -> String?
        /// 返回 0 表示成功，否则为 errno。
        var signal: (pid_t, Int32) -> Int32
        var ownPid: pid_t
        /// 提示性弹窗（不能结束的原因）。
        var inform: (_ title: String, _ message: String) -> Void
        /// 确认弹窗；completion 传入是否确认。
        var confirm: (_ title: String, _ message: String, _ confirmTitle: String, _ completion: @escaping (Bool) -> Void) -> Void
        var after: (_ seconds: Double, _ work: @escaping () -> Void) -> Void

        static func system(inform: @escaping (String, String) -> Void,
                           confirm: @escaping (String, String, String, @escaping (Bool) -> Void) -> Void) -> Environment {
            Environment(processName: ProcessTerminator.processName, processStart: ProcessTerminator.processStart,
                        signal: { pid, sig in kill(pid, sig) == 0 ? 0 : errno }, ownPid: getpid(), inform: inform, confirm: confirm,
                        after: { seconds, work in DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work) })
        }
    }

    static let critical: Set<String> = ["kernel_task", "launchd", "WindowServer", "loginwindow", "logd", "opendirectoryd",
                                        "configd", "securityd", "coreservicesd", "notifyd", "UserEventAgent", "powerd", "syslogd"]

    /// 与采样器相同的取名方式（proc_name 最长 32 字节，过长时用可执行文件名）
    static func processName(_ pid: pid_t) -> String {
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

    static func processStart(_ pid: pid_t) -> String? {
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size else { return nil }
        return "\(bsd.pbi_start_tvsec):\(bsd.pbi_start_tvusec)"
    }

    private let environment: Environment

    init(_ environment: Environment) { self.environment = environment }

    /// completion：(名称, 是否已结束, 说明)。
    func request(pid: pid_t, name: String, start: String?, completion: @escaping (String, Bool, String) -> Void) {
        let env = environment
        if pid <= 1 || pid == env.ownPid || ProcessTerminator.critical.contains(name) {
            let reason = pid == env.ownPid ? "这是 MacPulse 本身。" : "这是 macOS 的核心进程，结束后可能导致系统异常或注销。"
            env.inform("不能结束「\(name)」", reason)
            completion(name, false, reason)
            return
        }
        let current = env.processName(pid)
        guard let identity = env.processStart(pid), start == nil || start == identity else {
            completion(name, false, "进程已退出或发生变化，请等待列表刷新。")
            return
        }
        if ProcessTerminator.critical.contains(current) {
            env.inform("不能结束「\(current)」", "这是 macOS 的核心进程。")
            completion(name, false, "这是 macOS 的核心进程。")
            return
        }
        guard !current.isEmpty, current == name || name.hasPrefix(current) || current.hasPrefix(name) else {
            completion(name, true, "")   // 进程已退出（或 PID 已被其他进程使用）
            return
        }
        env.confirm("结束进程「\(name)」？", "PID \(pid)。该进程中未保存的内容将会丢失。", "结束进程") { [self] confirmed in
            guard confirmed else { completion(name, false, "已取消"); return }
            send(pid: pid, name: current, label: name, start: identity, signal: SIGTERM, completion: completion)
        }
    }

    private func send(pid: pid_t, name: String, label: String, start: String, signal: Int32,
                      completion: @escaping (String, Bool, String) -> Void) {
        let env = environment
        guard env.processStart(pid) == start, env.processName(pid) == name else {
            completion(label, false, "进程已退出或发生变化，请等待列表刷新。")
            return
        }
        let error = env.signal(pid, signal)
        if error != 0 {
            if error == ESRCH { completion(label, true, ""); return }
            let reason = error == EPERM ? "该进程属于系统或其他用户，没有权限结束。" : String(cString: strerror(error))
            env.inform("无法结束「\(label)」", reason)
            completion(label, false, reason)
            return
        }
        env.after(2) { [self] in
            let alive = env.signal(pid, 0) == 0 && env.processStart(pid) == start && env.processName(pid) == name
            guard alive && signal == SIGTERM else {
                completion(label, !alive, alive ? "未能结束「\(label)」" : "")
                return
            }
            env.confirm("「\(label)」未响应", "是否强制结束？进程将立即终止。", "强制结束") { [self] force in
                if force { send(pid: pid, name: name, label: label, start: start, signal: SIGKILL, completion: completion) }
                else { completion(label, false, "已取消强制结束") }
            }
        }
    }
}
