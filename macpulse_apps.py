"""MacPulse metadata and cleanup guards around the original Pearcleaner scanner.

Discovery executes the upstream Swift sources through macpulse_pearcleaner.
This module adds metadata evidence, shared-data protection and snapshots;
it does not implement a second application-file matching algorithm.
Upstream: 7724df7111bff82ae243301cf701992ef05ecf19. Apache-2.0 WITH Commons
Clause; see third_party/pearcleaner/LICENSE.md and THIRD_PARTY_NOTICES.txt.
This module never deletes files. Only the native application can trash a plan.
"""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import stat
import subprocess
import tempfile
import time


# Adapted from Locations.apps / Locations.reverse; personal documents and
# system-managed caches are deliberately outside the cleanup scope.
LOCATIONS = {
    "Application Support": "应用数据", "Caches": "缓存", "Preferences": "偏好设置",
    "Saved Application State": "恢复状态", "Containers": "沙盒数据",
    "Group Containers": "共享容器", "Application Scripts": "应用脚本",
    "HTTPStorages": "网络数据", "WebKit": "网页数据", "Logs": "日志",
    "LaunchAgents": "后台服务", "LaunchDaemons": "后台服务",
    "PrivilegedHelperTools": "特权辅助程序", "PreferencePanes": "偏好面板",
    "Internet Plug-Ins": "插件",
}
SUFFIXES = (".plist", ".savedstate", ".binarycookies", ".lockfile", ".log", ".crash", ".ips")
CODE_LOCATIONS = ("Frameworks", "Helpers", "PlugIns", "XPCServices", "Applications",
                  "Library/LoginItems", "Library/LaunchServices")
EMBEDDED_MAX_DEPTH = 14
EMBEDDED_MAX_DIRECTORIES = 8000
EMBEDDED_APP_SECONDS = .5
EMBEDDED_INDEX_SECONDS = 8
TREE_MAX_NODES = 100000
APP_TREE_MAX_NODES = 300000
TREE_SECONDS = 2
APP_TREE_SECONDS = 6
TREE_RECHECK_SECONDS = 10
PLAN_RECHECK_SECONDS = 30
MIN_SAMPLED_NODES = 256


def normalized(value):
    # Pearcleaner's pearFormat and strippingTrailingDigits, using Unicode letters.
    return "".join(c for c in str(value).casefold() if c.isalnum())


def identity(path):
    st = os.lstat(path)
    return {"dev": st.st_dev, "ino": st.st_ino, "mode": st.st_mode,
            "mtime_ns": st.st_mtime_ns}


def unlinked_path(path):
    """Reject links in *any* path component, not only in the leaf."""
    path = Path(os.path.abspath(path))
    for component in reversed((path, *path.parents)):
        try:
            if component.is_symlink():
                return False
        except OSError:
            return False
    return True


def plist_metadata(path):
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        with os.fdopen(fd, "rb") as stream:
            if os.fstat(stream.fileno()).st_size > 2_000_000:
                return {}
            obj = plistlib.loads(stream.read(2_000_001))
        return obj if isinstance(obj, dict) else {}
    except (OSError, ValueError, plistlib.InvalidFileException):
        return {}


