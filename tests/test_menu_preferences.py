"""Check production display/collection rules and persisted window preferences in isolation."""
import argparse
import contextlib
import copy
import importlib.util
import io
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock


PROJECT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("macpulse_preferences", PROJECT / "macpulse.py")
mp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mp)


class PreferencePersistenceTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix="macpulse-preferences-")
        self.addCleanup(folder.cleanup)
        patch = mock.patch.multiple(mp, APP_DIR=folder.name, CONFIG_PATH=str(Path(folder.name) / "config.json"))
        patch.start()
        self.addCleanup(patch.stop)
        self.initial = copy.deepcopy(mp.DEFAULT_CONFIG)
        self.initial.update(perf_off=["gpu"], menubar_off=["cpu", "net"], menubar_order=list(reversed(mp.PERF_CARDS)))
        mp.save_config(self.initial)

    def configure(self, *items):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            status = mp.cmd_config(argparse.Namespace(items=list(items), json=True, no_report=True))
        self.assertEqual(status, 0, output.getvalue())
        self.assertTrue(json.loads(output.getvalue())["ok"])
        return mp.load_config()

    def test_hidden_metrics_remain_enabled_after_restart(self):
        cfg = self.configure("menubar_off=" + ",".join(mp.PERF_CARDS))
        self.assertEqual(cfg["perf_off"], ["gpu"])
        self.assertEqual(cfg["menubar_off"], mp.PERF_CARDS)
        cfg = self.configure("menubar_off=none", "perf_off=mem,gpu")
        self.assertEqual(cfg["menubar_off"], [])
        self.assertEqual(cfg["perf_off"], ["mem", "gpu"])

    def test_lightweight_mode_and_menu_visibility_keep_a_reopen_entry(self):
        self.configure("menubar_visible=off")
        cfg = self.configure("lightweight_mode=on")
        self.assertTrue(cfg["lightweight_mode"] and cfg["menubar_visible"])
        cfg = self.configure("menubar_visible=off")
        self.assertFalse(cfg["lightweight_mode"] or cfg["menubar_visible"])
        for key in ("perf_off", "menubar_off", "menubar_order"):
            self.assertEqual(cfg[key], self.initial[key])
        cfg = self.configure("menubar_visible=on")
        self.assertFalse(cfg["lightweight_mode"])
        self.assertTrue(cfg["menubar_visible"])

    def test_cycle_groups_interval_and_monitor_switches_persist_independently(self):
        cfg = self.configure("menubar_cycle=on", "menubar_cycle_items=disk,net", "menubar_cycle_seconds=5")
        self.assertTrue(cfg["menubar_cycle"])
        self.assertEqual(cfg["menubar_cycle_items"], ["disk", "net"])
        self.assertEqual(cfg["menubar_cycle_seconds"], 5)
        cfg = self.configure("menubar_cycle=off", "menubar_cycle_seconds=10")
        self.assertEqual(cfg["menubar_cycle_items"], ["disk", "net"])
        self.assertEqual(cfg["perf_off"], self.initial["perf_off"])

    def test_application_thresholds_and_notification_switches_persist_independently(self):
        cfg = self.configure("app_alerts_enabled=on", "notify=off", "notify_app_alerts=on",
                             "alert_app_cpu_percent=45", "alert_app_memory_gb=2.5",
                             "alert_app_disk_mbps=15", "alert_app_network_mbps=3", "alert_app_seconds=120")
        self.assertTrue(cfg["app_alerts_enabled"])
        self.assertTrue(cfg["notify_app_alerts"])
        self.assertFalse(cfg["notify"])
        self.assertEqual([cfg[key] for key in ("alert_app_cpu_percent", "alert_app_memory_gb",
            "alert_app_disk_mbps", "alert_app_network_mbps", "alert_app_seconds")], [45, 2.5, 15, 3, 120])
        cfg = self.configure("app_alerts_enabled=off", "notify_app_alerts=off")
        self.assertFalse(cfg["app_alerts_enabled"] or cfg["notify_app_alerts"])
        self.assertEqual(cfg["alert_app_seconds"], 120)


class NativeMonitorPreferencesTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which("swiftc"), "requires Swift")
    def test_every_monitor_and_placement_combination(self):
        source = (PROJECT / "app/main.swift").read_text()
        rules = source[source.index("let perfCardIDs ="):source.index("/// 注入报告页面")]
        harness = '''
import Foundation
func readConfig() -> [String: Any] { [:] }
''' + rules + '''
let order = ["gpu", "net", "cpu", "mem", "disk", "sensors", "battery"]
for disabledMask in 0..<(1 << perfCardIDs.count) {
    let off = perfCardIDs.enumerated().compactMap { disabledMask & (1 << $0.offset) != 0 ? $0.element : nil }
    let monitored = perfCardIDs.filter { !off.contains($0) }
    for hiddenMask in 0..<(1 << perfCardIDs.count) {
        let hidden = perfCardIDs.enumerated().compactMap { hiddenMask & (1 << $0.offset) != 0 ? $0.element : nil }
        for visible in [false, true] {
            let cfg: [String: Any] = ["perf_off": off, "menubar_off": hidden, "menubar_order": order,
                                      "menubar_visible": visible, "lightweight_mode": true]
            let prefs = MonitorPreferences(cfg)
            assert(prefs.monitored == monitored)
            assert(prefs.menubar == order.filter { !off.contains($0) && !hidden.contains($0) })
            assert(prefs.menubarVisible == visible && prefs.lightweightMode == visible)
            for (page, panel) in [(false, false), (true, false), (false, true)] {
                let args = prefs.monitorArguments(pageVisible: page, panelVisible: panel)
                if monitored.isEmpty { assert(args.isEmpty); continue }
                assert(args[1] == (page || panel ? "1" : "2"))
                assert(args[3] == monitored.sorted().joined(separator: ","))
                assert(!args.contains("--no-top")) // Background anomalies need process snapshots.
                assert(args.contains("--apps")) // Application monitoring also runs in the background.
            }
        }
    }
}
let legacy = MonitorPreferences(["menubar_order": ["net", "invalid", "net"], "perf_off": ["invalid"]])
assert(legacy.menubar == ["net", "cpu", "mem", "disk", "gpu", "sensors", "battery"])
assert(legacy.menubarVisible && !legacy.lightweightMode)
let grouped: [String: Any] = ["menubar_order": ["cpu", "mem", "disk", "net", "gpu"], "menubar_off": ["gpu", "sensors", "battery"],
    "menubar_cycle": true, "menubar_cycle_items": ["disk", "net"], "menubar_cycle_seconds": 5]
let cycling = MonitorPreferences(grouped)
assert(cycling.menubarGroups == [["cpu", "mem"], ["disk", "net"]] && cycling.cycleSeconds == 5)
for phase in 0..<6 { assert(cycling.menubarGroups[phase % 2] == (phase % 2 == 0 ? ["cpu", "mem"] : ["disk", "net"])) }
var changed = grouped
changed["perf_off"] = ["disk", "net"]
assert(MonitorPreferences(changed).menubarGroups == [["cpu", "mem"]])
changed["perf_off"] = ["cpu", "mem"]
assert(MonitorPreferences(changed).menubarGroups == [["disk", "net"]])
changed["menubar_cycle"] = false
assert(MonitorPreferences(changed).menubarGroups.isEmpty)
assert(MonitorPreferences(changed).monitored == ["disk", "net", "gpu", "sensors", "battery"])
let quiet = MonitorPreferences(["alerts_enabled": false, "app_alerts_enabled": false])
assert(quiet.monitorArguments(pageVisible: false, panelVisible: false).contains("--no-top"))
assert(!quiet.monitorArguments(pageVisible: true, panelVisible: false).contains("--no-top"))
assert(!quiet.monitorArguments(pageVisible: false, panelVisible: true).contains("--no-top"))
for metric in ["disk", "net"] {
    let single = MonitorPreferences(["alerts_enabled": false, "app_alerts_enabled": false, "perf_off": perfCardIDs.filter { $0 != metric }])
    let args = single.monitorArguments(pageVisible: false, panelVisible: true)
    assert(args[3] == metric && !args.contains("--no-top") && !args.contains("--apps"))
}
for recordEvents in [false, true] {
    for applicationAlerts in [false, true] {
        let prefs = MonitorPreferences(["alerts_enabled": recordEvents, "app_alerts_enabled": applicationAlerts])
        for (page, panel) in [(false, false), (true, false), (false, true)] {
            let args = prefs.monitorArguments(pageVisible: page, panelVisible: panel)
            assert(args.contains("--apps") == (page || applicationAlerts))
            assert(args.contains("--no-top") == (!page && !panel && !recordEvents && !applicationAlerts))
        }
    }
}
changed["menubar_off"] = perfCardIDs
assert(MonitorPreferences(changed).menubarGroups.isEmpty)
print("passed")
'''
        with tempfile.TemporaryDirectory(prefix="macpulse-native-preferences-") as folder:
            folder = Path(folder)
            swift = folder / "main.swift"
            swift.write_text(harness)
            binary = folder / "preferences"
            built = subprocess.run([shutil.which("swiftc"), "-module-cache-path", str(folder / "cache"),
                                    "-o", str(binary), str(swift)], capture_output=True, text=True)
            self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(result.stdout.strip(), "passed")


if __name__ == "__main__":
    unittest.main()
