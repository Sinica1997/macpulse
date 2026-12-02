"""On-demand application growth from existing storage snapshots.

Only application metadata is read from disk. Sizes always come from history.db;
this module never walks an application's data tree or starts a cleaner scan.
"""
from __future__ import annotations

import hashlib
import json
import math
import os
from pathlib import Path
import sqlite3
import tempfile
import time
import zlib

from macpulse_discovery import ENGINE, REVISION


CATEGORIES = {
    "Application Support": "应用数据", "Caches": "缓存", "Logs": "日志",
    "Containers": "沙盒数据", "Group Containers": "共享容器",
    "Preferences": "偏好设置", "Saved Application State": "恢复状态",
    "HTTPStorages": "网络数据", "WebKit": "网页数据",
    "Application Scripts": "应用脚本", "LaunchAgents": "后台服务",
    "LaunchDaemons": "后台服务", "PrivilegedHelperTools": "辅助程序",
}
SUFFIXES = (".plist", ".savedstate", ".log")


def within(path, parent):
    return path == parent or path.startswith(parent.rstrip("/") + "/")


def minimal_paths(paths):
    result, kept = [], set()
    for path in sorted(set(paths), key=lambda p: (p.count("/"), p)):
        parent = path
        while parent not in kept and parent != "/":
            parent = os.path.dirname(parent)
        if parent not in kept:
            result.append(path)
            kept.add(path)
    return result


def read_json(path, limit=8_000_000):
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        with os.fdopen(fd, encoding="utf-8") as stream:
            st = os.fstat(stream.fileno())
            if st.st_size > limit or st.st_uid != os.getuid():
                return None
            value = json.load(stream)
            return value if isinstance(value, dict) else None
    except (OSError, ValueError, TypeError):
        return None


