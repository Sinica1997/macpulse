// 结束进程：核心进程保护、身份核对、确认与强制结束。
// 系统调用和弹窗都通过 Environment 注入：大部分用例用一张假的进程表驱动，不会弹出任何对话框；
// 最后一个用例对自己启动的 /bin/sleep 子进程走一遍真实的流程（移植自旧的 test_process_control.py）。

import Darwin
import Foundation

/// 一张假的进程表和一套假的弹窗：记下终止流程做了什么，并按预先给定的方式作答。
private final class FakeSystem {
    struct Entry { var name: String; var start: String }

    var processes: [pid_t: Entry] = [:]
    /// 进程收到某个信号后是否退出。
    var dies: (Int32) -> Bool = { _ in true }
    /// 发信号时强制返回的错误码；nil 表示按进程表处理。
    var signalError: Int32?
    /// 依次回答每一个确认弹窗；用完之后一律取消。
    var answers: [Bool] = []
    /// 确认弹窗打开期间发生的事（例如进程自己退出了）。
    var whileConfirming: (() -> Void)?

    private(set) var signals: [(pid: pid_t, signal: Int32)] = []
    private(set) var informs: [(title: String, message: String)] = []
    private(set) var confirms: [(title: String, message: String, button: String)] = []
    private(set) var delayed: [(seconds: Double, work: () -> Void)] = []
    private(set) var results: [(name: String, ok: Bool, message: String)] = []

    static let ownPid: pid_t = 999
    private lazy var terminator = ProcessTerminator(ProcessTerminator.Environment(
        processName: { [unowned self] pid in self.processes[pid]?.name ?? "" },
        processStart: { [unowned self] pid in self.processes[pid]?.start },
        signal: { [unowned self] pid, signal in
            self.signals.append((pid, signal))
            if let error = self.signalError { return error }
            guard self.processes[pid] != nil else { return ESRCH }
            if signal != 0, self.dies(signal) { self.processes[pid] = nil }
            return 0
        },
        ownPid: FakeSystem.ownPid,
        inform: { [unowned self] title, message in self.informs.append((title, message)) },
        confirm: { [unowned self] title, message, button, completion in
            self.confirms.append((title, message, button))
            self.whileConfirming?()
            completion(self.answers.isEmpty ? false : self.answers.removeFirst())
        },
        after: { [unowned self] seconds, work in self.delayed.append((seconds, work)) }))

    init(_ processes: [pid_t: Entry] = [:], answers: [Bool] = []) {
        self.processes = processes
        self.answers = answers
    }

    func request(_ pid: pid_t, _ name: String, start: String?) {
        terminator.request(pid: pid, name: name, start: start) { [unowned self] name, ok, message in
            self.results.append((name, ok, message))
        }
    }

    /// 让“2 秒后”的检查现在就执行。
    func runDelayed() {
        let pending = delayed
        delayed.removeAll()
        for item in pending { item.work() }
    }

    var sentSignals: [Int32] { signals.map { $0.signal } }
    var lastResult: String { results.last.map { "\($0.name)|\($0.ok)|\($0.message)" } ?? "没有结果" }
}

private let safari = FakeSystem.Entry(name: "Safari", start: "6:0")
private let changed = "进程已退出或发生变化，请等待列表刷新。"

/// 一个很快会自行退出的子进程：即使测试程序中途崩溃，也不会留下长期存在的进程。
private func spawnSleep(seconds: Int = 15) throws -> Process {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = [String(seconds)]
    child.standardOutput = FileHandle.nullDevice
    child.standardError = FileHandle.nullDevice
    try child.run()
    return child
}

private func stop(_ child: Process) {
    if child.isRunning { child.terminate() }
    child.waitUntilExit()
}

