"""Exercise the Swift Homebrew adapter against JSON and a fake brew process."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "requires macOS and swiftc")
class HomebrewModelTests(unittest.TestCase):
    def test_public_cli_metadata_and_command_arguments(self):
        project = Path(__file__).resolve().parents[1]
        with tempfile.TemporaryDirectory(prefix="macpulse-homebrew-build-") as temporary:
            directory = Path(temporary)
            executable = directory / "homebrew-tests"
            compile_result = subprocess.run([
                shutil.which("swiftc"), "-module-cache-path", str(directory / "modules"),
                str(project / "app/native/Pages/Homebrew/HomebrewModel.swift"),
                str(project / "tests/HomebrewModelTests.swift"), "-o", str(executable),
            ], capture_output=True, text=True, timeout=180)
            self.assertEqual(compile_result.returncode, 0, compile_result.stdout + compile_result.stderr)
            run_result = subprocess.run([str(executable)], capture_output=True, text=True, timeout=30)
            self.assertEqual(run_result.returncode, 0, run_result.stdout + run_result.stderr)
            self.assertIn("Homebrew JSON and command tests passed", run_result.stdout)


if __name__ == "__main__":
    unittest.main()
