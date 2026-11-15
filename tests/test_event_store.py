"""Storage events recorded by scans share performance.db with the native app.

The app owns the history tables and the live alert state machine; the scan job
only appends storage events.  These tests model the app's side with plain SQL
written in the app's schema, so no real monitoring or notification happens.
"""
import copy
import importlib.util
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock


PROJECT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("macpulse_under_test", PROJECT / "macpulse.py")
mp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mp)
sys.path.insert(0, str(PROJECT))
from macpulse_performance import EventStore, LEGACY_TABLES  # noqa: E402

# The tables the native app creates (app/native/Core/PerfStore.swift).
NATIVE_SCHEMA = """
CREATE TABLE IF NOT EXISTS perf_10s (bucket INTEGER PRIMARY KEY, flags INTEGER NOT NULL DEFAULT 0, data BLOB NOT NULL);
CREATE TABLE IF NOT EXISTS perf_1m (bucket INTEGER PRIMARY KEY, flags INTEGER NOT NULL DEFAULT 0, data BLOB NOT NULL);
CREATE TABLE IF NOT EXISTS app_1m (minute INTEGER PRIMARY KEY, data BLOB NOT NULL);
CREATE TABLE IF NOT EXISTS app_names (id INTEGER PRIMARY KEY, key TEXT UNIQUE NOT NULL, name TEXT NOT NULL,
    path TEXT, seen INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS events (
    id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL,
    kind TEXT NOT NULL, title TEXT NOT NULL, message TEXT NOT NULL,
    value REAL, threshold REAL, processes TEXT NOT NULL, path TEXT, app_key TEXT);
CREATE INDEX IF NOT EXISTS event_time ON events(ts);
CREATE TABLE IF NOT EXISTS alert_state (
    key TEXT PRIMARY KEY, active INTEGER NOT NULL DEFAULT 0,
    last_event REAL NOT NULL DEFAULT 0);
"""


class EventStoreTestCase(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="macpulse-events-test-")
        self.addCleanup(self.temp.cleanup)
        self.data = Path(self.temp.name) / "data"
        self.data.mkdir()
        self.config = self.data / "config.json"
        self.now = [time.time()]
        self.write_config()

    def write_config(self, **values):
        current = {"alerts_enabled": True, "alert_free_gb": 20, "alert_cooldown_minutes": 30}
        if self.config.exists():
            current = json.loads(self.config.read_text())
        current.update(values)
        self.config.write_text(json.dumps(current))

    def store(self):
        store = EventStore(self.data, self.config, clock=lambda: self.now[0])
        self.addCleanup(store.close)
        return store

    def database(self):
        con = sqlite3.connect(self.data / "performance.db")
        self.addCleanup(con.close)
        return con

    def native_episode(self, key, kind, age, active=True, app_key=None):
        """What the app writes when it records an alert of its own."""
        con = self.database()
        con.executescript(NATIVE_SCHEMA)
        stamp = self.now[0] - age
        with con:
            con.execute("INSERT INTO events(ts,kind,title,message,value,threshold,processes,path,app_key) VALUES(?,?,?,?,?,?,?,?,?)",
                        (stamp, kind, "标题", "说明", 1.0, 2.0, "[]", None, app_key))
            con.execute("INSERT OR REPLACE INTO alert_state(key,active,last_event) VALUES(?,?,?)", (key, 1 if active else 0, stamp))


