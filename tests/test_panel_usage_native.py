"""Run the native panel/usage bridge with disposable views and a fake sampler."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class PanelUsageNativeTests(unittest.TestCase):
    def test_panel_open_samples_without_main_subscription_and_close_returns_to_idle(self):
        compiler = shutil.which('swiftc')
        if not compiler:
            self.skipTest('Swift compiler is unavailable')
        source = (ROOT / 'app/main.swift').read_text()
        methods = source[source.index('    func sendPanelInit()'):source.index('    func resizePanel(')]
        methods += source[source.index('    func updateUsage(force:'):source.index('    // MARK: 扫描')]
        harness = r'''
import Foundation
func formatBytes(_ value: Double) -> String { String(value) }
enum Occlusion { case visible }
class Window { var isVisible = false; var occlusionState: Set<Occlusion> = [] }
class WebView {
    var scripts: [String] = []
    func evaluateJavaScript(_ script: String) { scripts.append(script) }
}
class Card { var toolTip = ""; func show(cpu: String?, mem: String) {} }
class Sampler {
    struct Part { var cpu = 20.0, mem = 100.0 }
    struct Sample { var cpu: Double? = 20; var mem = 100.0; var parts = [("main", Part())] }
    var count = 0
    func sample() -> Sample { count += 1; return Sample() }
}
class History {
    struct Record { var json: [String: Any] = ["t": Date().timeIntervalSince1970, "cpu": 1, "mem": 100] }
    var since: TimeInterval?
    func snapshot(since: TimeInterval? = nil) -> [[String: Any]] { self.since = since; return [Record().json] }
    func append(at: Date, cpu: Double?, mem: Double) -> Record { Record() }
}
struct Preferences { var lightweightMode = true }
class Harness {
    var window = Window(), usage = Sampler(), usageCard = Card(), usageHistory = History()
    var usageQueue = DispatchQueue(label: "panel-usage-test")
    var usageSampling = false, usageHistoryOn = false, panelOpen = true, panelReady = true
    var usageLastSample = Date().addingTimeInterval(-3)
    var latestUsage: [String: Any]?
    var panelWeb: WebView? = WebView(), panelCards: [String] = [], history: [String] = []
    var preferences = Preferences(), alertFree = 20e9
    var sent: [(String, [Any], WebView?)] = []
    func sendJS(_ name: String, _ args: [Any], to target: WebView? = nil) { sent.append((name,args,target)) }
METHODS
}
func pump(until condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(3)
    while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    precondition(condition(), "native callback did not arrive")
}
let app = Harness()
app.updateUsage()
pump { !app.usageSampling }
assert(app.usage.count == 1, "an open panel samples at two seconds even with its main window hidden")
assert(app.sent.count == 1 && app.sent[0].0 == "mpPanelUsageSample" && app.sent[0].2 === app.panelWeb)
assert(app.latestUsage != nil && !app.usageHistoryOn, "the panel is independent of the main report subscription")
app.sent = []; app.panelOpen = false; app.usageLastSample = Date().addingTimeInterval(-3)
app.updateUsage()
assert(!app.usageSampling && app.usage.count == 1, "a closed panel does not keep fast sampling active")
app.usageLastSample = Date().addingTimeInterval(-11); app.updateUsage()
pump { !app.usageSampling }
assert(app.usage.count == 2 && app.sent.isEmpty, "background history continues without rendering the closed panel")
app.panelOpen = true; app.usageLastSample = Date()
app.sendPanelInit()
pump { !app.usageSampling && app.sent.contains { $0.0 == "mpPanelUsageHistory" } }
assert(app.usage.count == 3, "reopening requests a fresh sample immediately")
assert(app.panelWeb!.scripts.count == 1)
assert(abs(app.usageHistory.since! - (Date().timeIntervalSince1970 - 600)) < 2, "only ten minutes of history are requested")
let snapshot = app.sent.first { $0.0 == "mpPanelUsageHistory" }!
assert(snapshot.2 === app.panelWeb && snapshot.1.count == 2, "history and current values go to the panel")
app.sent = []; app.usageHistoryOn = true; app.updateUsage(force: true)
pump { !app.usageSampling }
assert(Set(app.sent.map { $0.0 }) == Set(["mpUsageSample", "mpPanelUsageSample"]))
app.sent = []; app.sendPanelUsageHistory(); app.panelOpen = false
app.usageQueue.sync {}
RunLoop.main.run(until: Date().addingTimeInterval(0.02))
assert(app.sent.isEmpty, "queued snapshots do not render a panel that has closed")
app.panelOpen = true; app.panelReady = false; app.updateUsage(force: true)
pump { !app.usageSampling }
assert(app.sent.count == 1 && app.sent[0].0 == "mpUsageSample", "the panel must be ready before receiving samples")
print("passed")
'''.replace('METHODS', methods)
        with tempfile.TemporaryDirectory(prefix='macpulse-panel-usage-') as directory:
            folder = Path(directory)
            swift = folder / 'main.swift'
            swift.write_text(harness)
            binary = folder / 'panel-usage'
            result = subprocess.run([compiler, '-swift-version', '5', '-module-cache-path',
                                     str(ROOT / '.build/module-cache'), str(swift), '-o', str(binary)],
                                    capture_output=True, text=True, timeout=90)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=12)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(result.stdout.strip(), 'passed')


if __name__ == '__main__':
    unittest.main()
