"""Default coverage fills data-volume gaps without rescanning aliases or mounts."""
import copy
import importlib.util
import os
from pathlib import Path
import tempfile
import unittest
from unittest import mock

SPEC = importlib.util.spec_from_file_location("scan_coverage", Path(__file__).resolve().parents[1] / "macpulse.py")
mp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mp)


class ScanCoverageTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="macpulse-coverage-")
        self.addCleanup(temporary.cleanup)
        self.base = Path(temporary.name).resolve()
        self.data = self.base / "Data"
        self.data.mkdir()
        for name in ("Users/alice", "usr/local/tools", "usr/share", ".Spotlight-V100", "cores", "Volumes"):
            (self.data / name).mkdir(parents=True, exist_ok=True)
        self.users = self.base / "Users"
        self.users.symlink_to(self.data / "Users", target_is_directory=True)
        self.local = self.base / "local"
        self.local.symlink_to(self.data / "usr/local", target_is_directory=True)
        self.cfg = copy.deepcopy(mp.DEFAULT_CONFIG)
        self.cfg["roots"] = [str(self.users), str(self.local)]
        patcher = mock.patch.multiple(mp, DATA_VOL=str(self.data), DEFAULT_CONFIG=self.cfg)
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_fills_uncovered_siblings_and_hidden_directories_once(self):
        roots = mp.resolve_roots(self.cfg)
        expected = {self.data / name for name in ("Users", "usr/local", "usr/share", ".Spotlight-V100", "cores", "Volumes")}
        self.assertEqual(set(map(Path, roots)), expected)
        self.assertFalse(any(mp.path_within(p, q) for p in roots for q in roots if p != q))
        self.assertEqual(mp.event_path(str(self.data / "usr/share/new"), roots), str(self.data / "usr/share/new"))

    def test_firmlink_aliases_are_not_scanned_twice(self):
        # On macOS, realpath need not collapse firmlinks. samefile still does.
        actual_realpath = os.path.realpath
        actual_join = os.path.join
        aliases = {str(self.users), str(self.local)}
        # Give the temporary aliases the Data counterparts of /Users and /usr/local.
        data_aliases = {str(self.users).lstrip("/"): str(self.data / "Users"),
                        str(self.local).lstrip("/"): str(self.data / "usr/local")}

        def join(parent, *children):
            if parent == str(self.data) and len(children) == 1 and children[0] in data_aliases:
                return data_aliases[children[0]]
            return actual_join(parent, *children)

        with mock.patch.object(mp.os.path, "realpath", side_effect=lambda p: p if p in aliases else actual_realpath(p)), \
                mock.patch.object(mp.os.path, "join", side_effect=join):
            roots = mp.resolve_roots(self.cfg)
        self.assertIn(str(self.users), roots)
        self.assertNotIn(str(self.data / "Users"), roots)
        self.assertIn(str(self.data / "usr/share"), roots)
        self.assertNotIn(str(self.data / "usr/local"), roots)
        self.assertNotIn(str(self.data / "usr"), roots)

    def test_explicit_custom_scope_is_preserved(self):
        cfg = dict(self.cfg, roots=[str(self.users)])
        self.assertEqual(mp.resolve_roots(cfg), [str(self.data / "Users")])

    def test_symlinks_and_other_filesystems_are_not_added(self):
        (self.data / "duplicate").symlink_to(self.data / "Users", target_is_directory=True)
        actual_scandir = os.scandir

        class MountedEntry:
            def __init__(self, entry):
                self.name, self.path, self.entry = entry.name, entry.path, entry

            def stat(self, **kwargs):
                result = self.entry.stat(**kwargs)
                if self.name != "Volumes":
                    return result
                return type("MountedStat", (), {"st_mode": result.st_mode, "st_dev": result.st_dev + 1})()

        class Entries:
            def __init__(self, path):
                self.iterator = actual_scandir(path)

            def __enter__(self):
                return (MountedEntry(entry) for entry in self.iterator)

            def __exit__(self, *args):
                self.iterator.close()

        with mock.patch.object(mp.os, "scandir", side_effect=Entries):
            roots = mp.resolve_roots(self.cfg)
        self.assertNotIn(str(self.data / "duplicate"), roots)
        self.assertNotIn(str(self.data / "Volumes"), roots)

    def test_missing_or_unreadable_data_volume_keeps_configured_roots(self):
        with mock.patch.object(mp, "DATA_VOL", str(self.base / "missing")):
            self.assertEqual(mp.resolve_roots(self.cfg), [str(self.data / "Users"), str(self.data / "usr/local")])
        with mock.patch.object(mp.os, "scandir", side_effect=PermissionError):
            self.assertEqual(mp.resolve_roots(self.cfg), [str(self.data / "Users"), str(self.data / "usr/local")])

    @unittest.skipUnless(os.path.exists("/usr/bin/du"), "requires the system du backend")
    def test_full_scan_accounts_for_new_content_without_false_growth(self):
        for name in ("Users/alice/photo", "usr/local/tools/command", "usr/share/resource", "cores/dump"):
            (self.data / name).write_bytes(b"x" * 16384)
        roots = mp.resolve_roots(self.cfg)
        found, _, totals, _ = mp.parallel_scan(roots, {}, 0, 0, workers=1)
        whole, _, total, _ = mp.parallel_scan([str(self.data)], {}, 0, 0, workers=1)
        # Only the directories above the scan roots themselves are excluded.
        directory_blocks = sum(os.lstat(p).st_blocks // 2 for p in (self.data, self.data / "usr"))
        self.assertEqual(sum(totals.values()) + directory_blocks, total[str(self.data)])
        old_roots = [str(self.data / "Users"), str(self.data / "usr/local")]
        old = {p: v for p, v in found.items() if any(mp.path_within(p, r) for r in old_roots)}
        delta = mp.compute_delta(found, old, [], [], roots, old_roots)
        self.assertTrue(all(value == 0 for value in delta.values()))
        self.assertIn(str(self.data / "cores/dump"), whole)


if __name__ == "__main__":
    unittest.main()
