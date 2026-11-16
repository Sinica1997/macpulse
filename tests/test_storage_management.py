"""Exercise real cleanup against isolated files, live descriptors and SQLite WAL."""
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import shutil
import sqlite3
import tempfile
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("storage_manager_tests", ROOT / "macpulse_storage.py")
storage = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(storage)
SPEC = importlib.util.spec_from_file_location("storage_management_app", ROOT / "macpulse.py")
mp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mp)


class StorageManagementTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="macpulse-management-test-")
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name).resolve()
        self.home = self.base / "home"
        self.data = self.home / "Library/Application Support/MacPulse"
        self.cache = self.home / "Library/Caches/MacPulse"
        self.logs = self.home / "Library/Logs/MacPulse"
        self.project = self.base / "project"
        self.tmp = self.base / "tmp/MacPulse"
        self.app = self.home / "Applications/MacPulse.app"
        self.manager = storage.StorageManager(home=self.home, data=self.data, cache=self.cache, logs=self.logs,
                                              project=self.project, app=self.app, temporary=self.tmp)

    def write(self, path, text="fixture" * 2048):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def database(self):
        self.data.mkdir(parents=True, exist_ok=True)
        con = sqlite3.connect(self.data / "history.db")
        con.execute("PRAGMA journal_mode=WAL")
        con.executescript(mp.SCHEMA)
        for sid in (1, 2):
            con.execute("INSERT INTO snapshots(id, ts) VALUES (?,?)", (sid, sid))
            con.execute("INSERT INTO paths(id,path) VALUES (?,?)", (sid, '/root/' + str(sid)))
            con.execute("INSERT INTO sizes(snap,pid,kb) VALUES (?,?,?)", (sid, sid, 100))
            con.execute("INSERT INTO disk(ts,total,free) VALUES (?,1000,500)", (sid,))
        con.execute("INSERT INTO ai_cache(path, result) VALUES ('/root/2','{}')")
        # What incremental updates continue from: the event-log position and the directory index.
        con.execute("INSERT INTO state(k,v) VALUES ('event_cursor','LOG:123')")
        con.execute("INSERT INTO dir_index(kind, data) VALUES (0, ?)", (mp.pack_dir_index({'/root/2': 100}),))
        con.commit()
        self.addCleanup(con.close)
        return con

    def test_inventory_does_not_create_app_files_and_includes_full_scope(self):
        result = self.manager.inventory()
        self.assertTrue(result["ok"])
        self.assertFalse(self.home.exists())
        self.assertFalse(self.tmp.exists())
        ids = {row["id"] for row in result["items"]}
        self.assertNotIn("usage", ids)          # merged into the performance database
        self.assertTrue({"report", "logs", "temporary", "database", "ai-cache", "performance", "preferences",
                         "web-data", "agents", "application", "source", "other"}.issubset(ids))
        self.assertTrue({"legacy", "legacy-program", "keychain"}.isdisjoint(ids))

    def test_inventory_excludes_retired_installations(self):
        self.write(self.home / ".macpulse/history.db")
        self.write(self.home / ".diskwatch/history.db")
        self.write(self.home / "Applications/DiskWatch.app/Contents/MacOS/DiskWatch")
        self.write(self.home / "Library/WebKit/local.diskwatch.agent/cache")
        result = self.manager.inventory()
        self.assertEqual(result["bytes"], 0)
        self.assertFalse(any("旧版" in row["label"] or "DiskWatch" in str(row["paths"]) for row in result["items"]))

    def test_storage_get_endpoint_does_not_open_or_create_a_database(self):
        import argparse
        import contextlib
        import io
        with mock.patch.object(mp, "storage_manager", return_value=self.manager), \
                mock.patch.object(mp, "open_db", side_effect=AssertionError("must not create a database")), \
                contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(mp.cmd_app(argparse.Namespace(action="storage-get")), 0)
        self.assertTrue(json.loads(output.getvalue())["ok"])
        self.assertFalse(self.home.exists())

    def test_total_deduplicates_hard_links_and_does_not_follow_directory_links(self):
        report = self.write(self.cache / "report.html")
        self.data.mkdir(parents=True)
        os.link(report, self.data / "report.html")
        outside = self.write(self.base / "unrelated/large", "outside" * 100_000)
        (self.data / "unrelated-link").symlink_to(outside.parent, target_is_directory=True)
        result = self.manager.inventory()
        self.assertEqual(sum(item["accounted_bytes"] for item in result["items"]), result["bytes"])
        item = next(row for row in result["items"] if row["id"] == "report")
        self.assertEqual(item["bytes"], report.stat().st_blocks * 512)
        other = next(row for row in result["items"] if row["id"] == "other")
        self.assertLess(other["bytes"], outside.stat().st_blocks * 512)

    def test_report_cleanup_keeps_settings_database_and_unrecognized_files(self):
        self.database()
        self.write(self.cache / "report.html")
        self.write(self.cache / "report-data.json", '{"nodes": []}')
        stamp = self.write(self.cache / "scan-stamp.json", '{"updated": 1}')
        config = self.write(self.data / "config.json", '{"roots": ["/test"]}')
        unknown = self.write(self.cache / "user-created-file")
        result = self.manager.clear("report", confirmed=True)
        self.assertTrue(result["ok"])
        self.assertFalse((self.cache / "report.html").exists())
        self.assertFalse((self.cache / "report-data.json").exists())     # rebuilt when the window opens
        self.assertTrue(stamp.exists())
        self.assertTrue((self.data / "history.db").exists())
        self.assertEqual(json.loads(config.read_text())["roots"], ["/test"])
        self.assertTrue(unknown.exists())
        other = next(row for row in self.manager.inventory()["items"] if row["id"] == "other")
        self.assertNotIn(str(stamp), other["paths"])

    def test_leftover_web_interface_data_is_cleared_by_the_backend(self):
        library = self.home / "Library"
        cache = self.write(library / "WebKit" / "local.macpulse.agent" / "WebsiteData" / "data.db")
        network = self.write(library / "Caches" / "local.macpulse.agent" / "Cache.db")
        cookies = self.write(library / "HTTPStorages" / "local.macpulse.agent.binarycookies")
        neighbour = self.write(library / "WebKit" / "com.example.other" / "data.db")
        item = next(row for row in self.manager.inventory()["items"] if row["id"] == "web-data")
        self.assertTrue(item["can_clear"])
        self.assertNotIn("native", item)        # no WebKit in the app any more: plain files, removed here
        result = self.manager.clear("web-data", confirmed=True)
        self.assertTrue(result["ok"])
        for path in (cache, network, cookies):
            self.assertFalse(path.exists(), path)
        self.assertTrue(neighbour.exists())
        self.assertFalse(next(row for row in result["inventory"]["items"] if row["id"] == "web-data")["can_clear"])

    def test_app_cleaner_engine_is_a_recognised_cache_that_respects_its_build_lock(self):
        engine = self.cache / "pearcleaner-engine"
        module = self.write(engine / "module-cache/Foundation.pcm")
        binary = self.write(engine / "pearcleaner-scan")
        lock = engine / "build.lock"
        lock.touch()
        items = {row["id"]: row for row in self.manager.inventory()["items"]}
        self.assertEqual(items["app-engine"]["group"], "cache")
        self.assertTrue(items["app-engine"]["can_clear"])
        self.assertGreater(items["app-engine"]["bytes"], 0)
        self.assertNotIn(str(engine), items["other"]["paths"])       # no longer an unrecognised folder
        with open(lock, "a+") as holder:                              # a build is running
            fcntl.flock(holder, fcntl.LOCK_EX)
            with self.assertRaisesRegex(RuntimeError, "扫描程序"):
                self.manager.clear("app-engine", confirmed=True)
        self.assertTrue(module.exists())
        result = self.manager.clear("app-engine", confirmed=True)
        self.assertTrue(result["ok"])
        self.assertFalse(module.exists())
        self.assertFalse(binary.exists())
        self.assertTrue(lock.exists())                                # kept so later builds stay mutually exclusive
        cleared = next(row for row in result["inventory"]["items"] if row["id"] == "app-engine")
        self.assertFalse(cleared["can_clear"])
        # "Clear all caches" includes it.
        self.write(engine / "module-cache/Foundation.pcm")
        self.manager.clear("all-cache", confirmed=True)
        self.assertFalse((engine / "module-cache").exists())

    def test_build_cache_cleanup_keeps_development_copies(self):
        module = self.write(self.project / ".build/module-cache/x.pcm")
        engine = self.write(self.project / ".build/pearcleaner-engine/engine")
        running = self.write(self.project / ".build/dev/MacPulseDev.app/Contents/MacOS/MacPulseDev")
        data = self.write(self.project / ".build/dev-storage/data/history.db")
        self.manager.clear("build", confirmed=True)
        self.assertFalse(module.exists())
        self.assertFalse(engine.exists())
        self.assertTrue(running.exists())
        self.assertTrue(data.exists())
        # Without development copies the whole folder goes, as before.
        shutil.rmtree(self.project / ".build")
        self.write(self.project / ".build/module-cache/x.pcm")
        self.manager.clear("build", confirmed=True)
        self.assertFalse((self.project / ".build").exists())

    def test_unconfirmed_and_unknown_categories_never_delete(self):
        report = self.write(self.cache / "report.html")
        for category in ("../../unrelated", "settings", "application", "keychain", "legacy"):
            with self.assertRaises(ValueError):
                self.manager.clear(category, confirmed=True)
        with self.assertRaises(ValueError):
            self.manager.clear("report")
        self.assertTrue(report.exists())

    def test_symlinked_root_and_leaf_cannot_delete_unrelated_data(self):
        outside = self.write(self.base / "unrelated/report.html")
        self.cache.parent.mkdir(parents=True)
        self.cache.symlink_to(outside.parent, target_is_directory=True)
        with self.assertRaises(ValueError):
            self.manager.clear("report", confirmed=True)
        self.assertTrue(outside.exists())
        self.cache.unlink()
        self.cache.mkdir()
        (self.cache / "report.html").symlink_to(outside)
        with self.assertRaises(ValueError):
            self.manager.clear("report", confirmed=True)
        self.assertTrue(outside.exists())

    def test_logs_are_truncated_without_replacing_live_descriptor(self):
        log = self.write(self.logs / "macpulse.log")
        with log.open("ab", buffering=0) as live:
            inode = log.stat().st_ino
            self.manager.clear("logs", confirmed=True)
            self.assertEqual(log.stat().st_ino, inode)
            self.assertEqual(log.stat().st_size, 0)
            live.write(b"new log\n")
        self.assertEqual(log.read_text(), "new log\n")

    def test_hard_linked_log_is_not_modified(self):
        log = self.write(self.logs / "macpulse.log", "must survive")
        os.link(log, self.base / "unrelated.log")
        with self.assertRaises(ValueError):
            self.manager.clear("logs", confirmed=True)
        self.assertEqual(log.read_text(), "must survive")

    def test_history_clear_preserves_latest_ai_and_incremental_baseline(self):
        con = self.database()
        self.write(self.cache / "report.html")
        result = self.manager.clear("database", confirmed=True)
        self.assertTrue(result["ok"])
        self.assertEqual(con.execute("SELECT id FROM snapshots").fetchall(), [(2,)])
        self.assertEqual(con.execute("SELECT snap,pid FROM sizes").fetchall(), [(2, 2)])
        self.assertEqual(con.execute("SELECT id FROM paths").fetchall(), [(2,)])
        self.assertEqual(con.execute("SELECT ts FROM disk").fetchall(), [(2,)])
        self.assertEqual(con.execute("SELECT count(*) FROM ai_cache").fetchone()[0], 1)
        # The latest scan stays, so the next update can still continue from it.
        self.assertEqual(mp.load_dir_index(con)[0], {'/root/2': 100})
        self.assertEqual(con.execute("SELECT v FROM state WHERE k='event_cursor'").fetchone()[0], "LOG:123")
        self.assertFalse((self.cache / "report.html").exists())
        self.assertEqual(con.execute("PRAGMA integrity_check").fetchone()[0], "ok")

    def test_ai_clear_keeps_scan_history(self):
        con = self.database()
        self.manager.clear("ai-cache", confirmed=True)
        self.assertEqual(con.execute("SELECT count(*) FROM ai_cache").fetchone()[0], 0)
        self.assertEqual(con.execute("SELECT count(*) FROM snapshots").fetchone()[0], 2)

    def test_linked_wal_is_rejected_before_database_mutation(self):
        con = self.database()
        os.link(self.data / "history.db-wal", self.base / "unrelated-wal")
        with self.assertRaisesRegex(ValueError, "辅助文件"):
            self.manager.clear("ai-cache", confirmed=True)
        self.assertEqual(con.execute("SELECT count(*) FROM ai_cache").fetchone()[0], 1)

    def test_active_scan_rejects_cleanup_before_mutation(self):
        report = self.write(self.cache / "report.html")
        self.data.mkdir(parents=True)
        with (self.data / "scan.lock").open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaisesRegex(RuntimeError, "正在扫描"):
                self.manager.clear("report", confirmed=True)
        self.assertTrue(report.exists())

    def test_temporary_cleanup_preserves_fresh_and_live_files(self):
        old = time.time() - 2 * 86400
        stale = self.write(self.cache / "report-stale.tmp")
        fresh = self.write(self.cache / "report-current.tmp")
        unknown = self.write(self.cache / "user.tmp")
        os.utime(stale, (old, old))
        os.utime(unknown, (old, old))
        dead = self.tmp / "build-dead"
        live = self.tmp / "build-live"
        self.write(dead / ".macpulse-owner.json", '{"pid": 99999}')
        self.write(live / ".macpulse-owner.json", json.dumps({"pid": os.getpid()}))
        os.utime(dead, (old, old))
        os.utime(live, (old, old))
        def kill(pid, signal):
            if pid == 99999:
                raise ProcessLookupError()
        with mock.patch.object(storage.os, "kill", side_effect=kill):
            self.manager.clear("temporary", confirmed=True)
        self.assertFalse(stale.exists())
        self.assertFalse(dead.exists())
        self.assertTrue(live.exists())
        self.assertTrue(fresh.exists())
        self.assertTrue(unknown.exists())

    def test_build_cache_cleanup_does_not_follow_internal_links(self):
        outside = self.write(self.base / "unrelated/kept")
        self.write(self.project / ".build/cache")
        (self.project / ".build/link").symlink_to(outside.parent, target_is_directory=True)
        self.manager.clear("build", confirmed=True)
        self.assertFalse((self.project / ".build").exists())
        self.assertTrue(outside.exists())

    def test_only_verified_crash_reports_are_managed(self):
        reports = self.home / "Library/Logs/DiagnosticReports"
        ours = self.write(reports / "MacPulse-2026.ips", json.dumps({"procPath": str(self.app / "Contents/MacOS/MacPulse")}))
        other = self.write(reports / "MacPulse-other.ips", '{"procPath": "/Applications/Unrelated.app/exe"}')
        self.manager.clear("crashes", confirmed=True)
        self.assertFalse(ours.exists())
        self.assertTrue(other.exists())

    def performance_database(self, timestamps):
        """The app's tables, plus the pre-migration tables an old install may still have."""
        con = sqlite3.connect(self.data / "performance.db")
        con.executescript("""
            CREATE TABLE perf_10s(bucket INTEGER PRIMARY KEY, flags INTEGER NOT NULL DEFAULT 0, data BLOB NOT NULL);
            CREATE TABLE perf_1m(bucket INTEGER PRIMARY KEY, flags INTEGER NOT NULL DEFAULT 0, data BLOB NOT NULL);
            CREATE TABLE app_1m(minute INTEGER PRIMARY KEY, data BLOB NOT NULL);
            CREATE TABLE app_names(id INTEGER PRIMARY KEY, key TEXT UNIQUE NOT NULL, name TEXT NOT NULL, path TEXT, seen INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE samples(bucket INTEGER PRIMARY KEY, first REAL, last REAL);
            CREATE TABLE application_samples(app_key TEXT, bucket INTEGER, first REAL, last REAL);
            CREATE TABLE events(id INTEGER PRIMARY KEY, ts REAL);
            CREATE TABLE alert_state(key TEXT PRIMARY KEY, last_event REAL);
            INSERT INTO app_names(key, name) VALUES ('/app', 'App');
        """)
        for i, stamp in enumerate(timestamps):
            con.execute("INSERT INTO perf_10s(bucket, data) VALUES (?, x'01')", (int(stamp),))
            con.execute("INSERT INTO perf_1m(bucket, data) VALUES (?, x'01')", (int(stamp),))
            con.execute("INSERT INTO app_1m(minute, data) VALUES (?, x'01')", (int(stamp),))
            con.execute("INSERT INTO samples VALUES (?,?,?)", (i, stamp, stamp))
            con.execute("INSERT INTO application_samples VALUES ('/app',?,?,?)", (i, stamp, stamp))
            con.execute("INSERT INTO events VALUES (?,?)", (i, stamp))
        con.execute("INSERT INTO alert_state VALUES ('app_cpu:/app',?)", (timestamps[-1],))
        con.commit()
        self.addCleanup(con.close)
        return con

    PERFORMANCE_TABLES = ("perf_10s", "perf_1m", "app_1m", "samples", "application_samples", "events")

    def test_all_cache_preserves_every_history_and_unknown_file(self):
        con = self.database()
        perf = self.performance_database([time.time()])
        usage = self.write(self.data / "resource-history.json", '[{"t":123,"mem":40}]')
        self.write(self.cache / "report.html")
        self.write(self.logs / "macpulse.log")
        self.write(self.project / ".build/cache")
        self.write(self.project / "__pycache__/cached.pyc")
        self.write(self.cache / "build/agent-build.json", '{"schema":1}')
        unknown = self.write(self.cache / "user-file")
        result = self.manager.clear("all-cache", confirmed=True)
        self.assertTrue(result["ok"])
        self.assertFalse((self.cache / "report.html").exists())
        self.assertFalse((self.project / ".build").exists())
        self.assertFalse((self.cache / "build/agent-build.json").exists())
        self.assertEqual((self.logs / "macpulse.log").stat().st_size, 0)
        self.assertTrue(unknown.exists())
        self.assertEqual(usage.read_text(), '[{"t":123,"mem":40}]')
        self.assertEqual(con.execute("SELECT count(*) FROM snapshots").fetchone()[0], 2)
        self.assertEqual(con.execute("SELECT count(*) FROM ai_cache").fetchone()[0], 1)
        for table in self.PERFORMANCE_TABLES:
            self.assertEqual(perf.execute("SELECT count(*) FROM " + table).fetchone()[0], 1, table)

    def test_all_history_erases_all_sources_but_preserves_settings(self):
        con = self.database()
        perf = self.performance_database([time.time() - 300, time.time()])
        con.execute("INSERT INTO state VALUES ('last_full_scan','123')")
        con.execute("INSERT INTO state VALUES ('alert_grow:/root','123')")
        con.commit()
        self.write(self.data / "resource-history.json", '[{"t":123,"mem":40}]')
        self.write(self.cache / "report.html")
        settings = self.write(self.data / "config.json", '{"keep":true}')
        self.manager.clear("all-history", confirmed=True)
        for table in ("snapshots", "sizes", "paths", "disk", "ai_cache", "ai_usage_log"):
            self.assertEqual(con.execute("SELECT count(*) FROM " + table).fetchone()[0], 0, table)
        for table in self.PERFORMANCE_TABLES + ("alert_state",):
            self.assertEqual(perf.execute("SELECT count(*) FROM " + table).fetchone()[0], 0, table)
        # The running app caches the numbering of application names; it prunes that table itself.
        self.assertEqual(perf.execute("SELECT count(*) FROM app_names").fetchone()[0], 1)
        # Without any scan left there is nothing to continue from: the next run starts with a full scan.
        self.assertEqual(con.execute("SELECT count(*) FROM dir_index").fetchone()[0], 0)
        self.assertIsNone(con.execute("SELECT v FROM state WHERE k='event_cursor'").fetchone())
        self.assertIsNone(con.execute("SELECT v FROM state WHERE k='last_full_scan'").fetchone())
        self.assertFalse((self.data / "resource-history.json").exists())
        self.assertFalse((self.cache / "report.html").exists())
        self.assertEqual(json.loads(settings.read_text()), {"keep": True})

    def test_all_history_reports_a_locked_performance_database_without_hiding_the_rest(self):
        con = self.database()
        perf = self.performance_database([time.time()])
        perf.execute("BEGIN EXCLUSIVE")          # the app is in the middle of a write
        try:
            original = sqlite3.connect      # keep the wait for the lock short
            with mock.patch.object(storage.sqlite3, "connect", side_effect=lambda *a, **k: original(*a, **{**k, "timeout": 0.05})):
                result = self.manager.clear("all-history", confirmed=True)
        finally:
            perf.rollback()
        self.assertTrue(result["ok"])
        self.assertIn("性能历史未能清除", result["message"])
        self.assertEqual(con.execute("SELECT count(*) FROM snapshots").fetchone()[0], 0)
        self.assertEqual(perf.execute("SELECT count(*) FROM perf_1m").fetchone()[0], 1)

    def test_all_history_can_retain_recent_days_across_databases(self):
        now = time.time()
        old, recent = now - 4 * 86400, now - 3600
        con = self.database()
        con.execute("UPDATE snapshots SET ts=CASE id WHEN 1 THEN ? ELSE ? END", (old, recent))
        con.execute("DELETE FROM disk")
        con.executemany("INSERT INTO disk(ts,total,free) VALUES (?,1,1)", [(int(old),), (int(recent),)])
        con.execute("UPDATE ai_cache SET ts=?", (recent,))
        con.execute("INSERT INTO ai_cache(path,ts,result) VALUES ('/old',?,'{}')", (old,))
        con.commit()
        perf = self.performance_database([old, recent])
        usage = self.write(self.data / "resource-history.json", json.dumps([{"t":old,"mem":1},{"t":recent,"mem":2}]))
        self.manager.clear("all-history", confirmed=True, keep_days=2)
        self.assertEqual(con.execute("SELECT id FROM snapshots").fetchall(), [(2,)])
        self.assertEqual(con.execute("SELECT snap FROM sizes").fetchall(), [(2,)])
        self.assertEqual(con.execute("SELECT path FROM ai_cache").fetchall(), [('/root/2',)])
        for table in self.PERFORMANCE_TABLES:
            self.assertEqual(perf.execute("SELECT count(*) FROM " + table).fetchone()[0], 1, table)
        # The latest scan survives, and with it the baseline for incremental updates.
        self.assertEqual(con.execute("SELECT count(*) FROM dir_index").fetchone()[0], 1)
        self.assertEqual(con.execute("SELECT v FROM state WHERE k='event_cursor'").fetchone()[0], "LOG:123")
        self.assertEqual(json.loads(usage.read_text()), [{"t":recent,"mem":2}])

    def test_bulk_clear_requires_confirmation_and_valid_integer_retention(self):
        con = self.database()
        for category in ("all-cache", "all-history"):
            with self.assertRaisesRegex(ValueError, "确认"):
                self.manager.clear(category)
        for days in (-1, 366, True, 1.5, "7", None):
            with self.assertRaisesRegex(ValueError, "保留天数"):
                self.manager.clear("all-history", confirmed=True, keep_days=days)
        self.assertEqual(con.execute("SELECT count(*) FROM snapshots").fetchone()[0], 2)

    def test_bulk_cache_does_not_mutate_files_during_an_active_update(self):
        report = self.write(self.cache / "report.html")
        manifest = self.write(self.cache / "build/agent-build.json", '{"schema":1}')
        compiled = self.write(self.project / ".build/cache")
        with (self.cache / "build/agent-build.lock").open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaisesRegex(RuntimeError, "正在构建"):
                self.manager.clear("all-cache", confirmed=True)
        self.assertTrue(report.exists())
        self.assertTrue(manifest.exists())
        self.assertTrue(compiled.exists())


if __name__ == "__main__":
    unittest.main()
