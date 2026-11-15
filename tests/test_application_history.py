"""Application aggregates, sustained alerts, and durable bounded history."""
import json
import pathlib
import sqlite3
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from macpulse_performance import DAY, PerformanceStore


class ApplicationHistoryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="macpulse-application-history-")
        self.addCleanup(self.temp.cleanup)
        self.path = pathlib.Path(self.temp.name)
        self.now = 1800000000.0
        self.config = {"performance_history_days": 7, "alert_cpu_percent": 0,
            "alert_memory_pressure": 0, "alert_temperature_c": 0, "alert_free_gb": 0,
            "app_alerts_enabled": True, "alert_app_cpu_percent": 60,
            "alert_app_memory_gb": 1, "alert_app_disk_mbps": 5,
            "alert_app_network_mbps": 2, "alert_app_seconds": 6,
            "alert_cooldown_minutes": 1}
        self.write_config()
        self.store = self.open()
        self.addCleanup(lambda: self.store.close())

    def write_config(self, **changes):
        self.config.update(changes)
        (self.path / "config.json").write_text(json.dumps(self.config))
        if hasattr(self, "store"):
            self.store._reload_config(force=True)

    def open(self):
        return PerformanceStore(self.path, clock=lambda: self.now)

    def restart(self):
        self.store.close()
        self.store = self.open()

    def process(self, pid=100, path="/Applications/Test.app", **metrics):
        row = {"pid": pid, "start": "123:0", "name": "Test Helper", "app_name": "Test",
            "app_path": path, "cpu": 40, "mem": 600e6,
            "disk_read": 2e6, "disk_write": 1e6, "net_in": 600000, "net_out": 500000}
        row.update(metrics)
        return row

    def sample(self, offset=0, rows=None, sampled_at=None):
        self.now += offset
        return self.store.ingest({"t": self.now, "top": {"sampled_at": self.now if sampled_at is None else sampled_at,
            "processes": [self.process()] if rows is None else rows}})

    def test_helpers_aggregate_per_application_and_emit_four_sustained_events(self):
        rows = [self.process(), self.process(pid=101)]
        self.assertEqual(self.sample(rows=rows), [])
        self.assertEqual(self.sample(offset=3, rows=rows), [])
        events = self.sample(offset=3, rows=rows)
        self.assertEqual({event["kind"] for event in events},
            {"application_cpu", "application_memory", "application_disk", "application_network"})
        for event in events:
            self.assertEqual(event["app_key"], "/Applications/Test.app")
            self.assertEqual([row["pid"] for row in event["processes"]], [100, 101])
        self.assertEqual(self.sample(offset=3, rows=rows), [])
        self.restart()
        self.assertEqual(self.sample(offset=3, rows=rows), [])
        self.assertEqual(len(self.store.events()["events"]), 4)

    def test_distinct_applications_are_never_pooled(self):
        rows = [self.process(), self.process(pid=101, path="/Applications/Other.app")]
        self.sample(rows=rows)
        self.assertEqual(self.sample(offset=6, rows=rows), [])
        self.assertEqual(len(self.store.application_history("/Applications/Test.app")["samples"]), 1)

    def test_disappearance_and_unknown_metrics_break_duration(self):
        high = [self.process(cpu=90)]
        self.sample(rows=high)
        self.sample(offset=3, rows=[])
        self.assertEqual(self.sample(offset=3, rows=high), [])
        self.sample(offset=3, rows=[self.process(cpu=None)])
        self.assertEqual(self.sample(offset=3, rows=high), [])
        self.assertEqual(len(self.sample(offset=6, rows=high)), 1)

    def test_repeated_snapshot_does_not_extend_sustained_interval(self):
        self.sample(rows=[self.process(cpu=90)])
        original = self.now
        self.assertEqual(self.sample(offset=6, rows=[self.process(cpu=90)], sampled_at=original), [])
        self.assertEqual(self.store.events()["events"], [])
        self.assertEqual(len(self.sample(offset=1, rows=[self.process(cpu=90)])), 1)

    def test_sleep_does_not_count_as_sustained_usage(self):
        self.sample(rows=[self.process(cpu=90)])
        self.assertEqual(self.sample(offset=60, rows=[self.process(cpu=90)]), [])
        self.assertEqual(self.sample(offset=3, rows=[self.process(cpu=90)]), [])
        self.assertEqual(len(self.sample(offset=3, rows=[self.process(cpu=90)])), 1)

    def test_history_survives_restart_and_keeps_means_peaks_and_collection_gaps(self):
        self.sample(rows=[self.process(cpu=10, mem=100)])
        self.sample(offset=3, rows=[self.process(cpu=30, mem=300)])
        self.sample(offset=3, rows=[self.process(cpu=50, mem=500)])
        self.restart()
        point = self.store.application_history("/Applications/Test.app")["samples"][0]
        self.assertAlmostEqual(point["cpu"], 250 / 7)
        self.assertAlmostEqual(point["mem"], 2500 / 7)
        self.assertEqual(point["cpu_peak"], 50)
        self.assertEqual(point["mem_peak"], 500)
        self.sample(offset=60)
        history = self.store.application_history("/Applications/Test.app")["samples"]
        self.assertEqual(len(history), 2)
        self.assertTrue(history[-1]["gap"])

    def test_peak_updates_only_that_application_and_cooldown_is_per_application(self):
        self.sample(rows=[self.process(cpu=80)])
        first = self.sample(offset=6, rows=[self.process(cpu=80)])[0]
        self.sample(offset=3, rows=[self.process(cpu=95)])
        event = self.store.events()["events"][0]
        self.assertEqual(event["id"], first["id"])
        self.assertEqual(event["value"], 95)
        self.sample(offset=3, rows=[])
        self.sample(offset=3, rows=[self.process(cpu=90)])
        self.assertEqual(self.sample(offset=6, rows=[self.process(cpu=90)]), [])
        other = [self.process(path="/Applications/Other.app", cpu=90)]
        self.sample(offset=3, rows=other)
        self.assertEqual(len(self.sample(offset=6, rows=other)), 1)

    def test_disabling_alerts_preserves_application_history(self):
        self.sample(rows=[self.process(cpu=90)])
        self.write_config(app_alerts_enabled=False)
        self.assertEqual(self.sample(offset=6, rows=[self.process(cpu=90)]), [])
        self.assertTrue(self.store.application_history("/Applications/Test.app")["samples"])
        self.write_config(app_alerts_enabled=True)
        self.assertEqual(self.sample(offset=3, rows=[self.process(cpu=90)]), [])
        self.assertEqual(len(self.sample(offset=6, rows=[self.process(cpu=90)])), 1)

    def test_disabled_metric_is_excluded_from_application_history_and_alerts(self):
        self.write_config(perf_off=["cpu", "disk"])
        rows = [self.process(cpu=90), self.process(pid=101, cpu=90)]
        self.sample(rows=rows)
        events = self.sample(offset=6, rows=rows)
        self.assertEqual({event["kind"] for event in events}, {"application_memory", "application_network"})
        point = self.store.application_history("/Applications/Test.app")["samples"][0]
        self.assertIsNone(point["cpu"])
        self.assertIsNone(point["cpu_peak"])
        self.assertEqual(point["mem"], 1.2e9)
        self.assertIsNone(events[0]["processes"][0]["cpu"])
        self.assertIsNone(events[0]["processes"][0]["disk_read"])

    def test_turning_off_cpu_breaks_episode_and_no_cpu_or_memory_records_when_both_off(self):
        high = [self.process(cpu=90)]
        self.sample(rows=high)
        self.assertEqual(len(self.sample(offset=6, rows=high)), 1)
        self.write_config(perf_off=["cpu", "mem", "disk", "net"])
        self.sample(offset=20, rows=high)
        history = self.store.application_history("/Applications/Test.app")["samples"]
        self.assertEqual(len(history), 1)
        self.assertEqual(self.store.con.execute("SELECT active FROM alert_state WHERE key='application_cpu:/Applications/Test.app'").fetchone()[0], 0)
        self.write_config(perf_off=[])
        self.assertEqual(self.sample(offset=60, rows=high), [])
        self.assertEqual(len(self.sample(offset=6, rows=high)), 1)

    def test_expiry_and_capacity_remove_application_buckets_without_restoring_buffer(self):
        self.write_config(performance_history_days=1)
        self.sample()
        self.now += DAY + 1
        self.store.maintain()
        self.assertEqual(self.store.application_history("/Applications/Test.app")["samples"], [])
        self.sample()
        with mock.patch.object(PerformanceStore, "max_bytes", new_callable=mock.PropertyMock, return_value=1):
            self.store.maintain()
            self.assertEqual(self.store.application_history("/Applications/Test.app")["samples"], [])
        self.restart()
        self.assertEqual(self.store.application_history("/Applications/Test.app")["samples"], [])

    def test_legacy_event_schema_migrates_without_losing_events(self):
        self.store.close()
        with sqlite3.connect(self.path / "performance.db") as con:
            con.execute("ALTER TABLE events DROP COLUMN app_key")
        self.store = self.open()
        columns = {row[1] for row in self.store.con.execute("PRAGMA table_info(events)")}
        self.assertIn("app_key", columns)
        self.assertTrue(self.store.application_history("process:Test")["ok"])


if __name__ == "__main__":
    unittest.main()
