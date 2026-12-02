"""Scan metadata, retention and worker limits use existing local history."""
import argparse
import contextlib
import io
import json
from pathlib import Path
import sqlite3
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

import macpulse


class ScanHistoryTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name)
        self.stack = contextlib.ExitStack()
        self.addCleanup(self.stack.close)
        for key, value in {"APP_DIR": str(self.directory), "DB_PATH": str(self.directory / "history.db"),
                           "CONFIG_PATH": str(self.directory / "config.json"),
                           "LOCK_PATH": str(self.directory / "scan.lock"),
                           "REPORT_DATA_PATH": str(self.directory / "report-data.json"),
                           "SCAN_STAMP_PATH": str(self.directory / "scan-stamp.json")}.items():
            self.stack.enter_context(patch.object(macpulse, key, value))
        self.con = macpulse.open_db()
        self.addCleanup(self.con.close)

    def snapshot(self, ts, kind="full", count=120):
        with self.con:
            sid = self.con.execute(
                "INSERT INTO snapshots(ts,seconds,roots,denied,kind,recorded_items) VALUES (?,?,?,?,?,?)",
                (ts, 2.6, '["/fixture"]', macpulse.pack_denied(["/fixture/private"]), kind, count)).lastrowid
            values = {"/fixture/" + str(i) + "x" * 180: (i + ts, 0) for i in range(count)}
            macpulse.store_snapshot_sizes(self.con, sid, values)
        return sid

    def test_metadata_is_paginated_and_legacy_counts_remain_available(self):
        ids = [self.snapshot(100 + i, "incremental" if i % 2 else "full", 3) for i in range(4)]
        self.con.execute("UPDATE snapshots SET recorded_items=NULL WHERE id=?", (ids[-1],))
        self.con.commit()
        page = macpulse.scan_history(self.con, {"limit": 2, "offset": 0})
        self.assertEqual([scan["id"] for scan in page["scans"]], ids[::-1][:2])
        self.assertEqual(page["scans"][0]["recorded_items"], 3)
        self.assertEqual(page["scans"][0]["seconds"], 2.6)
        self.assertEqual(page["scans"][0]["denied_count"], 1)
        self.assertTrue(page["has_more"])
        self.assertEqual(page["next_offset"], 2)
        self.assertEqual(page["total"], 4)
        next_page = macpulse.scan_history(self.con, {"limit": 2, "offset": page["next_offset"]})
        self.assertEqual([scan["id"] for scan in next_page["scans"]], ids[::-1][2:])
        self.assertFalse(next_page["has_more"])
        for request in ({"limit": 0}, {"limit": 101}, {"limit": 1.5}, {"offset": -1}, {"offset": True}):
            with self.subTest(request=request), self.assertRaises(ValueError):
                macpulse.scan_history(self.con, request)

    def test_old_schema_can_be_read_without_migration(self):
        legacy = sqlite3.connect(":memory:")
        self.addCleanup(legacy.close)
        legacy.executescript(macpulse.SCHEMA)
        legacy.execute("INSERT INTO snapshots(id,ts,seconds,roots,denied) VALUES (1,123,4,'[]','[]')")
        result = macpulse.scan_history(legacy)
        self.assertEqual(result["scans"][0]["kind"], "full")
        self.assertEqual(result["scans"][0]["recorded_items"], 0)
        self.assertNotIn("recorded_items", [row[1] for row in legacy.execute("PRAGMA table_info(snapshots)")])

    def test_permission_details_are_bounded_while_total_count_is_preserved(self):
        sid = self.snapshot(100, count=1)
        self.con.execute("UPDATE snapshots SET denied=? WHERE id=?",
                         (macpulse.pack_denied(["/fixture/private/%d" % i for i in range(80)]), sid))
        result = macpulse.scan_history(self.con)["scans"][0]
        self.assertEqual(result["denied_count"], 80)
        self.assertEqual(len(result["denied"]), 40)
        self.assertTrue(result["denied_truncated"])

    def test_capacity_pruning_preserves_latest_scan_and_incremental_index(self):
        ids = [self.snapshot(100 + i) for i in range(20)]
        with self.con:
            macpulse.save_dir_index(self.con, {"/fixture": 123})
            self.con.execute("INSERT INTO ai_cache VALUES ('/fixture',1,'custom','model','retained')")
        with patch.object(macpulse, "scan_history_limit_bytes", return_value=1):
            self.assertTrue(macpulse.enforce_scan_history_limit(self.con, {}))
        self.assertEqual(self.con.execute("SELECT id FROM snapshots").fetchall(), [(ids[-1],)])
        self.assertEqual(self.con.execute("SELECT COUNT(*) FROM sizes").fetchone()[0], 120)
        self.assertEqual(macpulse.load_dir_index(self.con)[0], {"/fixture": 123})
        self.assertEqual(self.con.execute("SELECT result FROM ai_cache").fetchone()[0], "retained")
        self.assertEqual(self.con.execute("PRAGMA integrity_check").fetchone()[0], "ok")

    def test_config_change_prunes_immediately_and_invalidates_cached_view(self):
        for i in range(3):
            self.snapshot(100 + i, count=2)
        Path(macpulse.REPORT_DATA_PATH).write_text("stale")
        with patch.object(macpulse, "scan_history_limit_bytes", return_value=1):
            self.assertTrue(macpulse.apply_scan_history_limit({}))
        self.assertFalse(Path(macpulse.REPORT_DATA_PATH).exists())
        self.assertTrue(Path(macpulse.SCAN_STAMP_PATH).exists())
        self.assertEqual(self.con.execute("SELECT COUNT(*) FROM snapshots").fetchone()[0], 1)

    def test_running_scan_reads_newly_saved_capacity_at_completion(self):
        original = {"scan_history_max_gb": 1}
        Path(macpulse.CONFIG_PATH).write_text(json.dumps({"scan_history_max_gb": 0.25}))
        self.assertEqual(macpulse.current_scan_history_config(original)["scan_history_max_gb"], 0.25)
        Path(macpulse.CONFIG_PATH).write_text("invalid")
        self.assertEqual(macpulse.current_scan_history_config(original), original)

    def test_worker_config_rejects_fractional_values_and_saves_integer(self):
        for raw, expected in (("2.5", 2), ("4", 0)):
            with contextlib.redirect_stdout(io.StringIO()):
                result = macpulse.cmd_config(argparse.Namespace(items=["scan_workers=" + raw], json=True, no_report=True))
            self.assertEqual(result, expected)
        self.assertEqual(macpulse.load_config()["scan_workers"], 4)

    def test_legacy_fractional_workers_are_normalized_to_the_effective_integer(self):
        Path(macpulse.CONFIG_PATH).write_text(json.dumps(dict(macpulse.DEFAULT_CONFIG, scan_workers=2.5)))
        self.assertEqual(macpulse.load_config()["scan_workers"], 2)
        self.assertEqual(json.loads(Path(macpulse.CONFIG_PATH).read_text())["scan_workers"], 2)

    def test_saved_capacity_survives_a_busy_or_failed_maintenance(self):
        for failure in (sqlite3.OperationalError("database is locked"), OSError("unavailable")):
            with self.subTest(failure=failure), patch.object(macpulse, "open_db", side_effect=failure), \
                    contextlib.redirect_stdout(io.StringIO()) as output:
                result = macpulse.cmd_config(argparse.Namespace(items=["scan_history_max_gb=0.25"], json=True, no_report=False))
            response = json.loads(output.getvalue())
            self.assertEqual(result, 0)
            self.assertTrue(response["ok"])
            self.assertTrue(response["maintenance_pending"])
            self.assertEqual(macpulse.load_config()["scan_history_max_gb"], 0.25)

    def test_missing_history_query_does_not_create_database(self):
        missing = self.directory / "missing/history.db"
        with patch.object(macpulse, "DB_PATH", str(missing)), patch.object(macpulse, "read_stdin_json", return_value={}), \
                contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(macpulse.cmd_app(argparse.Namespace(action="scan-history-get")), 0)
        self.assertEqual(json.loads(output.getvalue())["scans"], [])
        self.assertFalse(missing.parent.exists())


class ScanWorkerTests(unittest.TestCase):
    def test_configured_parallelism_limits_running_scan_processes(self):
        units = [("/fixture/%d" % i, macpulse.SOLO_UNIT_KB) for i in range(18)]
        for workers in (1, 2, 4):
            with self.subTest(workers=workers):
                active = maximum = 0
                lock = threading.Lock()

                def scan(paths, *_arguments):
                    nonlocal active, maximum
                    with lock:
                        active += 1
                        maximum = max(maximum, active)
                    time.sleep(0.003)
                    with lock:
                        active -= 1
                    return [], {path: 1 for path in paths}, [], {}

                with patch.object(macpulse, "plan_scan", return_value=(units, {})), patch.object(macpulse, "du_batch", side_effect=scan):
                    result = macpulse.parallel_scan([path for path, _ in units], {}, 0, 0, workers)
                self.assertEqual(maximum, workers)
                self.assertEqual(len(result[0]), len(units))
        self.assertEqual(macpulse.CONFIG_RULES["scan_workers"][0], int)
        for value in (None, "invalid", float("nan"), float("inf")):
            self.assertEqual(macpulse.scan_workers({"scan_workers": value}), 3)


if __name__ == "__main__":
    unittest.main()
