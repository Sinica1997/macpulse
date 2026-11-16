"""Native core and logic tests.

The Swift test files under tests/native are compiled together with the
application sources (everything except the app entry point) into one command
line program.  The test cases run without a window server: nothing creates a
window or an application object, so views are only exercised through their
pure helpers.

The same program has a second mode, the window release check: it opens the
main window and the menu bar panel off screen, shows every page, closes them
and fails if any of the app's own views, pages or windows is still alive.
That mode needs a graphical login session and is skipped without one.
"""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


# 测试程序写过的偏好域：测试程序自己的默认域（窗口释放检查会记下页面与窗口位置）和用例共用的偏好域。
# 跑完后连文件一起删掉，不在 ~/Library/Preferences 里留下任何东西。
PREFERENCE_DOMAINS = ("native-tests", "local.macpulse.native-tests")


def remove_preference_domains():
    preferences = Path.home() / "Library" / "Preferences"
    for domain in PREFERENCE_DOMAINS:
        subprocess.run(["defaults", "delete", domain], capture_output=True)
        # 清空过的偏好域会留下一个空文件，defaults 把它当作不存在，只能直接删
        (preferences / (domain + ".plist")).unlink(missing_ok=True)


PROJECT = Path(__file__).resolve().parents[1]
NATIVE = PROJECT / "app" / "native"
TESTS = PROJECT / "tests" / "native"


def application_sources():
    """All application sources except the entry point (the tests bring their own main.swift)."""
    files = [PROJECT / "app" / "HardwareSensors.swift"]
    files += sorted(p for p in NATIVE.rglob("*.swift") if p != NATIVE / "App" / "main.swift")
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
        remove_preference_domains()

    def test_native_suite(self):
        result = subprocess.run([self.binary], capture_output=True, text=True, timeout=600)
        lines = result.stdout.splitlines()
        passed = [line for line in lines if line.startswith("ok ")]
        self.assertTrue(passed, result.stdout[-2000:] + result.stderr[-2000:])
        self.assertEqual(result.returncode, 0, "\n" + "\n".join(line for line in lines if not line.startswith("ok ")) + result.stderr[-2000:])

    def test_closing_the_window_releases_every_view_and_page(self):
        result = subprocess.run([self.binary, "--window-release"], capture_output=True, text=True, timeout=300)
        if result.stdout.startswith("skipped"):
            self.skipTest(result.stdout.strip())
        self.assertEqual(result.returncode, 0, "\n" + result.stdout[-3000:] + result.stderr[-1500:])
        self.assertIn("窗口释放检查通过", result.stdout)


if __name__ == "__main__":
    unittest.main()
