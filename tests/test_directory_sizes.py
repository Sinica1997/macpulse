"""Exercise the production native directory walker against real filesystem allocations."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "macOS Swift runtime required")
class DirectorySizeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory(prefix="macpulse-directory-tests-")
        cls.addClassCleanup(cls.build.cleanup)
        root = Path(cls.build.name)
        source = (Path(__file__).resolve().parents[1] / "app/main.swift").read_text()
        start = source.index("    func directorySize(")
        method = source[start:source.index("    // MARK: 设置", start)]
        swift = root / "main.swift"
        swift.write_text("import Foundation\nimport Darwin\nclass Reader {\n" + method + "}\n" + r'''
let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let reader = Reader()
let result: (Double, Bool)
if CommandLine.arguments.contains("--shared") {
    var links = Set<String>()
    let first = reader.directorySize(directory.appendingPathComponent("a"), countedLinks: &links, cancelled: { false })
    let second = reader.directorySize(directory.appendingPathComponent("b"), countedLinks: &links, cancelled: { false })
    result = (first.0 + second.0, first.1 && second.1)
} else {
    result = reader.directorySize(directory, cancelled: { CommandLine.arguments.contains("--cancel") })
}
let data = try JSONSerialization.data(withJSONObject: ["bytes": result.0, "complete": result.1])
print(String(data: data, encoding: .utf8)!)
''')
        cls.binary = root / "reader"
        subprocess.run(["swiftc", "-module-cache-path", str(root / "modules"), str(swift), "-o", str(cls.binary)],
                       check=True, capture_output=True, text=True, timeout=60)

    def measure(self, path, *args):
        result = subprocess.run([str(self.binary), str(path), *args], check=True, capture_output=True, text=True, timeout=20)
        return json.loads(result.stdout)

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
            # Allocated bytes include directory entries, count a hardlinked file once,
            # and exclude the contents of a symlink's target.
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


if __name__ == "__main__":
    unittest.main()
