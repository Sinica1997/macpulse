"""The storage browser can query individual files without rescanning the disk."""
import argparse
import contextlib
import io
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest.mock import patch

import macpulse


class BrowseHistoryTests(unittest.TestCase):
    def setUp(self):
        self.con = sqlite3.connect(":memory:")
        self.addCleanup(self.con.close)
        self.con.executescript(macpulse.SCHEMA)

    def snapshot(self, ts, sizes, denied=(), roots=("/fixture",)):
        sid = self.con.execute("INSERT INTO snapshots(ts,roots,denied) VALUES (?,?,?)",
                               (ts, json.dumps(roots), macpulse.pack_denied(denied))).lastrowid
        macpulse.store_snapshot_sizes(self.con, sid, sizes)
        self.con.commit()
        return sid

    def test_file_histories_include_small_recorded_files_and_preserve_unknowns(self):
        path = "/fixture/Img/图片.dat"
        self.snapshot(100, {})
        self.snapshot(200, {path: (4, 1)})
        self.snapshot(300, {path: (8, 1)})
        self.snapshot(400, {path: (16, 1)})
        with patch.object(macpulse.os, "scandir", side_effect=AssertionError("History must not scan files")):
            result = macpulse.browse_history(self.con, {"paths": [path, "/fixture/missing"], "latest_ts": 300})
        self.assertEqual(result["snap_ts"], [100, 200, 300])
        self.assertEqual(result["history"][path], [None, 4, 8])
        self.assertEqual(result["history"]["/fixture/missing"], [None, None, None])

    def test_denied_or_uncovered_measurements_remain_unknown(self):
        path = "/fixture/Img/photo.dat"
        sizes = {path: (10, 1), "/fixture/Img": (20, 0)}
        self.snapshot(100, sizes, denied=["/fixture/Img"])
        self.snapshot(200, sizes, roots=["/elsewhere"])
        self.snapshot(300, sizes)
        self.snapshot(400, sizes, denied=[path])
        result = macpulse.browse_history(self.con, {"paths": [path, "/fixture/Img"], "latest_ts": 400})
        self.assertEqual(result["history"][path], [None, None, 10, None])
        self.assertEqual(result["history"]["/fixture/Img"], [None, None, 20, None])

    def test_request_is_bounded_and_validated(self):
        for request in ({"paths": ["/x"] * 5, "latest_ts": 100}, {"paths": "x", "latest_ts": 100},
                        {"paths": ["relative"], "latest_ts": 100}, {"paths": ["/x"], "latest_ts": True},
                        {"paths": ["/x"], "latest_ts": float("nan")}, []):
            with self.subTest(request=request), self.assertRaises(ValueError):
                macpulse.browse_history(self.con, request)

    def test_command_reads_existing_database_without_migrating_legacy_schema(self):
        self.snapshot(100, {"/fixture/photo.dat": (4, 1)})
        with tempfile.TemporaryDirectory() as temporary:
            database = Path(temporary) / "history.db"
            destination = sqlite3.connect(database)
            self.con.backup(destination)
            destination.close()
            before = database.read_bytes()
            with patch.object(macpulse, "DB_PATH", str(database)), \
                    patch.object(macpulse, "read_stdin_json", return_value={"paths": ["/fixture/photo.dat"], "latest_ts": 100}), \
                    contextlib.redirect_stdout(io.StringIO()) as output:
                self.assertEqual(macpulse.cmd_app(argparse.Namespace(action="browse-history-get")), 0)
            self.assertEqual(json.loads(output.getvalue())["history"], {"/fixture/photo.dat": [4]})
            self.assertEqual(database.read_bytes(), before)

    def test_command_does_not_create_missing_history(self):
        with tempfile.TemporaryDirectory() as temporary:
            database = Path(temporary) / "missing/history.db"
            with patch.object(macpulse, "DB_PATH", str(database)), \
                    patch.object(macpulse, "read_stdin_json", return_value={}), \
                    contextlib.redirect_stdout(io.StringIO()) as output:
                self.assertEqual(macpulse.cmd_app(argparse.Namespace(action="browse-history-get")), 0)
            self.assertEqual(json.loads(output.getvalue())["history"], {})
            self.assertFalse(database.parent.exists())


if __name__ == "__main__":
    unittest.main()
