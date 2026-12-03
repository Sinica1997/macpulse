"""Cache candidates and application labels from existing storage measurements.

Target locations and Spotify/Gradle exclusions were reviewed against MacSai
afc252e8d7eaf641d3ae9bc65e5b7660e8603ee2. Detection uses MacPulse snapshots.
"""
from __future__ import annotations

import fnmatch
import json
import os
import re
from pathlib import Path

from macpulse_app_growth import within
from macpulse_apps import normalized, unlinked_path


SYSTEM_CATEGORY = "系统缓存与日志"
INSTALLER_CATEGORY = "安装包与归档"
LOG_EXTENSIONS = {"log", "txt", "crash", "diag", "ips", "gz"}
ELECTRON_CACHES = {
    "Cache", "Code Cache", "GPUCache", "CachedData", "CachedProfilesData",
    "ShaderCache", "GrShaderCache", "DawnGraphiteCache", "DawnWebGPUCache",
    "GraphiteDawnCache", "GPUPersistentCache", "component_crx_cache", "extensions_crx_cache",
}


def cleanup_application_category(app):
    """Keep every measured location for an application in its owning category."""
    identifier = str(app.get("bundle_id") or app.get("app_bundle_id") or "").casefold()
    name = str(app.get("name") or app.get("app_name") or "").casefold()
    path = str(app.get("path") or app.get("app_path") or "").casefold()
    if identifier == "com.apple.dt.xcode" or name == "xcode":
        return "Xcode"
    if identifier.startswith(("com.docker.", "com.parallels.", "com.vmware.", "com.utmapp.")):
        return "容器与虚拟机"
    developer_ids = ("com.microsoft.vscode", "com.visualstudio.code", "com.vscodium", "com.todesktop.230313mzl4w4u92",
                     "com.exafunction.windsurf", "dev.zed.", "com.jetbrains.", "com.sublimetext.", "com.panic.nova")
    developer_names = {"code", "visual studio code", "visual studio code - insiders", "vs code", "vs code insiders",
                       "cursor", "vscodium", "windsurf", "zed", "sublime text", "nova"}
    if identifier.startswith(developer_ids) or name in developer_names or Path(path).stem in developer_names:
        return "开发工具"
    return "应用"


def editor_extension_hints(cur, minimum_kb, home, apps, excluded=(), rules=()):
    """Offer superseded extension versions and downloaded packages under Code."""
    home = str(home)
    disabled = disabled_patterns(rules)
    found = {}
    pattern = re.compile(r"^(.+?)-(\d+(?:\.\d+){1,3})(?:-((?:darwin|linux|win32|alpine|web)[a-z0-9_-]*))?$", re.I)
    for folder, support, identifier, title in (
            (".vscode", "Code", "com.microsoft.VSCode", "Code"),
            (".vscode-insiders", "Code - Insiders", "com.microsoft.VSCodeInsiders", "Code - Insiders")):
        installed = home + "/" + folder + "/extensions"
        owner = next((app for app in apps if str(app.get("bundle_id", "")).casefold() == identifier.casefold()),
                     {"name": title, "path": "", "bundle_id": identifier})
        names = {Path(path).name for path in cur if os.path.dirname(path) == installed}
        # Read only the directory listing, so a smaller new version omitted from the
        # snapshot still prevents the latest measured version being called obsolete.
        if unlinked_path(installed):
            try:
                with os.scandir(installed) as stream:
                    names.update(entry.name for entry in stream if entry.is_dir(follow_symlinks=False))
            except OSError:
                pass
        active = set()
        manifest = installed + "/extensions.json"
        if unlinked_path(manifest):
            try:
                with open(manifest, encoding="utf-8") as stream:
                    entries = json.load(stream)
                for entry in entries if isinstance(entries, list) else []:
                    if not isinstance(entry, dict):
                        continue
                    location = entry.get("relativeLocation")
                    if not location and isinstance(entry.get("location"), dict):
                        location = entry["location"].get("path")
                    if isinstance(location, str):
                        active.add(Path(location).name)
            except (OSError, ValueError):
                pass
        versions = {}
        parsed = {}
        for name in names:
            if not unlinked_path(installed + "/" + name):
                continue
            match = pattern.fullmatch(name)
            if match:
                key = (match[1].casefold(), (match[3] or "").casefold())
                version = tuple(int(part) for part in match[2].split("."))
                parsed[name] = key, version
                versions[key] = max(versions.get(key, version), version)
        cache_roots = [home + "/Library/Application Support/" + support + "/" + name
                       for name in ("CachedExtensionVSIXs", "CachedExtensions")]
        for path, (kb, is_file) in cur.items():
            if kb < minimum_kb or disabled_path(path, disabled) or any(within(path, own) for own in excluded):
                continue
            name = Path(path).name
            old = (os.path.dirname(path) == installed and not is_file and name not in active and name in parsed
                   and parsed[name][1] < versions[parsed[name][0]])
            download = path in cache_roots
            if not old and not download or not unlinked_path(path):
                continue
            note = ("已检测到同一平台的更新版本，当前扩展清单未引用此版本。退出 Code 后清理；需要回退时可重新安装。" if old else
                    "编辑器下载的扩展安装缓存，退出 Code 后可清理，之后按需重新下载。")
            found[path] = [path, kb, "旧扩展 · " + name if old else "扩展安装包缓存", note, "开发工具",
                           {key: owner.get(key, "") for key in ("name", "path", "bundle_id")}, bool(is_file)]
    return found


