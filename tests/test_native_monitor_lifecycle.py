"""Exercise production native lifecycle and notification methods without showing UI."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


def swift_method(source, marker, after=0):
    start = source.index(marker, after)
    opening = source.index("{", start)
    depth = 1
    cursor = opening + 1
    while depth:
        if source[cursor] == "{":
            depth += 1
        elif source[cursor] == "}":
            depth -= 1
        cursor += 1
    return source[start:cursor].replace("@objc ", "")


class NativeMonitoringLifecycleTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        compiler = shutil.which("swiftc")
        if not compiler:
            raise unittest.SkipTest("Swift compiler is unavailable")
        cls.temporary = tempfile.TemporaryDirectory(prefix="macpulse-native-lifecycle-")
        cls.addClassCleanup(cls.temporary.cleanup)
        folder = Path(cls.temporary.name)
        source = (ROOT / "app/main.swift").read_text()
        preferences = source[source.index("let perfCardIDs ="):source.index("/// 注入报告页面")]
        delegate = source.index("final class AppDelegate:")
        markers = ["func applicationShouldTerminateAfterLastWindowClosed(", "@objc func showWindow()",
            "func windowWillClose(", "func updateActivationPolicy()", "func startPerf()", "func stopPerf()",
            "func refreshMonitor()", "func handleSample(", "func killMonitor()", "func syncMonitoringActivity()",
            "func requestNotificationPermission()", "func notifyPerformanceEvent(",
            "func deliverPendingPerformanceNotification()", "func webView(_ webView: WKWebView, didFinish"]
        methods = "\n".join(swift_method(source, marker, delegate) for marker in markers)
        first_notification = source.index("func userNotificationCenter(", delegate)
        methods += "\n" + swift_method(source, "func userNotificationCenter(", first_notification)
        methods += "\n" + swift_method(source, "func userNotificationCenter(", first_notification + 1)
        harness = r'''
import Foundation
var fixtureConfig: [String: Any] = [:]
func readConfig() -> [String: Any] { fixtureConfig }
enum ActivationPolicy { case regular, accessory }
class NSWindow: NSObject { func makeKeyAndOrderFront(_ sender: Any?) {} }
class NSApplication: NSObject {
    var policy = ActivationPolicy.regular
    func setActivationPolicy(_ value: ActivationPolicy) { policy = value }
    func activate(ignoringOtherApps: Bool) {}
}
let NSApp = NSApplication()
class WKNavigation: NSObject {}
class WKWebView: NSObject {
    var scripts: [String] = []
    func evaluateJavaScript(_ script: String) { scripts.append(script) }
}
final class FakeProcess { var isRunning = true; func terminate() { isRunning = false } }
final class FakeRecorder { var samples: [String] = []; func record(_ sample: String) { samples.append(sample) } }
struct UNAuthorizationOptions: OptionSet {
    let rawValue: Int
    static let alert = Self(rawValue: 1), sound = Self(rawValue: 2)
}
struct UNNotificationPresentationOptions: OptionSet {
    let rawValue: Int
    static let banner = Self(rawValue: 1), sound = Self(rawValue: 2), list = Self(rawValue: 4)
}
enum UNAuthorizationStatus { case notDetermined, authorized, provisional, denied }
struct NotificationSettings { var authorizationStatus: UNAuthorizationStatus }
struct UNNotificationSound { static let `default` = Self() }
class UNMutableNotificationContent {
    var title = "", body = ""
    var sound: UNNotificationSound?
    var userInfo: [String: Any] = [:]
}
struct UNNotificationRequest {
    let identifier: String, content: UNMutableNotificationContent
    let trigger: String?
}
struct UNNotification { let request: UNNotificationRequest }
struct UNNotificationResponse { let notification: UNNotification }
final class UNUserNotificationCenter {
    static let shared = UNUserNotificationCenter()
    static func current() -> UNUserNotificationCenter { shared }
    var status = UNAuthorizationStatus.authorized
    var grantPermission = true, permissionChecks = 0
    var requests: [UNNotificationRequest] = []
    var requestedOptions: UNAuthorizationOptions = []
    func getNotificationSettings(completionHandler: (NotificationSettings) -> Void) { completionHandler(NotificationSettings(authorizationStatus: status)) }
    func requestAuthorization(options: UNAuthorizationOptions, completionHandler: (Bool, Error?) -> Void) {
        permissionChecks += 1; requestedOptions = options; completionHandler(grantPermission, nil)
    }
    func add(_ request: UNNotificationRequest) { requests.append(request) }
    func reset() { requests = []; permissionChecks = 0; requestedOptions = []; status = .authorized; grantPermission = true }
}
''' + preferences + r'''
final class Harness {
    var preferences = MonitorPreferences(["lightweight_mode": true, "app_alerts_enabled": true])
    var window = NSWindow(), web = WKWebView(), panelWeb: WKWebView? = WKWebView()
    var mainWindowOpen = true, pageOn = true, panelOpen = false, panelReady = true, mainWebReady = true
    var pendingPerformanceAppKey: String?
    var monitoringActivity: NSObjectProtocol?
    var perfArgs: [String] = [], perfProc: FakeProcess?
    var latest: [String: Any] = [:], history: [String] = []
    var performanceRecorder = FakeRecorder()
    var sent: [(String, [Any])] = []
    var starts = 0, simulatePageResubscription = false
    func sendJS(_ name: String, _ arguments: [Any]) {
        sent.append((name, arguments))
        if name == "mpWindowShown" && simulatePageResubscription { startPerf() }
    }
    func startMonitor(_ args: [String]) { starts += 1; perfProc = FakeProcess(); syncMonitoringActivity() }
    func updateStatusTitle() {}
''' + methods + r'''
}

func lifecycle() {
    let app = Harness()
    app.startPerf()
    assert(app.perfArgs[1] == "1" && app.perfArgs.contains("--apps"))
    assert(app.monitoringActivity != nil)
    let visibleRecorder = app.performanceRecorder
    app.windowWillClose(Notification(name: Notification.Name("close"), object: app.window))
    assert(!app.mainWindowOpen && !app.pageOn && NSApp.policy == .accessory)
    assert(app.perfProc?.isRunning == true && app.perfArgs[1] == "2" && app.perfArgs.contains("--apps"))
    assert(app.monitoringActivity != nil && app.performanceRecorder === visibleRecorder)
    assert(!app.applicationShouldTerminateAfterLastWindowClosed(NSApp))
    let sample: [String: Any] = ["t": 123, "top": ["sampled_at":123, "processes":[["pid":42,"name":"Fixture","cpu":99]]]]
    let json = String(data: try! JSONSerialization.data(withJSONObject: sample), encoding: .utf8)!
    app.handleSample(sample, json: json)
    assert(app.performanceRecorder.samples == [json], "closed-window sampling still records the complete application list")
    assert(app.web.scripts.isEmpty, "the closed page does not receive high-frequency rendering work")
    let compact = try! JSONSerialization.jsonObject(with: app.history[0].data(using: .utf8)!) as! [String: Any]
    assert((compact["top"] as! [String: Any])["processes"] == nil)
    // No visibilitychange is emitted: showWindow must ask the page to resubscribe itself.
    app.simulatePageResubscription = true
    app.showWindow()
    assert(app.mainWindowOpen && app.pageOn && NSApp.policy == .regular)
    assert(app.sent.last!.0 == "mpWindowShown" && app.perfArgs[1] == "1")
    app.preferences = MonitorPreferences(["menubar_visible":false,"app_alerts_enabled":true])
    app.stopPerf()
    assert(app.perfProc?.isRunning == true && app.perfArgs.contains("--apps"))
    app.preferences = MonitorPreferences(["perf_off":perfCardIDs])
    app.refreshMonitor()
    assert(app.perfProc == nil && app.monitoringActivity == nil && app.perfArgs.isEmpty)
    app.preferences = MonitorPreferences([:]); app.startPerf(); app.killMonitor()
    assert(app.monitoringActivity == nil, "quit or an explicit monitor stop releases the background activity")
}

func notifications() {
    let app = Harness(), center = UNUserNotificationCenter.current()
    let event: [String: Any] = ["id":42,"kind":"application_cpu","title":"Fixture CPU","message":"CPU 95% for 60 seconds","app_key":"/Applications/Fixture.app"]
    for (enabled, appEnabled) in [(false,true),(true,false)] {
        fixtureConfig = ["notify":enabled,"notify_app_alerts":appEnabled]; center.reset(); app.sent = []
        app.notifyPerformanceEvent(event)
        assert(center.requests.isEmpty && center.permissionChecks == 0)
        assert(app.sent.count == 1 && app.sent[0].0 == "mpPerformanceEvent", "muting notifications must still update the anomaly archive")
    }
    fixtureConfig = ["notify":true,"notify_app_alerts":true]
    for status in [UNAuthorizationStatus.authorized,.provisional,.notDetermined,.denied] {
        center.reset(); center.status = status
        app.notifyPerformanceEvent(event)
        assert(center.requests.count == (status == .denied ? 0 : 1))
        assert(center.permissionChecks == (status == .notDetermined ? 1 : 0))
    }
    center.reset(); center.status = .notDetermined; center.grantPermission = false
    app.notifyPerformanceEvent(event); assert(center.requests.isEmpty)
    center.reset(); app.notifyPerformanceEvent(event)
    let request = center.requests[0]
    assert(request.identifier == "performance-42" && request.content.title == "Fixture CPU")
    assert(request.content.body == "CPU 95% for 60 seconds" && request.content.sound != nil)
    assert(request.content.userInfo["app_key"] as? String == "/Applications/Fixture.app")
    var presented: UNNotificationPresentationOptions = []
    app.userNotificationCenter(center, willPresent: UNNotification(request: request)) { presented = $0 }
    assert(presented.contains(.banner) && presented.contains(.list) && presented.contains(.sound), "foreground alerts use the macOS notification banner")
    // Clicking while the first report is still loading retains the target app until didFinish.
    app.mainWebReady = false; app.sent = []
    var completed = false
    app.userNotificationCenter(center, didReceive: UNNotificationResponse(notification: UNNotification(request: request))) { completed = true }
    assert(completed)
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    assert(app.pendingPerformanceAppKey == "/Applications/Fixture.app")
    assert(!app.sent.contains { $0.0 == "mpShowApplication" })
    app.webView(app.web, didFinish: WKNavigation())
    assert(app.pendingPerformanceAppKey == nil && app.sent.last!.0 == "mpShowApplication")
    assert(app.sent.last!.1[0] as? String == "/Applications/Fixture.app")
    app.pendingPerformanceAppKey = ""; app.deliverPendingPerformanceNotification()
    assert(app.sent.last!.0 == "mpShowPage" && app.sent.last!.1[0] as? String == "perf")
    app.mainWebReady = false; app.webView(WKWebView(), didFinish: WKNavigation())
    assert(!app.mainWebReady, "a separate panel must not mark the main report ready")
}
if CommandLine.arguments[1] == "lifecycle" { lifecycle() } else { notifications() }
print("passed")
'''
        swift = folder / "main.swift"
        swift.write_text(harness)
        cls.binary = folder / "native-lifecycle"
        result = subprocess.run([compiler, "-module-cache-path", str(ROOT / ".build/module-cache"),
            "-o", str(cls.binary), str(swift)], capture_output=True, text=True, timeout=90)
        if result.returncode:
            raise AssertionError(result.stdout + result.stderr)

    def run_scenario(self, name):
        result = subprocess.run([str(self.binary), name], capture_output=True, text=True, timeout=8)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stdout.strip(), "passed")

    def test_lightweight_close_keeps_sampling_recording_and_reopen_resubscribes(self):
        self.run_scenario("lifecycle")

    def test_macos_notifications_respect_permissions_and_defer_navigation_until_ready(self):
        self.run_scenario("notifications")


if __name__ == "__main__":
    unittest.main()
