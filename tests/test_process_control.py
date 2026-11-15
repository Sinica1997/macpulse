"""Exercise production process controls against disposable children, without native dialogs."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


PROJECT = Path(__file__).resolve().parents[1]


class ProcessControlTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which("swiftc"), "requires macOS Swift")
    def test_identity_guards_protection_cancel_and_confirmed_child_termination(self):
        source = (PROJECT / "app/main.swift").read_text()
        identity = source[source.index("    func processName("):source.index("    func sendKillResult(")]
        controls = source[source.index("    func requestKill("):source.index("    // MARK: 主菜单")]
        # Use the production methods unchanged. Only the AppKit dialog/result
        # boundary is replaced, so no test can present a real confirmation.
        fixture = r'''
import Foundation
import Darwin

enum NSApplication {
    enum ModalResponse: Equatable { case alertFirstButtonReturn, alertSecondButtonReturn }
}
final class FixtureButton {
    let title: String
    var hasDestructiveAction = false
    init(_ title: String) { self.title = title }
}
final class NSAlert {
    enum Style { case warning }
    var alertStyle = Style.warning
    var messageText = ""
    var informativeText = ""
    var buttons: [FixtureButton] = []
    func addButton(withTitle title: String) -> FixtureButton {
        let button = FixtureButton(title); buttons.append(button); return button
    }
}
final class NativeControlFixture {
    var results: [(String, Bool, String)] = []
    var protections: [(String, String)] = []
    var confirmations: [(NSAlert, Bool)] = []
    var nextResponse = NSApplication.ModalResponse.alertSecondButtonReturn
    func showAlert(_ title: String, _ text: String) { protections.append((title, text)) }
    func sendKillResult(_ name: String, _ ok: Bool, _ error: String) { results.append((name, ok, error)) }
    func presentProcessConfirmation(_ alert: NSAlert, fromPanel: Bool,
                                    completion: @escaping (NSApplication.ModalResponse) -> Void) {
        confirmations.append((alert, fromPanel)); completion(nextResponse)
    }
''' + identity + controls + r'''
}

struct FixtureFailure: Error, CustomStringConvertible { let description: String }
func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw FixtureFailure(description: message) }
}
func stop(_ child: Process) {
    if child.isRunning { child.terminate() }
    child.waitUntilExit()
}
func runFixture() throws {
    let target = Process(), sentinel = Process()
    for child in [target, sentinel] {
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        // Even a crashed or timed-out harness cannot leave a long-lived child.
        child.arguments = ["10"]
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
    }
    try target.run()
    defer { stop(target) }
    try sentinel.run()
    defer { stop(sentinel) }
    let controller = NativeControlFixture()
    let pid = target.processIdentifier
    let name = controller.processName(pid)
    guard let start = controller.processStart(pid) else { throw FixtureFailure(description: "child identity unavailable") }
    try require(name == "sleep", "fixture must target its own sleep child")

    controller.requestKill(pid: pid, name: name, start: "recycled-pid")
    try require(target.isRunning && sentinel.isRunning, "stale start must not signal a process")
    try require(controller.results.last?.1 == false && controller.confirmations.isEmpty,
                "stale start must reject before confirmation")
    controller.requestKill(pid: pid, name: "unrelated-program", start: start)
    try require(target.isRunning && controller.confirmations.isEmpty,
                "a mismatched name must never reach confirmation or signal delivery")

    // Recheck identity at actual signal delivery, after a confirmation could
    // have remained open while the original process exited or PID was reused.
    controller.sendSignal(pid: pid, name: name, label: name, start: "recycled-pid", sig: SIGTERM)
    try require(target.isRunning && controller.results.last?.1 == false, "signal delivery must reject a stale start")
    controller.sendSignal(pid: pid, name: "unrelated-program", label: name, start: start, sig: SIGTERM)
    try require(target.isRunning && controller.results.last?.1 == false, "signal delivery must reject a changed name")

    let beforeProtection = controller.results.count
    controller.requestKill(pid: 1, name: "launchd", start: nil)
    controller.requestKill(pid: pid, name: "WindowServer", start: start)
    controller.requestKill(pid: getpid(), name: controller.processName(getpid()), start: controller.processStart(getpid()))
    try require(controller.protections.count == 3 && controller.confirmations.isEmpty,
                "core processes and MacPulse itself must stop before confirmation")
    try require(controller.protections.last?.1.contains("MacPulse") == true,
                "self-protection must explain the protected identity")
    let rejected = controller.results.dropFirst(beforeProtection)
    try require(rejected.count == 3 && rejected.allSatisfy { !$0.1 && !$0.2.isEmpty },
                "every protected-process refusal must return a failure so pending panel controls recover")
    try require(target.isRunning && sentinel.isRunning, "protection checks must not affect fixture children")

    let beforeCancellation = controller.results.count
    controller.requestKill(pid: pid, name: name, start: start, fromPanel: true)
    try require(target.isRunning, "cancelled confirmation must keep the process alive")
    try require(controller.confirmations.count == 1 && controller.confirmations[0].1,
                "the panel request must use the panel confirmation boundary")
    try require(controller.confirmations[0].0.buttons.first?.hasDestructiveAction == true,
                "the confirmation must identify its destructive action")
    try require(controller.results.count == beforeCancellation + 1 && controller.results.last?.1 == false &&
                controller.results.last?.2 == "已取消",
                "cancelling must return an explicit failure result so the panel can enable its button again")

    let priorResults = controller.results.count
    controller.nextResponse = .alertFirstButtonReturn
    controller.requestKill(pid: pid, name: name, start: start, fromPanel: true)
    target.waitUntilExit()
    try require(target.terminationReason == .uncaughtSignal && target.terminationStatus == SIGTERM,
                "a confirmed matching identity must receive SIGTERM")
    try require(sentinel.isRunning, "termination must affect only the selected fixture child")
    let deadline = Date().addingTimeInterval(3)
    while controller.results.count == priorResults && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    try require(controller.results.count == priorResults + 1 && controller.results.last?.1 == true,
                "the asynchronous result must report that the selected process exited")
    try require(controller.confirmations.count == 2, "an exited process must not prompt for force termination")
    try require(sentinel.isRunning, "the unrelated fixture child must remain alive through result reporting")
}
do {
    try runFixture()
    print("process control fixtures passed")
} catch {
    fputs("\(error)\n", stderr)
    exit(1)
}
'''
        with tempfile.TemporaryDirectory(prefix="macpulse-process-control-") as directory:
            folder = Path(directory)
            swift, binary = folder / "main.swift", folder / "process-control-test"
            swift.write_text(fixture)
            build = subprocess.run(["swiftc", "-swift-version", "5", "-module-cache-path", str(folder / "cache"),
                                    "-o", str(binary), str(swift)], capture_output=True, text=True, timeout=120)
            self.assertEqual(build.returncode, 0, build.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=20)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("process control fixtures passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
