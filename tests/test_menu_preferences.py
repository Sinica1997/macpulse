"""Check that monitor, menu bar and alert preferences persist independently (the native rules are covered in tests/native)."""
import argparse
import contextlib
import copy
import importlib.util
import io
import json
from pathlib import Path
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


if __name__ == "__main__":
    unittest.main()
