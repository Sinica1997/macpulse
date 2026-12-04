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


class DirectVolumeReadingTests(unittest.TestCase):
    """APFS volume usage and the startup disk name come straight from the kernel; diskutil is only a fallback."""
    GB = 1 << 30
    USED = {"/": 14, "/System/Volumes/Data": 150, "/System/Volumes/VM": 7, "/System/Volumes/Preboot": 9,
            "/System/Volumes/Update": 1, "/Volumes/Recovery": 2}

    def reading(self, used, mounts=("/Volumes/Recovery",), container_used=None):
        blocks = 1000 * self.GB // 4096
        used_total = sum(used.values()) * self.GB if container_used is None else container_used
        data = os.statvfs_result((4096, 4096, blocks, blocks - used_total // 4096, 0, 0, 0, 0, 0, 255))
        with patch.object(macpulse.os, "statvfs", return_value=data), \
             patch.object(macpulse.os, "listdir", return_value=["Macintosh HD", "Recovery"]), \
             patch.object(macpulse.os.path, "islink", side_effect=lambda p: p == "/Volumes/Macintosh HD"), \
             patch.object(macpulse.os.path, "ismount", side_effect=lambda p: p in mounts), \
             patch.object(macpulse, "volume_space_used", side_effect=lambda p: used.get(p, used["/System/Volumes/Data"]) * self.GB), \
             patch.object(macpulse.subprocess, "run", side_effect=AssertionError("diskutil must not run")):
            return macpulse.apfs_volumes_direct()

    def test_reads_every_role_without_diskutil(self):
        result = self.reading(self.USED)
        self.assertEqual(result, {"System": 14 * self.GB, "Data": 150 * self.GB, "VM": 7 * self.GB, "Preboot": 9 * self.GB,
                                  "Update": 1 * self.GB, "Recovery": 2 * self.GB})

    def test_unmounted_recovery_falls_back(self):
        self.assertIsNone(self.reading(self.USED, mounts=()))

    def test_unmounted_fixed_role_is_caught_by_container_total(self):
        # An unmounted /System/Volumes/VM would read the Data volume again and overshoot the container total.
        used = {k: v for k, v in self.USED.items() if k != "/System/Volumes/VM"}
        self.assertIsNone(self.reading(used, container_used=sum(self.USED.values()) * self.GB))

    def test_startup_disk_name_from_volumes_link(self):
        with patch.object(macpulse.os, "listdir", return_value=["Backup", "Work HD"]), \
             patch.object(macpulse.os.path, "islink", side_effect=lambda p: p == "/Volumes/Work HD"), \
             patch.object(macpulse.os.path, "realpath", side_effect=lambda p: "/" if p == "/Volumes/Work HD" else p), \
             patch.object(macpulse.subprocess, "run", side_effect=AssertionError("diskutil must not run")):
            self.assertEqual(macpulse.root_volume_name(), "Work HD")


if __name__ == "__main__":
    unittest.main()
