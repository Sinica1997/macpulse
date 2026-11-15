"""Verify durable machine history, incident continuity, and retention safety."""
import json
import pathlib
import sqlite3
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from macpulse_performance import DAY, PerformanceStore


class PerformanceHistoryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="macpulse-performance-test-")
        self.addCleanup(self.temp.cleanup)
        self.path = pathlib.Path(self.temp.name)
        self.config_path = self.path / "config.json"
        self.now = 1_800_000_000.0
        self.settings = {"performance_history_days": 7, "alert_cpu_percent": 80,
                         "alert_cpu_seconds": 4, "alert_temperature_c": 90,
                         "alert_temperature_seconds": 4, "alert_memory_seconds": 4,
                         "alert_cooldown_minutes": 1, "alert_free_gb": 0}
        self.write_config()
        self.store = self.open_store()
        self.addCleanup(lambda: self.store.close())

    def write_config(self, **changes):
        self.settings.update(changes)
        self.config_path.write_text(json.dumps(self.settings))

    def open_store(self):
        return PerformanceStore(self.path, self.config_path, clock=lambda: self.now)

    def restart(self):
        self.store.close()
        self.store = self.open_store()

    def sample(self, offset=0, cpu=10, pressure=1, temperature=40, **extras):
        self.now += offset
        row = {"t": self.now, "cpu": {"total": cpu, "cores": [cpu, cpu]},
               "mem": {"used": 200, "total": 1000, "pressure": pressure},
               "sensors": {"cpu": temperature, "temperatures": [{"name": "CPU", "group": "cpu", "celsius": temperature}]},
               "top": {"cpu": [{"pid": 123, "name": "Test App", "cpu": cpu, "mem": 1234}],
                       "mem": [{"pid": 123, "name": "Test App", "cpu": cpu, "mem": 1234}]}}
        row.update(extras)
        return self.store.ingest(row)

    def test_restart_preserves_means_peaks_and_excludes_routine_processes(self):
        self.sample(cpu=10)
        self.sample(offset=2, cpu=40)
        self.sample(offset=2, cpu=70)
        self.restart()
        result = self.store.history()
        self.assertEqual(len(result["samples"]), 1)
        row = result["samples"][0]
        self.assertAlmostEqual(row["cpu"]["total"], 46)
        self.assertEqual(row["peaks"]["cpu.total"], 70)
        self.assertNotIn("top", row)
        self.assertEqual(row["mem"]["pressure"], 1)
        self.assertEqual(result["retention_days"], 7)

    def test_query_aggregation_keeps_short_peak_and_real_time_gap(self):
        for i in range(30):
            self.sample(offset=10 if i else 0, cpu=99 if i == 10 else 10)
        result = self.store.history(seconds=600, max_points=5)
        self.assertLessEqual(len(result["samples"]), 5)
        self.assertEqual(max(row["peaks"]["cpu.total"] for row in result["samples"]), 99)
        self.sample(offset=120, cpu=20)
        result = self.store.history(seconds=600, max_points=5)
        self.assertTrue(result["samples"][-1]["gap"])
        self.assertGreater(result["samples"][-1]["first_t"] - result["samples"][-2]["t"], 15)

    def test_sustained_incident_records_processes_once_and_survives_restart(self):
        self.assertEqual(self.sample(cpu=90), [])
        self.assertEqual(self.sample(offset=2, cpu=95), [])
        events = self.sample(offset=2, cpu=99)
        self.assertEqual(len(events), 1)
        event = events[0]
        self.assertEqual(event["kind"], "cpu")
        self.assertEqual([p["name"] for p in event["processes"]], ["Test App"])
        self.assertIn("不能", event["process_note"])
        self.assertEqual(self.sample(offset=10, cpu=99), [])
        self.restart()
        self.assertEqual(self.sample(offset=2, cpu=99), [])
        self.assertEqual(self.sample(offset=4, cpu=99), [])
        self.assertEqual(len(self.store.events()["events"]), 1)
        # Recovery followed by another episode respects persisted cooldown.
        self.sample(offset=2, cpu=10)
        self.sample(offset=2, cpu=99)
        self.assertEqual(self.sample(offset=4, cpu=99), [])
        self.sample(offset=60, cpu=10)
        self.sample(offset=2, cpu=99)
        self.assertEqual(len(self.sample(offset=4, cpu=99)), 1)

    def test_missing_data_sleep_and_restart_do_not_count_as_sustained_load(self):
        self.sample(cpu=95)
        self.assertEqual(self.sample(offset=60, cpu=95), [])
        self.assertEqual(self.sample(offset=2, cpu=95), [])
        self.restart()
        self.assertEqual(self.sample(offset=1, cpu=95), [])
        self.assertEqual(self.sample(offset=2, cpu=95), [])
        self.assertEqual(len(self.sample(offset=2, cpu=95)), 1)

    def test_event_application_identity_survives_database_reopen(self):
        process = {"pid": 321, "name": "Example Helper (Renderer)", "app_name": "Example",
                   "app_path": "/Applications/Example.app", "start": "123:456",
                   "cpu": 25.5, "mem": 456789}
        # An anomaly can start before its sustained-load delay; retain that peak's
        # full identity even after the live process snapshot has changed.
        self.sample(cpu=99, top={"cpu": [process], "mem": [process]})
        event = self.sample(offset=4, cpu=85)[0]
        self.assertEqual(event["processes"], [process])
        self.restart()
        persisted = self.store.events()["events"]
        self.assertEqual(len(persisted), 1)
        self.assertEqual(persisted[0]["processes"], [process])

    def test_temperature_memory_and_disk_have_independent_rules(self):
        self.write_config(alert_free_gb=20)
        self.store._reload_config(force=True)
        events = self.sample(cpu=10, temperature=95, pressure=2, disk={"free": 10e9})
        self.assertEqual([event["kind"] for event in events], ["disk_free"])
        events = self.sample(offset=4, cpu=10, temperature=95, pressure=4, disk={"free": 10e9})
        self.assertEqual({event["kind"] for event in events}, {"temperature", "memory"})
        self.assertEqual(self.sample(offset=4, cpu=10, temperature=99, pressure=4, disk={"free": 10e9}), [])
        # A scanner using the same incident key cannot send a duplicate.
        self.assertIsNone(self.store.record_storage_event("disk_free", "Disk", "Low", 10, 20))

    def test_dynamic_config_disable_preserves_history_and_reenables_rules(self):
        self.sample(cpu=95)
        self.write_config(alerts_enabled=False)
        self.store._reload_config(force=True)
        self.assertEqual(self.sample(offset=4, cpu=95), [])
        self.assertIsNone(self.store.record_storage_event("directory_growth", "Growth", "Huge", 5, 2, path="/test"))
        self.write_config(alerts_enabled=True, alert_cpu_percent=0, alert_temperature_c=0, alert_memory_pressure=0)
        self.store._reload_config(force=True)
        self.assertEqual(self.sample(offset=4, cpu=100, temperature=120, pressure=4), [])
        self.assertTrue(self.store.history()["samples"])

    def test_directory_cooldown_is_per_path_and_persisted(self):
        first = self.store.record_storage_event("directory_growth", "Growth", "Huge", 5, 2, path="/a")
        self.assertIsNotNone(first)
        self.assertIsNone(self.store.record_storage_event("directory_growth", "Growth", "Huge", 5, 2, path="/a"))
        self.assertIsNotNone(self.store.record_storage_event("directory_growth", "Growth", "Huge", 5, 2, path="/b"))
        self.restart()
        self.assertIsNone(self.store.record_storage_event("directory_growth", "Growth", "Huge", 5, 2, path="/a"))
        self.now += 61
        self.assertIsNotNone(self.store.record_storage_event("directory_growth", "Growth", "Huge", 6, 2, path="/a"))

    def test_age_limit_cleans_even_below_capacity_and_never_restores_expired_buffer(self):
        self.write_config(performance_history_days=1)
        self.store._reload_config(force=True)
        self.sample()
        self.store.record_storage_event("directory_growth", "Growth", "Huge", 5, 2)
        self.now += DAY + 1
        self.store.maintain()
        self.assertEqual(self.store.history()["samples"], [])
        self.assertEqual(self.store.events()["events"], [])
        self.restart()
        self.assertEqual(self.store.history()["samples"], [])

    def test_capacity_can_trim_recent_day_and_does_not_restore_deleted_buffer(self):
        self.sample()
        self.store.record_storage_event("directory_growth", "Growth", "Huge", 5, 2)
        self.sample(offset=DAY + 1)
        # A simulated low quota exercises the actual compaction/deletion path
        # without allocating tens of megabytes in this filesystem test.
        with mock.patch.object(PerformanceStore, "max_bytes", new_callable=mock.PropertyMock, return_value=1):
            self.store.maintain()
            history = self.store.history(seconds=7 * DAY)
            self.assertEqual(history["samples"], [])
            self.assertTrue(history["storage"]["over_limit"])
            self.assertEqual(self.store.events()["events"], [])
        self.restart()
        self.assertEqual(self.store.history(seconds=7 * DAY)["samples"], [])

    def test_recent_records_are_trimmed_oldest_first_under_capacity(self):
        for index in range(30):
            self.sample(offset=10, cpu=index, info={"padding": "x" * 12000})
        with mock.patch.object(PerformanceStore, "max_bytes", new_callable=mock.PropertyMock, return_value=180000):
            self.store.maintain()
            history = self.store.history()
            self.assertLess(len(history["samples"]), 30)
            self.assertGreater(len(history["samples"]), 0)
            self.assertEqual(history["samples"][-1]["t"], self.now)
            self.assertLessEqual(history["storage"]["bytes"], 180000)

    def test_peak_updates_time_and_active_app_snapshot_without_duplicate_event(self):
        self.sample(cpu=85)
        self.sample(offset=4, cpu=90)
        peak_time = self.now + 2
        self.assertEqual(self.sample(offset=2, cpu=99, top={"cpu": [{"pid": 321, "name": "Peak Helper",
            "app_name": "Peak App", "app_path": "/Applications/Peak.app", "start": "123:1", "cpu": 80, "mem": 999}]}), [])
        self.sample(offset=2, cpu=92)
        events = self.store.events()["events"]
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0]["ts"], peak_time)
        self.assertEqual(events[0]["value"], 99)
        self.assertEqual(events[0]["processes"][0]["app_name"], "Peak App")

    def test_event_range_is_applied_before_limit(self):
        self.store.record_storage_event("directory_growth", "Old", "Old", 5, 2, path="/old")
        self.now += 7200
        self.store.record_storage_event("directory_growth", "Recent", "Recent", 5, 2, path="/recent")
        self.assertEqual([event["title"] for event in self.store.events(seconds=3600)["events"]], ["Recent"])
        self.assertEqual(len(self.store.events(seconds=86400)["events"]), 2)

    def test_peak_before_sustained_threshold_delay_is_preserved(self):
        first_time = self.now
        self.sample(cpu=99)
        self.sample(offset=2, cpu=90)
        event = self.sample(offset=2, cpu=85)[0]
        self.assertEqual(event["value"], 99)
        self.assertEqual(event["ts"], first_time)
        self.sample(offset=2, cpu=100)
        self.assertEqual(self.store.events()["events"][0]["value"], 100)

    def test_own_resource_history_shares_the_log_budget(self):
        self.write_config(performance_history_max_gb=0.01)
        self.store._reload_config(force=True)
        (self.path / "resource-history.json").write_bytes(b"x" * 12345)
        self.assertEqual(self.store.max_bytes, 10000000 - 12345)

    def test_independent_reader_sees_committed_buckets_and_wal_is_valid(self):
        self.sample()
        self.sample(offset=10)
        reader = self.open_store()
        try:
            self.assertEqual(reader.con.execute("PRAGMA journal_mode").fetchone()[0], "wal")
            self.assertEqual(reader.con.execute("PRAGMA integrity_check").fetchone()[0], "ok")
            self.assertEqual(len(reader.history()["samples"]), 1)
            self.assertIsNotNone(reader.record_storage_event("directory_growth", "Growth", "Huge", 5, 2, path="/a"))
            self.assertEqual(len(self.store.events()["events"]), 1)
        finally:
            reader.close()

    def test_invalid_clock_and_metric_values_do_not_corrupt_history(self):
        self.assertEqual(self.store.ingest({"t": float("nan")}), [])
        self.assertEqual(self.store.ingest({"t": self.now + 120, "cpu": {"total": 100}}), [])
        self.sample(cpu=10)
        self.assertEqual(self.store.ingest({"t": self.now - 20, "cpu": {"total": 100}}), [])
        self.sample(offset=1, cpu=float("nan"))
        self.restart()
        result = self.store.history()
        self.assertIsNone(result["samples"][0]["cpu"]["total"])
        self.assertEqual(result["samples"][0]["peaks"]["cpu.total"], 10)
        json.dumps(result, allow_nan=False)
        self.assertEqual(result["buckets"], 1)


if __name__ == "__main__":
    unittest.main()