func runProcessTerminatorTests() {
    test("ProcessTerminator：系统核心进程与 MacPulse 自身在确认之前就被拒绝") {
        let system = FakeSystem([1: .init(name: "launchd", start: "1:0"), 500: .init(name: "WindowServer", start: "5:0"),
                                 FakeSystem.ownPid: .init(name: "MacPulse", start: "9:0"), 600: safari],
                                answers: [true, true, true, true, true])      // 即使用户会点确认，也不该走到确认这一步
        system.request(1, "launchd", start: nil)
        system.request(500, "WindowServer", start: "5:0")
        system.request(FakeSystem.ownPid, "MacPulse", start: "9:0")
        system.request(0, "kernel_task", start: nil)
        // 名称来自界面上的列表：只要是核心进程的名称，不管 PID 指向谁都拒绝
        system.request(600, "loginwindow", start: "6:0")
        expectEqual(system.informs.count, 5)
        expect(system.confirms.isEmpty && system.signals.isEmpty && system.delayed.isEmpty)
        expectEqual(system.results.map { $0.name }, ["launchd", "WindowServer", "MacPulse", "kernel_task", "loginwindow"])
        expect(system.results.allSatisfy { !$0.ok && !$0.message.isEmpty }, "每次拒绝都要给出结果和原因，界面才能恢复按钮")
        expectEqual(system.informs.first?.title, "不能结束「launchd」")
        expect(system.informs.first?.message.contains("核心进程") == true)
        guard system.informs.count == 5 else { return }
        expectEqual(system.informs[2].title, "不能结束「MacPulse」")
        expectEqual(system.informs[2].message, "这是 MacPulse 本身。")
        expectEqual(system.processes.count, 4, "进程表不应有任何变化")
    }

    test("ProcessTerminator：保护名单里的每一个名称都不能结束") {
        expect(ProcessTerminator.critical.isSuperset(of: ["kernel_task", "launchd", "WindowServer", "loginwindow"]))
        for name in ProcessTerminator.critical.sorted() {
            let system = FakeSystem([600: .init(name: name, start: "6:0")], answers: [true])
            system.request(600, name, start: "6:0")
            expect(system.signals.isEmpty && system.confirms.isEmpty, name)
            expectEqual(system.results.count, 1, name)
            expect(system.results.first?.ok == false, name)
        }
    }

    test("ProcessTerminator：PID 已被核心进程复用时拒绝") {
        // 列表里还是旧进程的名字，但这个 PID 现在属于 launchd
        let system = FakeSystem([700: .init(name: "launchd", start: "7:0")], answers: [true])
        system.request(700, "Safari", start: nil)
        expectEqual(system.informs.map { $0.title }, ["不能结束「launchd」"])
        expectEqual(system.lastResult, "Safari|false|这是 macOS 的核心进程。")
        expect(system.confirms.isEmpty && system.signals.isEmpty)
    }

    test("ProcessTerminator：启动时间对不上或进程已退出时拒绝，不弹出确认") {
        let system = FakeSystem([600: safari], answers: [true, true])
        system.request(600, "Safari", start: "5:999")        // 同名、同 PID，但启动时间不同：PID 被复用了
        expectEqual(system.lastResult, "Safari|false|" + changed)
        system.request(601, "Safari", start: "6:0")          // 这个 PID 上已经没有进程
        expectEqual(system.lastResult, "Safari|false|" + changed)
        expectEqual(system.results.count, 2)
        expect(system.confirms.isEmpty && system.signals.isEmpty && system.informs.isEmpty)
        expect(system.processes[600] != nil)
    }

    test("ProcessTerminator：PID 上已经是另一个进程时视为原进程已退出，不发信号") {
        let system = FakeSystem([600: .init(name: "Mail", start: "6:0")], answers: [true])
        system.request(600, "Safari", start: nil)
        expectEqual(system.lastResult, "Safari|true|", "要结束的进程已经不在了：按已结束处理")
        expect(system.confirms.isEmpty && system.signals.isEmpty)
        expect(system.processes[600] != nil, "现在占用这个 PID 的进程不能受影响")
    }

    test("ProcessTerminator：列表里的名称与系统给出的名称互为前缀时仍是同一个进程") {
        // 系统给出的进程名最长 32 字节，过长的会被截断；两边的写法可能一长一短
        let system = FakeSystem([600: .init(name: "com.apple.WebKit.WebContent", start: "6:0")])
        system.request(600, "com.apple.WebKit.WebContent.Development", start: "6:0")
        system.request(600, "com.apple.WebKit", start: "6:0")
        expectEqual(system.confirms.count, 2)
        expectEqual(system.results.map { $0.message }, ["已取消", "已取消"])
        // 结果用的是界面上的名称，界面靠它找到对应的那一行
        expectEqual(system.results.map { $0.name }, ["com.apple.WebKit.WebContent.Development", "com.apple.WebKit"])
    }

    test("ProcessTerminator：用户取消后不发信号") {
        let system = FakeSystem([4242: safari], answers: [false])
        system.request(4242, "Safari", start: "6:0")
        expectEqual(system.confirms.count, 1)
        expectEqual(system.confirms.first?.title, "结束进程「Safari」？")
        expect(system.confirms.first?.message.contains("PID 4242") == true)
        expectEqual(system.confirms.first?.button, "结束进程")
        expectEqual(system.lastResult, "Safari|false|已取消")
        expect(system.signals.isEmpty && system.delayed.isEmpty && system.informs.isEmpty)
        expect(system.processes[4242] != nil)
    }

    test("ProcessTerminator：确认弹窗打开期间进程退出、被替换或换了名字，确认后不发信号") {
        // 弹窗可能开着很久；真正发信号之前要重新核对身份
        let mutations: [(String, (FakeSystem) -> Void)] = [
            ("进程自己退出了", { $0.processes[600] = nil }),
            ("PID 被新的同名进程复用", { $0.processes[600] = .init(name: "Safari", start: "8:0") }),
            ("同一个 PID 上换成了别的程序", { $0.processes[600] = .init(name: "Mail", start: "6:0") }),
        ]
        for (label, mutate) in mutations {
            let system = FakeSystem([600: safari], answers: [true])
            system.whileConfirming = { [unowned system] in mutate(system) }
            system.request(600, "Safari", start: "6:0")
            expectEqual(system.confirms.count, 1, label)
            expect(system.signals.isEmpty, label)
            expectEqual(system.lastResult, "Safari|false|" + changed, label)
            expect(system.delayed.isEmpty, label)
        }
    }

    test("ProcessTerminator：确认后发送 SIGTERM，两秒后确认进程已退出才报告成功") {
        let system = FakeSystem([600: safari], answers: [true])
        system.request(600, "Safari", start: "6:0")
        expectEqual(system.sentSignals, [SIGTERM])
        expectEqual(system.signals.first?.pid, 600)
        expect(system.results.isEmpty, "要等确认进程是否真的退出之后才给出结果")
        expectEqual(system.delayed.map { $0.seconds }, [2])
        system.runDelayed()
        expectEqual(system.sentSignals, [SIGTERM, 0], "用信号 0 探测进程是否还在，不会影响它")
        expectEqual(system.lastResult, "Safari|true|")
        expectEqual(system.confirms.count, 1, "已经退出的进程不再询问是否强制结束")
        expect(system.informs.isEmpty)
    }

    test("ProcessTerminator：进程不响应 SIGTERM 时询问是否强制结束，同意后发送 SIGKILL") {
        let system = FakeSystem([600: safari], answers: [true, true])
        system.dies = { $0 == SIGKILL }
        system.request(600, "Safari", start: "6:0")
        system.runDelayed()                                   // 两秒后进程还在
        expectEqual(system.confirms.count, 2)
        expectEqual(system.confirms.last?.title, "「Safari」未响应")
        expectEqual(system.confirms.last?.button, "强制结束")
        expectEqual(system.sentSignals, [SIGTERM, 0, SIGKILL])
        expect(system.results.isEmpty)
        system.runDelayed()
        expectEqual(system.lastResult, "Safari|true|")
        expectEqual(system.results.count, 1)
        expect(system.processes[600] == nil)
    }

    test("ProcessTerminator：拒绝强制结束时进程保留；强制结束后仍在则如实报告失败") {
        let declined = FakeSystem([600: safari], answers: [true, false])
        declined.dies = { _ in false }
        declined.request(600, "Safari", start: "6:0")
        declined.runDelayed()
        expectEqual(declined.lastResult, "Safari|false|已取消强制结束")
        expectEqual(declined.sentSignals, [SIGTERM, 0], "没有同意就不能发 SIGKILL")
        expect(declined.processes[600] != nil)

        let stubborn = FakeSystem([600: safari], answers: [true, true, true])
        stubborn.dies = { _ in false }
        stubborn.request(600, "Safari", start: "6:0")
        stubborn.runDelayed()
        stubborn.runDelayed()
        expectEqual(stubborn.sentSignals, [SIGTERM, 0, SIGKILL, 0])
        expectEqual(stubborn.lastResult, "Safari|false|未能结束「Safari」")
        expectEqual(stubborn.confirms.count, 2, "强制结束之后不再追问")
        expect(stubborn.delayed.isEmpty)
    }

    test("ProcessTerminator：等待的两秒里 PID 被别的进程复用，按原进程已退出处理") {
        let system = FakeSystem([600: safari], answers: [true, true])
        system.dies = { _ in false }
        system.request(600, "Safari", start: "6:0")
        system.processes[600] = .init(name: "Safari", start: "9:9")      // 原进程退出，新的同名进程拿到了同一个 PID
        system.runDelayed()
        expectEqual(system.lastResult, "Safari|true|")
        expectEqual(system.confirms.count, 1, "不能对新进程提出强制结束")
        expectEqual(system.sentSignals, [SIGTERM, 0])
    }

    test("ProcessTerminator：发信号失败时说明原因；进程恰好已经退出算作成功") {
        let denied = FakeSystem([600: safari], answers: [true])
        denied.signalError = EPERM
        denied.request(600, "Safari", start: "6:0")
        expectEqual(denied.lastResult, "Safari|false|该进程属于系统或其他用户，没有权限结束。")
        expectEqual(denied.informs.map { $0.title }, ["无法结束「Safari」"])
        expect(denied.delayed.isEmpty)

        let gone = FakeSystem([600: safari], answers: [true])
        gone.signalError = ESRCH
        gone.request(600, "Safari", start: "6:0")
        expectEqual(gone.lastResult, "Safari|true|")
        expect(gone.informs.isEmpty && gone.delayed.isEmpty)

        let other = FakeSystem([600: safari], answers: [true])
        other.signalError = EINVAL
        other.request(600, "Safari", start: "6:0")
        expectEqual(other.lastResult, "Safari|false|" + String(cString: strerror(EINVAL)))
        expectEqual(other.informs.count, 1)
    }

    test("ProcessTerminator：读取真实进程的名称与启动时间") {
        let me = getpid()
        let start = try require(ProcessTerminator.processStart(me))
        // “秒:微秒”，与进程列表里每一行的 start 是同一种写法
        let parts = start.split(separator: ":")
        expectEqual(parts.count, 2)
        expect(parts.allSatisfy { Int($0) != nil }, start)
        expect(abs(Double(parts.first.flatMap { Int($0) } ?? 0) - Date().timeIntervalSince1970) < 3600, "启动时间应在最近：\(start)")
        expectEqual(ProcessTerminator.processStart(me), start, "同一个进程的启动时间不变")
        expect(!ProcessTerminator.processName(me).isEmpty)
        // 不存在的进程
        expect(ProcessTerminator.processStart(0x7FFF_FFF0) == nil)
        expectEqual(ProcessTerminator.processName(0x7FFF_FFF0), "")
    }

    test("ProcessTerminator：对真实的 sleep 子进程走完整流程，只影响被选中的那一个") {
        let target = try spawnSleep()
        defer { stop(target) }
        let sentinel = try spawnSleep()
        defer { stop(sentinel) }
        let pid = target.processIdentifier

        var answers: [Bool] = [], confirms = 0
        var informs: [(title: String, message: String)] = [], results: [(name: String, ok: Bool, message: String)] = []
        var delayed: [() -> Void] = [], delivered: [Int32] = [], stray: [pid_t] = []
        var environment = ProcessTerminator.Environment.system(
            inform: { title, message in informs.append((title, message)) },
            confirm: { _, _, _, completion in
                confirms += 1
                completion(answers.isEmpty ? false : answers.removeFirst())
            })
        // 保险：除了被选中的那个子进程，任何 PID 都不会真的收到信号
        let deliver = environment.signal
        environment.signal = { victim, signal in
            guard victim == pid else { stray.append(victim); return EPERM }
            delivered.append(signal)
            return deliver(victim, signal)
        }
        environment.after = { _, work in delayed.append(work) }
        let terminator = ProcessTerminator(environment)
        func request(_ pid: pid_t, _ name: String, _ start: String?) {
            terminator.request(pid: pid, name: name, start: start) { results.append(($0, $1, $2)) }
        }

        let name = ProcessTerminator.processName(pid)
        let start = try require(ProcessTerminator.processStart(pid), "读不到子进程的启动时间")
        expectEqual(name, "sleep")

        // 启动时间对不上（PID 被复用的情形）、名称对不上：都不确认、不发信号
        request(pid, name, "recycled-pid")
        expect(results.last?.ok == false)
        request(pid, "unrelated-program", start)
        expectEqual(confirms, 0)
        expect(delivered.isEmpty && target.isRunning && sentinel.isRunning)

        // 核心进程与测试程序自己：在确认之前拒绝，并给出失败结果
        let before = results.count
        request(1, "launchd", nil)
        request(pid, "WindowServer", start)
        request(getpid(), ProcessTerminator.processName(getpid()), ProcessTerminator.processStart(getpid()))
        expectEqual(informs.count, 3)
        expect(informs.last?.message.contains("MacPulse") == true)
        expectEqual(confirms, 0)
        expectEqual(results.count, before + 3)
        expect(results.suffix(3).allSatisfy { !$0.ok && !$0.message.isEmpty })
        expect(delivered.isEmpty && target.isRunning && sentinel.isRunning)

        // 取消
        answers = [false]
        request(pid, name, start)
        expectEqual(confirms, 1)
        expect(results.last?.ok == false && results.last?.message == "已取消")
        expect(delivered.isEmpty && target.isRunning)

        // 确认：子进程收到 SIGTERM 并退出
        answers = [true]
        let count = results.count
        request(pid, name, start)
        expectEqual(delivered, [SIGTERM])
        guard delivered == [SIGTERM] else { return }          // 没有发出信号就不必等子进程退出了
        target.waitUntilExit()
        expect(target.terminationReason == .uncaughtSignal, "子进程应因信号而结束")
        expectEqual(target.terminationStatus, SIGTERM)
        expectEqual(results.count, count, "结果在两秒后的检查里给出")
        expectEqual(delayed.count, 1)
        for work in delayed { work() }
        expectEqual(results.count, count + 1)
        expect(results.last?.ok == true && results.last?.name == "sleep" && results.last?.message == "")
        expectEqual(confirms, 2, "已经退出的进程不再询问是否强制结束")
        expect(stray.isEmpty, "不应向其他进程发信号：\(stray)")
        expect(sentinel.isRunning, "另一个子进程不受影响")
    }
}
