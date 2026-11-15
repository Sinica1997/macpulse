"""Scan cadence migration and real growth comparisons, without scanning user files."""
import argparse
import contextlib
import copy
import importlib.util
import io
import json
from pathlib import Path
import re
import tempfile
import unittest
from unittest import mock

PROJECT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("macpulse_scan_settings", PROJECT / "macpulse.py")
mp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mp)


class ScanSettingsTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix="macpulse-cadence-")
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        patch = mock.patch.multiple(mp, APP_DIR=folder.name, CONFIG_PATH=str(self.root / "config.json"),
                                    DB_PATH=str(self.root / "history.db"), REPORT_PATH=str(self.root / "report.html"))
        patch.start()
        self.addCleanup(patch.stop)

    def test_legacy_short_intervals_are_persistently_migrated(self):
        for old in (30, 60, 300):
            cfg = {**mp.DEFAULT_CONFIG, "incremental_interval_seconds": old, "incremental_scan": False}
            mp.save_config(cfg)
            current = mp.load_config()
            self.assertEqual(current["incremental_interval_seconds"], 3600)
            self.assertFalse(current["incremental_scan"])
            self.assertEqual(json.loads(Path(mp.CONFIG_PATH).read_text())["incremental_interval_seconds"], 3600)
        with mock.patch.object(mp, "save_config") as save:
            mp.load_config()
        save.assert_not_called()

    def test_all_requested_intervals_persist_and_minutes_are_rejected(self):
        for seconds in (3600, 10800, 21600, 43200, 86400, 172800, 259200, 604800, 2592000):
            with contextlib.redirect_stdout(io.StringIO()):
                result = mp.cmd_config(argparse.Namespace(items=[f"incremental_interval_seconds={seconds}"],
                                                          json=True, no_report=True))
            self.assertEqual(result, 0)
            self.assertEqual(mp.load_config()["incremental_interval_seconds"], seconds)
        for seconds in (60, 3599, 2592001):
            with contextlib.redirect_stdout(io.StringIO()):
                result = mp.cmd_config(argparse.Namespace(items=[f"incremental_interval_seconds={seconds}"],
                                                          json=True, no_report=True))
            self.assertEqual(result, 2)
        self.assertEqual(mp.load_config()["incremental_interval_seconds"], 2592000)

    def configure(self, *items, report=False):
        with contextlib.redirect_stdout(io.StringIO()) as output:
            code = mp.cmd_config(argparse.Namespace(items=list(items), json=True, no_report=not report))
        return code, json.loads(output.getvalue())

    def test_history_retention_accepts_whole_days_and_rejects_fractions_and_out_of_range(self):
        for day in (1, 7):
            code, result = self.configure("performance_history_days=%d" % day)
            self.assertEqual((code, result["config"]["performance_history_days"]), (0, day))
        for value in (0, 8, 1.5, "nan", "inf"):
            code, result = self.configure("performance_history_days=%s" % value)
            self.assertEqual(code, 2)
            self.assertFalse(result["ok"])
        code, result = self.configure("performance_history_max_gb=0.01")
        self.assertEqual(result["config"]["performance_history_max_gb"], 0.01)
        self.assertEqual(mp.load_config()["performance_history_days"], 7)

    def test_menu_bar_refresh_interval_is_validated_and_defaults_to_two_seconds(self):
        self.assertEqual(mp.DEFAULT_CONFIG["menubar_refresh_seconds"], 2)
        for seconds in (1, 2, 5, 10):
            code, result = self.configure("menubar_refresh_seconds=%d" % seconds)
            self.assertEqual((code, result["config"]["menubar_refresh_seconds"]), (0, seconds))
        for seconds in (0, 0.5, 11):
            self.assertEqual(self.configure("menubar_refresh_seconds=%s" % seconds)[0], 2)
        self.assertEqual(mp.load_config()["menubar_refresh_seconds"], 10)

    def test_saving_a_setting_refreshes_interface_data_but_never_the_browser_report(self):
        data = self.root / "cache" / "report-data.json"
        with mock.patch.object(mp, "REPORT_DATA_PATH", str(data)), mock.patch.object(mp, "CACHE_DIR", str(data.parent)), \
                mock.patch.object(mp, "root_volume_name", return_value="Test Disk"), \
                mock.patch.object(mp, "open_deleted_files", return_value=[]):
            self.assertEqual(self.configure("min_growth_mb=75")[0], 0)
            self.assertFalse(data.exists())                      # --no-report: settings only
            self.assertEqual(self.configure("min_growth_mb=80", report=True)[0], 0)
            self.assertEqual(json.loads(data.read_text())["config"]["min_growth_mb"], 80)
        self.assertFalse(Path(mp.REPORT_PATH).exists())

    def test_each_growth_period_uses_its_own_snapshot_and_exports_matching_columns(self):
        cfg = copy.deepcopy(mp.DEFAULT_CONFIG)
        cfg.update(roots=["/fixture"], min_growth_mb=1)
        con = mp.open_db()
        self.addCleanup(con.close)
        latest = 2_000_000_000
        ages = [30 * 86400, 7 * 86400, 3 * 86400, 2 * 86400, 86400, 21600, 10800, 3600, 0]
        with con:
            con.execute("INSERT INTO paths(id,path) VALUES (1,'/fixture')")
            for i, age in enumerate(ages):
                sid = con.execute("INSERT INTO snapshots(ts,total,free,seconds,roots,denied,tm_snapshots,kind) "
                                  "VALUES (?,1000000000,500000000,0,'[\"/fixture\"]','[]',0,'full')",
                                  (latest - age,)).lastrowid
                con.execute("INSERT INTO sizes(snap,pid,kb) VALUES (?,1,?)", (sid, (i + 1) * 10000))
        result = mp.analyze(con, cfg)
        expected = {}
        for key, _, seconds in mp.PERIODS:
            age = seconds if seconds is not None else ages[0]
            expected[key] = (len(ages) - ages.index(age) - 1) * 10000
            self.assertEqual(result["periods"][key]["span"], age)
            self.assertEqual(result["periods"][key]["delta"]["/fixture"], expected[key])
        with mock.patch.object(mp, "root_volume_name", return_value="Fixture"), \
                mock.patch.object(mp, "open_deleted_files", return_value=[]):
            mp.build_report(con, cfg, result)
        payload = json.loads(re.search(r'<script id="mp-data" type="application/json">(.*?)</script>',
                                       Path(mp.REPORT_PATH).read_text(), re.S)[1])
        self.assertEqual(payload["period_keys"], mp.PERIOD_KEYS)
        self.assertEqual(dict(zip(payload["period_keys"], payload["nodes"][0][3:])), expected)


if __name__ == "__main__":
    unittest.main()
