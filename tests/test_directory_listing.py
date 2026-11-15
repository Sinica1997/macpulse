"""Live folder reading (the storage browser): sizes, hard links, symlinks, unreadable folders, pausing and cancelling.

Compiles app/native/Pages/Storage/DirectoryListing.swift on its own (it only needs Foundation).
Every fixture lives in a temporary directory that is removed when the test ends.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SOURCE = Path(__file__).resolve().parents[1] / "app/native/Pages/Storage/DirectoryListing.swift"

HARNESS = r'''
import Foundation

let arguments = CommandLine.arguments
let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)

func emit(_ object: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: object)
    print(String(data: data, encoding: .utf8)!)
}

if arguments.contains("--list") || arguments.contains("--list-pause") || arguments.contains("--list-cancel") {
    // 完整流程：后台读取 → 回调。回调送到一个串行队列（代替主线程），主线程用信号量等待。
    let deliver = DispatchQueue(label: "deliver"), work = DispatchQueue(label: "work")
    let listing = DirectoryListing(queue: work, deliver: deliver)
    listing.batchInterval = 0
    let done = DispatchSemaphore(value: 0)
    var entries: [[String: Any]] = []
    var sizes: [String: [String: Any]] = [:]
    var own = 0.0
    var failure: String?
    var batches = 0
    var finishedCalls = 0
    let pausing = arguments.contains("--list-pause")
    if pausing { work.suspend() }
    deliver.sync {
        listing.start(directory.path, listed: { contents, error in
            failure = error
            own = contents?.ownBytes ?? 0
            for entry in contents?.entries ?? [] {
                var row: [String: Any] = ["name": entry.name, "dir": entry.isDirectory, "link": entry.isLink, "partial": entry.partial]
                if let size = entry.size { row["size"] = size }
                if let modified = entry.modified { row["modified"] = modified }
                entries.append(row)
            }
            if arguments.contains("--list-cancel") { listing.cancel() }
        }, sized: { batch in
            batches += 1
            for size in batch { sizes[size.name] = ["bytes": size.bytes, "complete": size.complete] }
        }, finished: {
            finishedCalls += 1
            done.signal()
        })
        if pausing { listing.pause() }
    }
    if pausing {
        // 暂停期间不应有任何结果送出；恢复后照常完成
        work.resume()
        let early = done.wait(timeout: .now() + 0.6)
        let before = deliver.sync { (entries.count, sizes.count, listing.isPaused, listing.isRunning) }
        deliver.sync { listing.resume() }
        let late = done.wait(timeout: .now() + 10)
        deliver.sync {
            emit(["pausedTimedOut": early == .timedOut, "pausedEntries": before.0, "pausedSizes": before.1, "wasPaused": before.2,
                  "wasRunning": before.3, "finished": late == .success, "entries": entries.count, "sizes": sizes.count,
                  "running": listing.isRunning])
        }
    } else if arguments.contains("--list-cancel") {
        let result = done.wait(timeout: .now() + 1.5)
        deliver.sync {
            emit(["finished": result == .success, "finishedCalls": finishedCalls, "sizes": sizes.count, "entries": entries.count,
                  "running": listing.isRunning])
        }
    } else {
        _ = done.wait(timeout: .now() + 15)
        deliver.sync {
            emit(["entries": entries, "sizes": sizes, "own": own, "error": failure ?? NSNull(), "batches": batches,
                  "finishedCalls": finishedCalls, "running": listing.isRunning])
        }
    }
} else {
    let reader = DirectoryListing.self
    let result: (Double, Bool)
    if arguments.contains("--shared") {
        var links = Set<String>()
        let first = reader.directorySize(directory.appendingPathComponent("a"), countedLinks: &links, cancelled: { false })
        let second = reader.directorySize(directory.appendingPathComponent("b"), countedLinks: &links, cancelled: { false })
        result = (first.0 + second.0, first.1 && second.1)
    } else {
        result = reader.directorySize(directory, cancelled: { arguments.contains("--cancel") })
    }
    emit(["bytes": result.0, "complete": result.1])
}
'''


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "macOS Swift runtime required")
class DirectoryListingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory(prefix="macpulse-directory-tests-")
        cls.addClassCleanup(cls.build.cleanup)
        root = Path(cls.build.name)
        main = root / "main.swift"
        main.write_text(HARNESS)
        cls.binary = root / "reader"
        result = subprocess.run(["swiftc", "-module-cache-path", str(root / "modules"), "-swift-version", "5",
                                 str(SOURCE), str(main), "-o", str(cls.binary)], capture_output=True, text=True, timeout=180)
        if result.returncode:
            raise AssertionError(result.stderr[-3000:])

    def measure(self, path, *args):
        result = subprocess.run([str(self.binary), str(path), *args], check=True, capture_output=True, text=True, timeout=30)
        return json.loads(result.stdout)

    # —— 以下四项与旧测试一一对应 ——

    def test_nested_allocations_hardlinks_and_symlinks(self):
        with tempfile.TemporaryDirectory(prefix="macpulse-size-fixture-") as directory:
            root = Path(directory)
            folder = root / "folder"
            folder.mkdir()
            nested = folder / "nested"
            nested.mkdir()
            data = nested / "file"
            data.write_bytes(b"x" * 1048576)
            os.link(data, folder / "hardlink")
            outside = root / "outside"
            outside.mkdir()
            (outside / "file").write_bytes(b"y" * 2097152)
            (folder / "symlink").symlink_to(outside, target_is_directory=True)
            measured = self.measure(folder)
            self.assertTrue(measured["complete"])
            expected = sum(p.lstat().st_blocks * 512 for p in [folder, nested, data, folder / "symlink"])
            self.assertEqual(measured["bytes"], expected)

    def test_refresh_cancellation_never_claims_a_complete_total(self):
        with tempfile.TemporaryDirectory(prefix="macpulse-size-cancel-") as directory:
            root = Path(directory)
            for index in range(405):
                (root / str(index)).touch()
            self.assertFalse(self.measure(root, "--cancel")["complete"])
            self.assertTrue(self.measure(root)["complete"])

    def test_sibling_totals_share_hardlink_accounting(self):
        with tempfile.TemporaryDirectory(prefix="macpulse-size-siblings-") as directory:
            root = Path(directory)
            first, second = root / "a", root / "b"
            first.mkdir()
            second.mkdir()
            data = first / "file"
            data.write_bytes(b"x" * 1048576)
            os.link(data, second / "same-file")
            measured = self.measure(root, "--shared")
            expected = sum(p.lstat().st_blocks * 512 for p in [first, second, data])
            self.assertTrue(measured["complete"])
            self.assertEqual(measured["bytes"], expected, "summing child directories must not count the same file twice")

    @unittest.skipIf(os.geteuid() == 0, "root bypasses file permissions")
    def test_unreadable_descendants_mark_the_total_incomplete(self):
        with tempfile.TemporaryDirectory(prefix="macpulse-size-permissions-") as directory:
            blocked = Path(directory) / "blocked"
            blocked.mkdir()
            (blocked / "file").write_bytes(b"hidden")
            blocked.chmod(0)
            try:
                self.assertFalse(self.measure(directory)["complete"])
            finally:
                blocked.chmod(0o700)

    def test_exact_batch_boundary_is_complete(self):
        # 文件数恰好是检查间隔（400）的整数倍时，未取消的遍历仍然是完整的
        with tempfile.TemporaryDirectory(prefix="macpulse-size-boundary-") as directory:
            root = Path(directory)
            for index in range(800):
                (root / str(index)).touch()
            measured = self.measure(root)
            self.assertTrue(measured["complete"])
            self.assertEqual(measured["bytes"], sum(p.lstat().st_blocks * 512 for p in [root, *root.iterdir()]))

    # —— 新增：目录列表与后台流程 ——

    def fixture(self, root):
        (root / "plain.bin").write_bytes(b"x" * 300000)
        sub = root / "sub"
        sub.mkdir()
        (sub / "inner.bin").write_bytes(b"y" * 700000)
        os.link(root / "plain.bin", sub / "plain-link")       # 硬链接：只在先遇到的位置计一次
        (root / "alias").symlink_to(sub, target_is_directory=True)
        empty = root / "empty"
        empty.mkdir()
        return sub, empty

    def test_listing_reports_entries_then_directory_sizes(self):
        with tempfile.TemporaryDirectory(prefix="macpulse-list-fixture-") as directory:
            root = Path(directory)
            sub, empty = self.fixture(root)
            listed = self.measure(root, "--list")
            self.assertIsNone(listed["error"])
            self.assertEqual(listed["finishedCalls"], 1)
            self.assertFalse(listed["running"])
            entries = {row["name"]: row for row in listed["entries"]}
            self.assertEqual(set(entries), {"plain.bin", "sub", "alias", "empty"})
            self.assertTrue(entries["sub"]["dir"] and not entries["sub"]["link"])
            self.assertTrue(entries["alias"]["link"] and not entries["alias"]["dir"], "symlinked folders are links, not folders")
            self.assertNotIn("size", entries["sub"], "folder sizes arrive later")
            self.assertEqual(entries["plain.bin"]["size"], (root / "plain.bin").lstat().st_blocks * 512)
            self.assertEqual(entries["alias"]["size"], (root / "alias").lstat().st_blocks * 512)
            self.assertEqual(listed["own"], root.lstat().st_blocks * 512)
            self.assertEqual(set(listed["sizes"]), {"sub", "empty"})
            # plain.bin 已经在上一层计过，sub 里的硬链接不再重复计入
            self.assertEqual(listed["sizes"]["sub"]["bytes"], sum(p.lstat().st_blocks * 512 for p in [sub, sub / "inner.bin"]))
            self.assertTrue(listed["sizes"]["sub"]["complete"])
            self.assertEqual(listed["sizes"]["empty"]["bytes"], empty.lstat().st_blocks * 512)
            self.assertIn("modified", entries["plain.bin"])

    def test_listing_failure_reports_a_reason(self):
        with tempfile.TemporaryDirectory(prefix="macpulse-list-missing-") as directory:
            listed = self.measure(Path(directory) / "missing", "--list")
            self.assertEqual(listed["error"], "文件夹不存在")
            self.assertEqual(listed["entries"], [])
            self.assertEqual(listed["finishedCalls"], 1)
            self.assertFalse(listed["running"])
            file = Path(directory) / "file"
            file.write_bytes(b"x")
            self.assertEqual(self.measure(file, "--list")["error"], "不是文件夹")

    @unittest.skipIf(os.geteuid() == 0, "root bypasses file permissions")
    def test_listing_marks_unreadable_folders_partial(self):
        with tempfile.TemporaryDirectory(prefix="macpulse-list-permissions-") as directory:
            root = Path(directory)
            blocked = root / "blocked"
            blocked.mkdir()
            (blocked / "file").write_bytes(b"hidden")
            blocked.chmod(0)
            try:
                listed = self.measure(root, "--list")
                self.assertFalse(listed["sizes"]["blocked"]["complete"])
                self.assertEqual(self.measure(blocked, "--list")["error"], "没有读取权限")
            finally:
                blocked.chmod(0o700)

    def test_pause_holds_results_until_resumed(self):
        with tempfile.TemporaryDirectory(prefix="macpulse-list-pause-") as directory:
            root = Path(directory)
            self.fixture(root)
            paused = self.measure(root, "--list-pause")
            self.assertTrue(paused["pausedTimedOut"], "nothing finishes while paused")
            self.assertTrue(paused["wasPaused"] and paused["wasRunning"])
            self.assertEqual(paused["pausedEntries"], 0)
            self.assertEqual(paused["pausedSizes"], 0)
            self.assertTrue(paused["finished"])
            self.assertEqual(paused["entries"], 4)
            self.assertEqual(paused["sizes"], 2)
            self.assertFalse(paused["running"])

    def test_cancel_stops_all_callbacks(self):
        with tempfile.TemporaryDirectory(prefix="macpulse-list-cancel-") as directory:
            root = Path(directory)
            for index in range(12):
                folder = root / ("d%d" % index)
                folder.mkdir()
                for inner in range(450):
                    (folder / str(inner)).touch()
            cancelled = self.measure(root, "--list-cancel")
            self.assertEqual(cancelled["entries"], 12)
            self.assertFalse(cancelled["finished"], "a cancelled listing never reports completion")
            self.assertEqual(cancelled["finishedCalls"], 0)
            self.assertEqual(cancelled["sizes"], 0, "results computed before the cancellation are dropped")
            self.assertFalse(cancelled["running"])


if __name__ == "__main__":
    unittest.main()