class ApplicationGrowth:
    def __init__(self, home, data, database, inventory):
        self.home, self.data = Path(home), Path(data)
        self.database = str(database)
        self.inventory = inventory
        self.cache_path = self.data / "app-growth-index.json"
        self.app_roots = [str(self.home / "Applications"), "/Applications", "/System/Applications", "/System/Library/CoreServices"]

    def _signature(self, apps):
        paths = set(self.app_roots)
        for app in apps:
            path = app["path"]
            paths.add(path)
            paths.add(str(Path(app.get("bundle_path") or path) / "Contents/Info.plist"))
            for parent in Path(path).parents:
                if any(within(str(parent), root) for root in self.app_roots):
                    paths.add(str(parent))
        signature = []
        for path in sorted(paths):
            try:
                st = os.stat(path)
                signature.append((path, st.st_mtime_ns, st.st_ino, st.st_size))
            except OSError:
                signature.append((path, None))
        return hashlib.sha256(json.dumps(signature).encode()).hexdigest()

    def applications(self, refresh=False):
        cached = read_json(self.cache_path)
        if (not refresh and cached and cached.get("schema") == 1 and isinstance(cached.get("apps"), list)
                and time.time() - cached.get("created", 0) < 6 * 3600
                and cached.get("signature") == self._signature(cached["apps"])):
            return cached["apps"], cached.get("warnings", [])
        inventory = self.inventory()
        apps = [{k: app[k] for k in ("path", "bundle_path", "attribution_path", "name", "bundle_id", "version") if k in app}
                for app in inventory.get("apps", [])]
        warnings = inventory.get("warnings", [])
        payload = {"schema": 1, "created": time.time(), "signature": self._signature(apps), "apps": apps, "warnings": warnings}
        # Cache failure must not prevent a read-only query from succeeding.
        temporary = None
        try:
            self.data.mkdir(parents=True, exist_ok=True, mode=0o700)
            descriptor, temporary = tempfile.mkstemp(prefix="app-growth-", suffix=".tmp", dir=self.data)
            with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
                json.dump(payload, stream, ensure_ascii=False)
            os.replace(temporary, self.cache_path)
        except OSError:
            pass
        finally:
            if temporary and os.path.exists(temporary):
                os.unlink(temporary)
        return apps, warnings

    def _locations(self):
        for library in (self.home / "Library", Path("/Library")):
            for folder, kind in CATEGORIES.items():
                yield str(library / folder), kind
        yield str(self.home / ".config"), "应用配置"

    def associations(self, apps, recorded_paths):
        owners, kinds, evidence, shared = {}, {}, {}, set()
        names = {}
        identifiers = {}
        by_path = {a["path"]: a for a in apps}

        def add(path, owner, kind, reason, is_shared=False):
            if not isinstance(path, str) or not os.path.isabs(path) or os.path.normpath(path) != path:
                return
            owners.setdefault(path, set()).add(owner)
            kinds[path] = kind
            evidence.setdefault(path, set()).add(reason)
            if is_shared:
                shared.add(path)

        for app in apps:
            key = app["path"]
            actual = app.get("attribution_path") or key
            add(actual, key, "应用本体", "已安装应用清单")
            for name in (app.get("name"), Path(key).stem):
                if name and "/" not in name:
                    names.setdefault(name.casefold(), set()).add(key)
            if app.get("bundle_id"):
                identifiers.setdefault(app["bundle_id"].casefold(), set()).add(key)

        locations = list(self._locations())
        # Only immediate application-specific roots are selected; recorded child
        # directories do not get summed again beneath their parent.
        for path in recorded_paths:
            for base, kind in locations:
                if not within(path, base) or path == base:
                    continue
                leaf = path[len(base) + 1:].split("/", 1)[0]
                root = base + "/" + leaf
                token = leaf.casefold()
                for suffix in SUFFIXES:
                    if token.endswith(suffix):
                        token = token[:-len(suffix)]
                        break
                matched = identifiers.get(token, set())
                reason = "目录名称精确匹配 Bundle ID"
                if not matched and kind not in ("沙盒数据", "共享容器", "应用脚本"):
                    matched = names.get(token, set())
                    reason = "目录名称精确匹配应用名称"
                for owner in matched:
                    add(root, owner, kind, reason, kind == "共享容器")
                break

        # Reuse confirmed results from the current local scanner without
        # invoking a cleaner for each app. Older engines are never trusted.
        scans = self.data / "app-cleaner"
        try:
            files = sorted(scans.glob("*.json"), key=lambda p: p.lstat().st_mtime, reverse=True)[:30]
        except OSError:
            files = []
        for file in files:
            body = read_json(file)
            if not body or time.time() - body.get("created", 0) > 86400:
                continue
            engine = body.get("engine")
            if (not isinstance(engine, dict) or engine.get("identifier") != ENGINE
                    or engine.get("revision") != REVISION):
                continue
            app = body.get("app") or {}
            owner = app.get("path")
            if owner not in by_path or app.get("bundle_id") != by_path[owner].get("bundle_id"):
                continue
            for item in body.get("items", []):
                path = item.get("path", "")
                if item.get("confidence") != "high" or not item.get("identity"):
                    continue
                if any(within(path, base) and path != base for base, _ in locations):
                    add(path, owner, item.get("kind", "关联文件"), "已有 MacPulse 高置信度关联记录", item.get("shared") is True)

        # Overlapping ownership is promoted to one shared root instead of being
        # counted once for every application or both parent and child.
        roots = minimal_paths(owners)
        roots_set = set(roots)
        for path in sorted(owners, key=len, reverse=True):
            if path in roots_set:
                continue
            parent = os.path.dirname(path)
            while parent not in roots_set and parent != "/":
                parent = os.path.dirname(parent)
            if parent in roots_set:
                if owners[parent] != owners[path] or path in shared:
                    shared.add(parent)
                owners[parent].update(owners[path])
                evidence[parent].update(evidence[path])
        exclusive = {a["path"]: [] for a in apps}
        shared_roots = []
        for path in roots:
            item = {"path": path, "kind": kinds[path], "evidence": sorted(evidence[path]),
                    "owners": sorted(owners[path])}
            if path in shared or len(owners[path]) > 1:
                shared_roots.append(item)
            else:
                exclusive[next(iter(owners[path]))].append(item)
        return exclusive, shared_roots

    @staticmethod
    def _scope(snapshot):
        raw = snapshot[3]
        if isinstance(raw, bytes):
            raw = zlib.decompress(raw).decode("utf-8")
        return json.loads(snapshot[2]), json.loads(raw) if raw else []

    @staticmethod
    def _covered(path, scope):
        roots, denied = scope
        return any(within(path, root) for root in roots) and not any(within(path, d) or within(d, path) for d in denied)

    def query(self, seconds=7 * 86400, refresh=False):
        if isinstance(seconds, bool) or not isinstance(seconds, (int, float)) or not math.isfinite(seconds) or not 3600 <= seconds <= 3650 * 86400:
            raise ValueError("时间范围应为 1 小时至 3650 天。")
        started = time.monotonic()
        apps, warnings = self.applications(refresh=refresh)
        empty = {"ok": True, "apps": [], "warnings": warnings, "latest_ts": 0, "base_ts": None,
                 "span": None, "snapshot_count": 0, "scope_note": "已识别关联文件；大小来自已有存储快照。"}
        if not os.path.isfile(self.database):
            return dict(empty, message="暂无存储扫描记录，请先运行扫描。")
        # No persistent DB/schema writes and no unpacking of the full directory
        # index. A single read transaction keeps concurrent scans consistent.
        with sqlite3.connect(Path(self.database).as_uri() + "?mode=ro", uri=True, timeout=10) as con:
            con.execute("PRAGMA temp_store=MEMORY")
            con.execute("BEGIN")
            snapshots = con.execute("SELECT id, ts, roots, denied FROM snapshots ORDER BY ts,id").fetchall()
            if not snapshots:
                return dict(empty, message="暂无存储扫描记录，请先运行扫描。")
            latest = snapshots[-1]
            previous = snapshots[:-1]
            base = min(previous, key=lambda s: abs(s[1] - (latest[1] - seconds))) if previous else None
            path_ids = dict(con.execute("SELECT path,id FROM paths"))
            exclusive, shared = self.associations(apps, path_ids)
            selected_roots = {item["path"] for items in [*exclusive.values(), shared] for item in items}
            relevant = [s for s in snapshots if base is None or s[1] >= base[1]]
            if len(relevant) > 90:
                relevant = [relevant[round(i * (len(relevant) - 1) / 89)] for i in range(90)]
            relevant = list({s[0]: s for s in [*relevant, latest, *([base] if base else [])]}.values())
            relevant.sort(key=lambda s: (s[1], s[0]))
            values = {s[0]: {} for s in relevant}
            scopes = {s[0]: self._scope(s) for s in relevant}
            con.execute("CREATE TEMP TABLE app_growth_pids(pid INTEGER PRIMARY KEY)")
            pid_paths = {path_ids[p]: p for p in selected_roots if p in path_ids}
            con.executemany("INSERT INTO app_growth_pids VALUES (?)", [(pid,) for pid in pid_paths])
            # The existing (snap,pid) primary key serves every batched snapshot
            # query; no per-app or per-directory database round trips.
            for snapshot in relevant:
                for pid, kb in con.execute("SELECT s.pid,s.kb FROM app_growth_pids w JOIN sizes s ON s.pid=w.pid AND s.snap=?", (snapshot[0],)):
                    values[snapshot[0]][pid_paths[pid]] = kb * 1024

        def size_for(items, snapshot):
            if snapshot is None or not items:
                return None, True
            known = values[snapshot[0]]
            measured = [known[i["path"]] for i in items if i["path"] in known]
            complete = all(i["path"] in known and self._covered(i["path"], scopes[snapshot[0]]) for i in items)
            return (sum(measured) if measured else None), not complete

        def measure(items, snapshot):
            amount, partial = size_for(items, snapshot)
            return amount if not partial else None

        def row(app, items, is_shared=False):
            amount, partial = size_for(items, latest)
            before, before_partial = size_for(items, base)
            comparable = amount is not None and before is not None and not partial and not before_partial
            delta = amount - before if comparable else None
            parts = []
            for item in items:
                path = item["path"]
                current = values[latest[0]].get(path)
                old = values[base[0]].get(path) if base else None
                current_ok = current is not None and self._covered(path, scopes[latest[0]])
                old_ok = base is not None and old is not None and self._covered(path, scopes[base[0]])
                parts.append(dict(item, bytes=current, partial=not current_ok,
                                  delta=current - old if current_ok and old_ok else None,
                                  owner_names=[a["name"] for a in apps if a["path"] in item["owners"]]))
            return {"id": app["path"], "path": app["path"], "name": app["name"], "bundle_id": app.get("bundle_id", ""),
                    "version": app.get("version", ""), "shared": is_shared, "bytes": amount, "partial": partial,
                    "delta": delta, "rate": delta / before if comparable and before > 0 else None,
                    "parts": parts, "shared_count": sum(app["path"] in i["owners"] for i in shared) if not is_shared else 0,
                    "history": [[s[1], measure(items, s)] for s in relevant],
                    "unmeasured": sum(i["path"] not in values[latest[0]] for i in items)}

        rows = [row(app, exclusive[app["path"]]) for app in apps]
        if shared:
            rows.append(row({"path": str(self.home / "Library/Group Containers"), "name": "共享关联目录"}, shared, True))
        rows.sort(key=lambda r: (r["delta"] is None, -(r["delta"] or 0), r["name"].casefold()))
        return dict(empty, apps=rows, latest_ts=latest[1], base_ts=base[1] if base else None,
                    span=latest[1] - base[1] if base else None, snapshot_count=len(snapshots),
                    query_seconds=round(time.monotonic() - started, 3),
                    message="仅汇总已识别关联文件。共享目录单独统计；缺少快照、读取受限或范围变化时不计算增长。")
