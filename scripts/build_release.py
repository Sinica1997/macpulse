#!/usr/bin/env python3
"""Build a self-contained, ad-hoc-signed macOS application and download assets.

The Python runtime is pinned by SHA-256. No login, launchd registration,
Keychain change or application installation happens during a release build.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import platform
import plistlib
import posixpath
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
sys.dont_write_bytecode = True
import macpulse

PYTHON_RELEASE = "20261201"
PYTHON_VERSION = "3.13.18"
RUNTIMES = {
    "arm64": ("aarch64", "268742d897c489ab565f7d6d00079ddf27cf5960abae4901dfb9abe51a774474"),
    "x86_64": ("x86_64", "da5273ffab2c8ea9dcade58c3f9fbf9df8cc43c7838b7d1e65b0a00b8c2e4e06"),
}
MACHO_MAGIC = {bytes.fromhex(value) for value in (
    "feedface", "cefaedfe", "feedfacf", "cffaedfe", "cafebabe", "bebafeca", "cafebabf", "bfbafeca")}


def sha256(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def runtime_filename(arch):
    machine = RUNTIMES[arch][0]
    return "cpython-%s+%s-%s-apple-darwin-install_only_stripped.tar.gz" % (PYTHON_VERSION, PYTHON_RELEASE, machine)


def runtime_archive(arch, supplied=None):
    filename = runtime_filename(arch)
    expected = RUNTIMES[arch][1]
    cache = ROOT / ".build/runtime-cache"
    cache.mkdir(parents=True, exist_ok=True)
    target = Path(supplied).expanduser().absolute() if supplied else cache / filename
    if not target.is_file():
        if supplied:
            raise RuntimeError("Runtime archive does not exist: %s" % target)
        url = "https://github.com/astral-sh/python-build-standalone/releases/download/%s/%s" % (PYTHON_RELEASE, filename.replace("+", "%2B"))
        print("Downloading pinned CPython runtime: %s" % filename, flush=True)
        temporary = target.with_suffix(target.suffix + ".partial")
        try:
            with urllib.request.urlopen(url, timeout=90) as response, temporary.open("wb") as output:
                shutil.copyfileobj(response, output)
            if sha256(temporary) != expected:
                raise RuntimeError("Downloaded Python runtime SHA-256 does not match the pinned release")
            os.replace(temporary, target)
        finally:
            temporary.unlink(missing_ok=True)
    if sha256(target) != expected:
        raise RuntimeError("Python runtime SHA-256 mismatch: %s" % target)
    return target


def extract_runtime(archive, destination):
    """Only unpack regular files and internal relative links below python/."""
    with tarfile.open(archive, "r:gz") as source:
        members = source.getmembers()
        for entry in members:
            name = PurePosixPath(entry.name)
            if name.is_absolute() or not name.parts or name.parts[0] != "python" or ".." in name.parts:
                raise RuntimeError("Unsafe Python archive member: %s" % entry.name)
            if not (entry.isdir() or entry.isfile() or entry.issym() or entry.islnk()):
                raise RuntimeError("Unsupported Python archive member: %s" % entry.name)
            if entry.issym() or entry.islnk():
                target = entry.linkname if entry.islnk() else posixpath.join(posixpath.dirname(entry.name), entry.linkname)
                target = PurePosixPath(posixpath.normpath(target))
                if target.is_absolute() or not target.parts or target.parts[0] != "python" or ".." in target.parts:
                    raise RuntimeError("Python archive link leaves the runtime: %s" % entry.name)
        source.extractall(destination, members=members)


def run(command):
    subprocess.run([os.fspath(item) for item in command], check=True)


def native_source_hashes():
    sources = set(macpulse.app_sources() + macpulse.widget_sources()) | {macpulse.MONITOR_SRC, macpulse.WATCHER_SRC}
    return {str(Path(path).relative_to(ROOT)): sha256(path) for path in sorted(sources)}


def compile_native(arch, app, workspace):
    inputs = native_source_hashes()
    compiler = shutil.which("swiftc")
    if not compiler:
        raise RuntimeError("Xcode Command Line Tools are required to create release binaries")
    module_cache = ROOT / ".build/module-cache"
    module_cache.mkdir(parents=True, exist_ok=True)
    common = [compiler, "-O", "-swift-version", "5", "-target", "%s-apple-macos13.0" % arch,
              "-module-cache-path", module_cache]
    executable = app / "Contents/MacOS/MacPulse"
    executable.parent.mkdir(parents=True, exist_ok=True)
    print("Compiling native %s application…" % arch, flush=True)
    run([*common, "-module-name", "MacPulse", *macpulse.app_sources(), "-o", executable])
    binaries = app / "Contents/Resources/backend/bin"
    binaries.mkdir(parents=True, exist_ok=True)
    monitor_entry = workspace / "main.swift"
    monitor_entry.write_text(Path(macpulse.HARDWARE_SRC).read_text() + "\n" + Path(macpulse.MONITOR_SRC).read_text())
    print("Compiling native helpers…", flush=True)
    run([*common, monitor_entry, "-o", binaries / "mpmon"])
    run([*common, macpulse.WATCHER_SRC, "-o", binaries / "mpwatch"])
    macpulse.build_widget_extension(app, arch=arch)
    if native_source_hashes() != inputs:
        raise RuntimeError("Native source changed while compiling; build from a frozen source checkout")
    manifest = app / "Contents/Resources/NATIVE_SOURCE_SHA256.json"
    manifest.write_text(json.dumps({"architecture": arch, "sources": inputs}, sort_keys=True, indent=2) + "\n")


def sign_bundle(app):
    native_files = []
    for path in app.rglob("*"):
        if path.is_symlink() or not path.is_file():
            continue
        with path.open("rb") as source:
            magic = source.read(4)
        if magic in MACHO_MAGIC:
            native_files.append(path)
    for path in sorted(native_files, key=lambda item: len(item.parts), reverse=True):
        run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", path])
    macpulse.sign_widget_extension(app)
    run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", "--entitlements",
         app / "Contents/Resources/MacPulseWidgetHost.entitlements", app])
    run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app])


def release_info(version, arch):
    info = macpulse.agent_bundle_info()
    # Release bundles never inherit the developer's data directories or paths.
    for key in list(info):
        if key.startswith("MacPulse") and key != "MacPulseWidgetGroup":
            info.pop(key)
    info.update(macpulse.bundle_version_fields(version))
    info.update(MacPulseBundledBackend=True, MacPulseReleaseArchitecture=arch,
                MacPulsePythonVersion=PYTHON_VERSION)
    return info


def populate_resources(app, version, arch):
    resources = app / "Contents/Resources"
    backend = resources / "backend"
    backend.mkdir(parents=True, exist_ok=True)
    sources = {path.name: sha256(path) for path in ROOT.glob("macpulse*.py")}
    for path in sorted(ROOT.glob("macpulse*.py")):
        shutil.copy2(path, backend / path.name)
    if {path.name: sha256(path) for path in ROOT.glob("macpulse*.py")} != sources:
        raise RuntimeError("Backend source changed while copying; build from a frozen source checkout")
    for name, digest in sources.items():
        if sha256(backend / name) != digest:
            raise RuntimeError("Backend source changed during resource packaging: %s" % name)
    (resources / "BACKEND_SOURCE_SHA256.json").write_text(json.dumps(sources, sort_keys=True, indent=2) + "\n")
    for name in ("LICENSE", "THIRD_PARTY_NOTICES.txt"):
        shutil.copy2(ROOT / name, resources / name)
    shutil.copy2(ROOT / "third_party/python/LICENSES.txt", resources / "PYTHON_LICENSES.txt")
    shutil.copy2(ROOT / "assets/AppIcon.icns", resources / "AppIcon.icns")
    shutil.copy2(ROOT / "LICENSE", backend / "LICENSE")
    shutil.copy2(ROOT / "THIRD_PARTY_NOTICES.txt", backend / "THIRD_PARTY_NOTICES.txt")
    (resources / "PYTHON_RUNTIME.txt").write_text(
        "CPython %s, python-build-standalone %s\n"
        "Source: https://github.com/astral-sh/python-build-standalone\n"
        "Runtime archive: %s\nSHA-256: %s\n"
        "The Python runtime and its bundled dependencies retain their own licenses.\n"
        "Complete dependency texts are included in PYTHON_LICENSES.txt,\n"
        "python/lib/python3.13/LICENSE.txt and the runtime's other license files.\n"
        "MacPulse's MIT license does not replace these component licenses.\n"
        % (PYTHON_VERSION, PYTHON_RELEASE, runtime_filename(arch), RUNTIMES[arch][1]))
    with (app / "Contents/Info.plist").open("wb") as output:
        plistlib.dump(release_info(version, arch), output, sort_keys=True)
    widget_info = app / "Contents/PlugIns/MacPulseWidget.appex/Contents/Info.plist"
    with widget_info.open("rb") as source:
        fields = plistlib.load(source)
    fields.update(macpulse.bundle_version_fields(version))
    with widget_info.open("wb") as output:
        plistlib.dump(fields, output, sort_keys=True)


def verify_relocation(app, arch, workspace):
    """Launch only the non-mutating backend command with isolated data."""
    if arch != platform.machine():
        print("Cross-built %s: runtime execution check requires that architecture." % arch, flush=True)
        return
    relocated = workspace / "relocation check" / "MacPulse.app"
    relocated.parent.mkdir()
    shutil.move(app, relocated)
    try:
        data = workspace / "smoke-data"
        data.mkdir()
        stale_paths = data / "app.json"
        stale_paths.write_text('{"python":"/missing/old-python","script":"/missing/old-checkout/macpulse.py"}')
        original_paths = stale_paths.read_bytes()
        environment = dict(os.environ, MACPULSE_DIR=str(data), MACPULSE_CACHE_DIR=str(data / "Caches"),
                           MACPULSE_LOG_DIR=str(data / "Logs"), PYTHONDONTWRITEBYTECODE="1",
                           CFFIXED_USER_HOME=str(workspace / "smoke-home"),
                           PYTHONHOME="/missing/system-python", PYTHONPATH="/missing/site-packages",
                           PYTHONSAFEPATH="1", PYTHONPLATLIBDIR="missing-libs", PYTHONINSPECT="1")
        result = subprocess.run([str(relocated / "Contents/MacOS/MacPulse"), "storage"],
                                env=environment, text=True, capture_output=True, timeout=30)
        if result.returncode or str(data) not in result.stdout or list(data.iterdir()) != [stale_paths] or stale_paths.read_bytes() != original_paths:
            raise RuntimeError("Relocated application backend smoke test failed: %s" % (result.stderr or result.stdout))
        print("Relocated application + embedded Python: OK", flush=True)
    finally:
        shutil.move(relocated, app)


def build_release(version, arch, output, runtime=None, skip_dmg=False, native_app=None):
    macpulse.bundle_version_fields(version)
    output = Path(output).expanduser().absolute()
    output.mkdir(parents=True, exist_ok=True)
    name = "MacPulse-%s-%s" % (version, arch)
    app_output = output / (name + ".app")
    zip_output = output / (name + ".zip")
    dmg_output = output / (name + ".dmg")
    for path in (app_output, zip_output, dmg_output):
        if path.exists() or path.is_symlink():
            raise RuntimeError("Release output already exists: %s" % path)
    archive = runtime_archive(arch, runtime)
    with tempfile.TemporaryDirectory(prefix="macpulse-release-", dir=output) as temporary:
        workspace = Path(temporary)
        app = workspace / "MacPulse.app"
        if native_app:
            manifest_path = Path(native_app) / "Contents/Resources/NATIVE_SOURCE_SHA256.json"
            manifest = json.loads(manifest_path.read_text())
            if manifest.get("architecture") != arch or manifest.get("sources") != native_source_hashes():
                raise RuntimeError("Precompiled native binaries do not match the current frozen source")
            for relative in ("Contents/MacOS/MacPulse", "Contents/Resources/backend/bin/mpmon", "Contents/Resources/backend/bin/mpwatch"):
                source = Path(native_app) / relative
                run(["/usr/bin/lipo", source, "-verify_arch", arch])
                destination = app / relative
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(source, destination)
            widget = "Contents/PlugIns/MacPulseWidget.appex"
            run(["/usr/bin/lipo", Path(native_app) / widget / "Contents/MacOS/MacPulseWidget", "-verify_arch", arch])
            shutil.copytree(Path(native_app) / widget, app / widget, symlinks=True)
            entitlement = "Contents/Resources/MacPulseWidgetHost.entitlements"
            shutil.copy2(Path(native_app) / entitlement, app / entitlement)
            shutil.copy2(manifest_path, app / "Contents/Resources/NATIVE_SOURCE_SHA256.json")
        else:
            compile_native(arch, app, workspace)
        populate_resources(app, version, arch)
        extract_runtime(archive, app / "Contents/Resources")
        runtime_license = app / "Contents/Resources/python/lib/python3.13/LICENSE.txt"
        if not runtime_license.is_file():
            raise RuntimeError("Python runtime license is missing")
        sign_bundle(app)
        verify_relocation(app, arch, workspace)
        staged_zip = workspace / zip_output.name
        staged_dmg = workspace / dmg_output.name
        run(["/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, staged_zip])
        if not skip_dmg:
            disk = workspace / "disk"
            disk.mkdir()
            shutil.copytree(app, disk / "MacPulse.app", symlinks=True)
            (disk / "Applications").symlink_to("/Applications", target_is_directory=True)
            (disk / "Install.txt").write_text(
                "MacPulse %s / %s\n\n"
                "Drag MacPulse.app to Applications, then open it from Applications.\n"
                "Python and the storage backend are included; no developer tools are needed.\n"
                "This community build is ad-hoc signed and is not Apple-notarized.\n"
                "Use macOS Privacy & Security to approve opening it if macOS requests it.\n"
                "Do not disable Gatekeeper or grant permissions to another application.\n\n"
                "将 MacPulse.app 拖入 Applications 后，从应用程序打开。\n"
                "已内置 Python，无需安装开发工具。当前版本未经过 Apple 公证。\n"
                % (version, arch))
            run(["/usr/bin/hdiutil", "create", "-volname", "MacPulse %s" % version,
                 "-srcfolder", disk, "-ov", "-format", "UDZO", staged_dmg])
        os.replace(app, app_output)
        os.replace(staged_zip, zip_output)
        if not skip_dmg:
            os.replace(staged_dmg, dmg_output)
    checksums = output / (name + ".sha256")
    assets = [zip_output] + ([] if skip_dmg else [dmg_output])
    checksums.write_text("".join("%s  %s\n" % (sha256(path), path.name) for path in assets))
    print("Release assets:\n" + "\n".join(str(path) for path in assets + [checksums]), flush=True)
    return assets


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", required=True)
    parser.add_argument("--arch", choices=sorted(RUNTIMES), default=platform.machine())
    parser.add_argument("--output-dir", type=Path, default=ROOT / ".build/releases")
    parser.add_argument("--runtime-archive", type=Path)
    parser.add_argument("--native-app", type=Path, help="Reuse previously compiled native binaries after checking their architecture")
    parser.add_argument("--skip-dmg", action="store_true")
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("Release builds require macOS and Xcode Command Line Tools")
    build_release(args.version, args.arch, args.output_dir, args.runtime_archive, args.skip_dmg, args.native_app)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