def disabled_patterns(rules):
    patterns = []
    for rule in rules:
        if not rule.get("enabled", True):
            pattern = os.path.expanduser(rule["path"])
            try:
                re.compile(fnmatch.translate(pattern))
                patterns.append(pattern)
            except re.error:
                continue
    return patterns


def disabled_path(path, patterns):
    parent = path
    while parent != "/":
        if any(fnmatch.fnmatchcase(parent, pattern) for pattern in patterns):
            return True
        parent = os.path.dirname(parent)
    return any(not any(char in pattern for char in "*?[") and within(pattern, path) for pattern in patterns)


class CleanupApplicationIndex:
    """Resolve exact app identifiers/names and their helper-directory suffixes."""

    def __init__(self, apps, home):
        self.home = str(home)
        self.apps = {app["path"]: app for app in apps if app.get("path") and app.get("name")}
        self.identifiers = {}
        self.names = {}
        for key, app in self.apps.items():
            identifier = app.get("bundle_id", "").casefold()
            if identifier:
                self.identifiers.setdefault(identifier, set()).add(key)
            aliases = {"com.microsoft.vscode": ("Code", "VS Code"),
                       "com.microsoft.vscodeinsiders": ("Code - Insiders", "VS Code Insiders")}.get(identifier, ())
            for name in (app["name"], Path(key).stem, app.get("executable", ""), *aliases):
                if name:
                    self.names.setdefault(normalized(name), set()).add(key)

    def _unique(self, matches):
        if len(matches) != 1:
            return None
        return self.apps[next(iter(matches))]

    def _token(self, token):
        token = token.casefold()
        exact = self.identifiers.get(token)
        if exact:
            return self._unique(exact)
        if token.startswith("group."):
            token = token[6:]
        elif re.match(r"^[a-z0-9]{10}\.", token):
            token = token.split(".", 1)[1]
        # Updaters and helpers retain the owning app's complete bundle ID.
        matches = set()
        longest = 0
        for identifier, paths in self.identifiers.items():
            if token == identifier or token.startswith(identifier + "."):
                if len(identifier) > longest:
                    matches, longest = set(paths), len(identifier)
                elif len(identifier) == longest:
                    matches.update(paths)
        if matches:
            return self._unique(matches)
        for suffix in (".savedstate", ".plist", ".log", ".crash", ".ips"):
            if token.endswith(suffix):
                token = token[:-len(suffix)]
                break
        return self._unique(self.names.get(normalized(token), set()))

    def resolve(self, path, rule=None):
        components = []
        for base in (self.home + "/Library", "/Library"):
            if within(path, base) and path != base:
                parts = path[len(base) + 1:].split("/")
                if parts[0] in ("Caches", "Logs", "Containers", "Group Containers", "Application Support", "Saved Application State", "Developer"):
                    components = parts[1:3]
                break
        for token in components:
            owner = self._token(token)
            if owner:
                return owner
        # Vendor/app nesting and dedicated helper names, e.g. Microsoft/EdgeUpdater and LarkShell.
        for token in [" ".join(components), *components]:
            base = re.sub(r"(?:[ ._-]?(?:Updater|ShipIt|Helper|Shell))$", "", token, flags=re.I)
            owner = self._token(base)
            if owner:
                return owner
        if rule:
            identifier = str(rule.get("app_bundle_id") or "").casefold()
            if identifier:
                return self._unique(self.identifiers.get(identifier, set()))
            return self._unique(self.names.get(normalized(rule.get("app_name", "")), set()))
        return None


