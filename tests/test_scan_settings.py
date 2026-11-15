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
