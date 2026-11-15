"""Verify application configuration, recorder events, and the public history query together."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest


PROJECT = Path(__file__).resolve().parents[1]


class ApplicationIntegrationTests(unittest.TestCase):
    def test_application_config_record_and_history_api_round_trip(self):
        with tempfile.TemporaryDirectory(prefix="macpulse-application-api-") as folder:
            root = Path(folder)
            env = dict(os.environ, MACPULSE_DIR=str(root / "data"), MACPULSE_CACHE_DIR=str(root / "cache"),
                       MACPULSE_LOG_DIR=str(root / "logs"), PYTHONDONTWRITEBYTECODE="1")

            def run(*args, payload=""):
                result = subprocess.run([sys.executable, str(PROJECT / "macpulse.py"), *args],
                    input=payload, capture_output=True, text=True, env=env, cwd=PROJECT, timeout=10)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                return result.stdout

            configured = json.loads(run("config", "--json", "--no-report", "app_alerts_enabled=on",
                "notify=off", "alert_app_cpu_percent=75", "alert_app_memory_gb=0", "alert_app_disk_mbps=0",
                "alert_app_network_mbps=0", "alert_app_seconds=1", "alert_cpu_percent=0", "alert_free_gb=0",
                "alert_memory_pressure=0", "alert_temperature_c=0"))
            self.assertTrue(configured["config"]["app_alerts_enabled"])
            app_key = "/Applications/测试 App.app"
            stamp = time.time() - 30
            samples = [{"t": stamp + delta, "top": {"sampled_at": stamp + delta, "processes": [
                {"pid": 42, "start": "123:0", "name": "测试 Helper", "app_name": "测试 App", "app_path": app_key,
                 "cpu": 90, "mem": 123456789}]}} for delta in (0, 3, 6)]
            emitted = [json.loads(line) for line in run("app", "perf-record",
                payload="".join(json.dumps(sample) + "\n" for sample in samples)).splitlines()]
            self.assertEqual(len(emitted), 1)
            self.assertEqual(emitted[0]["event"]["kind"], "application_cpu")
            self.assertEqual(emitted[0]["event"]["app_key"], app_key)
            queried = json.loads(run("app", "perf-app-history", payload=json.dumps({
                "app_key": app_key, "seconds": 3600, "max_points": 100})))
            self.assertTrue(queried["ok"])
            self.assertEqual(queried["app_key"], app_key)
            self.assertTrue(queried["samples"])
            self.assertEqual(queried["samples"][-1]["cpu"], 90)
            self.assertEqual(queried["samples"][-1]["cpu_peak"], 90)
            self.assertEqual(queried["samples"][-1]["mem"], 123456789)
            empty = json.loads(run("app", "perf-app-history", payload=json.dumps({"app_key": "process:Absent"})))
            self.assertEqual(empty["samples"], [])


if __name__ == "__main__":
    unittest.main()
