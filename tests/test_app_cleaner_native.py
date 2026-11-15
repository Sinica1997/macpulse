"""Execute the native path/identity guard against real, disposable filesystem objects."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('swiftc'), 'requires the macOS Swift compiler')
class NativeApplicationCleanerTests(unittest.TestCase):
    def test_native_guard_rechecks_file_identity_links_running_apps_and_own_paths(self):
        source = (ROOT / 'app/main.swift').read_text()
        display_and_protection = source[source.index('    func displayPath('):source.index('    func requestDelete(')]
        error = source[source.index('    private func cleanerError('):source.index('    private func finishApplicationTrash(')]
        identity_and_guard = source[source.index('    private func applicationTrashIdentity('):source.index('    private func runningApplicationPaths(')]
        process_paths = source[source.index('func readableProcessExecutablePaths('):source.index('// 持久数据使用用户域')]
        harness = r'''
import Foundation
import Darwin
PROCESS_PATHS
let fixtureRoot = URL(fileURLWithPath: CommandLine.arguments[1])
let dataDir = fixtureRoot.appendingPathComponent("own/data")
let cacheDir = fixtureRoot.appendingPathComponent("own/cache")
let logDir = fixtureRoot.appendingPathComponent("own/logs")
let scriptPath = "/nonexistent-macpulse-native-fixture/source/main.py"
class Guard {
METHODS
    func check(_ item: [String: Any], running: [String] = []) throws {
        try checkApplicationTrashItem(item, runningPaths: running)
    }
    func checkOwner(_ plan: [String: Any], running: [String]) throws {
        try checkApplicationTrashOwner(plan, runningPaths: running)
    }
}
func item(_ url: URL) -> [String: Any] {
    var info = stat()
    precondition(lstat(url.path, &info) == 0)
    return ["id": "fixture", "path": url.path, "identity": [
        "dev": NSNumber(value: Int64(info.st_dev)), "ino": NSNumber(value: UInt64(info.st_ino)),
        "mode": NSNumber(value: UInt64(info.st_mode)),
        "mtime_ns": NSNumber(value: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec))]]
}
func requireRejected(_ title: String, _ work: () throws -> Void) {
    do { try work(); fatalError("accepted unsafe operation: " + title) }
    catch { print("rejected " + title) }
}
let fm = FileManager.default
let guarder = Guard()
let regular = fixtureRoot.appendingPathComponent("ordinary-file")
try Data("valid".utf8).write(to: regular)
let original = item(regular)
try guarder.check(original)
print("accepted unchanged regular file")
try Data("changed file contents".utf8).write(to: regular)
requireRejected("changed identity") { try guarder.check(original) }
let directory = fixtureRoot.appendingPathComponent("parent")
try fm.createDirectory(at: directory, withIntermediateDirectories: true)
let nested = directory.appendingPathComponent("nested")
try Data("nested".utf8).write(to: nested)
let nestedItem = item(nested)
let moved = fixtureRoot.appendingPathComponent("moved-parent")
try fm.moveItem(at: directory, to: moved)
try fm.createSymbolicLink(at: directory, withDestinationURL: moved)
requireRejected("symlink ancestor") { try guarder.check(nestedItem) }
let linked = fixtureRoot.appendingPathComponent("linked")
try fm.createSymbolicLink(at: linked, withDestinationURL: regular)
requireRejected("symlink leaf") { try guarder.check(item(linked)) }
let app = fixtureRoot.appendingPathComponent("Fixture.app")
try fm.createDirectory(at: app, withIntermediateDirectories: true)
let appItem = item(app)
let workerURL = app.appendingPathComponent("Contents/MacOS/background-worker")
try fm.createDirectory(at: workerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try fm.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: workerURL)
let worker = Process()
worker.executableURL = workerURL
worker.arguments = ["15"]
try worker.run()
defer { if worker.isRunning { worker.terminate(); worker.waitUntilExit() } }
let processPaths = readableProcessExecutablePaths()
if processPaths.contains(workerURL.path) {
    requireRejected("background helper without a GUI application") {
        try guarder.checkOwner(["app": ["path": app.path]], running: processPaths)
    }
    print("background helper detected")
} else {
    print("process enumeration restricted in test environment")
}
requireRejected("running owner when only related data selected") {
    try guarder.checkOwner(["app": ["path": app.path]], running: [app.path])
}
requireRejected("running application") { try guarder.check(appItem, running: [app.path]) }
requireRejected("running application nested in target") { try guarder.check(item(fixtureRoot), running: [app.path]) }
let own = fixtureRoot.appendingPathComponent("own")
try fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
requireRejected("ancestor of own data") { try guarder.check(item(own)) }
let missing = fixtureRoot.appendingPathComponent("disappeared")
try Data("missing".utf8).write(to: missing)
let disappeared = item(missing)
try fm.removeItem(at: missing)
requireRejected("disappeared file") { try guarder.check(disappeared) }
let system = URL(fileURLWithPath: "/System")
requireRejected("system directory") { try guarder.check(item(system)) }
print("native guard checks passed")
'''.replace('METHODS', display_and_protection + error + identity_and_guard).replace('PROCESS_PATHS', process_paths)
        (ROOT / '.build').mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='macpulse-native-compiler-') as compiler_dir, \
                tempfile.TemporaryDirectory(prefix='native-cleaner-fixture-', dir=ROOT / '.build') as fixture_dir:
            swift = Path(compiler_dir) / 'guard.swift'
            swift.write_text(harness)
            binary = Path(compiler_dir) / 'guard'
            compile_result = subprocess.run(['swiftc', '-swift-version', '5', '-module-cache-path', str(ROOT / '.build/module-cache'),
                                             str(swift), '-o', str(binary)], capture_output=True, text=True, timeout=120)
            self.assertEqual(compile_result.returncode, 0, compile_result.stderr)
            run_result = subprocess.run([str(binary), fixture_dir], capture_output=True, text=True, timeout=20)
            self.assertEqual(run_result.returncode, 0, run_result.stderr)
            self.assertIn('native guard checks passed', run_result.stdout)
            self.assertIn('background helper detected', run_result.stdout,
                          'the disposable helper must be detected without a GUI application')


if __name__ == '__main__':
    unittest.main()
