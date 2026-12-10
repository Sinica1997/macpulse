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

# Debug fixtures run several times slower on hosted CI virtual machines than on a developer Mac
# (the slowest takes about 9 seconds locally); a fixture still running after this is treated as hung.
RUN_TIMEOUT = int(os.environ.get("MACPULSE_NATIVE_TIMEOUT", "300"))


def annotate(title, output, stack=""):
    """On GitHub Actions, surface a failure as an annotation, which is readable without access to the job log.
    Keeps the end of the output and the start of the stack sample (the outermost callers)."""
    if os.environ.get("GITHUB_ACTIONS") != "true":
        return
    lines = [line for line in output.splitlines() if line.strip()][-15:]
    lines += [line for line in stack.splitlines() if line.strip()][:90]
    message = "\n".join(lines) or "(no output)"
    message = message.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
    print("::error title=%s::%s" % (title, message), flush=True)


def main_thread_stack(pid):
    """Sample a hung fixture with the system `sample` tool and return its main thread's call graph."""
    report = Path(tempfile.gettempdir()) / ("macpulse-hang-%d.txt" % pid)
    try:
        subprocess.run(["/usr/bin/sample", str(pid), "3", "-file", str(report)],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
        text = report.read_text(errors="replace")
    except (OSError, subprocess.SubprocessError):
        return "(stack sample unavailable)"
    finally:
        try:
            report.unlink()
        except OSError:
            pass
    lines = text.splitlines()
    graph = next((i for i, line in enumerate(lines) if line.startswith("Call graph:")), None)
    if graph is None:
        return "(no call graph in sample)"
    main = next((i for i in range(graph, len(lines)) if "Main Thread" in lines[i] or "com.apple.main-thread" in lines[i]), graph + 1)
    frames = []
    for line in lines[main:]:
        if not line.strip() or line.startswith("Total number in stack") or line.startswith("Binary Images"):
            break
        frames.append(" ".join(line.strip().lstrip("+!:| ").split("  [0x")[0].split()))
    return "Stack sample (main thread first):\n" + "\n".join(frames[:120])


def run(arguments, title, timeout, **options):
    """Run one step and echo its output; on failure, annotate it and stop with a non-zero status."""
    process = subprocess.Popen(arguments, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               text=True, errors="replace", **options)
    try:
        output, _ = process.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        stack = main_thread_stack(process.pid)
        process.kill()
        output, _ = process.communicate()
        sys.stdout.write(output)
        print(stack, flush=True)
        annotate(title, "%s\nTimed out after %d seconds" % (output, timeout), stack)
        raise SystemExit("%s: timed out after %d seconds" % (title, timeout))
    sys.stdout.write(output)
    sys.stdout.flush()
    if process.returncode:
        annotate(title, "%s\nExit status %d" % (output, process.returncode))
        raise SystemExit("%s: exit status %d" % (title, process.returncode))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--only", action="append", default=[], metavar="FIXTURE",
                        help="run only the named fixture (repeatable)")
    args = parser.parse_args()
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
                "PerformanceAITests.swift", "SelfPerformanceTests.swift", "CleanupRegressionTests.swift", "AppGrowthLayoutRegressionTests.swift", "AIInteractionRegressionTests.swift")]]),
            ("performance-monitoring", [*sources,
                *[str(ROOT / "tests" / name) for name in (
                    "PerformanceMonitoringTests.swift", "ChartsRegressionTests.swift",
                    "SamplingRegressionTests.swift", "PerformanceEventsRegressionTests.swift", "WidgetRegressionTests.swift")]]),
            ("homebrew", [str(ROOT / "app/native/Pages/Homebrew/HomebrewModel.swift"),
                          str(ROOT / "tests/HomebrewModelTests.swift")]),
        ]
        unknown = set(args.only) - {name for name, _ in fixtures}
        if unknown:
            parser.error("unknown fixture: %s" % ", ".join(sorted(unknown)))
        for name, fixture_sources in fixtures:
            if args.only and name not in args.only:
                continue
            executable = directory / name
            print("Compiling native fixture: %s" % name, flush=True)
            run([*command, *fixture_sources, "-o", str(executable)], "Native fixture %s did not compile" % name, 900,
                cwd=ROOT, env=env)
            started = time.monotonic()
            run([str(executable)], "Native fixture %s failed" % name, RUN_TIMEOUT, cwd=directory, env=env)
            print("Native fixture %s finished in %.1f s" % (name, time.monotonic() - started), flush=True)
    print("Native regression checks passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
