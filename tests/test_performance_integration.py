"""Exercise the actual recorder/config/query CLIs without touching user data."""
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import time
import unittest


PROJECT = Path(__file__).resolve().parents[1]
SCRIPT = PROJECT / "macpulse.py"


class PerformanceIntegrationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="macpulse-performance-cli-")
        self.addCleanup(self.temp.cleanup)
        self.data = Path(self.temp.name) / "data"
        self.env = dict(os.environ, MACPULSE_DIR=str(self.data),
                        MACPULSE_CACHE_DIR=str(Path(self.temp.name) / "cache"),
                        MACPULSE_LOG_DIR=str(Path(self.temp.name) / "logs"),
                        PYTHONDONTWRITEBYTECODE="1")
        self.configure(notify="off", alerts_enabled="on", alert_free_gb=0,
                       alert_cpu_percent=80, alert_cpu_seconds=1,
                       alert_temperature_c=0, alert_memory_pressure=0)

    def run_cli(self, args, data=None, check=True):
        payload = "" if data is None else json.dumps(data)
        result = subprocess.run([sys.executable, str(SCRIPT), *args], input=payload,
                                text=True, capture_output=True, env=self.env,
                                cwd=PROJECT, timeout=15)
        if check:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result, json.loads(result.stdout)

    def configure(self, **values):
        return self.run_cli(["config", "--json", "--no-report", *[str(k) + "=" + str(v) for k, v in values.items()]])[1]

    def samples(self, cpu=95):
        stamp = time.time() - 15
        return [{"t": stamp + i, "cpu": {"total": cpu}, "mem": {"used": 200, "total": 1000, "pressure": 1},
                 "top": {"cpu": [{"pid": 42, "name": "Example", "cpu": cpu, "mem": 200}]}}
                for i in (0, 2, 4)]

    def record(self, rows):
        result = subprocess.run([sys.executable, str(SCRIPT), "app", "perf-record"],
                                input="".join(json.dumps(row) + "\n" for row in rows),
                                text=True, capture_output=True, env=self.env, cwd=PROJECT, timeout=15)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return [json.loads(line) for line in result.stdout.splitlines()]

    def test_stream_persistence_query_and_notifications_off_still_record(self):
        emitted = self.record(self.samples())
        self.assertEqual([row["event"]["kind"] for row in emitted], ["cpu"])
        _, history = self.run_cli(["app", "perf-history"], {"seconds": 86400, "max_points": 20})
        self.assertTrue(history["samples"])
        self.assertEqual(history["samples"][-1]["cpu"]["total"], 95)
        self.assertTrue(all("top" not in row for row in history["samples"]))
        _, events = self.run_cli(["app", "perf-events"], {"limit": 10})
        self.assertEqual(len(events["events"]), 1)
        self.assertEqual(events["events"][0]["processes"][0]["name"], "Example")
        self.assertTrue((self.data / "performance.db").exists())
        # Reopening the recorder in the same continuing episode cannot notify again.
        rows = self.samples()
        for row in rows:
            row["t"] += 7
        self.assertEqual(self.record(rows), [])

    def test_zero_thresholds_disable_incidents_without_disabling_history(self):
        self.configure(alert_cpu_percent=0, alert_temperature_c=0, alert_free_gb=0,
                       alert_growth_gb=0, alert_memory_pressure=0)
        rows = self.samples(cpu=100)
        for row in rows:
            row.update(sensors={"cpu": 120, "temperatures": []}, disk={"free": 0})
            row["mem"]["pressure"] = 4
        self.assertEqual(self.record(rows), [])
        _, events = self.run_cli(["app", "perf-events"])
        self.assertEqual(events["events"], [])
        _, history = self.run_cli(["app", "perf-history"])
        self.assertTrue(history["samples"])

    def test_config_accepts_integer_days_and_rejects_fractional_out_of_range(self):
        for day in (1, 7):
            settings = self.configure(performance_history_days=day)
            self.assertEqual(settings["config"]["performance_history_days"], day)
        for value in (0, 8, 1.5, "nan", "inf"):
            result, settings = self.run_cli(["config", "--json", "--no-report", "performance_history_days=" + str(value)], check=False)
            self.assertEqual(result.returncode, 2)
            self.assertFalse(settings["ok"])
        settings = self.configure(performance_history_max_gb=0.01)
        self.assertEqual(settings["config"]["performance_history_max_gb"], 0.01)
        _, settings = self.run_cli(["config", "--json", "--no-report"])
        self.assertEqual(settings["config"]["performance_history_days"], 7)

    def test_scanner_deduplicates_disk_and_each_directory_with_stream(self):
        self.configure(alert_free_gb=20, alert_growth_gb=2)
        rows = self.samples(cpu=10)
        for row in rows:
            row["disk"] = {"free": 10e9}
        self.assertEqual([v["event"]["kind"] for v in self.record(rows)], ["disk_free"])
        code = '''
import importlib.util, json, pathlib, sqlite3
from unittest import mock
spec = importlib.util.spec_from_file_location("mp", %r)
mp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mp)
cfg = mp.load_config()
con = sqlite3.connect(":memory:")
a = {"periods": {"1d": {"span": 86400, "culprits": [("/test/a", 8e9/1024, 3e9/1024), ("/test/b", 9e9/1024, 4e9/1024)]}}}
with mock.patch.object(mp, "notify", side_effect=AssertionError("real notification forbidden")), mock.patch.object(mp.os, "access", return_value=False), mock.patch.object(mp, "log"):

    mp.check_alerts(con, cfg, 10e9, a)
    mp.check_alerts(con, cfg, 10e9, a)
with mp.performance_store() as store:
    print(json.dumps(store.events()))
''' % str(SCRIPT)
        result = subprocess.run([sys.executable, "-c", code], text=True, capture_output=True,
                                env=self.env, cwd=PROJECT, timeout=15)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        events = json.loads(result.stdout)["events"]
        self.assertEqual(sum(row["kind"] == "disk_free" for row in events), 1)
        self.assertEqual({row["path"] for row in events if row["kind"] == "directory_growth"}, {"/test/a", "/test/b"})
        self.assertEqual(len(events), 3)

    def scan_disk(self, free_gb):
        code = """
import importlib.util, json, sqlite3
from unittest import mock
spec = importlib.util.spec_from_file_location("mp", %r)
mp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mp)
with mock.patch.object(mp, "notify", side_effect=AssertionError("notification forbidden")), mock.patch.object(mp.os, "access", return_value=False), mock.patch.object(mp, "log"):
    mp.check_alerts(sqlite3.connect(":memory:"), mp.load_config(), %r * 1e9, None)
with mp.performance_store() as store:
    print(json.dumps(store.events()))
""" % (str(SCRIPT), free_gb)
        result = subprocess.run([sys.executable, "-c", code], text=True, capture_output=True,
                                env=self.env, cwd=PROJECT, timeout=15)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return json.loads(result.stdout)["events"]

    def activate_old_disk_episode(self):
        self.configure(alert_free_gb=20, alert_cooldown_minutes=1)
        rows = self.samples(cpu=10)
        for row in rows:
            row["t"] -= 120  # More than the configured cooldown before recovery.
            row["disk"] = {"free": 10e9}
        self.assertEqual([v["event"]["kind"] for v in self.record(rows)], ["disk_free"])

    def test_scan_recovery_allows_later_scan_incident_after_gui_exits(self):
        self.activate_old_disk_episode()
        self.assertEqual(len(self.scan_disk(50)), 1)
        events = self.scan_disk(10)
        self.assertEqual(len(events), 2)
        self.assertEqual({event["kind"] for event in events}, {"disk_free"})
        self.assertEqual(len(self.scan_disk(10)), 2)

    def test_scan_recovery_allows_later_stream_incident_and_disabled_rule_resets(self):
        self.activate_old_disk_episode()
        self.assertEqual(len(self.scan_disk(50)), 1)
        rows = self.samples(cpu=10)
        for row in rows:
            row["disk"] = {"free": 10e9}
        self.assertEqual([v["event"]["kind"] for v in self.record(rows)], ["disk_free"])
        self.configure(alerts_enabled="off")
        self.scan_disk(10)
        import sqlite3
        with sqlite3.connect(self.data / "performance.db") as con:
            self.assertEqual(con.execute("SELECT active FROM alert_state WHERE key='disk_free'").fetchone()[0], 0)

    def test_recorder_reloads_settings_while_running(self):
        self.configure(alert_cpu_percent=0)
        process = subprocess.Popen([sys.executable, str(SCRIPT), "app", "perf-record"],
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   text=True, env=self.env, cwd=PROJECT)
        self.addCleanup(lambda: process.poll() is None and process.kill())
        rows = self.samples()
        process.stdin.write(json.dumps(rows[0]) + "\n")
        process.stdin.flush()
        # Wait until the recorder has actually opened the isolated DB, so the
        # change below exercises live reloading rather than initial startup.
        deadline = time.monotonic() + 3
        while not (self.data / "performance.db").exists() and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertTrue((self.data / "performance.db").exists())
        self.configure(alert_cpu_percent=80)
        time.sleep(5.1)  # The production configuration refresh is throttled to 5 s.
        for row in rows[1:]:
            process.stdin.write(json.dumps(row) + "\n")
        process.stdin.flush()
        ready, _, _ = select.select([process.stdout], [], [], 3)
        self.assertTrue(ready, "recorder did not emit after a live threshold change")
        event = json.loads(process.stdout.readline())["event"]
        self.assertEqual(event["kind"], "cpu")
        process.stdin.close()
        process.stdin = None
        stdout, stderr = process.communicate(timeout=5)
        self.assertEqual(process.returncode, 0, stdout + stderr)

    def test_discrete_battery_values_and_pressure_are_not_fractional_states(self):
        rows = self.samples(cpu=10)[:2]
        # Force the samples into the same ten-second bucket.
        rows[0]["t"] = int(time.time() // 10) * 10 - 20
        rows[1]["t"] = rows[0]["t"] + 2
        rows[0]["battery"] = {"present": True, "cycles": 100, "health": 94, "charging": False, "condition": "Normal"}
        rows[1]["battery"] = {"present": True, "cycles": 101, "health": 93, "charging": True, "condition": "Service Recommended"}
        rows[0]["mem"]["pressure"] = 2
        rows[1]["mem"]["pressure"] = 4
        self.record(rows)
        _, history = self.run_cli(["app", "perf-history"])
        sample = history["samples"][-1]
        self.assertEqual(sample["battery"]["cycles"], 101)
        self.assertEqual(sample["battery"]["health"], 93)
        self.assertIs(sample["battery"]["charging"], True)
        self.assertEqual(sample["battery"]["condition"], "Service Recommended")
        self.assertEqual(sample["mem"]["pressure"], 4)


if __name__ == "__main__":
    unittest.main()