def ordinary_hints(cur, minimum_kb, home, rules, excluded=()):
    """Recognize app cache roots and log entries without walking data trees again."""
    home = str(home)
    user_caches = home + "/Library/Caches"
    user_logs = home + "/Library/Logs"
    scopes = {
        user_caches: ("缓存", "应用"),
        "/Library/Caches": ("系统缓存", SYSTEM_CATEGORY),
        user_logs: ("日志", "应用"),
        "/Library/Logs": ("系统日志", SYSTEM_CATEGORY),
        "/private/var/log": ("系统日志", SYSTEM_CATEGORY),
        "/var/log": ("系统日志", SYSTEM_CATEGORY),
    }
    disabled = disabled_patterns(rules)
    enabled = {os.path.expanduser(rule["path"]): rule.get("enabled", True) for rule in rules}

    def blocked(path):
        if disabled_path(path, disabled):
            return True
        return any(within(path, own) or within(own, path) for own in excluded if own)

    # Sandboxed applications keep their standard caches and logs inside their container.
    for path, (_, is_file) in cur.items():
        if is_file or not path.endswith(("/Library/Caches", "/Library/Logs")):
            continue
        if path.startswith((home + "/Library/Containers/", home + "/Library/Group Containers/")):
            log = path.endswith("/Logs")
            if enabled.get(user_logs if log else user_caches, True):
                scopes[path] = ("运行日志" if log else "沙盒缓存", "应用")

    out = {}
    for path, (kb, is_file) in cur.items():
        if kb < minimum_kb:
            continue
        parent = os.path.dirname(path)
        scope = scopes.get(parent)
        # Sandbox caches form one application entry, including small nested files.
        if path in scopes and path not in (user_caches, user_logs, "/Library/Caches", "/Library/Logs", "/private/var/log", "/var/log"):
            scope = scopes[path]
        elif parent.startswith((home + "/Library/Containers/", home + "/Library/Group Containers/")) and parent in scopes:
            continue
        # Known Electron cache subdirectories are safe to identify under app support.
        support = home + "/Library/Application Support/"
        relative = path[len(support):].split("/") if path.startswith(support) else []
        wrappers = relative[1:-1]
        electron_layout = all(part in ("Default", "Service Worker") or part.startswith("Profile ") for part in wrappers)
        if not scope and not is_file and 2 <= len(relative) <= 4 and electron_layout:
            if relative[-1] in ELECTRON_CACHES or relative[-2:] in (["Service Worker", "CacheStorage"], ["Service Worker", "ScriptCache"]):
                if enabled.get(user_caches, True):
                    scope = ("应用缓存", "应用")
        if not scope or not enabled.get(parent, True) or blocked(path):
            continue
        if path.startswith(user_caches + "/") and Path(path).name.casefold().startswith(("com.spotify.client", "org.gradle")):
            continue
        kind, category = scope
        if is_file and "日志" in kind and Path(path).suffix.lower().lstrip(".") not in LOG_EXTENSIONS:
            continue
        checked_path = "/private" + path if path.startswith("/var/log/") else path
        if not unlinked_path(checked_path):
            continue
        note = ("退出对应应用后清理旧日志；保留排查问题所需的近期记录。" if "日志" in kind else
                "退出对应应用后清理，缓存会在需要时重新生成。")
        if category == SYSTEM_CATEGORY:
            note = "由系统或后台服务生成；清理前核对用途与权限。"
        out[path] = [path, kb, Path(path).name + " · " + kind, note, category, {}, bool(is_file)]
    return out, set(scopes)


