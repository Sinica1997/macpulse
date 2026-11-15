"""Keep settings and live monitoring usable after the last history is removed."""
import argparse
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("macpulse_empty_report", ROOT / "macpulse.py")
mp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mp)
SPEC = importlib.util.spec_from_file_location("macpulse_empty_report_storage", ROOT / "macpulse_storage.py")
storage = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(storage)


class EmptyReportTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="macpulse-empty-report-")
        self.addCleanup(temporary.cleanup)
        self.base = Path(temporary.name).resolve()
        self.data, self.cache = self.base / "data", self.base / "cache"
        self.home = self.base / "home"
        self.home.mkdir()
        self.report = self.cache / "report.html"
        patcher = mock.patch.multiple(mp, APP_DIR=str(self.data), CACHE_DIR=str(self.cache),
            LOG_DIR=str(self.base / "logs"), DB_PATH=str(self.data / "history.db"),
            REPORT_PATH=str(self.report), CONFIG_PATH=str(self.data / "config.json"), HOME=str(self.home),
            ai_summary=mock.Mock(return_value={"configured": False, "cache": {}}),
            active_hints=mock.Mock(return_value=[]), match_hints=mock.Mock(return_value=[]),
            open_deleted_files=mock.Mock(return_value=None), root_volume_name=mock.Mock(return_value="Test Disk"),
            disk_usage=mock.Mock(return_value=(1_000_000_000, 700_000_000)))
        patcher.start()
        self.addCleanup(patcher.stop)
        self.con = mp.open_db()
        self.addCleanup(self.con.close)
        self.cfg = dict(mp.DEFAULT_CONFIG, roots=[str(self.home)], alert_app_cpu_percent=37,
                        alert_app_seconds=45, notify_app_alerts=False)

    def payload(self):
        html = self.report.read_text()
        data = html.split('<script id="mp-data" type="application/json">', 1)[1].split('</script>', 1)[0]
        return html, json.loads(data)

    def assert_empty_report(self):
        html, payload = self.payload()
        self.assertIn('data-page="settings"', html)
        self.assertIn('data-page="perf"', html)
        self.assertEqual(payload["scan_count"], 0)
        self.assertEqual(payload["nodes"], [])
        self.assertEqual(payload["history"], {})
        self.assertEqual(payload["snap_ts"], [])
        self.assertEqual(payload["snap_scopes"], [])
        self.assertTrue(all(value is None for value in payload["periods"].values()))
        self.assertEqual(payload["config"]["alert_app_cpu_percent"], 37)
        self.assertEqual(payload["config"]["alert_app_seconds"], 45)
        self.assertFalse(payload["config"]["notify_app_alerts"])
        for key in mp.PERFORMANCE_CONFIG_KEYS:
            self.assertIn(key, payload["config"])
        self.assertEqual(self.con.execute("SELECT count(*) FROM snapshots").fetchone()[0], 0)
        self.assertEqual(self.con.execute("SELECT count(*) FROM sizes").fetchone()[0], 0)

    def test_new_database_exports_complete_empty_interface_without_fake_scan(self):
        self.assertEqual(mp.build_report(self.con, self.cfg), str(self.report))
        self.assert_empty_report()
        self.assertEqual(self.con.execute("SELECT count(*) FROM disk").fetchone()[0], 0)
        self.assertIsNone(self.con.execute("SELECT v FROM state WHERE k='last_full_scan'").fetchone())

    def test_report_command_succeeds_after_all_history_was_cleared(self):
        self.con.execute("INSERT INTO snapshots(ts,total,free,seconds,roots,denied) VALUES (1,1000,700,1,?,'[]')",
                         (json.dumps([str(self.home)]),))
        self.con.execute("INSERT INTO paths(id,path) VALUES (1,?)", (str(self.home),))
        self.con.execute("INSERT INTO sizes(snap,pid,kb) VALUES (1,1,4)")
        self.con.commit()
        mp.build_report(self.con, self.cfg)
        self.assertEqual(self.payload()[1]["scan_count"], 1)
        manager = storage.StorageManager(home=self.home, data=self.data, cache=self.cache,
            logs=self.base / "logs", project=self.base / "project", app=self.base / "MacPulse.app",
            temporary=self.base / "temporary")
        self.assertTrue(manager.clear("all-history", confirmed=True)["ok"])
        self.assertFalse(self.report.exists())
        connections = []
        open_db = mp.open_db
        def open_report_database():
            con = open_db()
            connections.append(con)
            return con
        with mock.patch.object(mp, "load_config", return_value=self.cfg), \
                mock.patch.object(mp, "open_db", side_effect=open_report_database), \
                mock.patch.object(mp.subprocess, "run", side_effect=AssertionError("no external tool needed")), \
                contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(mp.cmd_report(argparse.Namespace(no_open=True)), 0)
        for con in connections:
            con.close()
        self.assertIn(str(self.report), output.getvalue())
        self.assert_empty_report()


if __name__ == "__main__":
    unittest.main()
