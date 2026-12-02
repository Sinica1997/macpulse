"""Conservative application-file discovery using macOS directory conventions.

This is MacPulse's own metadata-only implementation. It does not use Spotlight,
read document contents, execute application code or depend on another cleaner.
Only exact file names in explicit application-data locations are considered.
Discovery never deletes files; macpulse_apps validates and protects its results.
"""
from __future__ import annotations

import os
from pathlib import Path
import plistlib
import stat


ENGINE = "macpulse-local"
REVISION = "1"

# These are application data locations documented by macOS, not search roots
# for recursive/fuzzy matching. Shared containers and services are excluded.
IDENTIFIER_LOCATIONS = {
    "Application Support": ("",),
    "Caches": ("",),
    "Preferences": (".plist",),
    "Logs": ("", ".log"),
    "Saved Application State": (".savedState",),
    "Containers": ("",),
    "Application Scripts": ("",),
    "HTTPStorages": ("", ".binarycookies"),
    "WebKit": ("",),
}
SYSTEM_LOCATIONS = {"Application Support", "Caches", "Preferences", "Logs"}
NAME_LOCATIONS = {"Application Support", "Caches", "Logs"}


def _unlinked(path):
    """No links in any component; missing leaf paths are simply not candidates."""
    for part in (path, *path.parents):
        try:
            if stat.S_ISLNK(part.lstat().st_mode):
                return False
        except FileNotFoundError:
            continue
        except OSError:
            return False
    return True


def _metadata(path):
    if not _unlinked(path):
        return {}
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))
        with os.fdopen(fd, "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                return {}
            data = stream.read(2_000_001)
        if len(data) > 2_000_000:
            return {}
        value = plistlib.loads(data)
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError, plistlib.InvalidFileException):
        return {}


def _component(value):
    return (isinstance(value, str) and bool(value.strip()) and len(value) <= 255
            and value not in (".", "..") and "/" not in value and "\0" not in value)


def discover(app, *, home, cache_dir=None, sensitivity="strict",
             search_text_content=False, excluded_paths=(), system_library="/Library"):
    """Return exact, bounded candidates compatible with the cleaner protocol.

    Strict uses the full bundle identifier. Enhanced also considers the exact
    application name in dedicated data/cache/log directories; deep adds exact
    names under ~/.config. Name-based results require manual review. Existing
    content-search preferences are accepted for migration but never executed.
    """
    if sensitivity not in ("strict", "enhanced", "deep"):
        raise ValueError("Unknown application discovery sensitivity")
    if not isinstance(app, dict) or not os.path.isabs(str(app.get("path", ""))):
        raise ValueError("An absolute application path is required")
    if not os.path.isabs(os.fspath(home)) or not os.path.isabs(os.fspath(system_library)):
        raise ValueError("Absolute home and system library paths are required")
    path = Path(os.path.abspath(app["path"]))
    if path.suffix.casefold() != ".app" or not _unlinked(path) or not path.is_dir():
        raise ValueError("Application must be a real, unlinked .app directory")
    bundle = Path(os.path.abspath(app.get("bundle_path") or path))
    if bundle != path and path not in bundle.parents:
        raise ValueError("Application metadata must remain inside its bundle")
    info = _metadata(bundle / "Contents/Info.plist")
    if not info:
        raise ValueError("Application Info.plist could not be read safely")
    identifier = info.get("CFBundleIdentifier", "")
    if not _component(identifier) or "." not in identifier:
        identifier = ""
    name = next((value for value in (info.get("CFBundleDisplayName"), info.get("CFBundleName"), path.stem)
                 if _component(value)), path.stem)
    names = {value for value in (name, info.get("CFBundleName"), path.stem) if _component(value)}
    excluded = [Path(os.path.abspath(os.path.expanduser(os.fspath(p)))) for p in excluded_paths]
    paths, matches, warnings = [], {}, []

    def add(candidate, confidence, reason, *, name_match=False):
        if any(candidate == blocked or blocked in candidate.parents or candidate in blocked.parents
               for blocked in excluded):
            return
        try:
            if not _unlinked(candidate):
                return
            mode = candidate.lstat().st_mode
            if not (stat.S_ISREG(mode) or stat.S_ISDIR(mode)):
                return
        except FileNotFoundError:
            return
        except OSError:
            warnings.append("无法读取候选路径，结果可能不完整：" + str(candidate))
            return
        key = str(candidate)
        if key not in matches:
            paths.append(key)
            matches[key] = {"confidence": confidence, "evidence": [reason],
                            "owner_identifier": identifier.casefold(), "name_match": name_match}

    add(path, "high", "所选应用的原始程序包")
    libraries = (Path(home) / "Library", Path(system_library))
    if identifier:
        for library in libraries:
            for location, suffixes in IDENTIFIER_LOCATIONS.items():
                if library == Path(system_library) and location not in SYSTEM_LOCATIONS:
                    continue
                for suffix in suffixes:
                    add(library / location / (identifier + suffix), "high",
                        "候选名称与完整 Bundle ID 精确一致：" + identifier)
    else:
        warnings.append("未能确认完整 Bundle ID；只列出应用本体，不推测关联数据。")
    if identifier and sensitivity in ("enhanced", "deep"):
        for location in sorted(NAME_LOCATIONS):
            for token in sorted(names):
                add(Path(home) / "Library" / location / token, "low",
                    "名称与应用名称精确一致；名称相同仍可能属于其他软件，请手动核实", name_match=True)
    if identifier and sensitivity == "deep":
        for token in sorted(names | {identifier}):
            add(Path(home) / ".config" / token, "low",
                "配置目录名称精确一致；配置可能含用户数据，请手动核实", name_match=True)
    if search_text_content:
        warnings.append("内容索引搜索已停用；当前扫描器仅检查明确位置的名称和程序包元数据。")
    return {"ok": True, "engine": ENGINE, "revision": REVISION,
            "paths": sorted(paths), "matches": matches, "warnings": warnings,
            "sensitivity": sensitivity, "search_text_content": False,
            "spotlight_enabled": False, "location_count": len(IDENTIFIER_LOCATIONS),
            "selected_path": str(path),
            "app": {"path": str(path), "name": name, "bundle_id": identifier}}