def installer_hints(cur, minimum_kb, home, excluded=(), rules=()):
    home = str(home)
    packages = {
        ".dmg": "macOS 磁盘镜像", ".pkg": "macOS 安装包", ".mpkg": "macOS 安装包", ".xip": "Apple 签名归档",
        ".iso": "光盘镜像", ".ipsw": "Apple 固件包", ".app": "下载的应用程序包",
        ".exe": "Windows 可执行文件", ".msi": "Windows 安装包", ".msix": "Windows 安装包",
        ".appx": "Windows 应用包", ".appxbundle": "Windows 应用包", ".msixbundle": "Windows 应用包",
        ".apk": "Android 安装包", ".apks": "Android 安装包", ".xapk": "Android 安装包", ".aab": "Android 应用包",
        ".ipa": "iOS 应用包", ".deb": "Debian 软件包", ".rpm": "RPM 软件包", ".appimage": "Linux 应用程序包",
        ".cab": "Windows 安装资源包", ".msu": "Windows 更新包", ".msp": "Windows 更新包",
        ".snap": "Linux 软件包", ".flatpak": "Linux 软件包", ".jar": "Java 应用归档",
        ".whl": "Python 软件包", ".egg": "Python 软件包", ".vsix": "编辑器扩展包", ".crx": "浏览器扩展包",
    }
    archives = (".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".zip", ".7z", ".rar", ".tar", ".tgz", ".tbz2", ".txz", ".tzst", ".gz", ".bz2", ".xz", ".zst")
    found = {}
    disabled = disabled_patterns(rules)
    for path, (kb, is_file) in cur.items():
        if kb < minimum_kb or not path.startswith(home + "/"):
            continue
        if not any(within(path, home + "/" + folder) for folder in ("Downloads", "Desktop")):
            continue
        if disabled_path(path, disabled) or any(within(path, own) for own in excluded) or any(part.lower().endswith((".app", ".pkg", ".mpkg")) for part in Path(path).parts[:-1]):
            continue
        suffix = Path(path).suffix.lower()
        kind = packages.get(suffix)
        archive = not kind and path.lower().endswith(archives)
        if not kind and not archive or not is_file and suffix not in (".app", ".pkg", ".mpkg"):
            continue
        if not unlinked_path(path):
            continue
        note = "压缩归档，可能包含安装文件或个人资料，请先核对内容。" if archive else "核对是否已安装及是否需要保留此文件，清理后可能需要重新下载。"
        if suffix in (".dmg", ".iso"):
            note = "磁盘镜像可能包含软件或其他文件，核对内容并推出已挂载的镜像后再清理。"
        if suffix == ".exe":
            note = "可能是安装程序或可直接运行的软件，请核对用途。"
        found[path] = [path, kb, Path(path).name, ("压缩归档" if archive else kind) + " · " + note, INSTALLER_CATEGORY, {}, bool(is_file)]
    return found


def cleanup_hints(cur, minimum_kb, home, rules, matched, apps, excluded=()):
    automatic, scopes = ordinary_hints(cur, minimum_kb, home, rules, excluded)
    automatic.update(installer_hints(cur, minimum_kb, home, excluded, rules))
    editor_hints = editor_extension_hints(cur, minimum_kb, home, apps, excluded, rules)
    automatic.update(editor_hints)
    scopes.add(str(home) + "/Downloads")
    index = CleanupApplicationIndex(apps, home)
    # Vendor folders such as Caches/Google can contain several independently owned apps.
    unidentified = {path for path, row in automatic.items() if not row[6] and not index.resolve(path)}
    children = {}
    for path, (kb, is_file) in cur.items():
        parent = os.path.dirname(path)
        if parent in unidentified and kb >= minimum_kb and not is_file:
            children.setdefault(parent, []).append(path)
    for parent, paths in children.items():
        if any(index.resolve(path) for path in paths):
            row = automatic.pop(parent)
            for path in paths:
                if unlinked_path(path):
                    automatic[path] = [path, cur[path][0], Path(path).name + " · " + row[2].split(" · ")[-1],
                                       row[3], row[4], {}, False]
    # Keep specific personal descriptions when automatic detection finds the same path.
    for row in matched:
        if row[0] not in scopes or row[0] in automatic:
            editor = editor_hints.get(row[0])
            automatic[row[0]] = list(row[:5]) + [editor[5] if editor else {}, bool(cur[row[0]][1])]
    compiled = []
    for rule in rules:
        if rule.get("enabled", True):
            try:
                compiled.append((re.compile(fnmatch.translate(os.path.expanduser(rule["path"]))).match, rule))
            except re.error:
                continue
    for path, row in automatic.items():
        rule = next((rule for match, rule in compiled if match(path)), None)
        owner = row[5] or index.resolve(path, rule)
        if owner:
            row[5] = {key: owner.get(key, "") for key in ("name", "path", "bundle_id")}
            row[4] = cleanup_application_category(owner)
            if rule is None and path not in editor_hints and " · " in row[2]:
                row[2] = row[2].rsplit(" · ", 1)[1]
            for prefix in (owner["name"], Path(owner.get("path", "")).stem):
                if row[2].startswith(prefix) and row[2] != prefix:
                    row[2] = row[2][len(prefix):].lstrip(" ·-：")
    return sorted(automatic.values(), key=lambda row: (-row[1], row[0]))
