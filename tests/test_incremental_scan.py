"""Incremental updates must agree with a fresh scan of the same small tree.

The hourly job replays the file changes macOS recorded since the last run and
re-lists only the directories whose direct contents changed; sizes of untouched
subdirectories come from the directory index written by the last full scan.

All data and SQLite databases live in temporary directories; system-volume
metadata calls are mocked.  The filesystem tests deliberately use the real du
backend so they exercise allocated-block accounting and snapshot merging.
"""
import copy
import importlib.util
import json
import os
from pathlib import Path
import random
import shutil
import sqlite3
import subprocess
import tempfile
import time
import unittest
from unittest import mock


PROJECT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("macpulse_under_test", PROJECT / "macpulse.py")
mp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mp)


class ScanTestCase(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="macpulse-incremental-test-")
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.root = self.base / "tree"
        self.root.mkdir()
        self.data = self.base / "app-data"
        self.cache = self.base / "cache"
        patcher = mock.patch.multiple(
            mp, APP_DIR=str(self.data), DB_PATH=str(self.data / "history.db"),
            CACHE_DIR=str(self.cache), LOG_DIR=str(self.base / "logs"),
            TEMP_DIR=str(self.base / "temporary"),
            CONFIG_PATH=str(self.data / "config.json"), REPORT_PATH=str(self.cache / "report.html"),
            REPORT_DATA_PATH=str(self.cache / "report-data.json"), SCAN_STAMP_PATH=str(self.cache / "scan-stamp.json"),
            LOCK_PATH=str(self.data / "scan.lock"), LOG_PATH=str(self.data / "macpulse.log"),
            FORCE_PATH=str(self.data / "scan_now"), WATCHER_BIN=str(self.base / "no-such-mpwatch"),
        )
        patcher.start()
        self.addCleanup(patcher.stop)
        for name, value in (
            ("disk_usage", (1_000_000_000, 500_000_000)),
            ("count_tm_snapshots", 0), ("apfs_volumes", {}),
        ):
            patcher = mock.patch.object(mp, name, return_value=value)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.cfg = copy.deepcopy(mp.DEFAULT_CONFIG)
        self.cfg.update(roots=[str(self.root)], min_dir_mb=0, min_file_mb=0, scan_workers=1)
        self.con = mp.open_db()
        self.addCleanup(self.con.close)

    def file(self, relative, size=16384):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("wb") as handle:
            handle.write(b"macpulse-test-data" * (size // 18 + 1))
            handle.truncate(size)
        return str(path)

    def baseline(self):
        return mp.full_scan(self.con, self.cfg)

    def latest(self):
        row = self.con.execute("SELECT id FROM snapshots ORDER BY id DESC LIMIT 1").fetchone()
        return mp.load_sizes(self.con, row[0])

    def snapshots(self):
        return self.con.execute("SELECT count(*) FROM snapshots").fetchone()[0]

    def fresh_scan(self):
        """A from-scratch scan of the current tree: (recorded entries, every directory total)."""
        dirs = {}
        found, _, _, _ = mp.parallel_scan(
            mp.resolve_roots(self.cfg), {}, mp.mb2kb(self.cfg["min_dir_mb"]),
            mp.mb2kb(self.cfg["min_file_mb"]), workers=1, dirs=dirs,
        )
        return found, dirs

    def assert_matches_full_scan(self):
        found, dirs = self.fresh_scan()
        self.assertEqual(self.latest(), found)
        # The index must stay exact as well, otherwise the next update inherits the error.
        # Empty directories are only discovered by listings, so compare the non-empty ones.
        index = mp.load_dir_index(self.con)[0]
        self.assertEqual({p: kb for p, kb in index.items() if p in dirs}, dirs)
        for path in set(index) - set(dirs):
            self.assertTrue(os.path.isdir(path) and not os.listdir(path), path)

    def apply(self, paths, deep=()):
        """Events name the changed items; the replay component reports their parent directories."""
        return mp.incremental_scan(self.con, self.cfg, sorted({os.path.dirname(p) for p in paths}), deep)


@unittest.skipUnless(os.path.exists("/usr/bin/du"), "requires the system du backend")
class IncrementalScanTests(ScanTestCase):
    def test_new_file_preserves_unchanged_branch_and_old_snapshot(self):
        self.file("changed/existing")
        kept = self.file("unchanged/keep", 32768)
        old_sid = self.baseline()
        old = mp.load_sizes(self.con, old_sid)
        new = self.file("changed/new", 65536)
        sid = self.apply([new])
        self.assertIsNotNone(sid)
        self.assert_matches_full_scan()
        self.assertEqual(self.latest()[kept], old[kept])
        self.assertEqual(mp.load_sizes(self.con, old_sid), old)
        self.assertEqual(self.con.execute("SELECT kind FROM snapshots WHERE id=?", (sid,)).fetchone()[0], "incremental")

    def test_incremental_snapshot_refreshes_volume_accounting(self):
        self.file("changed/existing")
        self.baseline()
        self.file("changed/new", 65536)
        volumes = {"Data": 600_000_000, "System": 100_000_000}
        with mock.patch.object(mp, "apfs_volumes", return_value=volumes):
            sid = self.apply([str(self.root / "changed/new")])
        stored = self.con.execute("SELECT volumes FROM snapshots WHERE id=?", (sid,)).fetchone()[0]
        self.assertEqual(json.loads(stored), volumes)

    def test_growth_then_shrink_updates_all_recorded_ancestors(self):
        target = self.file("a/b/c/data", 8192)
        self.file("other/keep")
        self.baseline()
        for size in (262144, 4096):
            self.file("a/b/c/data", size)
            self.assertIsNotNone(self.apply([target]))
            self.assert_matches_full_scan()

    def test_deleted_file_and_deleted_subtree_are_removed(self):
        target = self.file("a/data")
        self.file("b/nested/data", 65536)
        self.file("keep")
        self.baseline()
        os.unlink(target)
        self.apply([target])
        self.assert_matches_full_scan()
        shutil.rmtree(self.root / "b")
        self.apply([str(self.root / "b")])
        self.assert_matches_full_scan()
        self.assertFalse(any(p.startswith(str(self.root / "b") + "/") for p in self.latest()))
        self.assertFalse(any(p.startswith(str(self.root / "b")) for p in mp.load_dir_index(self.con)[0]))

    def test_events_inside_a_deleted_subtree_fall_back_to_the_surviving_ancestor(self):
        gone = self.file("a/b/c/data", 65536)
        self.file("keep")
        self.baseline()
        shutil.rmtree(self.root / "a")
        # Only the innermost removal is reported; its directory no longer exists.
        self.apply([gone])
        self.assert_matches_full_scan()

    def test_move_across_directories_updates_source_and_destination(self):
        source = self.file("source/nested/data", 131072)
        self.file("destination/keep")
        self.baseline()
        destination = str(self.root / "destination" / "moved")
        os.rename(source, destination)
        self.apply([source, destination])
        self.assert_matches_full_scan()
        self.assertNotIn(source, self.latest())
        self.assertIn(destination, self.latest())

    def test_moved_directory_tree_is_dropped_from_the_source_and_scanned_at_the_destination(self):
        self.file("source/project/src/a", 65536)
        self.file("source/project/src/deep/b", 32768)
        self.file("destination/keep")
        self.baseline()
        os.rename(self.root / "source" / "project", self.root / "destination" / "project")
        self.apply([str(self.root / "source" / "project"), str(self.root / "destination" / "project")])
        self.assert_matches_full_scan()
        self.assertIn(str(self.root / "destination" / "project" / "src" / "deep"), self.latest())

    def test_duplicate_and_overlapping_events_do_not_double_count(self):
        target = self.file("a/nested/data")
        self.file("b/keep")
        self.baseline()
        self.file("a/nested/data", 131072)
        self.apply([target, target, str(self.root / "a"), str(self.root / "a" / "nested")])
        self.assert_matches_full_scan()

    def test_nested_changes_at_several_levels_are_each_counted_once(self):
        self.file("a/one")
        self.file("a/b/two")
        self.file("a/b/c/three")
        self.baseline()
        changed = [self.file("a/one", 65536), self.file("a/b/two", 131072), self.file("a/b/c/three", 4096),
                   self.file("a/b/c/four", 262144)]
        self.apply(changed)
        self.assert_matches_full_scan()

    def test_unrecorded_small_subtree_and_threshold_crossings(self):
        self.cfg.update(min_dir_mb=0.12, min_file_mb=0.1)
        target = self.file("small/nested/data", 8192)
        self.baseline()
        self.assertNotIn(str(self.root / "small"), self.latest())
        self.assertNotIn(target, self.latest())
        self.file("small/nested/data", 262144)
        self.apply([target])
        self.assert_matches_full_scan()
        self.assertIn(target, self.latest())
        self.file("small/nested/data", 8192)
        self.apply([target])
        self.assert_matches_full_scan()
        self.assertNotIn(target, self.latest())
        self.assertIn(str(self.root), self.latest())

    def test_change_in_one_directory_does_not_rescan_its_siblings(self):
        """The point of the index: a small file changing in a big directory must not start du at all."""
        for index in range(12):
            self.file("big/child-%d/data" % index, 65536)
        target = self.file("big/notes.txt", 4096)
        self.baseline()
        self.file("big/notes.txt", 131072)
        with mock.patch.object(mp, "du_batch", wraps=mp.du_batch) as scanner:
            self.assertIsNotNone(self.apply([target]))
        scanner.assert_not_called()
        self.assert_matches_full_scan()

    def test_new_directory_tree_is_measured_once_and_indexed(self):
        self.file("keep/data")
        self.baseline()
        created = [self.file("new/a/one", 65536), self.file("new/a/deep/two", 32768), self.file("new/b/three", 8192)]
        with mock.patch.object(mp, "du_batch", wraps=mp.du_batch) as scanner:
            self.apply([str(self.root / "new")] + created)
        self.assertEqual([call.args[0] for call in scanner.call_args_list], [[str(self.root / "new")]])
        self.assert_matches_full_scan()
        # A later change inside the new tree is handled from the index again.
        self.file("new/a/deep/two", 262144)
        with mock.patch.object(mp, "du_batch", wraps=mp.du_batch) as scanner:
            self.apply([created[1]])
        scanner.assert_not_called()
        self.assert_matches_full_scan()

    def test_empty_directory_is_recognised_without_du_and_later_filled(self):
        self.file("keep/data")
        self.baseline()
        empty = self.root / "empty"
        empty.mkdir()
        with mock.patch.object(mp, "du_batch", wraps=mp.du_batch) as scanner:
            self.apply([str(empty)])
        scanner.assert_not_called()
        self.assert_matches_full_scan()
        added = self.file("empty/data", 65536)
        self.apply([added])
        self.assert_matches_full_scan()

    def test_directory_replaced_by_file_and_back(self):
        self.file("slot/child")
        self.file("keep")
        old_sid = self.baseline()
        old_sizes = mp.load_sizes(self.con, old_sid)
        slot = self.root / "slot"
        shutil.rmtree(slot)
        self.file("slot", 65536)
        file_sid = self.apply([str(slot)])
        self.assert_matches_full_scan()
        self.assertEqual(self.latest()[str(slot)][1], 1)
        self.assertEqual(mp.load_sizes(self.con, old_sid), old_sizes)
        file_sizes = mp.load_sizes(self.con, file_sid)
        slot.unlink()
        child = self.file("slot/new-child", 131072)
        self.apply([str(slot), child])
        self.assert_matches_full_scan()
        self.assertEqual(self.latest()[str(slot)][1], 0)
        self.assertEqual(mp.load_sizes(self.con, old_sid), old_sizes)
        self.assertEqual(mp.load_sizes(self.con, file_sid), file_sizes)

    def test_symbolic_link_to_a_directory_is_not_followed(self):
        self.file("real/data", 131072)
        self.file("links/keep")
        self.baseline()
        link = self.root / "links" / "alias"
        link.symlink_to(self.root / "real")
        self.apply([str(link)])
        self.assert_matches_full_scan()
        self.assertNotIn(str(link / "data"), self.latest())

    def test_no_change_does_not_append_a_duplicate_snapshot(self):
        target = self.file("a/data")
        sid = self.baseline()
        count = self.snapshots()
        self.assertIsNone(self.apply([target]))
        self.assertEqual(self.snapshots(), count)
        self.assertEqual(self.con.execute("SELECT max(id) FROM snapshots").fetchone()[0], sid)

    def test_no_events_is_a_no_op(self):
        self.file("a/data")
        self.baseline()
        self.assertIsNone(mp.incremental_scan(self.con, self.cfg, []))
        self.assertEqual(self.snapshots(), 1)

    def test_outside_roots_and_similar_prefix_are_ignored(self):
        self.file("keep")
        self.baseline()
        outside = self.base / "tree-other"
        outside.mkdir()
        path = outside / "data"
        path.write_bytes(b"outside")
        count = self.snapshots()
        self.assertIsNone(self.apply([str(path)]))
        self.assertEqual(self.snapshots(), count)
        self.assert_matches_full_scan()

    def test_deep_rescan_replaces_a_subtree_whose_events_were_lost(self):
        self.file("lost/a/one", 16384)
        self.file("lost/b/two", 16384)
        self.file("keep/data")
        self.baseline()
        # The system coalesced the individual events: only "rescan this directory" is known.
        self.file("lost/a/one", 262144)
        shutil.rmtree(self.root / "lost" / "b")
        self.file("lost/c/three", 65536)
        mp.incremental_scan(self.con, self.cfg, [], [str(self.root / "lost")])
        self.assert_matches_full_scan()

    def test_deep_rescan_of_a_root_is_a_full_scan(self):
        self.file("a/data")
        self.baseline()
        self.file("a/data", 262144)
        with mock.patch.object(mp, "full_scan", wraps=mp.full_scan) as full:
            mp.incremental_scan(self.con, self.cfg, [], [str(self.root)])
        full.assert_called_once()
        self.assert_matches_full_scan()

    def test_stale_permission_marker_is_dropped_only_where_the_listing_proves_it(self):
        target = self.file("changed/data")
        self.file("unchanged/keep")
        sid = self.baseline()
        stale = str(self.root / "changed" / "previously-denied")
        unchanged = str(self.root / "unchanged" / "still-denied")
        with self.con:
            self.con.execute("UPDATE snapshots SET denied=? WHERE id=?",
                             (mp.pack_denied([stale, unchanged]), sid))
        self.file("changed/data", 131072)
        self.apply([target])
        denied = mp.parse_denied(self.con.execute(
            "SELECT denied FROM snapshots ORDER BY id DESC LIMIT 1").fetchone()[0])
        self.assertNotIn(stale, denied)
        self.assertIn(unchanged, denied)
        self.assert_matches_full_scan()

    @unittest.skipIf(os.geteuid() == 0, "permission checks do not apply to root")
    def test_unreadable_known_directory_keeps_its_recorded_size(self):
        hidden = self.file("branch/blocked/data", 65536)
        target = self.file("branch/readable/data")
        self.baseline()
        before = self.latest()
        blocked = self.root / "branch" / "blocked"
        blocked.chmod(0)
        self.addCleanup(blocked.chmod, 0o755)
        self.file("branch/readable/data", 131072)
        # The parent is listed, the protected child is not read again: its last known size stands.
        self.apply([target, str(blocked)])
        latest = self.latest()
        self.assertEqual(latest[str(blocked)], before[str(blocked)])
        self.assertEqual(latest[hidden], before[hidden])
        self.assertGreater(latest[str(self.root)][0], before[str(self.root)][0])

    @unittest.skipIf(os.geteuid() == 0, "permission checks do not apply to root")
    def test_changed_directory_that_became_unreadable_is_marked_and_preserved(self):
        target = self.file("branch/blocked/data", 65536)
        self.file("keep/data")
        self.baseline()
        before = self.latest()
        blocked = self.root / "branch" / "blocked"
        blocked.chmod(0)
        self.addCleanup(blocked.chmod, 0o755)
        self.file("keep/more", 65536)
        self.apply([target, str(self.root / "keep" / "more")])
        latest = self.latest()
        self.assertEqual(latest[str(blocked)], before[str(blocked)])
        denied = mp.parse_denied(self.con.execute("SELECT denied FROM snapshots ORDER BY id DESC LIMIT 1").fetchone()[0])
        self.assertIn(str(blocked), denied)

    @unittest.skipIf(os.geteuid() == 0, "permission checks do not apply to root")
    def test_unreadable_new_directory_counts_as_zero_and_recovers_after_authorization(self):
        self.file("keep/data")
        self.baseline()
        hidden = self.file("locked/data", 131072)
        locked = self.root / "locked"
        locked.chmod(0)
        self.addCleanup(locked.chmod, 0o755)
        self.apply([str(locked)])
        denied = mp.parse_denied(self.con.execute("SELECT denied FROM snapshots ORDER BY id DESC LIMIT 1").fetchone()[0])
        self.assertIn(str(locked), denied)
        self.assertNotIn(hidden, self.latest())
        # No permanent exclusion: the next listing of its parent tries again.
        locked.chmod(0o755)
        self.apply([str(self.root / "trigger")])
        self.assertIn(hidden, self.latest())
        self.assertEqual(mp.parse_denied(self.con.execute(
            "SELECT denied FROM snapshots ORDER BY id DESC LIMIT 1").fetchone()[0]), [])
        self.assert_matches_full_scan()

    def test_failed_listing_raises_and_leaves_history_untouched(self):
        target = self.file("a/data")
        self.baseline()
        before = self.latest()
        self.file("a/data", 131072)
        with mock.patch.object(mp.os, "scandir", side_effect=OSError(5, "Input/output error")):
            with self.assertRaises(OSError):
                self.apply([target])
        self.assertEqual(self.latest(), before)
        self.assertEqual(self.snapshots(), 1)

    def test_changed_scope_or_thresholds_fall_back_to_a_full_scan(self):
        target = self.file("a/data")
        self.baseline()
        self.cfg["min_dir_mb"] = 1
        with mock.patch.object(mp, "full_scan", return_value=7) as full:
            self.assertEqual(self.apply([target]), 7)
        full.assert_called_once()

    def test_very_large_change_sets_are_calibrated_with_a_full_scan(self):
        changed = [self.file("d%d/data" % index) for index in range(4)]
        self.baseline()
        for path in changed:
            self.file(os.path.relpath(path, self.root), 65536)
        with mock.patch.object(mp, "INCREMENTAL_MAX_DIRS", 3), mock.patch.object(mp, "full_scan", wraps=mp.full_scan) as full:
            self.assertIsNotNone(self.apply(changed))
        full.assert_called_once()
        self.assert_matches_full_scan()

    def test_database_without_an_index_falls_back_to_a_full_scan(self):
        target = self.file("a/data")
        self.baseline()
        with self.con:
            self.con.execute("DELETE FROM dir_index")
        self.file("a/data", 131072)
        self.assertIsNotNone(self.apply([target]))
        self.assertEqual(self.con.execute("SELECT kind FROM snapshots ORDER BY id DESC LIMIT 1").fetchone()[0], "full")
        self.assertIsNotNone(mp.load_dir_index(self.con))
        self.assert_matches_full_scan()

    def test_index_revisions_are_folded_into_a_new_baseline(self):
        target = self.file("a/data", 4096)
        self.baseline()
        with mock.patch.object(mp, "DIR_INDEX_MAX_PATCHES", 4):
            for step in range(1, 8):
                self.file("a/data", 4096 + step * 8192)
                self.apply([target])
                rows = self.con.execute("SELECT kind FROM dir_index ORDER BY id").fetchall()
                self.assertEqual(rows[0][0], 0)
                self.assertLess(len(rows), 5)
                self.assert_matches_full_scan()

    def test_index_survives_reopening_the_database(self):
        target = self.file("a/b/data")
        self.baseline()
        self.file("a/b/data", 131072)
        self.file("a/new/inner/data", 65536)
        self.apply([target, str(self.root / "a" / "new")])
        other = mp.open_db()
        try:
            self.assertEqual(mp.load_dir_index(other)[0], mp.load_dir_index(self.con)[0])
        finally:
            other.close()
        self.assert_matches_full_scan()

    def test_random_sequences_of_changes_always_match_a_fresh_scan(self):
        rng = random.Random(int(os.environ.get("MACPULSE_TEST_SEED", "20261116")))
        for name in ("a", "b", "c"):
            for index in range(3):
                self.file("%s/d%d/f%d" % (name, index, index), rng.choice([4096, 16384, 65536]))
        self.baseline()
        for _ in range(40):
            events = []
            for _ in range(rng.randint(1, 5)):
                directories = sorted(str(p) for p in self.root.rglob("*") if p.is_dir()) + [str(self.root)]
                files = sorted(str(p) for p in self.root.rglob("*") if p.is_file())
                action = rng.choice(["create", "create", "grow", "delete", "mkdir", "rmtree", "move"])
                if action == "create":
                    parent = rng.choice(directories)
                    path = os.path.join(parent, "n%d" % rng.randrange(10 ** 6))
                    Path(path).write_bytes(b"x" * rng.choice([1, 4096, 20000, 70000]))
                    events.append(path)
                elif action == "grow" and files:
                    path = rng.choice(files)
                    Path(path).write_bytes(b"y" * rng.choice([0, 4096, 50000, 150000]))
                    events.append(path)
                elif action == "delete" and files:
                    path = rng.choice(files)
                    os.unlink(path)
                    events.append(path)
                elif action == "mkdir":
                    parent = rng.choice(directories)
                    path = os.path.join(parent, "dir%d" % rng.randrange(10 ** 6), "sub")
                    os.makedirs(path)
                    events += [os.path.dirname(path), path]
                    if rng.random() < 0.7:
                        Path(path, "data").write_bytes(b"z" * rng.choice([4096, 30000]))
                        events.append(os.path.join(path, "data"))
                elif action == "rmtree" and len(directories) > 2:
                    path = rng.choice(directories[:-1])
                    if os.path.isdir(path):
                        shutil.rmtree(path)
                        events.append(path)
                elif action == "move" and len(directories) > 2:
                    source = rng.choice(directories[:-1])
                    target = os.path.join(rng.choice(directories), "moved%d" % rng.randrange(10 ** 6))
                    if os.path.isdir(source) and not mp.path_within(target, source) and os.path.isdir(os.path.dirname(target)):
                        os.rename(source, target)
                        events += [source, target]
            self.apply(events)
            self.assert_matches_full_scan()


@unittest.skipUnless(os.path.exists("/usr/bin/du"), "requires the system du backend")
class DirectoryIndexTests(ScanTestCase):
    def test_du_output_identifies_every_non_empty_directory(self):
        self.file("a/one")
        self.file("a/b/two")
        self.file("a/b/c/three")
        (self.root / "a" / "empty").mkdir()
        self.file("file-at-top")
        (self.root / "a.txt").write_bytes(b"x" * 5000)       # shares a prefix with directory "a"
        (self.root / "a b").mkdir()
        self.file("a b/data")
        _, totals, _, dirs = mp.du_batch([str(self.root)], 0, 0, collect_dirs=True)
        expected = {os.fsencode(str(p)) for p in self.root.rglob("*") if p.is_dir() and any(p.iterdir())}
        expected.add(os.fsencode(str(self.root)))
        self.assertEqual(set(dirs), expected)
        self.assertEqual(dirs[os.fsencode(str(self.root))], totals[str(self.root)])

    def test_directories_are_not_collected_unless_requested(self):
        self.file("a/one")
        self.assertEqual(mp.du_batch([str(self.root)], 0, 0)[3], {})

    def test_full_scan_stores_one_compressed_baseline(self):
        for index in range(30):
            self.file("level/%d/inner/data" % index, 4096)
        self.baseline()
        rows = self.con.execute("SELECT kind, length(data) FROM dir_index").fetchall()
        self.assertEqual([kind for kind, _ in rows], [0])
        index, patches = mp.load_dir_index(self.con)
        self.assertEqual(patches, 0)
        self.assertEqual(index, self.fresh_scan()[1])
        raw = sum(len(os.fsencode(p)) + 8 for p in index)
        self.assertLess(rows[0][1], raw / 4)                # sorted paths share prefixes
        self.baseline()
        self.assertEqual(self.con.execute("SELECT count(*) FROM dir_index").fetchone()[0], 1)

    def test_split_large_directories_are_indexed_too(self):
        self.file("big/part-a/data", 65536)
        self.file("big/part-b/data", 65536)
        self.file("big/direct", 8192)
        with mock.patch.object(mp, "SPLIT_MIN_KB", 1):
            self.baseline()                                  # first scan: nothing known to split by
            self.baseline()                                  # second scan splits "big"
            index = mp.load_dir_index(self.con)[0]
        self.assertEqual(index, self.fresh_scan()[1])

    def test_paths_that_are_not_valid_utf8_round_trip(self):
        table = {os.fsdecode(b"/tmp/caf\xe9/data"): 12, "/tmp/中文": 34, "/tmp/tab\tand\nnewline": 5}
        self.assertEqual(mp.unpack_dir_index(mp.pack_dir_index(table)), table)
        with self.con:
            mp.save_dir_index(self.con, table)
            mp.patch_dir_index(self.con, {**table, os.fsdecode(b"/tmp/new\xff"): 7}, [os.fsdecode(b"/tmp/new\xff")], ["/tmp/中文"], 0)
        loaded, patches = mp.load_dir_index(self.con)
        self.assertEqual(patches, 1)
        self.assertEqual(loaded[os.fsdecode(b"/tmp/new\xff")], 7)

    def test_empty_index_round_trips(self):
        self.assertEqual(mp.unpack_dir_index(mp.pack_dir_index({})), {})


class ReplayFlowTests(ScanTestCase):
    """The hourly job: replay recorded changes, update, and only then advance the position."""

    def setUp(self):
        super().setUp()
        self.watcher = self.base / "mpwatch"
        self.watcher.write_text("#!/bin/sh\nexit 0\n")
        self.watcher.chmod(0o755)
        patcher = mock.patch.object(mp, "WATCHER_BIN", str(self.watcher))
        patcher.start()
        self.addCleanup(patcher.stop)
        self.position = 100
        self.replies = []
        self.calls = []

        def run_watcher(arguments, timeout=150):
            self.calls.append(list(arguments))
            if arguments == ["--current"]:
                return {"cursor": str(self.position), "uuid": "LOG-A", "reset": False}, [], []
            reply = self.replies.pop(0)
            if isinstance(reply, Exception):
                raise reply
            return reply

        patcher = mock.patch.object(mp, "run_watcher", side_effect=run_watcher)
        patcher.start()
        self.addCleanup(patcher.stop)
        patcher = mock.patch.object(mp, "log")
        patcher.start()
        self.addCleanup(patcher.stop)

    def reply(self, changed=(), deep=(), cursor=200, uuid="LOG-A", reset=False):
        self.replies.append(({"cursor": str(cursor), "uuid": uuid, "reset": reset, "dirs": len(changed), "deep": len(deep)},
                             list(changed), list(deep)))

    def cursor(self):
        return mp.state_get(self.con, "event_cursor")

    def test_full_scan_records_the_position_taken_before_scanning(self):
        self.file("a/data")
        real = mp.parallel_scan

        def scan(*args, **kwargs):
            self.position = 150                 # changes keep arriving while du runs
            return real(*args, **kwargs)

        with mock.patch.object(mp, "parallel_scan", side_effect=scan):
            self.baseline()
        self.assertEqual(self.cursor(), "LOG-A:100")

    def test_full_scan_without_the_component_clears_the_position(self):
        self.file("a/data")
        self.baseline()
        self.assertEqual(self.cursor(), "LOG-A:100")
        with mock.patch.object(mp, "WATCHER_BIN", str(self.base / "missing")):
            self.baseline()
        self.assertIsNone(self.cursor())

    def test_replayed_changes_update_only_the_affected_directories(self):
        target = self.file("a/data")
        self.file("b/keep")
        self.baseline()
        self.file("a/data", 131072)
        self.reply(changed=[os.path.dirname(target)], cursor=240)
        with mock.patch.object(mp, "full_scan", wraps=mp.full_scan) as full:
            sid = mp.update_from_changes(self.con, self.cfg)
        full.assert_not_called()
        self.assertIsNotNone(sid)
        self.assertEqual(self.calls[-1], ["--since", "100", "--", str(self.root)])
        self.assertEqual(self.cursor(), "LOG-A:240")
        self.assert_matches_full_scan()

    def test_quiet_period_advances_the_position_without_a_snapshot(self):
        self.file("a/data")
        self.baseline()
        self.reply(cursor=180)
        self.assertIsNone(mp.update_from_changes(self.con, self.cfg))
        self.assertEqual(self.cursor(), "LOG-A:180")
        self.assertEqual(self.snapshots(), 1)

    def test_own_data_directories_do_not_trigger_updates(self):
        self.file("a/data")
        self.baseline()
        self.reply(changed=[str(self.data), str(self.cache / "nested"), str(self.base / "logs")], cursor=190)
        with mock.patch.object(mp, "incremental_scan") as incremental:
            self.assertIsNone(mp.update_from_changes(self.con, self.cfg))
        incremental.assert_not_called()
        self.assertEqual(self.cursor(), "LOG-A:190")

    def test_reset_rebuilt_log_and_replay_errors_fall_back_to_a_full_scan(self):
        self.file("a/data")
        self.baseline()
        cases = [
            lambda: self.reply(reset=True),
            lambda: self.reply(uuid="LOG-B"),
            lambda: self.replies.append(OSError("mpwatch: 回放文件事件超时")),
            lambda: self.replies.append(subprocess.TimeoutExpired("mpwatch", 150)),
            lambda: self.replies.append(ValueError("bad header")),
        ]
        for index, prepare in enumerate(cases):
            with self.subTest(case=index):
                prepare()
                self.position = 300 + index
                with mock.patch.object(mp, "full_scan", wraps=mp.full_scan) as full:
                    self.assertIsNotNone(mp.update_from_changes(self.con, self.cfg))
                full.assert_called_once()
                self.assertEqual(self.cursor(), "LOG-A:%d" % (300 + index))

    def test_missing_position_or_changed_scope_requires_a_full_scan(self):
        self.file("a/data")
        self.baseline()
        with self.con:
            self.con.execute("DELETE FROM state WHERE k='event_cursor'")
        with mock.patch.object(mp, "full_scan", return_value=5) as full:
            self.assertEqual(mp.update_from_changes(self.con, self.cfg), 5)
            self.cfg["min_file_mb"] = 7
            mp.state_set(self.con, "event_cursor", "LOG-A:1")
            self.assertEqual(mp.update_from_changes(self.con, self.cfg), 5)
        self.assertEqual(full.call_count, 2)
        self.assertEqual(self.replies, [])

    def test_failed_update_keeps_the_position_and_calibrates_after_three_failures(self):
        target = self.file("a/data")
        self.baseline()
        for attempt in (1, 2):
            self.reply(changed=[os.path.dirname(target)], cursor=200 + attempt)
            with mock.patch.object(mp, "incremental_scan", side_effect=OSError("test failure")), \
                    mock.patch.object(mp, "full_scan") as full:
                self.assertIsNone(mp.update_from_changes(self.con, self.cfg))
            full.assert_not_called()
            self.assertEqual(self.cursor(), "LOG-A:100")
            self.assertEqual(mp.state_get(self.con, "incremental_failures"), str(attempt))
        self.reply(changed=[os.path.dirname(target)], cursor=203)
        with mock.patch.object(mp, "incremental_scan", side_effect=OSError("test failure")):
            self.assertIsNotNone(mp.update_from_changes(self.con, self.cfg))
        self.assertEqual(mp.state_get(self.con, "incremental_failures"), "0")
        self.assertEqual(self.snapshots(), 2)

    def test_crash_before_advancing_the_position_repeats_harmlessly(self):
        target = self.file("a/data")
        self.baseline()
        self.file("a/data", 131072)
        mp.incremental_scan(self.con, self.cfg, [os.path.dirname(target)])
        count = self.snapshots()
        # The position was not advanced: the same directories are reported again.
        self.reply(changed=[os.path.dirname(target)], cursor=260)
        self.assertIsNone(mp.update_from_changes(self.con, self.cfg))
        self.assertEqual(self.snapshots(), count)
        self.assert_matches_full_scan()

    def auto_run(self, **patches):
        with mock.patch.object(mp, "set_scan_priority"), mock.patch.object(mp, "check_alerts") as alerts, \
                mock.patch.object(mp, "build_report") as report, mock.patch.object(mp, "build_report_data") as data:
            mp.auto_run(self.con, self.cfg)
        report.assert_not_called()
        data.assert_not_called()
        return alerts

    def test_first_run_after_upgrade_builds_the_baseline_even_when_no_scan_is_due(self):
        self.file("a/data")
        self.baseline()
        with self.con:
            self.con.execute("DELETE FROM dir_index")
            self.con.execute("DELETE FROM state WHERE k='event_cursor'")
        self.auto_run()
        self.assertEqual(self.snapshots(), 2)
        self.assertIsNotNone(mp.load_dir_index(self.con))
        self.assertEqual(self.cursor(), "LOG-A:100")

    def test_hourly_run_updates_incrementally_between_full_scans(self):
        target = self.file("a/data")
        self.baseline()
        mp.state_set(self.con, "last_incremental", int(time.time()) - 3700)
        self.file("a/data", 131072)
        self.reply(changed=[os.path.dirname(target)], cursor=210)
        with mock.patch.object(mp, "full_scan", wraps=mp.full_scan) as full:
            alerts = self.auto_run()
        full.assert_not_called()
        self.assertEqual(self.con.execute("SELECT kind FROM snapshots ORDER BY id DESC LIMIT 1").fetchone()[0], "incremental")
        self.assertIsNotNone(alerts.call_args.args[3])       # growth is analysed only for a new snapshot
        self.assert_matches_full_scan()

    def test_hourly_run_does_nothing_when_no_update_is_due(self):
        self.file("a/data")
        self.baseline()
        calls = len(self.calls)
        alerts = self.auto_run()
        self.assertEqual(len(self.calls), calls)
        self.assertEqual(self.snapshots(), 1)
        self.assertIsNone(alerts.call_args.args[3])
        self.assertEqual(self.con.execute("SELECT count(*) FROM disk").fetchone()[0], 1)

    def test_disabled_incremental_updates_only_record_free_space(self):
        self.file("a/data")
        self.baseline()
        mp.state_set(self.con, "last_incremental", int(time.time()) - 86400)
        self.cfg["incremental_scan"] = False
        calls = len(self.calls)
        self.auto_run()
        self.assertEqual(len(self.calls), calls)
        self.assertEqual(self.snapshots(), 1)

    def test_due_or_requested_full_scan_takes_priority(self):
        self.file("a/data")
        self.baseline()
        mp.state_set(self.con, "last_full_scan", int(time.time()) - 13 * 3600)
        self.cfg["scan_interval_hours"] = 12
        self.auto_run()
        self.assertEqual([row[0] for row in self.con.execute("SELECT kind FROM snapshots ORDER BY id")], ["full", "full"])
        Path(mp.FORCE_PATH).touch()
        self.auto_run()
        self.assertFalse(os.path.exists(mp.FORCE_PATH))
        self.assertEqual(self.snapshots(), 3)

    def test_hourly_run_leaves_only_a_small_stamp_for_the_interface(self):
        self.file("a/data")
        self.baseline()
        self.auto_run()
        stamp = Path(mp.SCAN_STAMP_PATH)
        self.assertLess(stamp.stat().st_size, 200)
        self.assertAlmostEqual(json.loads(stamp.read_text())["updated"], time.time(), delta=30)
        self.assertEqual(sorted(p.name for p in self.cache.iterdir()), ["scan-stamp.json"])

    def test_legacy_watch_queue_is_removed_when_the_database_is_opened(self):
        with self.con:
            self.con.execute("CREATE TABLE watch_events (seq INTEGER PRIMARY KEY, path TEXT, flags INTEGER, event_id TEXT)")
            self.con.execute("INSERT INTO watch_events(path, flags, event_id) VALUES ('/x', 256, '5')")
            self.con.executemany("INSERT OR REPLACE INTO state(k, v) VALUES (?, ?)",
                                 [("watch_cursor", "5"), ("watch_report_pending", "1"), ("last_full_scan", "9")])
        other = mp.open_db()
        try:
            tables = {row[0] for row in other.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            self.assertNotIn("watch_events", tables)
            self.assertIn("dir_index", tables)
            self.assertIsNone(mp.state_get(other, "watch_cursor"))
            self.assertEqual(mp.state_get(other, "last_full_scan"), "9")
        finally:
            other.close()

    def test_legacy_watch_entry_point_unloads_its_own_agent(self):
        plist = self.base / "local.macpulse.watch.plist"
        plist.write_text("legacy")
        with mock.patch.object(mp, "WATCH_PLIST_PATH", str(plist)), mock.patch.object(mp.subprocess, "run") as run:
            self.assertEqual(mp.cmd_watch(mock.Mock()), 0)
        self.assertFalse(plist.exists())
        self.assertEqual(run.call_args.args[0][:2], ["launchctl", "bootout"])
        self.assertTrue(run.call_args.args[0][2].endswith(mp.WATCH_LABEL))


class WatcherOutputTests(unittest.TestCase):
    def test_header_and_nul_separated_paths_are_parsed(self):
        header = {"cursor": "42", "uuid": "U", "reset": False, "events": 3, "dirs": 2, "deep": 1}
        output = json.dumps(header).encode() + b"\n" + b"/a/one\0/a/t\xc3\xa9st two\0/deep/dir\0"
        result = subprocess.CompletedProcess([], 0, stdout=output, stderr=b"")
        with mock.patch.object(mp.subprocess, "run", return_value=result) as run:
            parsed, changed, deep = mp.run_watcher(["--since", "1", "--", "/a"])
        self.assertEqual(parsed["cursor"], "42")
        self.assertEqual(changed, ["/a/one", "/a/tést two"])
        self.assertEqual(deep, ["/deep/dir"])
        self.assertEqual(run.call_args.args[0][1:], ["--since", "1", "--", "/a"])

    def test_failure_exit_is_reported_with_the_component_message(self):
        result = subprocess.CompletedProcess([], 5, stdout=b"", stderr="mpwatch: 回放文件事件超时\n".encode())
        with mock.patch.object(mp.subprocess, "run", return_value=result):
            with self.assertRaisesRegex(OSError, "超时"):
                mp.run_watcher(["--since", "1", "--", "/a"])

    def test_event_cursor_is_none_when_the_component_is_unavailable_or_broken(self):
        with mock.patch.object(mp, "WATCHER_BIN", "/nonexistent/mpwatch"):
            self.assertIsNone(mp.event_cursor())
        with mock.patch.object(mp.os, "access", return_value=True), \
                mock.patch.object(mp, "run_watcher", side_effect=OSError("boom")):
            self.assertIsNone(mp.event_cursor())
        with mock.patch.object(mp.os, "access", return_value=True), \
                mock.patch.object(mp, "run_watcher", return_value=({"cursor": "77", "uuid": "U"}, [], [])):
            self.assertEqual(mp.event_cursor(), "U:77")


@unittest.skipUnless(shutil.which("swiftc"), "requires the Swift compiler")
class ReplayComponentTests(unittest.TestCase):
    """The real component against the real system event log, on a private temporary tree."""

    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="macpulse-replay-test-")
        cls.binary = os.path.join(cls.temp.name, "mpwatch")
        result = subprocess.run(["swiftc", "-O", "-swift-version", "5", str(PROJECT / "app" / "mpwatch.swift"), "-o", cls.binary],
                                capture_output=True, text=True)
        if result.returncode != 0:
            cls.temp.cleanup()
            raise unittest.SkipTest("cannot build mpwatch: " + result.stderr[-400:])

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def run_component(self, *arguments):
        with mock.patch.object(mp, "WATCHER_BIN", self.binary):
            return mp.run_watcher(list(arguments), timeout=120)

    def test_current_position_is_reported_without_scanning(self):
        header, changed, deep = self.run_component("--current")
        self.assertGreater(int(header["cursor"]), 0)
        self.assertTrue(header["uuid"])
        self.assertEqual((changed, deep), ([], []))

    def test_missing_or_future_position_asks_for_a_new_baseline(self):
        tree = os.path.realpath(self.temp.name)
        header, _, _ = self.run_component("--", tree)
        self.assertTrue(header["reset"])
        header, _, _ = self.run_component("--since", str(2 ** 62), "--", tree)
        self.assertTrue(header["reset"])

    def test_changes_made_after_a_position_are_replayed_as_their_directories(self):
        tree = Path(os.path.realpath(self.temp.name)) / "tree"
        (tree / "quiet").mkdir(parents=True)
        (tree / "busy").mkdir()
        (tree / "quiet" / "old").write_bytes(b"x")
        time.sleep(1.5)                                   # let the creation of the tree reach the log first
        start = self.run_component("--current")[0]["cursor"]
        (tree / "busy" / "new").write_bytes(b"y" * 5000)
        (tree / "busy" / "nested").mkdir()
        (tree / "busy" / "nested" / "inner").write_bytes(b"z")
        expected = {str(tree / "busy"), str(tree / "busy" / "nested")}
        deadline = time.monotonic() + 30
        while True:
            header, changed, deep = self.run_component("--since", start, "--", str(tree))
            reported = {os.path.realpath(p) for p in changed}
            if expected <= reported or time.monotonic() > deadline:
                break
            time.sleep(1)
        self.assertFalse(header["reset"])
        self.assertTrue(expected <= reported, (expected, reported))
        # The system may merge older events for the same item into a later record, so extra
        # directories can be reported; that only costs one more listing.
        self.assertTrue(all(mp.path_within(p, str(tree)) for p in reported), reported)
        self.assertEqual(deep, [])
        self.assertGreater(int(header["cursor"]), int(start))
        # Replaying from the returned position reports nothing new.
        _, later, _ = self.run_component("--since", header["cursor"], "--", str(tree))
        self.assertEqual([p for p in later if os.path.realpath(p) in expected], [])


if __name__ == "__main__":
    unittest.main()
