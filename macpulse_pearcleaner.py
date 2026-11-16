"""Build and invoke the original Pearcleaner Swift application search engine.

Association rules are executed by upstream AppPathFinder.findPathsCLI(), never
reimplemented in Python. The pinned reference files stay unmodified on disk.
"""
from __future__ import annotations

import fcntl
import hashlib
import json
import os
import platform
from pathlib import Path
import shutil
import subprocess
import tempfile


REVISION = "7724df7111bff82ae243301cf701992ef05ecf19"
ENGINE = "pearcleaner-swift"
ROOT = Path(__file__).resolve().parent
UPSTREAM = ROOT / "third_party" / "pearcleaner"
ADAPTER = ROOT / "app" / "pearcleaner"
UPSTREAM_SHA256 = {
    "AppPathsFetch.swift": "902952dd216791702ae57d494ffc04e4aafb0674eb7eec4995c4139a911672d5",
    "Locations.swift": "299de5c0a9a3a7ec4d3fa3a2409bf43637fba081e0c917ab1d24b0905ebc9002",
    "Conditions.swift": "cd8e61b2f4e167378186e9a55d6c9561f49d25988379d0692b618ffb958a5c34",
}


def _replace_once(source, old, new):
    if source.count(old) != 1:
        raise RuntimeError("Pinned Pearcleaner source does not match its build adapter")
    return source.replace(old, new, 1)


def adapted_finder_source():
    """Apply auditable dependency/runtime adapters; leave all search rules intact."""
    source = (UPSTREAM / "AppPathsFetch.swift").read_text()
    source = _replace_once(source, "import AlinFoundation\n", "")
    source = _replace_once(
        source,
        "FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: containerBundleIdentifier)",
        "engineGroupContainer(identifier: containerBundleIdentifier)",
    )
    source = _replace_once(
        source,
        'FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?.appendingPathComponent("Containers")',
        "engineContainersDirectory()",
    )
    source = _replace_once(
        source,
        "let home = FileManager.default.homeDirectoryForCurrentUser.path",
        "let home = URL(fileURLWithPath: engineRuntimeHome()).path",
    )
    source = _replace_once(
        source,
        "private func spotlightSupplementalPaths() -> [URL] {",
        "private func spotlightSupplementalPaths() -> [URL] {\n"
        "        if engineFixtureMode { return [] } // MacPulse isolated fixtures only",
    )
    return source


def _source_inputs():
    paths = [UPSTREAM / name for name in ("AppPathsFetch.swift", "Locations.swift", "Conditions.swift")]
    paths.extend(sorted(ADAPTER.glob("*.swift")))
    required = {"Adapter.swift", "main.swift", "UpstreamHelpers.swift", "UpstreamMetadata.swift"}
    if not required.issubset({path.name for path in paths}):
        raise RuntimeError("The Pearcleaner Swift engine source bundle is incomplete")
    for name, expected in UPSTREAM_SHA256.items():
        if hashlib.sha256((UPSTREAM / name).read_bytes()).hexdigest() != expected:
            raise RuntimeError("Pinned Pearcleaner reference source was modified: " + name)
    return paths


def source_fingerprint():
    digest = hashlib.sha256()
    digest.update((REVISION + platform.machine()).encode())
    # Include the transformation code itself so an adapter change rebuilds the engine.
    digest.update(Path(__file__).read_bytes())
    for path in _source_inputs():
        digest.update(str(path.relative_to(ROOT)).encode())
        digest.update(path.read_bytes())
    return digest.hexdigest()


