"""Exercise the production Swift history store using an isolated data directory.

Run with: python3 -m unittest discover -s tests -p 'test_usage_history.py'
Only Foundation is needed; the GUI and the user's ~/.macpulse are never opened.
"""
import pathlib
import shutil
import subprocess
import tempfile
import unittest


class UsageHistoryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        compiler = shutil.which("swiftc")
        if not compiler:
            raise unittest.SkipTest("Swift compiler is unavailable")
        cls.build = tempfile.TemporaryDirectory(prefix="macpulse-history-build-")
        cls.addClassCleanup(cls.build.cleanup)
        directory = pathlib.Path(cls.build.name)
        source = (pathlib.Path(__file__).resolve().parents[1] / "app/main.swift").read_text()
        start = source.index("final class UsageHistory {")
        end = source.index("/// 工具栏右上角", start)
        harness = '''
import Foundation
let dataDir = URL(fileURLWithPath: CommandLine.arguments[1])
'''+ source[start:end] + '''
let store = UsageHistory()
let base = floor(Date().timeIntervalSince1970 / 10) * 10 - 100
switch CommandLine.arguments[2] {
case "aggregation":
    let first = store.append(at: Date(timeIntervalSince1970: base), cpu: 10, mem: 100)
    assert(first.gap && first.cpu == 10)
    let merged = store.append(at: Date(timeIntervalSince1970: base + 2), cpu: 20, mem: 200)
    assert(abs(merged.cpu! - 50.0 / 3) < 0.000001)
    assert(merged.cpuPeak == 20 && merged.memPeak == 200 && merged.mem == 200)
    _ = store.append(at: Date(timeIntervalSince1970: base + 4), cpu: nil, mem: 150)
    let rows = store.snapshot()
    assert(rows.count == 1)
    assert(abs((rows[0]["cpu"] as! Double) - 50.0 / 3) < 0.000001)
    assert(rows[0]["mem_peak"] as! Double == 200)
case "recent-window":
    _ = store.append(at: Date(timeIntervalSince1970: base - 720), cpu: 10, mem: 100)
    _ = store.append(at: Date(timeIntervalSince1970: base - 300), cpu: 20, mem: 200)
    _ = store.append(at: Date(timeIntervalSince1970: base), cpu: 30, mem: 300)
    let rows = store.snapshot(since: base - 600)
    assert(rows.count == 2 && rows[0]["mem"] as! Double == 200)
    assert(store.snapshot().count == 3, "a panel snapshot must not trim the persisted history")
case "lifecycle":
    _ = store.append(at: Date(timeIntervalSince1970: base), cpu: 10, mem: 100)
    let gap = store.append(at: Date(timeIntervalSince1970: base + 42), cpu: 30, mem: 150)
    assert(gap.gap && store.snapshot().count == 2)
    store.saveIfNeeded(force: true)
    let restored = UsageHistory()
    assert(restored.snapshot().count == 2)
    let restart = restored.append(at: Date(timeIntervalSince1970: base + 44), cpu: nil, mem: 175)
    assert(restart.gap && restart.cpu == nil && restored.snapshot().count == 2)
    let backward = restored.append(at: Date(timeIntervalSince1970: base - 20), cpu: 5, mem: 50)
    assert(backward.gap && restored.snapshot().count == 1)
case "retention":
    _ = store.append(at: Date(timeIntervalSince1970: base - 86410), cpu: 10, mem: 100)
    _ = store.append(at: Date(timeIntervalSince1970: base), cpu: 8, mem: 60)
    store.saveIfNeeded(force: true)
    let data = try! Data(contentsOf: dataDir.appendingPathComponent("resource-history.json"))
    let json = try! JSONSerialization.jsonObject(with: data) as! [[String: Any]]
    assert(json.count == 1)
    // A corrupt or interrupted old file must not prevent a new history session.
    try! Data("broken json".utf8).write(to: dataDir.appendingPathComponent("resource-history.json"))
    let restored = UsageHistory()
    assert(restored.snapshot().isEmpty)
    assert(restored.append(at: Date(), cpu: 1, mem: 20).gap)
case "clear":
    _ = store.append(at: Date(timeIntervalSince1970: base), cpu: 10, mem: 100)
    store.saveIfNeeded(force: true)
    try! store.clear()
    assert(store.snapshot().isEmpty)
    assert(!FileManager.default.fileExists(atPath: dataDir.appendingPathComponent("resource-history.json").path))
    store.saveIfNeeded(force: true)
    assert(UsageHistory().snapshot().isEmpty)
    let new = store.append(at: Date(), cpu: 2, mem: 30)
    assert(new.gap && store.snapshot().count == 1)
    store.saveIfNeeded(force: true)
    let restarted = UsageHistory()
    assert(restarted.snapshot().count == 1)
    assert(restarted.snapshot()[0]["mem"] as! Double == 30)
case "clear-keeping-recent":
    store.configure(days: 7, maxBytes: 1_000_000_000)
    _ = store.append(at: Date(timeIntervalSince1970: base - 3 * 86400), cpu: 1, mem: 10)
    _ = store.append(at: Date(timeIntervalSince1970: base), cpu: 2, mem: 20)
    store.saveIfNeeded(force: true)
    try! store.clear(keepingDays: 2)
    assert(store.snapshot().count == 1)
    assert(store.snapshot()[0]["mem"] as! Double == 20)
    let restored = UsageHistory()
    restored.configure(days: 7, maxBytes: 1_000_000_000)
    assert(restored.snapshot().count == 1)
    _ = store.append(at: Date(), cpu: 3, mem: 30)
    store.saveIfNeeded(force: true)
    assert(store.snapshot().count == 2)
case "seven-days":
    store.configure(days: 7, maxBytes: 1_000_000_000)
    _ = store.append(at: Date(timeIntervalSince1970: base - 7 * 86400 - 30), cpu: 1, mem: 10)
    _ = store.append(at: Date(timeIntervalSince1970: base - 6 * 86400), cpu: 2, mem: 20)
    _ = store.append(at: Date(timeIntervalSince1970: base - 2 * 86400), cpu: 3, mem: 30)
    _ = store.append(at: Date(timeIntervalSince1970: base), cpu: 4, mem: 40)
    assert(store.snapshot().count == 3)
    store.saveIfNeeded(force: true)
    // Configure before first load, as the application does: loading with the
    // default day first would permanently discard six-day-old records.
    let restored = UsageHistory()
    restored.configure(days: 7, maxBytes: 1_000_000_000)
    assert(restored.snapshot().count == 3)
    assert(restored.snapshot()[0]["mem"] as! Double == 20)
    // Shrinking retention must trim immediately and persist the new limit.
    restored.configure(days: 1, maxBytes: 1_000_000_000)
    assert(restored.snapshot().count == 1)
    restored.configure(days: 7, maxBytes: 1_000_000_000)
    assert(restored.snapshot().count == 1)
    let final = UsageHistory()
    final.configure(days: 7, maxBytes: 1_000_000_000)
    assert(final.snapshot().count == 1)
case "capacity":
    store.configure(days: 7, maxBytes: 1_000_000_000)
    for index in 0..<1500 {
        _ = store.append(at: Date(timeIntervalSince1970: base - 15000 + Double(index * 10)), cpu: 10, mem: Double(index))
    }
    assert(store.snapshot().count == 1500)
    // The smallest supported total budget is 10 MB; own history gets 5%.
    // It must trim recent records without waiting for a new sample or a day.
    store.configure(days: 7, maxBytes: 10_000_000)
    let rows = store.snapshot()
    assert(rows.count == 976)
    assert(rows.first!["mem"] as! Double == 524)
    assert(rows.last!["mem"] as! Double == 1499)
    let saved = try! Data(contentsOf: dataDir.appendingPathComponent("resource-history.json"))
    assert(saved.count <= 500_000)
    let restored = UsageHistory()
    restored.configure(days: 7, maxBytes: 10_000_000)
    assert(restored.snapshot().count == rows.count)
    assert(restored.snapshot().last!["mem"] as! Double == 1499)
case "extreme-budget":
    // A malformed manually edited configuration must not trap converting an
    // unbounded finite Double to Int before the day-count limit is applied.
    store.configure(days: 7, maxBytes: Double.greatestFiniteMagnitude)
    _ = store.append(at: Date(timeIntervalSince1970: base - 6 * 86400), cpu: 1, mem: 10)
    _ = store.append(at: Date(timeIntervalSince1970: base), cpu: 2, mem: 20)
    assert(store.snapshot().count == 2)
    store.configure(days: 7, maxBytes: -Double.greatestFiniteMagnitude)
    assert(store.snapshot().count == 1)
default: fatalError("Unknown scenario")
}
print("passed")
'''
        swift = directory / "UsageHistoryTests.swift"
        swift.write_text(harness)
        cls.binary = directory / "UsageHistoryTests"
        subprocess.run([compiler, "-module-cache-path", str(directory / "module-cache"),
                        "-o", str(cls.binary), str(swift)], check=True, capture_output=True, text=True)

    def run_scenario(self, name):
        with tempfile.TemporaryDirectory(prefix="macpulse-history-data-") as directory:
            result = subprocess.run([str(self.binary), directory, name], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(result.stdout.strip(), "passed")

    def test_weighted_cpu_average_and_peaks(self):
        self.run_scenario("aggregation")

    def test_recent_panel_snapshot_preserves_the_full_history(self):
        self.run_scenario("recent-window")

    def test_gaps_restart_and_clock_rollback(self):
        self.run_scenario("lifecycle")

    def test_retention_and_corrupt_file_recovery(self):
        self.run_scenario("retention")

    def test_clear_does_not_restore_old_in_memory_records(self):
        self.run_scenario("clear")

    def test_clear_can_keep_recent_records_without_restoring_older_memory(self):
        self.run_scenario("clear-keeping-recent")

    def test_seven_day_restore_and_immediate_retention_reduction(self):
        self.run_scenario("seven-days")

    def test_small_capacity_trims_recent_records_and_survives_restart(self):
        self.run_scenario("capacity")

    def test_extreme_finite_budget_cannot_crash_configuration(self):
        self.run_scenario("extreme-budget")


if __name__ == "__main__":
    unittest.main()