class ApplicationCleaner:
    def __init__(self, home, data_dir, *, app_roots=None, system_library="/Library", excluded=(),
                 engine_cache=None, discovery_locations=None):
        self.home = Path(home).absolute()
        self.data = Path(data_dir).absolute()
        self.sessions = self.data / "app-cleaner"
        self.app_roots = [Path(p).absolute() for p in (app_roots or
            (self.home / "Applications", "/Applications", "/System/Applications", "/System/Library/CoreServices"))]
        self.system_library = Path(system_library)
        self.engine_cache = Path(engine_cache) if engine_cache else self.data / "app-cleaner-engine"
        # Explicit roots are used by isolated filesystem tests. The production
        # scanner gets Locations.apps unchanged and uses its real Spotlight index.
        self.discovery_locations = discovery_locations
        self._isolated_discovery = app_roots is not None
        self.excluded = [self.data, *(Path(p).absolute() for p in excluded)]
        self.warnings = set()
        self.truncated = False
        self.visited = 0
        self.deadline = 0
        self._entry_problems = 0
        self.inventory_complete = True
        self.identifiers_complete = True
        self._identifier_deadline = 0
        self.attribution_risks = []
        self.inventory_blind = False

    def _warn(self, message):
        if len(self.warnings) < 30:
            self.warnings.add(message)

    def _attribution_risk(self, path, owner="", app=None):
        """An unreadable app affects its own names/namespaces, not every app."""
        if self.inventory_blind:
            return True
        name = normalized(Path(path).name)
        owner = owner.casefold()
        for risk in self.attribution_risks:
            if app and app.get("path") == risk.get("path"):
                return True
            identifier = str(risk.get("bundle_id") or "").casefold()
            names = {normalized(risk.get("name") or ""), normalized(Path(risk.get("path") or "").stem)} - {""}
            if any(len(token) >= 4 and token in name for token in names):
                return True
            if owner and identifier and (owner == identifier or owner.startswith(identifier + ".") or identifier.startswith(owner + ".")):
                return True
            components = identifier.split(".")
            vendor = normalized(components[1]) if len(components) >= 3 else ""
            if len(vendor) >= 4 and vendor in name:
                return True
        return False

    def _entries(self, path, *, required=False):
        try:
            if not unlinked_path(path):
                self._entry_problems += 1
                return []
            with os.scandir(path) as entries:
                result = []
                for entry in entries:
                    if len(result) >= 10000:
                        self.truncated = True
                        self._entry_problems += 1
                        self._warn("目录项目过多，未能完整读取：%s" % path)
                        break
                    result.append(entry)
                return sorted(result, key=lambda e: (e.name.casefold(), e.name))
        except FileNotFoundError:
            if required:
                self._entry_problems += 1
                self._warn("扫描期间目录已变化：%s" % path)
            return []
        except OSError:
            self._entry_problems += 1
            self._warn("无法读取：%s；扫描结果可能不完整，请检查磁盘访问权限。" % path)
            return []

    def _protected(self, path):
        p = Path(path)
        if not unlinked_path(p):
            return "路径含符号链接，保留"
        if any(p == q or q in p.parents or p in q.parents for q in self.excluded):
            return "MacPulse 自身文件，保留"
        if p.name == "MacPulse.app" or str(p).startswith(("/System/", "/usr/", "/private/", "/opt/homebrew/")):
            return "系统、软件包管理器或当前应用管理的文件，保留"
        bases = [self.home, *(self.home / name for name in
                 ("Desktop", "Documents", "Downloads", "Pictures", "Music", "Movies", "Applications", "Library"))]
        if p in bases or p in self.home.parents:
            return "个人文件夹或磁盘基础目录，保留"
        if p == self.system_library or p.parent == self.system_library:
            return "系统资源基础目录，保留"
        # Root services need an official uninstaller to unregister reliably.
        if self.system_library in p.parents and any(x in p.parts for x in ("LaunchAgents", "LaunchDaemons", "PrivilegedHelperTools", "Extensions")):
            return "系统级后台组件，请使用该应用的官方卸载程序"
        return ""

    def _app(self, path):
        bundle_path = Path(path)
        info = plist_metadata(bundle_path / "Contents/Info.plist")
        if (bundle_path / "Wrapper").is_dir():
            for entry in self._entries(bundle_path / "Wrapper"):
                if entry.name.endswith(".app") and not entry.is_symlink():
                    candidate = plist_metadata(Path(entry.path) / "Contents/Info.plist")
                    if candidate:
                        bundle_path, info = Path(entry.path), candidate
                        break
        if not info and (bundle_path / "Contents/MacOS/run.sh").is_file():
            # Let the original metadata reader resolve Steam launchers. This
            # inventory step never guesses their bundle ID or game association.
            info = {"CFBundleName": bundle_path.stem}
        if not info:
            return None
        bid = info.get("CFBundleIdentifier")
        return {"path": str(path), "bundle_path": str(bundle_path), "name": str(info.get("CFBundleDisplayName") or info.get("CFBundleName") or Path(path).stem),
                "bundle_id": str(bid or ""), "version": str(info.get("CFBundleShortVersionString") or ""),
                "executable": str(info.get("CFBundleExecutable") or ""),
                "protected": bool(self._protected(path)) or str(bid or "").startswith("com.apple.")}

    def inventory(self):
        apps, seen = [], set()
        before = self._entry_problems
        self.inventory_complete = True
        self.identifiers_complete = True
        self.inventory_blind = False
        self.attribution_risks = []
        def visit(root, depth):
            if depth > 4:
                self.inventory_complete = False
                self.attribution_risks.append({"path": str(root), "name": root.name})
                return
            for e in self._entries(root):
                if e.is_symlink():
                    if e.name.endswith(".app"):
                        # A linked installed app still owns its identifiers. Read
                        # only its canonical bundle metadata for attribution; the
                        # alias itself remains protected and cannot be removed.
                        try:
                            target = Path(e.path).resolve(strict=True)
                            linked = self._app(target) if target.suffix.casefold() == ".app" else None
                        except OSError:
                            linked = None
                        if linked:
                            linked.update(path=e.path, attribution_path=str(target), protected=True, linked=True)
                            apps.append(linked)
                            seen.add(e.path)
                        else:
                            self.inventory_complete = False
                            self.attribution_risks.append({"path": e.path, "name": Path(e.name).stem})
                    continue
                if not e.is_dir(follow_symlinks=False):
                    continue
                if e.name.endswith(".app"):
                    if e.path not in seen:
                        seen.add(e.path)
                        app = self._app(e.path)
                        if app:
                            apps.append(app)
                        else:
                            self.inventory_complete = False
                            self.attribution_risks.append({"path": e.path, "name": Path(e.name).stem})
                    continue
                if (e.name in ("Resources", "MacOS", "Versions", "Headers", "PrivateHeaders", "_CodeSignature")
                        or e.name.endswith((".bundle", ".framework", ".xpc", ".appex", ".plugin", ".lproj"))):
                    continue
                if len(seen) < 3000 and not e.name.startswith("."):
                    visit(Path(e.path), depth + 1)
                elif len(seen) >= 3000:
                    self.inventory_complete = False
        for root in self.app_roots:
            visit(root, 0)
        apps.sort(key=lambda a: (a["name"].casefold(), a["path"]))
        self.inventory_complete = self.inventory_complete and before == self._entry_problems
        self.inventory_blind = before != self._entry_problems
        self._identifier_deadline = time.monotonic() + EMBEDDED_INDEX_SECONDS
        if not self.inventory_complete:
            self._warn("部分应用信息未能完整读取；相关标识无法确认共享关系时仅供查看，其余应用仍可操作。")
        return {"ok": True, "apps": apps, "warnings": sorted(self.warnings), "complete": self.inventory_complete}

    def _entitlements(self, app):
        try:
            result = subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", ":-", app["path"]],
                                    capture_output=True, timeout=4)
            raw = result.stdout
            start = raw.find(b"<?xml")
            if start < 0:
                start = raw.find(b"<plist")
            obj = plistlib.loads(raw[start:]) if start >= 0 else {}
            groups = obj.get("com.apple.security.application-groups", [])
            return [g for g in groups if isinstance(g, str)] if isinstance(groups, list) else []
        except (OSError, ValueError, subprocess.SubprocessError, plistlib.InvalidFileException):
            return []

    def _locations(self):
        for library in (self.home / "Library", self.system_library):
            for sub, kind in LOCATIONS.items():
                yield library / sub, kind
        yield self.home / ".config", "应用配置"

    def _usage(self, path, *, metadata=False, node_limit=TREE_MAX_NODES,
               seconds=TREE_SECONDS, respect_deadline=True):
        """Allocated size and a deterministic metadata digest; never read contents.

        A budget-limited digest explicitly covers its first ``nodes`` entries.
        Validators replay that same prefix. Enumeration failures are different:
        the tree cannot be safely replayed and remains read-only.
        """
        total, count, partial, enumeration_ok = 0, 0, False, True
        end = time.monotonic() + seconds
        if respect_deadline and self.deadline:
            end = min(self.deadline, end)
        root = Path(path)
        stack = [root]
        digest = hashlib.sha256()
        while stack:
            if count >= node_limit or (count > 0 and time.monotonic() > end):
                partial = True
                break
            p = stack.pop()
            try:
                st = p.lstat()
                total += st.st_blocks * 512
                count += 1
                record = (str(p.relative_to(root)), st.st_dev, st.st_ino,
                          st.st_mode, st.st_mtime_ns, st.st_size)
                digest.update(json.dumps(record, ensure_ascii=True, separators=(",", ":")).encode("ascii") + b"\n")
                if stat.S_ISDIR(st.st_mode):
                    before = self._entry_problems
                    entries = self._entries(p, required=True)
                    if before != self._entry_problems:
                        partial, enumeration_ok = True, False
                    # Include link metadata but never descend through a link.
                    stack.extend(Path(e.path) for e in reversed(entries))
            except OSError:
                partial, enumeration_ok = True, False
        fingerprint = {"algorithm": "sha256-metadata-v1", "digest": digest.hexdigest(),
                       "nodes": count, "complete": not partial, "enumeration_ok": enumeration_ok}
        return (total, partial, fingerprint) if metadata else (total, partial)

    def _item(self, path, kind, confidence, evidence, *, shared=False):
        path = Path(path)
        if kind == "共享容器":
            shared = True
            evidence = [*evidence, "共享容器可能被同开发商的多个应用使用，保留"]
        guard = self._protected(path)
        if kind in ("后台服务", "特权辅助程序"):
            guard = "后台组件需要先注销服务，请使用应用的官方卸载程序；此处仅展示关联证据"
        size, partial, fingerprint = self._usage(path, metadata=True,
            node_limit=APP_TREE_MAX_NODES if kind == "应用" else TREE_MAX_NODES,
            seconds=APP_TREE_SECONDS if kind == "应用" else TREE_SECONDS)
        if not fingerprint["enumeration_ok"]:
            guard = "目录未能完整读取，无法校验内容变化；此处仅供查看，请检查访问权限后重新扫描"
        elif partial:
            evidence = [*evidence, "目录较大：仅校验已读取的前 %d 项元数据，其余子项未覆盖；请先退出应用并核对后再选择" % fingerprint["nodes"]]
            if fingerprint["nodes"] < MIN_SAMPLED_NODES:
                guard = "本次读取的目录元数据过少，无法可靠校验；请重新扫描"
        if guard:
            evidence = [*evidence, guard]
        try:
            ident = identity(path)
        except OSError:
            return None
        samples = []
        if stat.S_ISDIR(ident["mode"]):
            for e in self._entries(path)[:12]:
                try:
                    st = e.stat(follow_symlinks=False)
                    samples.append({"name": e.name, "directory": stat.S_ISDIR(st.st_mode),
                                    "bytes": st.st_size, "mtime": int(st.st_mtime), "symlink": e.is_symlink()})
                except OSError:
                    continue
        selectable = not guard and not shared
        return {"id": hashlib.sha256(str(path).encode()).hexdigest()[:24], "path": str(path), "name": path.name,
                "kind": kind, "bytes": size, "size_partial": partial, "confidence": confidence,
                "evidence": evidence, "shared": shared, "protected": bool(guard), "can_select": selectable,
                "default_selected": selectable and not partial and confidence == "high" and kind in ("应用", "缓存", "日志", "恢复状态"),
                "identity": ident, "children": samples, "mtime": ident["mtime_ns"] // 10**9,
                "tree_fingerprint": fingerprint, "validation_scope": "complete" if not partial else "sampled"}

    def _discover(self, app, sensitivity, search_text_content):
        from macpulse_pearcleaner import discover
        fixture = self.discovery_locations
        request_app = dict(app)
        if self._isolated_discovery:
            # This list only redirects isolated tests. Production always lets the
            # unchanged upstream Locations type supply its entire search scope.
            if fixture is None:
                fixture = {"apps": list(dict.fromkeys(str(p) for p in
                    (self.home, self.home / "Library", *(p for p, _ in self._locations())))), "reverse": []}
            request_app["entitlements"] = self._entitlements(app)
        return discover(request_app, cache_dir=self.engine_cache, home=self.home,
                        sensitivity=sensitivity, search_text_content=search_text_content,
                        excluded_paths=(), test_locations=fixture)

    def _kind(self, path, app_path):
        if path == Path(app_path):
            return "应用"
        matches = [(len(root.parts), kind) for root, kind in self._locations()
                   if path != root and root in path.parents]
        if matches:
            return max(matches)[1]
        if path.suffix.casefold() == ".app":
            return "应用"
        return "关联文件"

    def scan(self, path, deep=None, *, sensitivity=None, search_text_content=False):
        # The old boolean remains an API migration only. Matching itself is
        # always performed by the upstream strict/enhanced/deep implementation.
        if deep is not None and type(deep) is not bool:
            raise ValueError("旧版搜索灵敏度参数无效。")
        if sensitivity is None:
            sensitivity = "strict" if deep is None or deep is False else "deep"
        if sensitivity not in ("strict", "enhanced", "deep"):
            raise ValueError("搜索灵敏度必须是 strict、enhanced 或 deep。")
        if type(search_text_content) is not bool:
            raise ValueError("Spotlight 内容索引选项无效。")
        search_text_content = search_text_content and sensitivity == "deep"
        apps = self.inventory()["apps"]
        path = os.path.abspath(os.path.expanduser(str(path or "")))
        app = next((a for a in apps if a["path"] == path), None)
        if app is None:
            raise ValueError("请选择已安装应用列表中的应用。")
        discovery = self._discover(app, sensitivity, search_text_content)
        if not discovery.get("ok"):
            raise RuntimeError(discovery.get("error") or "Pearcleaner 原版扫描失败。")
        paths = discovery.get("paths")
        if not isinstance(paths, list) or any(not isinstance(p, str) or not os.path.isabs(p) for p in paths):
            raise ValueError("Pearcleaner 扫描结果格式无效。")
        # Preserve the authoritative upstream candidate list. No local matcher
        # adds, removes or broadens candidates after findPathsCLI().
        paths = list(dict.fromkeys(paths))
        metadata = discovery.get("app") or {}
        app["engine_metadata"] = metadata
        if metadata.get("bundle_id"):
            app["bundle_id"] = str(metadata["bundle_id"])
        if metadata.get("name"):
            app["name"] = str(metadata["name"])
        installed_ids = {a["path"]: self._installed_identifiers([a]) for a in apps}
        own_ids = installed_ids[app["path"]]
        app["related_bundle_ids"] = sorted(own_ids - {app["bundle_id"].casefold()})
        self.deadline = time.monotonic() + 30
        items = []
        for raw_path in paths:
            p = Path(raw_path)
            kind = self._kind(p, path)
            name = p.name.casefold()
            owner = next((bid for bid in sorted(own_ids, key=len, reverse=True)
                          if name == bid or name.startswith(bid + ".")), app["bundle_id"].casefold())
            exact = name in (owner, owner + ".plist", owner + ".savedstate", owner + ".log")
            confidence = "high" if p == Path(path) or exact else "low"
            evidence = ["Pearcleaner 原版 Swift 扫描器：" + sensitivity,
                        "包含专用应用规则、原版搜索路径及 Spotlight 补充搜索"]
            if exact:
                evidence.append("候选名称与完整 Bundle ID 一致：" + owner)
            if kind == "沙盒数据":
                container_id = str(plist_metadata(p / ".com.apple.containermanagerd.metadata.plist").get("MCMMetadataIdentifier") or "")
                if container_id and container_id.casefold() in own_ids:
                    confidence, owner = "high", container_id.casefold()
                    evidence.append("容器元数据 MCMMetadataIdentifier：" + container_id)
            shared = False
            independent = next((a for a in apps if a["path"] != app["path"] and Path(a["path"]) == p), None)
            if independent:
                shared = True
                evidence.append("同时匹配到另一个已安装应用：" + independent["name"] + "；请单独选择该应用后卸载")
            others = [a["name"] for a in apps if a["path"] != app["path"] and owner and
                      any(owner == bid or owner.startswith(bid + ".") or bid.startswith(owner + ".")
                          for bid in installed_ids[a["path"]])]
            if others and kind != "应用":
                shared = True
                evidence.append("另有已安装应用可能使用：" + "、".join(others[:6]))
            components = app["bundle_id"].casefold().split(".")
            vendor = normalized(components[1]) if len(components) >= 3 else ""
            if kind != "应用" and vendor and normalized(p.name) == vendor:
                shared = True
                evidence.append("上游候选包含开发商目录，可能由多个应用共用；仅供查看")
            if app["protected"]:
                shared = True
                evidence.append("系统或受保护应用的关联文件，保留")
            if kind != "应用" and self._attribution_risk(p, owner, app):
                shared = True
                evidence.append("相关应用或辅助程序标识索引不完整，无法确认是否共享；仅供查看")
            item = self._item(p, kind, confidence, evidence, shared=shared)
            if item:
                item["owner_identifier"] = owner
                items.append(item)
            else:
                self._warn("原版扫描发现的路径在统计时已无法读取：" + raw_path)
                items.append({"id": hashlib.sha256(raw_path.encode()).hexdigest()[:24],
                              "path": raw_path, "name": p.name, "kind": kind, "bytes": 0,
                              "size_partial": True, "confidence": confidence,
                              "evidence": [*evidence, "路径已消失或无法读取，请重新扫描；此项仅供查看"],
                              "shared": shared, "protected": True, "can_select": False,
                              "default_selected": False, "identity": None, "children": [],
                              "mtime": 0, "tree_fingerprint": None,
                              "validation_scope": "unavailable", "owner_identifier": owner})
        for warning in discovery.get("warnings", []):
            self._warn(str(warning))
        engine = discovery.get("engine")
        engine = dict(engine) if isinstance(engine, dict) else {"name": str(engine or "Pearcleaner")}
        if engine.get("name") == "pearcleaner-swift":
            engine.update(name="Pearcleaner", identifier="pearcleaner-swift")
        engine.update(revision=discovery.get("revision") or engine.get("revision"),
                      sensitivity=sensitivity, search_text_content=search_text_content)
        return self._save(app, items, discovery={"engine": engine, "engine_paths": paths})

    def _installed_identifiers(self, apps):
        ids = {a["bundle_id"].casefold() for a in apps if a["bundle_id"]}
        # Inspect code locations, including nested helpers in Frameworks. Resource
        # trees are not traversed; links (e.g. Framework Versions/Current) are never
        # followed. Real version directories are inspected separately.
        if not self._identifier_deadline:
            self._identifier_deadline = time.monotonic() + EMBEDDED_INDEX_SECONDS
        for app in apps:
            before = self._entry_problems
            end = min(self._identifier_deadline, time.monotonic() + EMBEDDED_APP_SECONDS)
            if self.deadline:
                end = min(end, self.deadline)
            count, complete = 0, True
            root = Path(app.get("bundle_path") or app.get("attribution_path") or app["path"])
            stack = [(root / "Contents" / sub, 0) for sub in reversed(CODE_LOCATIONS)]
            seen = set()
            while stack:
                directory, depth = stack.pop()
                if directory in seen:
                    continue
                seen.add(directory)
                if time.monotonic() > end or count >= EMBEDDED_MAX_DIRECTORIES:
                    complete = False
                    break
                try:
                    if directory.is_symlink():
                        if directory.suffix.casefold() in (".app", ".xpc", ".appex", ".framework"):
                            try:
                                target = directory.resolve(strict=True)
                                if root not in target.parents:
                                    complete = False
                                    self.attribution_risks.append({"path": str(directory), "name": directory.stem})
                            except OSError:
                                complete = False
                                self.attribution_risks.append({"path": str(directory), "name": directory.stem})
                        continue
                    if not directory.is_dir():
                        continue
                    count += 1
                    if depth > EMBEDDED_MAX_DEPTH:
                        complete = False
                        continue
                    suffix = directory.suffix.casefold()
                    if suffix in (".app", ".xpc", ".appex", ".bundle", ".framework"):
                        found = False
                        for relative in ("Contents/Info.plist", "Info.plist", "Resources/Info.plist"):
                            info_path = directory / relative
                            if not unlinked_path(info_path):
                                continue
                            info = plist_metadata(info_path)
                            if info.get("CFBundleIdentifier"):
                                ids.add(str(info["CFBundleIdentifier"]).casefold())
                                found = True
                                break
                        if not found and suffix in (".app", ".xpc", ".appex"):
                            complete = False
                            self.attribution_risks.append({"path": str(directory), "name": directory.stem})
                        if suffix != ".framework":
                            stack.extend((directory / "Contents" / sub, depth + 1) for sub in reversed(CODE_LOCATIONS))
                            continue
                    entries = self._entries(directory, required=True)
                    resources = directory / "Resources"
                    if not resources.is_symlink() and resources.is_dir():
                        for resource in self._entries(resources, required=True):
                            if (not resource.is_symlink() and resource.is_dir(follow_symlinks=False)
                                    and Path(resource.name).suffix.casefold() in (".app", ".xpc", ".appex", ".framework")):
                                stack.append((Path(resource.path), depth + 1))
                    for entry in reversed(entries):
                        if entry.is_symlink():
                            if Path(entry.name).suffix.casefold() in (".app", ".xpc", ".appex", ".framework"):
                                try:
                                    target = Path(entry.path).resolve(strict=True)
                                    if root not in target.parents:
                                        complete = False
                                        self.attribution_risks.append({"path": entry.path, "name": Path(entry.name).stem})
                                except OSError:
                                    complete = False
                                    self.attribution_risks.append({"path": entry.path, "name": Path(entry.name).stem})
                            continue
                        if not entry.is_dir(follow_symlinks=False):
                            continue
                        # Ordinary app Resources contain documents/assets, not the
                        # code bundles we are indexing. Framework version resources
                        # are checked through their exact metadata path instead.
                        if entry.name.startswith(".") or entry.name in ("Resources", "Headers", "PrivateHeaders", "_CodeSignature"):
                            continue
                        child = Path(entry.path)
                        if directory.name == "Versions":
                            info = plist_metadata(child / "Resources/Info.plist")
                            if info.get("CFBundleIdentifier"):
                                ids.add(str(info["CFBundleIdentifier"]).casefold())
                        stack.append((child, depth + 1))
                except OSError:
                    complete = False
            if not complete or before != self._entry_problems:
                self.identifiers_complete = False
                self.truncated = True
                self.attribution_risks.append(dict(app))
                self._warn("应用辅助程序标识未能完整读取：%s；无法确认共享关系的文件仅供查看。" % app["name"])
        return ids

    def _save(self, app, items, *, discovery=None):
        if not unlinked_path(self.sessions):
            raise ValueError("扫描快照目录不能是符号链接。")
        self.sessions.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(self.sessions, 0o700)
        # Parent/child candidates must not count or trash the same data twice.
        result = []
        for item in sorted(items, key=lambda x: (len(Path(x["path"]).parts), x["path"])):
            parent = next((p for p in result if Path(p["path"]) in Path(item["path"]).parents), None)
            if parent and not parent["shared"] and not parent["protected"] and not discovery:
                continue
            result.append(item)
        scan_id = secrets.token_hex(16)
        body = {"ok": True, "scan_id": scan_id, "app": app, "items": result, "mode": "application",
                "created": int(time.time()), "warnings": sorted(self.warnings), "truncated": self.truncated,
                "total_bytes": sum(i["bytes"] for i in result if not any(Path(p["path"]) in Path(i["path"]).parents for p in result if p is not i))}
        if discovery:
            body.update(discovery)
        fd, temporary = tempfile.mkstemp(prefix="scan-", suffix=".tmp", dir=self.sessions)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as stream:
                json.dump(body, stream, ensure_ascii=False)
            os.replace(temporary, self.sessions / (scan_id + ".json"))
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
        # Keep a small, time-limited set of ownership snapshots.
        scans = sorted(self.sessions.glob("*.json"), key=lambda p: p.lstat().st_mtime, reverse=True)
        for index, p in enumerate(scans):
            if not p.is_symlink() and (index >= 30 or time.time() - p.lstat().st_mtime > 86400):
                p.unlink()
        return body

    def load(self, scan_id):
        if not isinstance(scan_id, str) or not re.fullmatch(r"[a-f0-9]{32}", scan_id):
            raise ValueError("扫描标识无效，请重新扫描。")
        path = self.sessions / (scan_id + ".json")
        if not unlinked_path(path):
            raise ValueError("扫描快照路径无效。")
        try:
            fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
            with os.fdopen(fd, encoding="utf-8") as stream:
                st = os.fstat(stream.fileno())
                if st.st_uid != os.getuid() or st.st_size > 8_000_000 or st.st_mode & 0o077:
                    raise ValueError("扫描快照权限无效。")
                body = json.load(stream)
        except FileNotFoundError:
            raise ValueError("扫描结果已过期，请重新扫描。")
        if body.get("scan_id") != scan_id or time.time() - body.get("created", 0) > 86400:
            raise ValueError("扫描结果已过期，请重新扫描。")
        if body.get("mode") != "application":
            raise ValueError("扫描类型已不再支持，请在应用卸载页重新扫描。")
        from macpulse_pearcleaner import ENGINE, REVISION
        engine = body.get("engine")
        paths = body.get("engine_paths")
        if (not isinstance(engine, dict) or engine.get("identifier") != ENGINE or
                engine.get("revision") != REVISION or not isinstance(paths, list) or
                any(not isinstance(p, str) for p in paths) or
                set(paths) != {item.get("path") for item in body.get("items", [])}):
            raise ValueError("应用卸载规则已更新，请使用原版 Pearcleaner 引擎重新扫描。")
        return body

    def validate(self, scan_id, selected_ids):
        # A validator can outlive the instance that performed the original scan;
        # only the fresh validation budget applies to this operation.
        self.deadline = 0
        body = self.load(scan_id)
        if not isinstance(selected_ids, list) or not selected_ids or len(selected_ids) > 500 or any(not isinstance(i, str) for i in selected_ids):
            raise ValueError("请选择要移到废纸篓的项目。")
        by_id = {i["id"]: i for i in body["items"]}
        result = []
        recheck_end = time.monotonic() + PLAN_RECHECK_SECONDS
        for key in dict.fromkeys(selected_ids):
            item = by_id.get(key)
            if not item or not item["can_select"] or item["shared"] or item["protected"]:
                raise ValueError("选项不属于本次扫描或属于受保护/共享文件。")
            path = Path(item["path"])
            if self._protected(path):
                raise ValueError("文件保护状态已改变，请重新扫描：" + str(path))
            try:
                current = identity(path)
            except OSError:
                raise ValueError("文件已改变或无法读取，请重新扫描：" + str(path))
            if current != item["identity"]:
                raise ValueError("文件在扫描后发生变化，请重新扫描：" + str(path))
            fingerprint = item.get("tree_fingerprint")
            if not isinstance(fingerprint, dict) or fingerprint.get("algorithm") != "sha256-metadata-v1":
                raise ValueError("扫描结果缺少目录内容校验，请重新扫描。")
            remaining = recheck_end - time.monotonic()
            if remaining <= 0:
                raise ValueError("所选文件过多，未能在时限内完成校验；请减少选择后重试。")
            expected_nodes = fingerprint.get("nodes", 0)
            if type(expected_nodes) is not int or not 1 <= expected_nodes <= APP_TREE_MAX_NODES:
                raise ValueError("扫描结果的目录校验无效，请重新扫描。")
            limit = expected_nodes + 1 if fingerprint.get("complete") else expected_nodes
            _, partial, fresh = self._usage(path, metadata=True, node_limit=limit,
                seconds=min(TREE_RECHECK_SECONDS, remaining), respect_deadline=False)
            if (not fresh["enumeration_ok"] or not fingerprint.get("enumeration_ok") or
                    fresh["nodes"] != expected_nodes or fresh["digest"] != fingerprint.get("digest") or
                    (fingerprint.get("complete") and partial)):
                raise ValueError("目录内容在扫描后发生变化或未能完成校验，请重新扫描：" + str(path))
            result.append(item)
        # Recheck concurrent installations so old scans cannot remove data shared
        # with an application installed after the scan.
        app = body["app"]
        if body["mode"] == "application":
            apps = self.inventory()["apps"]
            self._identifier_deadline = min(self._identifier_deadline, recheck_end)
            other_ids = self._installed_identifiers([a for a in apps if a["path"] != app["path"]])
            if any(i["kind"] != "应用" and self._attribution_risk(i["path"], i.get("owner_identifier", ""), app) for i in result):
                raise ValueError("应用标识索引不完整，无法确认共享关系；请检查访问权限后重新扫描。")
            for item in result:
                owner = item.get("owner_identifier", "")
                if item["kind"] != "应用" and owner and any(owner == bid or owner.startswith(bid + ".") or bid.startswith(owner + ".") for bid in other_ids):
                    raise ValueError("另有应用可能共用这些数据，请重新扫描。")
        if time.monotonic() > recheck_end:
            raise ValueError("所选文件过多，未能在时限内完成校验；请减少选择后重试。")
        # A directory and an item inside it may both be selected: count that data once.
        chosen = {i["path"] for i in result}
        return {"ok": True, "scan_id": scan_id, "app": app, "items": result,
                "total_bytes": sum(i["bytes"] for i in result
                                   if not any(str(parent) in chosen for parent in Path(i["path"]).parents))}