def _binary_digest(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def ensure_engine(cache_dir):
    """Compile under a process lock and publish only a complete executable."""
    engine_dir = Path(cache_dir).expanduser() / "pearcleaner-engine"
    engine_dir.mkdir(parents=True, exist_ok=True)
    executable = engine_dir / "pearcleaner-scan"
    manifest = engine_dir / "source.json"
    with (engine_dir / "build.lock").open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        # 旧版本把 Swift 模块缓存（约 200 MB）长期留在这里；它只在编译时有用，现在放进编译用的临时目录。
        legacy_cache = engine_dir / "module-cache"
        if legacy_cache.is_dir() and not legacy_cache.is_symlink():
            shutil.rmtree(str(legacy_cache), ignore_errors=True)
        fingerprint = source_fingerprint()
        try:
            current = json.loads(manifest.read_text())
        except (OSError, ValueError):
            current = {}
        if current.get("fingerprint") == fingerprint and os.access(str(executable), os.X_OK):
            try:
                if current.get("binary_sha256") == _binary_digest(executable):
                    return str(executable)
            except OSError:
                pass
        swiftc = shutil.which("swiftc")
        if not swiftc:
            raise RuntimeError("Swift compiler is required to build the original Pearcleaner engine")
        with tempfile.TemporaryDirectory(prefix="build-", dir=str(engine_dir)) as staging:
            staging_path = Path(staging)
            generated = staging_path / "AppPathsFetch.swift"
            generated.write_text(adapted_finder_source())
            sources = [str(generated)]
            sources.extend(str(UPSTREAM / name) for name in ("Locations.swift", "Conditions.swift"))
            sources.extend(str(path) for path in sorted(ADAPTER.glob("*.swift")))
            staged_executable = staging_path / "pearcleaner-scan"
            command = [swiftc, "-O", "-swift-version", "5", "-module-cache-path",
                       str(staging_path / "module-cache"), *sources, "-o", str(staged_executable)]
            build = subprocess.run(command, capture_output=True, text=True, timeout=240)
            if build.returncode:
                raise RuntimeError("Pearcleaner Swift engine compilation failed:\n" + build.stderr[-16000:])
            staged_manifest = staging_path / "source.json"
            staged_manifest.write_text(json.dumps({"engine": ENGINE, "revision": REVISION,
                                                   "fingerprint": fingerprint,
                                                   "binary_sha256": _binary_digest(staged_executable)}, sort_keys=True))
            os.chmod(str(staged_executable), 0o755)
            os.replace(str(staged_executable), str(executable))
            os.replace(str(staged_manifest), str(manifest))
        return str(executable)


def _fixture_locations(test_locations, home, app_path):
    if isinstance(test_locations, dict):
        custom = {"apps": list(test_locations.get("apps", [])),
                  "reverse": list(test_locations.get("reverse", []))}
    elif isinstance(test_locations, (list, tuple)):
        custom = {"apps": list(test_locations), "reverse": []}
    else:
        raise ValueError("test_locations must contain explicit fixture locations")
    fixture_root = os.path.realpath(home)
    for path in [app_path, *custom["apps"], *custom["reverse"]]:
        if not isinstance(path, str) or not os.path.isabs(path):
            raise ValueError("Fixture paths must be absolute")
        resolved = os.path.realpath(path)
        if os.path.commonpath([fixture_root, resolved]) != fixture_root:
            raise ValueError("Fixture application and scan locations must stay inside the fixture home")
    return custom


def discover(app, *, cache_dir, home, sensitivity="strict", search_text_content=False,
             excluded_paths=(), test_locations=None):
    """Return upstream paths and the original app metadata used for matching.

    Production inspects app['path'] using extracted original Pearcleaner metadata
    code. Explicit app name/identifier/entitlement overrides apply only to fixtures.
    Fixtures use test_locations={'apps': [...], 'reverse': []} and never Spotlight.
    """
    if sensitivity not in ("strict", "enhanced", "deep"):
        raise ValueError("Unknown Pearcleaner sensitivity")
    if not isinstance(app, dict) or not os.path.isabs(str(app.get("path", ""))):
        raise ValueError("An absolute application path is required")
    home = os.fspath(home)
    if not os.path.isabs(home):
        raise ValueError("An absolute home path is required")
    request = {"app": app, "home": home, "sensitivity": sensitivity,
               "search_text_content": bool(search_text_content),
               "excluded_paths": list(excluded_paths)}
    if test_locations is not None:
        request["test_locations"] = _fixture_locations(test_locations, home, app["path"])
    executable = ensure_engine(cache_dir)
    result = subprocess.run([executable], input=json.dumps(request), capture_output=True,
                            text=True, timeout=180)
    if result.returncode:
        raise RuntimeError("Pearcleaner Swift engine failed: " + result.stderr[-4000:])
    try:
        response = json.loads(result.stdout)
    except ValueError as error:
        raise RuntimeError("Pearcleaner Swift engine returned invalid JSON") from error
    if not isinstance(response, dict):
        raise RuntimeError("Pearcleaner Swift engine returned an invalid response object")
    if not response.get("ok"):
        raise RuntimeError(str(response.get("error", "Pearcleaner scan failed")))
    if response.get("engine") != ENGINE or response.get("revision") != REVISION:
        raise RuntimeError("Unexpected Pearcleaner engine revision")
    return response
