"""Native core and logic tests.

The Swift test files under tests/native are compiled together with the
application sources (everything except the app entry point) into one command
line program.  It runs without a window server: nothing creates a window or an
application object, so views are only exercised through their pure helpers.
"""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


PROJECT = Path(__file__).resolve().parents[1]
NATIVE = PROJECT / "app" / "native"
TESTS = PROJECT / "tests" / "native"


def application_sources():
    """All application sources except the entry point (the tests bring their own main.swift)."""
    files = [PROJECT / "app" / "HardwareSensors.swift"]
    files += sorted(p for p in NATIVE.rglob("*.swift") if p != NATIVE / "App" / "main.swift")
    # Development aid, same as tools/dev.py --pages: compile only some page folders while others are being written.
    pages = [name for name in os.environ.get("MACPULSE_DEV_PAGES", "").split(",") if name]
    if pages:
        allowed = tuple(str(NATIVE / "Pages" / name) + os.sep for name in pages)
        files = [p for p in files if not str(p).startswith(str(NATIVE / "Pages") + os.sep) or str(p).startswith(allowed)]
    return files


@unittest.skipUnless(shutil.which("swiftc"), "requires the Swift compiler")
class NativeCoreTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="macpulse-native-tests-")
        cls.binary = os.path.join(cls.temp.name, "native-tests")
        cache = PROJECT / ".build" / "module-cache"
        cache.mkdir(parents=True, exist_ok=True)
        command = ["swiftc", "-module-cache-path", str(cache), "-Onone", "-swift-version", "5", "-module-name", "MacPulse",
                   "-target", "%s-apple-macos13.0" % os.uname().machine, "-o", cls.binary]
        command += [str(p) for p in application_sources()] + [str(p) for p in sorted(TESTS.glob("*.swift"))]
        result = subprocess.run(command, capture_output=True, text=True)
        if result.returncode != 0:
            cls.temp.cleanup()
            errors = [line for line in result.stderr.splitlines() if "error" in line]
            raise AssertionError("native tests do not compile:\n" + "\n".join(errors[:40] or [result.stderr[-3000:]]))

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def test_native_suite(self):
        result = subprocess.run([self.binary], capture_output=True, text=True, timeout=600)
        lines = result.stdout.splitlines()
        passed = [line for line in lines if line.startswith("ok ")]
        self.assertTrue(passed, result.stdout[-2000:] + result.stderr[-2000:])
        self.assertEqual(result.returncode, 0, "\n" + "\n".join(line for line in lines if not line.startswith("ok ")) + result.stderr[-2000:])


if __name__ == "__main__":
    unittest.main()
