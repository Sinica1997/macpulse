"""Storage migration uses only isolated fixtures; launchd, App and Keychain are mocked."""
import argparse
import contextlib
import fcntl
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

SPEC = importlib.util.spec_from_file_location("macpulse_storage_tests", Path(__file__).resolve().parents[1] / "macpulse.py")
mp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mp)


class StorageTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix="macpulse-storage-test-")
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        data, cache, logs = mp.storage_paths(str(self.root), {})
        self.data, self.cache, self.logs = map(Path, (data, cache, logs))
        self.legacy = self.root / ".macpulse"
        self.plist = self.root / "Library/LaunchAgents/local.macpulse.plist"
        self.watch_plist = self.plist.with_name("local.macpulse.watch.plist")
        self.link = self.root / "usr/local/bin/macpulse"
        self.script = self.root / "project/macpulse.py"
        patcher = mock.patch.multiple(mp, HOME=str(self.root), APP_DIR=data, CACHE_DIR=cache, LOG_DIR=logs,
            TEMP_DIR=str(self.root / "tmp/MacPulse"),
            LEGACY_APP_DIR=str(self.legacy), OLD_APP_DIR=str(self.root / ".diskwatch"),
            CONFIG_PATH=str(self.data / "config.json"), DB_PATH=str(self.data / "history.db"),
            REPORT_PATH=str(self.cache / "report.html"), LOG_PATH=str(self.logs / "macpulse.log"),
            LOCK_PATH=str(self.data / "scan.lock"), APP_PATHS_FILE=str(self.data / "app.json"),
            PLIST_PATH=str(self.plist), WATCH_PLIST_PATH=str(self.watch_plist),
            LINK_PATH=str(self.link), SCRIPT_PATH=str(self.script))
        patcher.start()
        self.addCleanup(patcher.stop)
        patcher = mock.patch.dict(os.environ, {}, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)

    def legacy_files(self):
        self.legacy.mkdir()
        for name, text in (("config.json", '{"scan_workers": 2}'), ("resource-history.json", "[]"),
                           ("ai.json", '{"endpoints": []}'), ("hints.json", "[]"),
                           ("report.html", "old report"), ("macpulse.log", "old log")):
            (self.legacy / name).write_text(text)

    def test_defaults_and_explicit_custom_root(self):
        self.assertEqual(mp.storage_paths("/Users/example", {}), (
            "/Users/example/Library/Application Support/MacPulse", "/Users/example/Library/Caches/MacPulse",
            "/Users/example/Library/Logs/MacPulse"))
        self.assertEqual(mp.storage_paths("/Users/example", {"MACPULSE_DIR": "/portable"}),
                         ("/portable", "/portable/Caches", "/portable/Logs"))
        self.assertEqual(mp.storage_paths("/Users/example", {"MACPULSE_DIR": "/portable", "MACPULSE_CACHE_DIR": "/cache"})[1], "/cache")

    def test_migration_preserves_committed_wal_and_all_settings(self):
        self.legacy_files()
        # Simulate an interrupted process: committed history is still in WAL, not the main DB.
        writer = "import sqlite3,os,sys; c=sqlite3.connect(sys.argv[1]); c.execute('PRAGMA journal_mode=WAL'); c.execute('CREATE TABLE kept(value)'); c.execute('INSERT INTO kept VALUES (42)'); c.commit(); os._exit(0)"
        subprocess.run([sys.executable, "-c", writer, str(self.legacy / "history.db")], check=True)
        self.assertTrue((self.legacy / "history.db-wal").exists())
        with mock.patch.object(mp.subprocess, "run", return_value=subprocess.CompletedProcess([], 1)):
            self.assertTrue(mp.migrate_storage())
            mp.relocate_derived_files()
            self.assertEqual(mp.migrate_storage(), [])
        self.assertFalse(self.legacy.exists())
        for name in ("config.json", "ai.json", "hints.json", "resource-history.json"):
            self.assertTrue((self.data / name).exists())
        with sqlite3.connect(self.data / "history.db") as con:
            self.assertEqual(con.execute("SELECT value FROM kept").fetchone(), (42,))
        self.assertEqual((self.cache / "report.html").read_text(), "old report")
        self.assertEqual((self.logs / "macpulse.log").read_text(), "old log")
        self.assertFalse((self.data / "report.html").exists())

    def test_conflicting_data_is_never_overwritten(self):
        self.legacy_files()
        self.data.mkdir(parents=True)
        (self.data / "history.db").write_text("keep newer database")
        with self.assertRaisesRegex(RuntimeError, "同时存在"):
            mp.migrate_storage()
        self.assertTrue(self.legacy.exists())
        self.assertEqual((self.data / "history.db").read_text(), "keep newer database")

    def test_running_app_prevents_migration(self):
        self.legacy_files()
        with mock.patch.object(mp.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)), \
                self.assertRaisesRegex(RuntimeError, "退出 MacPulse"):
            mp.migrate_storage()
        self.assertFalse(self.data.exists())

    def test_busy_scan_restores_stopped_launch_agents(self):
        self.legacy_files()
        self.plist.parent.mkdir(parents=True)
        self.plist.touch()
        self.watch_plist.touch()
        def run(command, **kwargs):
            return subprocess.CompletedProcess(command, 1 if command[0] == "pgrep" else 0)
        with (self.legacy / "scan.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with mock.patch.object(mp.subprocess, "run", side_effect=run) as calls, \
                    self.assertRaisesRegex(RuntimeError, "仍在使用"):
                mp.migrate_storage()
        restored = [c.args[0][-1] for c in calls.call_args_list if c.args[0][:2] == ["launchctl", "bootstrap"]]
        self.assertEqual(set(restored), {str(self.plist), str(self.watch_plist)})
        self.assertTrue(self.legacy.exists())
        self.assertFalse(self.data.exists())

    def test_symlink_is_not_moved(self):
        target = self.root / "user-owned"
        target.mkdir()
        self.legacy.symlink_to(target, target_is_directory=True)
        with self.assertRaisesRegex(RuntimeError, "普通目录"):
            mp.migrate_storage()
        self.assertTrue(target.exists())

    def test_derived_file_conflict_keeps_both(self):
        self.data.mkdir(parents=True)
        self.cache.mkdir(parents=True)
        (self.data / "report.html").write_text("older")
        (self.cache / "report.html").write_text("newer")
        with contextlib.redirect_stdout(io.StringIO()):
            mp.relocate_derived_files()
        self.assertEqual((self.data / "report.html").read_text(), "older")
        self.assertEqual((self.cache / "report.html").read_text(), "newer")

    def test_storage_inspection_does_not_create_directories(self):
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(mp.cmd_storage(None), 0)
        self.assertIn(str(self.data), output.getvalue())
        self.assertFalse(self.data.exists())
        self.assertFalse(self.cache.exists())
        self.assertFalse(self.logs.exists())

    def test_cli_does_not_create_an_empty_database_before_migration(self):
        self.legacy_files()
        with mock.patch.object(sys, "argv", ["macpulse", "status"]), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(mp.main(), 1)
        self.assertFalse(self.data.exists())

    def install(self, link_cli):
        self.link.parent.mkdir(parents=True, exist_ok=True)
        self.script.parent.mkdir(parents=True, exist_ok=True)
        self.script.touch()
        args = argparse.Namespace(hours=None, python="/usr/bin/python3", link_cli=link_cli)
        with mock.patch.object(mp, "migrate_old_install", return_value=[]), \
                mock.patch.object(mp, "build_monitor"), mock.patch.object(mp, "build_watcher", return_value=None), \
                mock.patch.object(mp, "build_agent_app", return_value=mp.AGENT_EXE), \
                mock.patch.object(mp, "agent_loaded", return_value=False), \
                mock.patch.object(mp.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(mp.cmd_install(args), 0)

    def test_install_is_user_scoped_and_cli_link_is_opt_in(self):
        self.install(False)
        self.assertFalse(self.link.exists())
        with self.plist.open("rb") as f:
            job = plistlib.load(f)
        self.assertEqual(job["StandardOutPath"], str(self.logs / "macpulse.log"))
        env = job["EnvironmentVariables"]
        self.assertEqual(mp.storage_paths(str(self.root), env), tuple(map(str, (self.data, self.cache, self.logs))))
        self.assertEqual(json.loads((self.data / "app.json").read_text())["script"], str(self.script))
        self.install(True)
        self.assertTrue(self.link.is_symlink())

    def test_install_removes_the_legacy_always_on_watch_agent(self):
        watch = Path(mp.WATCH_PLIST_PATH)
        watch.parent.mkdir(parents=True, exist_ok=True)
        watch.write_text("legacy keep-alive watcher")
        calls = []

        def run(arguments, **kwargs):
            calls.append(list(arguments))
            return subprocess.CompletedProcess(arguments, 0)

        self.link.parent.mkdir(parents=True, exist_ok=True)
        self.script.parent.mkdir(parents=True, exist_ok=True)
        self.script.touch()
        args = argparse.Namespace(hours=None, python="/usr/bin/python3", link_cli=False)
        with mock.patch.object(mp, "migrate_old_install", return_value=[]), \
                mock.patch.object(mp, "build_monitor"), mock.patch.object(mp, "build_watcher", return_value=mp.WATCHER_BIN), \
                mock.patch.object(mp, "build_agent_app", return_value=mp.AGENT_EXE), \
                mock.patch.object(mp, "agent_loaded", return_value=False), \
                mock.patch.object(mp.subprocess, "run", side_effect=run), \
                contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(mp.cmd_install(args), 0)
        self.assertFalse(watch.exists())
        self.assertIn(["launchctl", "bootout", "gui/%d/%s" % (os.getuid(), mp.WATCH_LABEL)], calls)
        # Only the hourly job is registered; nothing keeps a process alive between runs.
        loaded = [call for call in calls if call[:2] == ["launchctl", "bootstrap"]]
        self.assertEqual([call[-1] for call in loaded], [str(self.plist)])
        with self.plist.open("rb") as f:
            job = plistlib.load(f)
        self.assertEqual(job["ProgramArguments"][1:], ["scan", "--auto"])
        self.assertEqual(job["StartInterval"], 3600)
        self.assertNotIn("KeepAlive", job)
        self.assertIn("不常驻监听", output.getvalue())

    def test_own_locations_are_excluded_from_replayed_changes(self):
        own = mp.own_directories()
        for parent in (self.data, self.cache, self.logs, Path(mp.TEMP_DIR)):
            self.assertTrue(any(mp.path_within(str(parent / "created"), d) for d in own), parent)
        self.assertFalse(any(mp.path_within(str(self.root / "Documents" / "file"), d) for d in own))


if __name__ == "__main__":
    unittest.main()
