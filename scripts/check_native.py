#!/usr/bin/env python3
"""Compile and execute native regression fixtures using isolated app data."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
sys.dont_write_bytecode = True
import macpulse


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
            subprocess.run([*command, *fixture_sources, "-o", str(executable)], cwd=ROOT,
                           env=env, check=True, timeout=900)
            subprocess.run([str(executable)], cwd=directory, env=env, check=True, timeout=60)
    print("Native regression checks passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
