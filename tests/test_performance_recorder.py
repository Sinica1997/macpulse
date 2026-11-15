"""Exercise the real Swift-to-Python recorder, without starting the app or notifications.

The harness extracts the production recorder class and uses isolated standard
storage paths. Its shutdown must drain queued writes and send EOF to the real
``macpulse.py app perf-record`` process, which commits its final partial bucket.
"""
import json
import os
import pathlib
import signal
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest


class PerformanceRecorderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        compiler = shutil.which("swiftc")
        if not compiler:
            raise unittest.SkipTest("Swift compiler is unavailable")
        cls.root = pathlib.Path(__file__).resolve().parents[1]
        cls.build = tempfile.TemporaryDirectory(prefix="macpulse-recorder-build-")
        cls.addClassCleanup(cls.build.cleanup)
        directory = pathlib.Path(cls.build.name)
        source = (cls.root / "app/main.swift").read_text()
        start = source.index("final class PerformanceRecorder {")
        end = source.index("\nfinal class AppDelegate:", start)
        harness = r'''
import Foundation
import Darwin

let pythonPath = CommandLine.arguments[1]
let scriptPath = CommandLine.arguments[2]
let fixturePath = CommandLine.arguments[3]
func pythonEnvironment() -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env["MACPULSE_DIR"] = fixturePath
    env["MACPULSE_CACHE_DIR"] = fixturePath + "/Caches"
    env["MACPULSE_LOG_DIR"] = fixturePath + "/Logs"
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    env["PYTHONIOENCODING"] = "utf-8"
    return env
}
''' + source[start:end] + r'''
// Match app startup: a child exiting between isRunning and write must throw,
// rather than let SIGPIPE terminate the GUI.
signal(SIGPIPE, SIG_IGN)
let received = DispatchSemaphore(value: 0)
let lock = NSLock()
var events: [[String: Any]] = []
let recorder = PerformanceRecorder { event in
    lock.lock()
    events.append(event)
    lock.unlock()
    received.signal()
}
let base = floor(Date().timeIntervalSince1970 / 10) * 10 - 30
let fixture: [(Double, Double)] = [(0, 20), (2, 90), (4, 95), (10, 30), (12, 40)]
let mode = CommandLine.arguments.count > 4 ? CommandLine.arguments[4] : "small"
let large = mode == "large" || mode == "stalled"
var largestSample = 0
for (offset, cpu) in fixture {
    var top: [String: Any] = ["cpu": [["pid": 4242, "name": "Recorder Fixture", "cpu": cpu, "mem": 1000]]]
    if large {
        // Several hundred distinct application identities exercise a real
        // process snapshot far larger than the macOS pipe buffer.
        top["sampled_at"] = base + offset
        top["processes"] = (0..<650).map { index -> [String: Any] in
            ["pid": 5000 + index, "start": "123:0", "name": "Helper \(index)",
             "app_name": "Fixture App \(index)", "app_path": "/Applications/Fixture App \(index).app",
             "cpu": 0.01, "mem": Double(1000000 + index),
             "disk_read": 0.0, "disk_write": 0.0, "net_in": 0.0, "net_out": 0.0]
        }
    }
    let sample: [String: Any] = [
        "t": base + offset,
        "cpu": ["total": cpu],
        "mem": ["used": 1000, "total": 8000, "pressure": 1],
        "top": top
    ]
    let data = try! JSONSerialization.data(withJSONObject: sample)
    largestSample = max(largestSample, data.count)
    recorder.record(String(data: data, encoding: .utf8)!)
}
// Immediately shut down: all five asynchronous writes must precede EOF.
recorder.shutdown()
if mode != "stalled" && received.wait(timeout: .now() + 4) == .timedOut {
    fputs("recorder did not deliver the real anomaly event\n", stderr)
    exit(2)
}
lock.lock()
let result: [String: Any] = ["events": events, "last_t": base + 12, "largest_sample": largestSample]
let output = try! JSONSerialization.data(withJSONObject: result)
lock.unlock()
withExtendedLifetime(recorder) {
    print(String(data: output, encoding: .utf8)!)
}
'''
        swift = directory / "RecorderHarness.swift"
        swift.write_text(harness)
        cls.binary = directory / "RecorderHarness"
        # Reuse the project's compiler cache; rebuilding Foundation in a fresh
        # directory costs much more than the integration scenario itself.
        built = subprocess.run(
            [compiler, "-module-cache-path", str(cls.root / ".build" / "module-cache"),
             "-o", str(cls.binary), str(swift)], capture_output=True, text=True, timeout=90)
        if built.returncode:
            raise AssertionError(built.stdout + built.stderr)

    def test_shutdown_drains_samples_commits_last_bucket_and_delivers_event(self):
        with tempfile.TemporaryDirectory(prefix="macpulse-recorder-data-") as directory:
            data_dir = pathlib.Path(directory)
            (data_dir / "config.json").write_text(json.dumps({
                "performance_history_days": 1,
                "alerts_enabled": True,
                "notify": False,
                "alert_cpu_percent": 80,
                "alert_cpu_seconds": 0,
                "alert_temperature_c": 0,
                "alert_memory_pressure": 0,
                "alert_free_gb": 0,
            }))
            started = time.monotonic()
            result = subprocess.run(
                [str(self.binary), sys.executable, str(self.root / "macpulse.py"), directory],
                capture_output=True, text=True, timeout=8)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            callback = json.loads(result.stdout)
            self.assertEqual(len(callback["events"]), 1)
            self.assertEqual(callback["events"][0]["kind"], "cpu")
            self.assertEqual(callback["events"][0]["processes"][0]["pid"], 4242)
            self.assertEqual(callback["events"][0]["processes"][0]["name"], "Recorder Fixture")

            # EOF commits in the child. A short bounded poll avoids assuming
            # the OS has reaped it before the Swift test process has returned.
            db = data_dir / "performance.db"
            last = None
            deadline = started + 9
            while time.monotonic() < deadline:
                if db.exists():
                    try:
                        with sqlite3.connect(f"file:{db}?mode=ro", uri=True) as con:
                            last = con.execute("SELECT max(last),sum(count),count(*) FROM samples").fetchone()
                            event = con.execute("SELECT kind,processes FROM events").fetchall()
                        if last[0] == callback["last_t"] and last[1] == 5:
                            break
                    except sqlite3.OperationalError:
                        pass
                time.sleep(0.025)
            self.assertIsNotNone(last, "recorder never created its SQLite history")
            self.assertEqual(last, (callback["last_t"], 5, 2), "EOF must commit the final partial bucket")
            self.assertEqual(len(event), 1)
            self.assertEqual(event[0][0], "cpu")
            self.assertEqual(json.loads(event[0][1])[0]["name"], "Recorder Fixture")
            self.assertLess(time.monotonic() - started, 10)

            # Query through the public app API as well as SQLite, to catch
            # schema/encoding drift between the recorder and history readers.
            env = dict(os.environ, MACPULSE_DIR=directory,
                       MACPULSE_CACHE_DIR=str(data_dir / "Caches"),
                       MACPULSE_LOG_DIR=str(data_dir / "Logs"), PYTHONDONTWRITEBYTECODE="1")
            queried = subprocess.run(
                [sys.executable, str(self.root / "macpulse.py"), "app", "perf-history"],
                input=json.dumps({"seconds": 60, "max_points": 5000}),
                capture_output=True, text=True, env=env, timeout=4)
            self.assertEqual(queried.returncode, 0, queried.stdout + queried.stderr)
            history = json.loads(queried.stdout)
            self.assertTrue(history["ok"])
            self.assertEqual(history["latest"], callback["last_t"])
            self.assertEqual(len(history["samples"]), 2)
            self.assertEqual(history["samples"][0]["peaks"]["cpu.total"], 95)
            self.assertNotIn("top", history["samples"][0])

    def test_large_application_snapshots_are_written_completely_across_pipe_backpressure(self):
        with tempfile.TemporaryDirectory(prefix="macpulse-recorder-large-") as directory:
            data_dir = pathlib.Path(directory)
            (data_dir / "config.json").write_text(json.dumps({"notify": False, "alert_free_gb": 0,
                "alert_cpu_percent": 80, "alert_cpu_seconds": 0,
                "alert_memory_pressure": 0, "alert_temperature_c": 0}))
            wrapper = data_dir / "delayed-recorder.py"
            wrapper.write_text("import runpy, sys, time\ntime.sleep(0.4)\n"
                + "sys.path.insert(0, " + repr(str(self.root)) + ")\n"
                + "sys.argv[0] = " + repr(str(self.root / "macpulse.py")) + "\n"
                + "runpy.run_path(sys.argv[0], run_name='__main__')\n")
            started = time.monotonic()
            result = subprocess.run([str(self.binary), sys.executable, str(wrapper), directory, "large"],
                capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            callback = json.loads(result.stdout)
            self.assertGreater(callback["largest_sample"], 128 * 1024)
            with sqlite3.connect(data_dir / "performance.db") as con:
                self.assertEqual(con.execute("SELECT sum(count) FROM samples").fetchone()[0], 5)
                self.assertEqual(con.execute("SELECT count(DISTINCT app_key),count(*),max(last) FROM application_samples").fetchone(),
                    (650, 1300, callback["last_t"]), "every application's final bucket must survive the complete pipe write and EOF")
                last = con.execute("SELECT mem_peak,cpu_peak FROM application_samples WHERE app_key=? ORDER BY bucket DESC LIMIT 1",
                    ("/Applications/Fixture App 649.app",)).fetchone()
                self.assertEqual(last, (1000649, 0.01))
            self.assertLess(time.monotonic() - started, 10)

    def test_unresponsive_reader_cannot_block_recorder_shutdown(self):
        with tempfile.TemporaryDirectory(prefix="macpulse-recorder-stalled-") as directory:
            root = pathlib.Path(directory)
            pid_file = root / "reader.pid"
            stalled = root / "stalled.py"
            stalled.write_text("import os, time\nfrom pathlib import Path\n"
                + "Path(" + repr(str(pid_file)) + ").write_text(str(os.getpid()))\n"
                + "time.sleep(30)\n")
            started = time.monotonic()
            try:
                result = subprocess.run([str(self.binary), sys.executable, str(stalled), directory, "stalled"],
                    capture_output=True, text=True, timeout=6)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertGreater(json.loads(result.stdout)["largest_sample"], 128 * 1024)
                self.assertLess(time.monotonic() - started, 4,
                    "the write deadline plus bounded child drain must limit shutdown")
                if pid_file.exists():
                    with self.assertRaises(ProcessLookupError):
                        os.kill(int(pid_file.read_text()), 0)
            finally:
                if pid_file.exists():
                    try:
                        os.kill(int(pid_file.read_text()), signal.SIGTERM)
                    except ProcessLookupError:
                        pass

if __name__ == "__main__":
    unittest.main()
