#!/usr/bin/env python3
"""Run repository checks using only the standard library and temporary data."""
import ast
import os
from pathlib import Path
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]


def main():
    sources = sorted(ROOT.glob("*.py")) + sorted((ROOT / "scripts").glob("*.py")) + sorted((ROOT / "tests").glob("*.py"))
    for source in sources:
        ast.parse(source.read_text(encoding="utf-8"), filename=str(source))
    print("Python syntax: %d files OK" % len(sources), flush=True)
    with tempfile.TemporaryDirectory(prefix="macpulse-check-") as directory:
        env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1", MACPULSE_DIR=directory,
                   MACPULSE_CACHE_DIR=str(Path(directory) / "Caches"),
                   MACPULSE_LOG_DIR=str(Path(directory) / "Logs"))
        return subprocess.call([sys.executable, "-B", "-m", "unittest", "discover", "-s", "tests", "-v"],
                               cwd=ROOT, env=env)


if __name__ == "__main__":
    raise SystemExit(main())
