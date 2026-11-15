// 轻量模式下的进程交接：主窗口关闭后，把常驻的工作（菜单栏、采样、历史）交给一个新启动的干净进程，自己退出。
//
// 为什么需要：界面用过之后，系统框架的缓存和内存分配器里的碎片无法在进程内归还。
// 实测只有菜单栏时约 15 MB；打开过主窗口再关闭，即使窗口、页面、视图全部释放，仍会留下 40–100 MB。
// 换一个进程是唯一能回到十几 MB 的办法，所以轻量模式（“只保留菜单栏和后台监控”）下关闭主窗口后做一次交接。
//
// 过程：
//   旧进程启动新进程（带 --takeover <标识> <旧进程号>）→ 新进程就绪后发出通知并等待 →
//   旧进程停止采样、把历史写入数据库、撤掉菜单栏项，然后退出 → 新进程开始采样并显示菜单栏项。
// 任何一步不顺利（新进程没启动、期间用户又打开了窗口或面板、开始了扫描）都放弃交接，旧进程照常运行。
//
// 这个文件只有判断和约定；启动进程、收发通知的代码在 AppDelegate。

import Foundation

enum Handover {
    static let ready = Notification.Name("local.macpulse.handover.ready")
    static let done = Notification.Name("local.macpulse.handover.done")
    static let cancel = Notification.Name("local.macpulse.handover.cancel")

    /// 决定能否交接所看的状态。
    struct State: Equatable {
        /// 作为 App 包运行（命令行测试程序、没有包标识的运行方式不交接）。
        var bundled = false
        /// 没有被调试用的运行方式（截图、测量）禁用。
        var enabled = true
        var lightweight = false
        /// 本进程打开过主窗口：没打开过就没有要归还的界面内存。
        var windowUsed = false
        var windowOpen = false
        var panelOpen = false
        /// 扫描、清理等维护操作、AI 分析或授权引导正在进行。
        var busy = false
    }

    enum Decision: Equatable {
        /// 现在就交接。
        case go
        /// 条件暂时不满足，稍后再看。
        case wait
        /// 不需要或不应该交接（要等下一次关闭主窗口再考虑）。
        case no
    }

    static func decide(_ state: State) -> Decision {
        guard state.bundled, state.enabled, state.lightweight, state.windowUsed else { return .no }
        if state.windowOpen { return .no }
        if state.panelOpen || state.busy { return .wait }
        return .go
    }

    /// 以接手方式启动时的参数。
    struct Takeover: Equatable {
        var token: String
        var pid: pid_t
    }

    /// 启动新进程时传给它的参数。
    static func arguments(token: String, pid: pid_t) -> [String] {
        ["--background", "--takeover", token, String(pid)]
    }

    /// 从命令行参数里读出接手信息；不是以接手方式启动、或参数不完整时返回 nil。
    static func takeover(from arguments: [String]) -> Takeover? {
        guard let index = arguments.firstIndex(of: "--takeover"), index + 2 < arguments.count,
              !arguments[index + 1].isEmpty, let pid = pid_t(arguments[index + 2]), pid > 1 else { return nil }
        return Takeover(token: arguments[index + 1], pid: pid)
    }

    /// 新进程要沿用的环境变量：数据、缓存、日志目录的位置（用环境变量指定了位置时，新进程必须用同一份数据）。
    static func inheritedEnvironment(_ environment: [String: String]) -> [String: String] {
        environment.filter { ["MACPULSE_DIR", "MACPULSE_CACHE_DIR", "MACPULSE_LOG_DIR"].contains($0.key) }
    }

    /// 这个进程号对应的进程是否还在运行。
    static func isRunning(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }
}
