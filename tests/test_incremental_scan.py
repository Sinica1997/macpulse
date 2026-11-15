"""Incremental snapshots must agree with a fresh scan of the same small tree.

All data and SQLite databases live in temporary directories; system-volume
metadata calls are mocked.  The filesystem tests deliberately use the real du
backend so they exercise allocated-block accounting and snapshot merging.
"""
import copy
import importlib.util
import os
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest import mock


PROJECT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("macpulse_under_test", PROJECT / "macpulse.py")
mp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mp)


@unittest.skipUnless(os.path.exists("/usr/bin/du"), "requires the system du backend")
class IncrementalScanTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="macpulse-incremental-test-")
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.root = self.base / "tree"
        self.root.mkdir()
        self.data = self.base / "app-data"
        patcher = mock.patch.multiple(
            mp, APP_DIR=str(self.data), DB_PATH=str(self.data / "history.db"),
            CACHE_DIR=str(self.base / "cache"), LOG_DIR=str(self.base / "logs"),
            TEMP_DIR=str(self.base / "temporary"),
            CONFIG_PATH=str(self.data / "config.json"), REPORT_PATH=str(self.data / "report.html"),
            LOCK_PATH=str(self.data / "scan.lock"), LOG_PATH=str(self.data / "macpulse.log"),
            FORCE_PATH=str(self.data / "scan_now"),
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

    def expected(self):
        roots = mp.resolve_roots(self.cfg)
        found, _, _, _ = mp.parallel_scan(
            roots, {}, mp.mb2kb(self.cfg["min_dir_mb"]),
            mp.mb2kb(self.cfg["min_file_mb"]), workers=1,
        )
        return found

    def assert_matches_full_scan(self):
        self.assertEqual(self.latest(), self.expected())

    def apply(self, paths):
        return mp.incremental_scan(self.con, self.cfg, paths)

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

    def test_incremental_snapshot_refreshes_volume_accounting(self):
        self.file("changed/existing")
        self.baseline()
        self.file("changed/new", 65536)
        volumes = {"Data": 600_000_000, "System": 100_000_000}
        with mock.patch.object(mp, "apfs_volumes", return_value=volumes):
            sid = self.apply([str(self.root / "changed/new")])
        import json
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

    def test_duplicate_and_overlapping_events_do_not_double_count(self):
        target = self.file("a/nested/data")
        self.file("b/keep")
        self.baseline()
        self.file("a/nested/data", 131072)
        self.apply([target, target, str(self.root / "a"), str(self.root / "a" / "nested")])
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

    def test_no_change_does_not_append_a_duplicate_snapshot(self):
        target = self.file("a/data")
        sid = self.baseline()
        count = self.con.execute("SELECT count(*) FROM snapshots").fetchone()[0]
        self.assertIsNone(self.apply([target]))
        self.assertEqual(self.con.execute("SELECT count(*) FROM snapshots").fetchone()[0], count)
        self.assertEqual(self.con.execute("SELECT max(id) FROM snapshots").fetchone()[0], sid)

    def test_rescanned_permission_markers_replace_only_that_subtree(self):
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

    def mark_baseline_denied(self, path):
        """Model a full baseline where du could not read one whole subtree."""
        sid = self.con.execute("SELECT max(id) FROM snapshots").fetchone()[0]
        old = mp.load_sizes(self.con, sid)
        kb = old[path][0]
        with self.con:
            for p in old:
                if mp.path_within(p, path):
                    self.con.execute("DELETE FROM sizes WHERE snap=? AND pid=(SELECT id FROM paths WHERE path=?)",
                                     (sid, p))
                elif mp.path_within(path, p):
                    self.con.execute("UPDATE sizes SET kb=kb-? WHERE snap=? AND pid=(SELECT id FROM paths WHERE path=?)",
                                     (kb, sid, p))
            self.con.execute("UPDATE snapshots SET denied=? WHERE id=?", (mp.pack_denied([path]), sid))

    def missing_scan_unit(self, path, denied=True, partial=False):
        actual = mp.du_batch

        def scan(paths, *args):
            entries, totals, markers = actual(paths, *args)
            if path in paths:
                if not partial:
                    entries = [e for e in entries if not mp.path_within(e[0], path)]
                totals.pop(path, None)
                if denied:
                    markers.append(path)
            return entries, totals, markers

        return mock.patch.object(mp, "du_batch", side_effect=scan)

    def test_known_unreadable_unit_does_not_block_updates_and_recovers_after_authorization(self):
        blocked = str(self.root / "branch" / "blocked")
        hidden = self.file("branch/blocked/data", 65536)
        target = self.file("branch/readable/data")
        kept = self.file("unchanged/data")
        old_sid = self.baseline()
        self.mark_baseline_denied(blocked)
        baseline = self.latest()
        count = self.con.execute("SELECT count(*) FROM snapshots").fetchone()[0]
        for size in (131072, 262144):
            self.file("branch/readable/data", size)
            # A direct child event scans branch and both its readable and
            # protected units, then applies its delta to the outer root.
            self.journal(str(self.root / "branch" / "event"))
            with self.missing_scan_unit(blocked) as scanner:
                self.assertTrue(self.apply_journal())
                expected, _, _, _ = mp.parallel_scan([str(self.root / "branch")], baseline, 0, 0, 1,
                                                     require_totals=True, previous_denied=[blocked])
            self.assertTrue(any(blocked in call.args[0] for call in scanner.call_args_list))
            latest = self.latest()
            self.assertNotIn(blocked, latest)
            self.assertNotIn(hidden, latest)
            self.assertEqual(latest[kept], baseline[kept])
            branch = str(self.root / "branch")
            delta = expected[branch][0] - baseline[branch][0]
            self.assertEqual(latest[str(self.root)][0], baseline[str(self.root)][0] + delta)
            self.assertEqual(self.con.execute("SELECT count(*) FROM watch_events").fetchone()[0], 0)
            self.assertEqual(mp.parse_denied(self.con.execute(
                "SELECT denied FROM snapshots ORDER BY id DESC LIMIT 1").fetchone()[0]), [blocked])
        self.assertEqual(mp.load_sizes(self.con, old_sid), baseline)
        self.assertEqual(self.con.execute("SELECT count(*) FROM snapshots").fetchone()[0], count + 2)
        # No permanent exclusion: du is tried again and succeeds after access
        # returns, replacing the marker with the previously unknown contents.
        self.journal(str(self.root / "branch" / "event"))
        self.assertTrue(self.apply_journal())
        self.assertIn(hidden, self.latest())
        self.assertEqual(mp.parse_denied(self.con.execute(
            "SELECT denied FROM snapshots ORDER BY id DESC LIMIT 1").fetchone()[0]), [])
        self.assert_matches_full_scan()

    def test_new_or_previously_readable_denial_preserves_snapshot_and_events(self):
        blocked = str(self.root / "branch" / "blocked")
        self.file("branch/blocked/data", 65536)
        self.file("branch/readable/data")
        sid = self.baseline()
        old = self.latest()
        self.journal(str(self.root / "branch" / "event"))
        for stale_marker in (False, True):
            with self.subTest(stale_marker=stale_marker):
                if stale_marker:
                    # Even a stale denial marker is insufficient if old
                    # readable descendants remain (the unit row may be sparse).
                    with self.con:
                        self.con.execute("UPDATE snapshots SET denied=? WHERE id=?",
                                         (mp.pack_denied([blocked]), sid))
                        self.con.execute("DELETE FROM sizes WHERE snap=? AND pid=(SELECT id FROM paths WHERE path=?)",
                                         (sid, blocked))
                    old = self.latest()
                with self.missing_scan_unit(blocked):
                    with self.assertRaisesRegex(OSError, "部分扫描单元"):
                        self.apply_journal()
                self.assertEqual(self.latest(), old)
                self.assertEqual(self.con.execute("SELECT count(*) FROM snapshots").fetchone()[0], 1)
                self.assertEqual(self.con.execute("SELECT count(*) FROM watch_events").fetchone()[0], 1)

    def test_old_denial_does_not_hide_a_new_unclassified_scan_failure(self):
        blocked = str(self.root / "branch" / "blocked")
        self.file("branch/blocked/data")
        self.file("branch/readable/data")
        self.baseline()
        self.mark_baseline_denied(blocked)
        old = self.latest()
        self.journal(str(self.root / "branch" / "event"))
        for denied, partial in ((False, False), (True, True)):
            with self.subTest(denied=denied, partial=partial), \
                    self.missing_scan_unit(blocked, denied=denied, partial=partial):
                with self.assertRaisesRegex(OSError, "部分扫描单元"):
                    self.apply_journal()
        self.assertEqual(self.latest(), old)
        self.assertEqual(self.con.execute("SELECT count(*) FROM watch_events").fetchone()[0], 1)

    def test_outside_roots_and_similar_prefix_are_ignored(self):
        self.file("keep")
        self.baseline()
        outside = self.base / "tree-other"
        outside.mkdir()
        path = outside / "data"
        path.write_bytes(b"outside")
        count = self.con.execute("SELECT count(*) FROM snapshots").fetchone()[0]
        self.assertIsNone(self.apply([str(path)]))
        self.assertEqual(self.con.execute("SELECT count(*) FROM snapshots").fetchone()[0], count)
        self.assert_matches_full_scan()

    def journal(self, path=None, flags=0x100, cursor=100, **extra):
        payload = {"cursor": str(cursor), **extra}
        if path is not None:
            payload["events"] = [{"path": str(path), "flags": flags, "id": str(cursor)}]
        mp.journal_events(self.con, payload, mp.resolve_roots(self.cfg))

    def apply_journal(self):
        # Report rendering and notifications are outside snapshot/journal semantics.
        with mock.patch.object(mp, "analyze", return_value={}), \
                mock.patch.object(mp, "check_alerts"), \
                mock.patch.object(mp, "build_report"), mock.patch.object(mp, "log"):
            return mp.apply_watch_events(self.con, self.cfg)

    def test_journal_and_cursor_survive_reopening_database(self):
        target = self.file("changed/data")
        self.baseline()
        self.journal(target, cursor=123)
        other = mp.open_db()
        try:
            self.assertEqual(mp.state_get(other, "watch_cursor"), "123")
            self.assertEqual(other.execute("SELECT path,event_id FROM watch_events").fetchall(),
                             [(target, "123")])
        finally:
            other.close()

    def test_delayed_ready_does_not_regress_replayed_cursor(self):
        target = self.file("changed/data")
        self.journal(target, cursor=200)
        self.journal(cursor=100, ready=True)
        self.assertEqual(mp.state_get(self.con, "watch_cursor"), "200")

    def test_event_id_reset_replaces_obsolete_checkpoint(self):
        self.journal(cursor=200, ready=True)
        self.journal(cursor=100, ready=True, reset=True)
        self.assertEqual(mp.state_get(self.con, "watch_cursor"), "100")
        self.assertTrue(self.con.execute("SELECT flags FROM watch_events").fetchone()[0]
                        & mp.WATCH_RESET_FLAGS)

    def test_root_changed_zero_id_preserves_valid_checkpoint(self):
        self.journal(cursor=200, ready=True)
        self.journal(self.root, flags=0x20, cursor=0)
        self.assertEqual(mp.state_get(self.con, "watch_cursor"), "200")
        self.assertTrue(self.con.execute("SELECT flags FROM watch_events").fetchone()[0]
                        & mp.WATCH_RESET_FLAGS)

    def test_self_generated_events_do_not_write_database_again(self):
        self.journal(cursor=100, ready=True)
        owned = self.root / ".macpulse"
        with mock.patch.object(mp, "APP_DIR", str(owned)):
            self.journal(owned / "history.db-wal", cursor=101)
            self.journal(owned / "report.html", cursor=102)
        self.assertEqual(self.con.execute("SELECT count(*) FROM watch_events").fetchone()[0], 0)
        self.assertEqual(mp.state_get(self.con, "watch_cursor"), "100")

    def test_deleted_report_cache_rebuilds_without_another_scan(self):
        self.file("unchanged/data")
        self.baseline()
        mp.state_set(self.con, "watch_report_pending", 0)
        count = self.con.execute("SELECT count(*) FROM snapshots").fetchone()[0]
        with mock.patch.object(mp, "analyze", return_value={}), mock.patch.object(mp, "check_alerts"), \
                mock.patch.object(mp, "build_report") as report, mock.patch.object(mp, "log"), \
                mock.patch.object(mp, "full_scan") as full, mock.patch.object(mp, "incremental_scan") as incremental:
            self.assertFalse(mp.apply_watch_events(self.con, self.cfg))
        report.assert_called_once()
        full.assert_not_called()
        incremental.assert_not_called()
        self.assertEqual(self.con.execute("SELECT count(*) FROM snapshots").fetchone()[0], count)

    def test_report_regenerates_in_a_separate_cache_directory(self):
        self.file("unchanged/data")
        self.baseline()
        report = self.base / "Library/Caches/MacPulse/report.html"
        with mock.patch.object(mp, "REPORT_PATH", str(report)), \
                mock.patch.object(mp, "root_volume_name", return_value="Test Disk"), \
                mock.patch.object(mp, "open_deleted_files", return_value=[]):
            self.assertEqual(mp.build_report(self.con, self.cfg), str(report))
            first = report.read_text()
            self.assertIn("Test Disk", first)
            report.unlink()
            self.assertEqual(mp.build_report(self.con, self.cfg), str(report))
        self.assertTrue(report.exists())
        self.assertFalse((self.data / "report.html").exists())
        self.assertEqual([p.name for p in report.parent.iterdir()], ["report.html"])

    def test_report_allows_event_journaling_during_export(self):
        target = self.file("changed/data")
        self.baseline()
        mp.state_set(self.con, "watch_report_pending", 1)

        def concurrent_event():
            writer = mp.open_db()
            try:
                mp.journal_events(writer, {
                    "cursor": "421", "events": [{"path": target, "flags": 0x100, "id": "421"}],
                }, [str(self.root)])
            finally:
                writer.close()
            return "Test Disk"

        with mock.patch.object(mp, "root_volume_name", side_effect=concurrent_event), \
                mock.patch.object(mp, "open_deleted_files", return_value=[]):
            self.assertEqual(mp.build_report(self.con, self.cfg), mp.REPORT_PATH)
        self.assertEqual(mp.state_get(self.con, "watch_report_pending"), "0")
        self.assertEqual(mp.state_get(self.con, "watch_cursor"), "421")
        self.assertEqual(self.con.execute("SELECT path FROM watch_events").fetchall(), [(target,)])
        self.assertFalse(self.con.in_transaction)

    def test_history_done_does_not_create_a_database_feedback_event(self):
        self.journal(cursor=100, ready=True)
        self.journal(self.root, flags=0x10, cursor=123)
        self.assertEqual(self.con.execute("SELECT count(*) FROM watch_events").fetchone()[0], 0)
        self.assertEqual(mp.state_get(self.con, "watch_cursor"), "100")

    def test_new_events_during_scan_remain_after_acknowledgement(self):
        target = self.file("changed/data")
        self.baseline()
        self.file("changed/data", 65536)
        self.journal(target, cursor=100)
        actual_scan = mp.incremental_scan

        def scan_and_receive(*args):
            sid = actual_scan(*args)
            self.journal(target, cursor=101)
            return sid

        with mock.patch.object(mp, "incremental_scan", side_effect=scan_and_receive):
            self.assertTrue(self.apply_journal())
        self.assertEqual(self.con.execute("SELECT event_id FROM watch_events").fetchall(), [("101",)])
        self.assert_matches_full_scan()

    def test_failed_scan_retains_events_for_retry(self):
        target = self.file("changed/data")
        self.baseline()
        self.journal(target, cursor=100)
        with mock.patch.object(mp, "incremental_scan", side_effect=OSError("test failure")):
            with self.assertRaises(OSError):
                self.apply_journal()
        self.assertEqual(self.con.execute("SELECT event_id FROM watch_events").fetchall(), [("100",)])

    def test_watch_waits_an_hour_even_with_legacy_minute_configuration(self):
        self.file("unchanged/data")
        self.baseline()
        cfg = {**self.cfg, "incremental_interval_seconds": 60}
        connection = mp.open_db()
        process = mock.Mock()
        process.poll.return_value = None
        ready = mock.Mock()
        ready.is_set.return_value = True
        clock = [1000]
        ticks = iter([4599, 4600, 4601])
        calls = []

        def tick(_):
            clock[0] = next(ticks)

        with mock.patch.object(mp.os, "getppid", side_effect=[12345, 12345, 12345, 12345, 1]), \
                mock.patch.object(mp.os, "access", return_value=True), \
                mock.patch.object(mp, "set_scan_priority"), \
                mock.patch.object(mp, "open_db", return_value=connection), \
                mock.patch.object(mp, "load_config", return_value=cfg), \
                mock.patch.object(mp.subprocess, "Popen", return_value=process), \
                mock.patch.object(mp.threading, "Thread"), mock.patch.object(mp.threading, "Event", return_value=ready), \
                mock.patch.object(mp.time, "monotonic", side_effect=lambda: clock[0]), \
                mock.patch.object(mp.time, "sleep", side_effect=tick), \
                mock.patch.object(mp, "apply_watch_events", side_effect=lambda *_: calls.append(clock[0])):
            self.assertEqual(mp.cmd_watch(mock.Mock()), 0)
        self.assertEqual(calls, [4600])

    def test_watch_exits_and_releases_resources_when_its_launcher_disappears(self):
        self.journal(self.root / "pending", cursor=100)
        pending = self.con.execute("SELECT path,event_id FROM watch_events").fetchall()
        cfg = {**self.cfg, "incremental_scan": False}
        connection = mp.open_db()
        process = mock.Mock()
        process.poll.return_value = None
        collector = mock.Mock()
        with mock.patch.object(mp.os, "getppid", side_effect=[12345, 12345, 1]), \
                mock.patch.object(mp.os, "access", return_value=True), \
                mock.patch.object(mp, "set_scan_priority"), \
                mock.patch.object(mp, "open_db", return_value=connection), \
                mock.patch.object(mp, "load_config", return_value=cfg), \
                mock.patch.object(mp.subprocess, "Popen", return_value=process) as launch, \
                mock.patch.object(mp.threading, "Thread", return_value=collector), \
                mock.patch.object(mp.time, "sleep") as sleep:
            self.assertEqual(mp.cmd_watch(mock.Mock()), 0)
        launch.assert_called_once()
        collector.start.assert_called_once()
        sleep.assert_called_once_with(5)
        process.terminate.assert_called_once()
        process.wait.assert_called_once_with(timeout=10)
        collector.join.assert_called_once_with(timeout=10)
        with self.assertRaises(mp.sqlite3.ProgrammingError):
            connection.execute("SELECT 1")
        self.assertEqual(self.con.execute("SELECT path,event_id FROM watch_events").fetchall(), pending)
        with (self.data / "watch.lock").open("a") as lock:
            mp.fcntl.flock(lock, mp.fcntl.LOCK_EX | mp.fcntl.LOCK_NB)
            mp.fcntl.flock(lock, mp.fcntl.LOCK_UN)

    def test_log_gaps_and_hardlink_events_force_full_reconciliation(self):
        target = self.file("changed/data")
        self.baseline()
        for flags in (0x1, 0x4, 0x100000, 0x200000):
            with self.subTest(flags=flags):
                self.journal(target, flags=flags)
                with mock.patch.object(mp, "full_scan", wraps=mp.full_scan) as full:
                    self.assertTrue(self.apply_journal())
                    full.assert_called_once()
                self.assertEqual(self.con.execute("SELECT count(*) FROM watch_events").fetchone()[0], 0)

    def test_configuration_change_forces_baseline_without_pending_events(self):
        self.file("changed/data")
        self.baseline()
        self.cfg["min_file_mb"] = 1
        with mock.patch.object(mp, "full_scan", wraps=mp.full_scan) as full:
            self.assertTrue(self.apply_journal())
            full.assert_called_once()
        self.assert_matches_full_scan()

    def test_thinned_full_snapshot_does_not_override_manual_full_scan_setting(self):
        self.file("changed/data")
        self.baseline()
        # Daily thinning may retain an incremental snapshot and remove the
        # corresponding full snapshot, but the durable last-full time remains.
        with self.con:
            self.con.execute("UPDATE snapshots SET kind='incremental'")
        self.cfg["scan_interval_hours"] = 0
        with mock.patch.object(mp, "full_scan") as full, \
                mock.patch.object(mp, "set_scan_priority"), \
                mock.patch.object(mp, "analyze", return_value={}), \
                mock.patch.object(mp, "check_alerts"), \
                mock.patch.object(mp, "build_report"), mock.patch.object(mp, "log"):
            mp.auto_run(self.con, self.cfg)
            full.assert_not_called()

    def test_manual_scan_waits_for_full_snapshot_after_incremental_finishes(self):
        target = self.file("changed/data")
        original = self.baseline()
        polls = []

        def background_progress(seconds):
            self.assertEqual(seconds, 2)
            polls.append(seconds)
            if len(polls) == 1:
                # A watch scan already holding the lock commits first.  It
                # must not satisfy or erase the manual full-scan request.
                self.file("changed/data", 65536)
                self.assertIsNotNone(self.apply([target]))
                self.assertTrue(Path(mp.FORCE_PATH).exists())
            elif len(polls) == 2:
                self.assertTrue(Path(mp.FORCE_PATH).exists())
                self.assertGreater(self.baseline(), original)
            else:
                self.fail("manual scan did not observe the completed full snapshot")

        lock = mock.Mock()
        with mock.patch.object(mp.subprocess, "run", return_value=mock.Mock(returncode=0)) as launch, \
                mock.patch.object(mp.time, "sleep", side_effect=background_progress), \
                mock.patch.object(mp, "acquire_lock", return_value=lock) as acquire, \
                mock.patch.object(mp, "print_disk_line"), \
                mock.patch.object(mp, "print_scan_summary"), mock.patch("builtins.print"):
            self.assertTrue(mp.scan_via_agent(self.cfg))
        self.assertEqual(len(polls), 2)
        acquire.assert_called_once()
        launch.assert_called_once()
        self.assertEqual(launch.call_args.args[0][:2], ["launchctl", "kickstart"])
        self.assertFalse(Path(mp.FORCE_PATH).exists())
        self.assertEqual([row[0] for row in self.con.execute("SELECT kind FROM snapshots ORDER BY id")],
                         ["full", "incremental", "full"])

    def test_forced_auto_scan_waits_for_incremental_lock(self):
        self.file("changed/data")
        self.baseline()
        self.cfg["scan_interval_hours"] = 0
        Path(mp.FORCE_PATH).touch()
        lock = mock.Mock()
        args = mock.Mock(auto=True, here=False)
        with mock.patch.object(mp, "load_config", return_value=self.cfg), \
                mock.patch.object(mp, "acquire_lock", side_effect=[None, None, lock]) as acquire, \
                mock.patch.object(mp.time, "sleep") as sleep, \
                mock.patch.object(mp, "full_scan", wraps=mp.full_scan) as full, \
                mock.patch.object(mp, "set_scan_priority"), \
                mock.patch.object(mp, "analyze", return_value={}), \
                mock.patch.object(mp, "check_alerts"), \
                mock.patch.object(mp, "build_report"), mock.patch.object(mp, "log"):
            self.assertEqual(mp.cmd_scan(args), 0)
        self.assertEqual(acquire.call_count, 3)
        self.assertEqual(sleep.call_args_list, [mock.call(1), mock.call(1)])
        full.assert_called_once()
        self.assertFalse(Path(mp.FORCE_PATH).exists())
        self.assertEqual(self.con.execute("SELECT count(*) FROM snapshots WHERE kind='full'").fetchone()[0], 2)

    def test_full_request_arriving_during_report_is_processed(self):
        self.file("changed/data")
        self.baseline()
        self.cfg["scan_interval_hours"] = 0
        reports = []

        def report_and_request(*args):
            reports.append(True)
            if len(reports) == 1:
                Path(mp.FORCE_PATH).touch()

        with mock.patch.object(mp, "load_config", return_value=self.cfg), \
                mock.patch.object(mp, "acquire_lock", return_value=mock.Mock()), \
                mock.patch.object(mp, "full_scan", wraps=mp.full_scan) as full, \
                mock.patch.object(mp, "set_scan_priority"), \
                mock.patch.object(mp, "analyze", return_value={}), \
                mock.patch.object(mp, "check_alerts"), \
                mock.patch.object(mp, "build_report", side_effect=report_and_request), \
                mock.patch.object(mp, "log"):
            self.assertEqual(mp.cmd_scan(mock.Mock(auto=True, here=False)), 0)
        self.assertEqual(len(reports), 2)
        full.assert_called_once()
        self.assertFalse(Path(mp.FORCE_PATH).exists())

    def test_report_failure_retries_after_snapshot_already_committed(self):
        target = self.file("changed/data")
        self.baseline()
        mp.state_set(self.con, "watch_report_pending", 0)
        self.file("changed/data", 65536)
        self.journal(target, cursor=100)
        before = self.con.execute("SELECT count(*) FROM snapshots").fetchone()[0]
        with mock.patch.object(mp, "analyze", return_value={}), \
                mock.patch.object(mp, "check_alerts"), \
                mock.patch.object(mp, "build_report", side_effect=[OSError("report failure"), None]) as report, \
                mock.patch.object(mp, "log"):
            with self.assertRaisesRegex(OSError, "report failure"):
                mp.apply_watch_events(self.con, self.cfg)
            self.assertEqual(self.con.execute("SELECT count(*) FROM snapshots").fetchone()[0], before + 1)
            self.assertEqual(mp.state_get(self.con, "watch_report_pending"), "1")
            self.assertEqual(self.con.execute("SELECT count(*) FROM watch_events").fetchone()[0], 1)
            # Repeating the same event produces no new size snapshot, but
            # still retries the pending report before acknowledging it.
            self.assertFalse(mp.apply_watch_events(self.con, self.cfg))
        self.assertEqual(report.call_count, 2)
        self.assertEqual(self.con.execute("SELECT count(*) FROM snapshots").fetchone()[0], before + 1)
        self.assertEqual(self.con.execute("SELECT count(*) FROM watch_events").fetchone()[0], 0)
        self.assertEqual(mp.state_get(self.con, "watch_report_pending"), "0")

    def test_journal_overflow_becomes_reconciliation_marker(self):
        with self.con:
            self.con.executemany("INSERT INTO watch_events(path,flags,event_id) VALUES (?,?,?)",
                                 [(str(self.root), 0x100, "1")] * 20000)
        self.journal(self.root, cursor=999)
        rows = self.con.execute("SELECT path,flags,event_id FROM watch_events").fetchall()
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0][0], "")
        self.assertTrue(rows[0][1] & mp.WATCH_RESET_FLAGS)
        self.assertEqual(mp.state_get(self.con, "watch_cursor"), "999")

    def test_data_volume_firmlink_events_match_finder_paths(self):
        roots = ["/Users", "/Applications", "/private"]
        self.assertEqual(mp.event_path("/System/Volumes/Data/Users/example/data", roots),
                         "/Users/example/data")
        self.assertEqual(mp.event_path("/System/Volumes/Data/Applications/Test.app/a", roots),
                         "/Applications/Test.app/a")
        self.assertIsNone(mp.event_path("/Users-archive/example/data", roots))


if __name__ == "__main__":
    unittest.main()
