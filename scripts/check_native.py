#!/usr/bin/env python3
"""Compile and execute native regression fixtures using isolated app data."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
sys.dont_write_bytecode = True
import macpulse

# Debug fixtures run several times slower on hosted CI virtual machines than on a developer Mac.
RUN_TIMEOUT = 600


def annotate(title, output):
    """On GitHub Actions, surface a failure as an annotation, which is readable without access to the job log."""
    if os.environ.get("GITHUB_ACTIONS") != "true":
        return
    lines = [line for line in output.splitlines() if line.strip()][-20:]
    message = "\n".join(lines) or "(no output)"
    message = message.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
    print("::error title=%s::%s" % (title, message), flush=True)


def run(arguments, title, **options):
    """Run one step and echo its output; on failure, annotate it and stop with a non-zero status."""
    try:
        result = subprocess.run(arguments, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                text=True, errors="replace", **options)
    except subprocess.TimeoutExpired as error:
        output = error.stdout or ""
        if isinstance(output, bytes):
            output = output.decode("utf-8", "replace")
        sys.stdout.write(output)
        annotate(title, "%s\nTimed out after %d seconds" % (output, error.timeout))
        raise SystemExit("%s: timed out after %d seconds" % (title, error.timeout))
    sys.stdout.write(result.stdout)
    sys.stdout.flush()
    if result.returncode:
        annotate(title, "%s\nExit status %d" % (result.stdout, result.returncode))
        raise SystemExit("%s: exit status %d" % (title, result.returncode))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.parse_args()
    compiler = shutil.which("swiftc")
    if sys.platform != "darwin" or not compiler:
        parser.error("Native regression checks require macOS and swiftc.")
    with tempfile.TemporaryDirectory(prefix="macpulse-native-check-") as temporary:
        directory = Path(temporary)
        env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1", MACPULSE_DIR=str(directory / "data"),
                   MACPULSE_CACHE_DIR=str(directory / "cache"), MACPULSE_LOG_DIR=str(directory / "logs"),
                   CFFIXED_USER_HOME=str(directory / "preferences"))
        command = [compiler, "-swift-version", "5", "-parse-as-library", "-module-name", "MacPulseRegression",
                   *macpulse.swift_cache_flags()]
        sources = [source for source in macpulse.app_sources() if Path(source) != Path(macpulse.APP_SRC)]
        fixtures = [
            ("updates", [str(ROOT / "app/native/Core/UpdateRelease.swift"),
                         str(ROOT / "app/native/Core/UpdateInstaller.swift"), str(ROOT / "tests/UpdateTests.swift")]),
            ("update-interactions", [*sources, str(ROOT / "tests/UpdateInteractionTests.swift")]),
            ("storage-browse", [*sources, str(ROOT / "tests/StorageBrowseTests.swift")]),
            ("ai-tool-storage", [*sources, *[str(ROOT / "tests" / name) for name in (
                "AIToolStorageTests.swift", "AIRuleProgressTests.swift", "AIToolsManagementTests.swift")]]),
            ("performance-ai", [*sources, *[str(ROOT / "tests" / name) for name in (
                "PerformanceAITests.swift", "CleanupRegressionTests.swift", "AppGrowthLayoutRegressionTests.swift", "AIInteractionRegressionTests.swift")]]),
            ("performance-monitoring", [*sources,
                *[str(ROOT / "tests" / name) for name in (
                    "PerformanceMonitoringTests.swift", "ChartsRegressionTests.swift",
                    "SamplingRegressionTests.swift", "PerformanceEventsRegressionTests.swift")]]),
            ("homebrew", [str(ROOT / "app/native/Pages/Homebrew/HomebrewModel.swift"),
                          str(ROOT / "tests/HomebrewModelTests.swift")]),
        ]
        for name, fixture_sources in fixtures:
            executable = directory / name
            print("Compiling native fixture: %s" % name, flush=True)
            run([*command, *fixture_sources, "-o", str(executable)], "Native fixture %s did not compile" % name,
                cwd=ROOT, env=env, timeout=900)
            started = time.monotonic()
            run([str(executable)], "Native fixture %s failed" % name, cwd=directory, env=env, timeout=RUN_TIMEOUT)
            print("Native fixture %s finished in %.1f s" % (name, time.monotonic() - started), flush=True)
    print("Native regression checks passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