class EventStoreTests(EventStoreTestCase):
    def test_store_only_creates_the_event_tables(self):
        store = self.store()
        tables = {row[0] for row in store.con.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        self.assertEqual(tables - {"sqlite_sequence"}, {"events", "alert_state"})
        self.assertTrue(set(LEGACY_TABLES).isdisjoint(tables))

    def test_native_history_tables_are_left_untouched(self):
        con = self.database()
        con.executescript(NATIVE_SCHEMA)
        with con:
            con.execute("INSERT INTO perf_1m(bucket,flags,data) VALUES (60, 0, x'0100')")
            con.execute("INSERT INTO app_names(key,name,seen) VALUES ('/Applications/A.app', 'A', 1)")
        store = self.store()
        self.assertIsNotNone(store.record_storage_event("disk_free", "磁盘空间不足", "可用空间只剩 10 GB", 10, 20))
        self.assertEqual(con.execute("SELECT count(*) FROM perf_1m").fetchone()[0], 1)
        self.assertEqual(con.execute("SELECT name FROM app_names").fetchone()[0], "A")
        columns = [row[1] for row in con.execute("PRAGMA table_info(events)")]
        self.assertEqual(columns, ["id", "ts", "kind", "title", "message", "value", "threshold", "processes", "path", "app_key"])

    def test_event_fields_round_trip_in_the_shared_schema(self):
        store = self.store()
        processes = [{"pid": 42, "name": "示例", "cpu": 12.5}]
        event = store.record_storage_event("directory_growth", "目录增长过快", "~/x 增长了 3 GB", 3.0, 2.0,
                                           path="/Users/x", processes=processes)
        self.assertEqual(event["path"], "/Users/x")
        row = self.database().execute("SELECT ts,kind,title,message,value,threshold,processes,path,app_key FROM events").fetchone()
        self.assertAlmostEqual(row[0], self.now[0])
        self.assertEqual(row[1:6], ("directory_growth", "目录增长过快", "~/x 增长了 3 GB", 3.0, 2.0))
        self.assertEqual(json.loads(row[6]), processes)
        self.assertEqual(row[7:], ("/Users/x", None))
        listed = store.events()["events"]
        self.assertEqual(listed[0]["processes"], processes)
        self.assertIn("同时活跃", listed[0]["process_note"])

    def test_cooldown_is_per_directory_and_persisted(self):
        store = self.store()
        self.assertIsNotNone(store.record_storage_event("directory_growth", "t", "m", 3, 2, path="/a"))
        self.assertIsNone(store.record_storage_event("directory_growth", "t", "m", 3, 2, path="/a"))
        self.assertIsNotNone(store.record_storage_event("directory_growth", "t", "m", 3, 2, path="/b"))
        store.close()
        self.now[0] += 29 * 60
        reopened = self.store()
        self.assertIsNone(reopened.record_storage_event("directory_growth", "t", "m", 3, 2, path="/a"))
        self.now[0] += 2 * 60
        self.assertIsNotNone(reopened.record_storage_event("directory_growth", "t", "m", 3, 2, path="/a"))
        self.assertEqual(len(reopened.events()["events"]), 3)

    def test_episode_the_app_marked_active_is_not_recorded_again(self):
        self.native_episode("disk_free", "disk_free", age=7200, active=True)
        store = self.store()
        self.assertIsNone(store.record_storage_event("disk_free", "磁盘空间不足", "m", 10, 20))
        self.assertEqual(len(store.events()["events"]), 1)

    def test_recovery_seen_by_a_scan_allows_a_later_episode(self):
        self.native_episode("disk_free", "disk_free", age=7200, active=True)
        store = self.store()
        store.observe_disk_space(50e9, 20)
        self.assertEqual(self.database().execute("SELECT active FROM alert_state WHERE key='disk_free'").fetchone()[0], 0)
        self.assertIsNotNone(store.record_storage_event("disk_free", "磁盘空间不足", "m", 10, 20))
        self.assertIsNone(store.record_storage_event("disk_free", "磁盘空间不足", "m", 9, 20))
        self.assertEqual(len(store.events()["events"]), 2)

    def test_low_space_does_not_clear_the_active_episode(self):
        self.native_episode("disk_free", "disk_free", age=60, active=True)
        store = self.store()
        store.observe_disk_space(10e9, 20)
        self.assertEqual(self.database().execute("SELECT active FROM alert_state WHERE key='disk_free'").fetchone()[0], 1)

    def test_healthy_space_without_an_active_episode_writes_nothing(self):
        store = self.store()
        before = store.con.total_changes
        store.observe_disk_space(300e9, 20)
        self.assertEqual(store.con.total_changes, before)

    def test_disabled_alerts_record_nothing_and_close_the_episode(self):
        self.native_episode("disk_free", "disk_free", age=7200, active=True)
        self.write_config(alerts_enabled=False)
        store = self.store()
        self.assertIsNone(store.record_storage_event("disk_free", "t", "m", 10, 20))
        store.observe_disk_space(10e9, 20)
        self.assertEqual(self.database().execute("SELECT active FROM alert_state WHERE key='disk_free'").fetchone()[0], 0)
        self.assertEqual(len(store.events()["events"]), 1)

    def test_settings_are_read_again_for_every_scan(self):
        store = self.store()
        self.write_config(alerts_enabled=False)
        self.assertIsNone(store.record_storage_event("disk_free", "t", "m", 10, 20))
        self.write_config(alerts_enabled=True, alert_cooldown_minutes=1)
        self.assertIsNotNone(store.record_storage_event("disk_free", "t", "m", 10, 20))
        self.now[0] += 61
        self.assertIsNotNone(store.record_storage_event("disk_free", "t", "m", 10, 20))

    def test_event_range_is_applied_before_the_limit(self):
        store = self.store()
        for age in (5000, 4000, 300, 200, 100):
            store.record_storage_event("directory_growth", "t", "m", 3, 2, path="/p%d" % age, ts=self.now[0] - age)
        recent = store.events(limit=2, seconds=600)["events"]
        self.assertEqual([row["path"] for row in recent], ["/p100", "/p200"])
        self.assertEqual(len(store.events(seconds=600)["events"]), 3)
        self.assertEqual(len(store.events()["events"]), 5)

    def test_application_events_written_by_the_app_are_listed_with_their_note(self):
        self.native_episode("application_cpu:/Applications/A.app", "application_cpu", age=30, active=True,
                            app_key="/Applications/A.app")
        event = self.store().events()["events"][0]
        self.assertEqual(event["app_key"], "/Applications/A.app")
        self.assertIn("子进程", event["process_note"])

    def test_legacy_event_table_gains_the_application_column_without_losing_rows(self):
        con = self.database()
        con.executescript("""
            CREATE TABLE events (id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL, kind TEXT NOT NULL, title TEXT NOT NULL,
                message TEXT NOT NULL, value REAL, threshold REAL, processes TEXT NOT NULL, path TEXT);
            INSERT INTO events(ts,kind,title,message,processes) VALUES (1, 'cpu', 'old', 'kept', '[]');
        """)
        con.commit()
        store = self.store()
        self.assertEqual([row["title"] for row in store.events()["events"]], ["old"])
        self.assertIsNotNone(store.record_storage_event("disk_free", "new", "m", 10, 20))
        self.assertEqual(len(store.events()["events"]), 2)

    def test_invalid_numbers_are_stored_as_missing(self):
        store = self.store()
        store.record_storage_event("disk_free", "t", "m", float("nan"), None)
        self.assertEqual(self.database().execute("SELECT value, threshold FROM events").fetchone(), (None, None))


class ScanAlertTests(EventStoreTestCase):
    """check_alerts as the hourly job calls it."""

    def setUp(self):
        super().setUp()
        patcher = mock.patch.multiple(mp, APP_DIR=str(self.data), CONFIG_PATH=str(self.config),
                                      MONITOR_BIN=str(self.data / "no-mpmon"), LOG_PATH=str(self.data / "macpulse.log"))
        patcher.start()
        self.addCleanup(patcher.stop)
        self.notify = mock.patch.object(mp, "notify").start()
        self.addCleanup(mock.patch.stopall)
        mock.patch.object(mp, "log").start()
        self.cfg = copy.deepcopy(mp.DEFAULT_CONFIG)
        self.cfg.update(alert_free_gb=20, alert_growth_gb=2, notify=True, alerts_enabled=True)
        self.write_config(alert_growth_gb=2)
        self.analysis = {"periods": {"1d": {"span": 86400, "culprits": [
            ("/test/a", 9e9 / 1024, 4e9 / 1024), ("/test/b", 8e9 / 1024, 3e9 / 1024), ("/test/small", 5e9 / 1024, 1e9 / 1024)]}}}

    def events(self):
        with mp.event_store() as store:
            return store.events()["events"]

    def test_scan_records_low_space_and_each_fast_growing_directory_once(self):
        mp.check_alerts(None, self.cfg, 10e9, self.analysis)
        mp.check_alerts(None, self.cfg, 10e9, self.analysis)
        events = self.events()
        self.assertEqual(sorted(row["kind"] for row in events), ["directory_growth", "directory_growth", "disk_free"])
        self.assertEqual({row["path"] for row in events if row["kind"] == "directory_growth"}, {"/test/a", "/test/b"})
        self.assertEqual(self.notify.call_count, 3)

    def test_episode_already_recorded_by_the_app_is_not_duplicated(self):
        self.native_episode("disk_free", "disk_free", age=30, active=True)
        mp.check_alerts(None, self.cfg, 10e9, None)
        self.assertEqual([row["kind"] for row in self.events()], ["disk_free"])
        self.notify.assert_not_called()

    def test_recovery_then_relapse_is_a_new_episode_even_when_the_app_is_not_running(self):
        self.native_episode("disk_free", "disk_free", age=7200, active=True)
        mp.check_alerts(None, self.cfg, 50e9, None)
        self.assertEqual(len(self.events()), 1)
        mp.check_alerts(None, self.cfg, 10e9, None)
        mp.check_alerts(None, self.cfg, 10e9, None)
        self.assertEqual(len(self.events()), 2)

    def test_without_a_new_snapshot_only_free_space_is_checked(self):
        mp.check_alerts(None, self.cfg, 300e9, None)
        self.assertEqual(self.events(), [])
        mp.check_alerts(None, self.cfg, 10e9, None)
        self.assertEqual([row["kind"] for row in self.events()], ["disk_free"])

    def test_notifications_can_be_off_while_events_are_still_recorded(self):
        self.cfg["notify"] = False
        mp.check_alerts(None, self.cfg, 10e9, self.analysis)
        self.assertEqual(len(self.events()), 3)
        self.notify.assert_not_called()

    def test_zero_thresholds_and_disabled_alerts_record_nothing(self):
        cfg = dict(self.cfg, alert_free_gb=0, alert_growth_gb=0)
        mp.check_alerts(None, cfg, 1e9, self.analysis)
        self.assertEqual(self.events(), [])
        self.write_config(alerts_enabled=False)
        mp.check_alerts(None, dict(self.cfg, alerts_enabled=False), 1e9, self.analysis)
        self.assertEqual(self.events(), [])

    def test_process_snapshot_is_attached_when_the_monitor_tool_is_available(self):
        snapshot = {"top": {"cpu": [{"pid": 1, "name": "busy", "cpu": 50}], "mem": [{"pid": 1, "name": "busy", "mem": 9}, {"pid": 2, "name": "big", "mem": 99}]}}
        result = subprocess.CompletedProcess([], 0, stdout=json.dumps(snapshot), stderr="")
        with mock.patch.object(mp.os, "access", return_value=True), mock.patch.object(mp.subprocess, "run", return_value=result) as run:
            mp.check_alerts(None, self.cfg, 10e9, None)
        self.assertEqual(run.call_args.args[0][1:], ["--once", "--metrics", "cpu,mem"])
        self.assertEqual([row["name"] for row in self.events()[0]["processes"]], ["busy", "big"])


if __name__ == "__main__":
    unittest.main()
