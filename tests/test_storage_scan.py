"""Incomplete scans must not replace storage history with apparent shrinkage."""
import contextlib
import io
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import macpulse


class StorageScanTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name)
        self.root = self.directory / "scanned"
        self.child = self.root / "application-data"
        self.child.mkdir(parents=True)
        self.stack = contextlib.ExitStack()
        self.addCleanup(self.stack.close)
        self.stack.enter_context(patch.object(macpulse, "APP_DIR", str(self.directory / "data")))
        self.stack.enter_context(patch.object(macpulse, "DB_PATH", str(self.directory / "data/history.db")))
        self.stack.enter_context(patch.object(macpulse, "TEMP_DIR", str(self.directory / "temporary")))
        for name, value in {"resolve_roots": [str(self.root)], "event_cursor": "cursor-before-scan",
                            "disk_usage": (1_000_000, 500_000), "count_tm_snapshots": 0,
                            "apfs_volumes": None, "thin_snapshots": None}.items():
            self.stack.enter_context(patch.object(macpulse, name, return_value=value))
        self.con = macpulse.open_db()
        self.addCleanup(self.con.close)
        self.cfg = dict(macpulse.DEFAULT_CONFIG, min_dir_mb=0, min_file_mb=0, scan_workers=1)
        self.output = ("4096\t%s\n" % self.child).encode()
        self.errors = b""
        self.returncode = 0
        self.invocations = []

        def popen(arguments, *, stdout, stderr, env):
            self.invocations.append((arguments, env))
            stderr.write(self.errors)
            process = unittest.mock.Mock()
            process.stdout = io.BytesIO(self.output)
            process.returncode = self.returncode
            process.wait.return_value = self.returncode
            return process

        self.stack.enter_context(patch.object(macpulse.subprocess, "Popen", side_effect=popen))

    def persisted(self):
        return list(self.con.iterdump())

    def seed(self):
        macpulse.full_scan(self.con, self.cfg)
        return self.persisted()

    def test_io_error_preserves_all_previous_snapshot_and_index_data(self):
        before = self.seed()
        self.returncode = 1
        self.output = b""
        self.errors = ("du: %s: Input/output error\n" % self.child).encode()
        with self.assertRaisesRegex(OSError, "已保留旧快照"):
            macpulse.full_scan(self.con, self.cfg)
        self.assertEqual(self.persisted(), before)

    def test_missing_total_is_not_a_zero_sized_directory(self):
        before = self.seed()
        self.output = b""
        with self.assertRaisesRegex(OSError, "未返回目录大小"):
            macpulse.full_scan(self.con, self.cfg)
        self.assertEqual(self.persisted(), before)

    def test_failed_exit_with_totals_but_no_coverage_diagnostics_is_rejected(self):
        before = self.seed()
        self.returncode = 1
        with self.assertRaisesRegex(OSError, "已保留旧快照"):
            macpulse.full_scan(self.con, self.cfg)
        self.assertEqual(self.persisted(), before)

    def test_first_scan_without_permission_records_partial_coverage(self):
        self.returncode = 1
        self.output = b""
        self.errors = ("du: %s: Operation not permitted\n" % self.child).encode()
        sid = macpulse.full_scan(self.con, self.cfg)
        denied = self.con.execute("SELECT denied FROM snapshots WHERE id=?", (sid,)).fetchone()[0]
        self.assertEqual(macpulse.parse_denied(denied), [str(self.child)])
        self.assertNotIn(str(self.child), macpulse.load_sizes(self.con, sid))

    def test_permission_diagnostic_does_not_hide_unrelated_missing_target(self):
        other = self.root / "another-application"
        other.mkdir()
        self.returncode = 1
        self.output = b""
        self.errors = ("du: %s: Permission denied\n" % self.child).encode()
        with self.assertRaisesRegex(OSError, "未返回目录大小"):
            macpulse.full_scan(self.con, self.cfg)
        self.assertEqual(self.con.execute("SELECT count(*) FROM snapshots").fetchone()[0], 0)

    def test_permission_diagnostics_use_a_predictable_locale(self):
        self.seed()
        self.assertEqual(self.invocations[0][1]["LC_ALL"], "en_US.UTF-8")


class UnicodeScanTests(unittest.TestCase):
    def test_real_du_preserves_unicode_paths_and_directory_totals(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / "Data Science项目代码"
            child = root / "中文资料"
            child.mkdir(parents=True)
            document = child / "résumé.txt"
            document.write_text("scan fixture", encoding="utf-8")
            with patch.object(macpulse, "TEMP_DIR", str(Path(temporary) / "runtime")):
                entries, totals, denied, directories = macpulse.du_batch([str(root)], 0, 0, collect_dirs=True)
            self.assertIn(str(root), totals)
            self.assertGreater(totals[str(root)], 0)
            self.assertIn((str(document), document.stat().st_blocks // 2, 1), entries)
            self.assertIn(os.fsencode(child), directories)
            self.assertEqual(denied, [])


if __name__ == "__main__":
    unittest.main()
