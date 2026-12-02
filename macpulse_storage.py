"""MacPulse-owned storage inventory and bounded maintenance operations.

Inspection never creates a database. Cleanup accepts category IDs, never paths
from the page. Symlinked roots and shared/hard-linked log files are not modified.
"""
from contextlib import contextmanager
import fcntl
import json
import math
import os
from pathlib import Path
import re
import shutil
import sqlite3
import stat
import time


BUNDLE_ID = "local.macpulse.agent"
# 旧版扫描程序缓存仅用于迁移清理；当前本地 Python 扫描器不会构建或运行它。
ENGINE_DIR = "pearcleaner-engine"
ENGINE_LOCK = "build.lock"


class StorageManager:
    def __init__(self, *, home, data, cache, logs, project, app, temporary):
        self.home, self.data, self.cache, self.logs, self.project, self.app, self.temporary = (
            Path(os.path.abspath(p)) for p in (home, data, cache, logs, project, app, temporary))
        self.db = self.data / "history.db"

    @staticmethod
    def _exists(path):
        return os.path.lexists(path)

    @staticmethod
    def _check_path(path):
        """Reject links in the mutable part of a path, including a linked root.

        /var is a standard macOS alias; compare below the resolved user/temp
        anchor instead of treating that OS alias as an app-controlled link.
        """
        path = Path(os.path.abspath(path))
        for part in (path, *path.parents):
            if part == Path("/var"):
                continue
            if part.is_symlink():
                raise ValueError("路径包含符号链接，已跳过：%s" % part)
        return path

    @contextmanager
    def maintenance(self):
        if not self.data.exists():
            yield
            return
        self._check_path(self.data)
        fd = os.open(self.data / "scan.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError as exc:
                raise RuntimeError("正在扫描或执行维护，请稍后重试。") from exc
            yield
        finally:
            os.close(fd)

    @contextmanager
    def engine_maintenance(self, category):
        """清理应用卸载扫描程序时持有它的编译锁：正在编译或准备扫描程序时拒绝清理。"""
        directory = self.cache / ENGINE_DIR
        if category not in {"all-cache", "app-engine"} or not directory.is_dir():
            yield
            return
        lock = self._check_path(directory / ENGINE_LOCK)
        fd = os.open(lock, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        try:
            if os.fstat(fd).st_nlink != 1:
                raise ValueError("扫描程序的编译锁有多个硬链接，已跳过。")
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError as exc:
                raise RuntimeError("正在准备应用卸载的扫描程序，请完成后再清理。") from exc
            yield
        finally:
            os.close(fd)

    @contextmanager
    def build_maintenance(self, category):
        if category not in {"all-cache", "build", "build-manifest", "temporary"} or not (self.cache / "build").exists():
            yield
            return
        lock = self._check_path(self.cache / "build/agent-build.lock")
        fd = os.open(lock, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        try:
            if os.fstat(fd).st_nlink != 1:
                raise ValueError("构建锁有多个硬链接，已跳过。")
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError as exc:
                raise RuntimeError("正在构建更新，请完成后再清理缓存。") from exc
            yield
        finally:
            os.close(fd)

    @contextmanager
    def database(self, write=False, path=None):
        path = self.db if path is None else Path(path)
        if not path.exists():
            yield None
            return
        self._check_path(path)
        for suffix in ("-wal", "-shm", "-journal"):
            self._check_path(Path(str(path) + suffix))
        if write:
            # A linked main database must not modify an unrelated inode.
            if path.stat().st_nlink != 1:
                raise ValueError("数据库有多个硬链接，已跳过维护。")
            for suffix in ("-wal", "-shm", "-journal"):
                sidecar = self._check_path(Path(str(path) + suffix))
                if sidecar.exists() and sidecar.stat().st_nlink != 1:
                    raise ValueError("数据库辅助文件有多个硬链接，已跳过维护。")
        uri = path.as_uri() + ("?mode=rw" if write else "?mode=ro")
        con = sqlite3.connect(uri, uri=True, timeout=2)
        try:
            con.execute("PRAGMA busy_timeout=2000")
            yield con
        finally:
            con.close()

    def database_counts(self):
        result = {"snapshots": 0, "ai": 0, "earliest_ts": None, "latest_ts": None, "error": None}
        try:
            with self.database() as con:
                if con is not None:
                    for key, table in (("snapshots", "snapshots"), ("ai", "ai_cache")):
                        result[key] = con.execute("SELECT count(*) FROM " + table).fetchone()[0]
                    result["earliest_ts"], result["latest_ts"] = con.execute("SELECT MIN(ts),MAX(ts) FROM snapshots").fetchone()
        except (OSError, sqlite3.Error) as exc:
            result["error"] = str(exc)
        return result

    def _temporary_paths(self):
        paths = [p for p in (self.project / "bin/mpmon.tmp", self.project / "bin/mpwatch.tmp") if p.exists()]
        for root in dict.fromkeys((self.data, self.cache, self.logs, self.cache / "build")):
            try:
                for entry in root.iterdir():
                    if re.fullmatch(r"(?:config|report|agent-build)-.+\.tmp|(?:ai|hints)\.json\.tmp", entry.name):
                        paths.append(entry)
            except OSError:
                pass
        if self.temporary.exists():
            paths.append(self.temporary)
        return paths

    def _crash_paths(self):
        reports = self.home / "Library/Logs/DiagnosticReports"
        result = []
        identities = (str(self.app), str(self.project / "bin/mpmon"), str(self.project / "bin/mpwatch"),
                      str(self.project / "macpulse.py"))
        for directory in (reports, reports / "Retired"):
            try:
                entries = list(directory.iterdir())
            except OSError:
                continue
            for entry in entries:
                if not re.fullmatch(r"(?:MacPulse|mpmon|mpwatch)[_-].+\.(?:ips|crash)", entry.name) or entry.is_symlink():
                    continue
                try:
                    with entry.open("r", errors="replace") as file:
                        content = file.read(512_000)
                    if any(identity in content or json.dumps(identity)[1:-1] in content for identity in identities):
                        result.append(entry)
                except OSError:
                    pass
        return result

    def definitions(self):
        library = self.home / "Library"
        counts = self.database_counts()
        def item(id, label, group, paths, detail, action=None, **extra):
            return dict(id=id, label=label, group=group, paths=list(dict.fromkeys(str(p) for p in paths)),
                        detail=detail, action=action, **extra)
        items = [
            item("report", "界面数据缓存", "cache", [self.cache / "report-data.json", self.cache / "report.html"],
                 "主窗口读取的扫描数据，清理后按需从已有历史重建；也可清除旧版本遗留的网页报告。", "清理"),
            item("logs", "运行日志", "cache", [self.logs / "macpulse.log"],
                 "清空日志内容；正在运行的后台任务可继续写入。", "清空"),
            item("temporary", "临时文件", "cache", self._temporary_paths(),
                 "仅清理超过 24 小时且没有存活创建进程的 MacPulse 临时文件；当前写入会保留。", "清理残留"),
            item("build", "编译缓存", "cache", self._build_paths(),
                 "Swift 模块等构建缓存，下一次安装或构建时重新生成。", "清理"),
            item("app-engine", "旧版应用扫描器残留", "cache", self._engine_paths(),
                 "旧版本留下的扫描程序和 Swift 编译缓存；当前扫描器直接使用本地 Python，不再调用或重建这些文件。", "清理"),
            item("build-manifest", "更新构建缓存", "cache", [self.cache / "build/agent-build.json"],
                 "已验证更新的构建清单；清理后下次更新会重新验证和构建。正在更新时保留。", "清理"),
            item("bytecode", "Python 缓存", "cache", [self.project / "__pycache__"],
                 "Python 运行时生成的字节码；不影响扫描历史和设置。", "清理"),
            item("web-data", "网页界面遗留缓存", "cache", [library / "WebKit" / BUNDLE_ID,
                 library / "Caches" / BUNDLE_ID, library / "HTTPStorages" / BUNDLE_ID,
                 library / "HTTPStorages" / (BUNDLE_ID + ".binarycookies")],
                 "旧版基于网页的界面留下的缓存与网络存储。新版界面是原生的，不使用这些文件，可以清理。", "清理"),
            item("crashes", "诊断报告", "cache", self._crash_paths(),
                 "仅包含报告中能确认程序路径属于此 MacPulse 安装的诊断文件。", "清理"),
            item("database", "扫描历史数据库", "data", [self.db, Path(str(self.db) + "-wal"), Path(str(self.db) + "-shm"), Path(str(self.db) + "-journal")],
                 "由扫描历史容量上限自动维护；包含增长排行与空间趋势。手动清理保留最新扫描与增量索引。", "清除较早历史",
                 records=counts["snapshots"], earliest_ts=counts["earliest_ts"], latest_ts=counts["latest_ts"], db_error=counts["error"]),
            item("ai-cache", "AI 分析记录", "data", [],
                 "保存在同一个历史数据库中，占用已计入上项。清除后再次分析会重新请求所配置的 AI 接口；第三方服务商可能计费，MacPulse 不收取费用。", "清除记录",
                 records=counts["ai"], db_error=counts["error"], location=str(self.db)),
            item("performance", "应用与整机性能、异常事件", "data", [self.data / "performance.db",
                 self.data / "performance.db-wal", self.data / "performance.db-shm"],
                 "由上方性能日志的保留天数和容量上限自动维护；包含整机与应用的 CPU / 内存历史、MacPulse 自身占用和异常时的关联进程。"),
            item("settings", "设置与清理规则", "data", [self.data / "config.json", self.data / "hints.json"],
                 "保留用户设置；在对应设置页修改或恢复清理规则。", tab="scan"),
            item("ai-settings", "AI 接口与提示词配置", "data", [self.data / "ai.json"],
                 "包含接口地址、模型和提示词；API Key 单独存放在钥匙串。", tab="ai"),
            item("signing", "固定更新签名配置", "program", [self.data / "signing.json", self.data / "signing.lock"],
                 "公开证书及身份指纹；私钥保存在用户钥匙串。保留此身份，正常更新可延续磁盘授权。"),
            item("preferences", "界面偏好", "data", [library / "Preferences" / (BUNDLE_ID + ".plist")],
                 "由 macOS 管理窗口、工具栏和页面偏好。重置后重新打开 App 恢复默认布局。", "重置界面偏好", native=True),
            item("runtime", "运行状态与启动配置", "program", [self.data / "app.json", self.data / "scan.lock",
                 self.data / "watch.lock", self.data / "scan_now", self.data / "app-cleaner", self.cache / "scan-stamp.json"],
                 "用于启动程序和协调扫描；应用清理快照限量保留，超过 24 小时失效。运行时保留。"),
            item("agents", "后台任务与命令链接", "program", [library / "LaunchAgents/local.macpulse.plist"],
                 "每小时运行一次的定时任务；通过卸载命令注销，运行期间不直接删除。"),
            item("application", "应用与运行组件", "program", [self.app, self.project / "bin/mpmon", self.project / "bin/mpwatch"],
                 "运行所需程序文件；完整卸载时退出 App 后移除。"),
            item("source", "项目源码与资源", "program", [self.project / "macpulse.py", self.project / "macpulse_storage.py", self.project / "macpulse_performance.py", self.project / "macpulse_signing.py", self.project / "macpulse_apps.py", self.project / "macpulse_discovery.py", self.project / "macpulse_app_growth.py", self.project / "LICENSE",
                 self.project / "THIRD_PARTY_NOTICES.txt", self.project / "third_party",
                 self.project / "report_template.html", self.project / "app", self.project / "assets"],
                 "本地源码、页面和图标，更新与构建时需要。"),
        ]
        link = Path("/usr/local/bin/macpulse")
        if link.is_symlink() and os.path.realpath(link) == str(self.project / "macpulse.py"):
            next(i for i in items if i["id"] == "agents")["paths"].append(str(link))
        # Every unrecognized child is visible, but isn't assumed to be disposable.
        known = {p for i in items for p in i["paths"]} | {str(self.cache), str(self.logs), str(self.cache / ENGINE_DIR)}
        other = []
        for root in dict.fromkeys((self.data, self.cache, self.logs)):
            try:
                for path in root.iterdir():
                    if str(path) not in known:
                        other.append(path)
            except OSError:
                pass
        items.append(item("other", "其他应用目录文件", "data", other,
                          "未识别的文件仅展示，不自动当作缓存删除。可在 Finder 中检查。"))
        return items

    def inventory(self):
        items = self.definitions()
        seen_total = set()
        total = 0
        deadline = time.monotonic() + 8
        for item in items:
            previous_total = total
            seen_item = set()
            size = count = 0
            partial = False
            errors = []
            present = []
            locations = []
            for name in item["paths"]:
                path = Path(name)
                if not self._exists(path):
                    continue
                present.append(name)
                before_size = size
                before_errors = len(errors)
                path_partial = False
                stack = [path]
                while stack:
                    current = stack.pop()
                    if time.monotonic() > deadline or count >= 100_000:
                        partial = True
                        path_partial = True
                        break
                    try:
                        st = current.lstat()
                        identity = (st.st_dev, st.st_ino)
                        if identity in seen_item:
                            continue
                        seen_item.add(identity)
                        allocated = st.st_blocks * 512
                        size += allocated
                        if identity not in seen_total:
                            total += allocated
                            seen_total.add(identity)
                        if stat.S_ISDIR(st.st_mode):
                            stack.extend(current.iterdir())
                        else:
                            count += 1
                    except OSError as exc:
                        errors.append(str(exc))
                        partial = True
                locations.append(dict(path=name, bytes=size - before_size,
                                      partial=path_partial or len(errors) > before_errors,
                                      is_file=not path.is_dir()))
            item.update(bytes=size, accounted_bytes=total - previous_total, files=count,
                        partial=partial, errors=errors[:3], existing_paths=present,
                        locations=locations,
                        present=bool(present) or bool(item.get("records")),
                        can_clear=bool(item.get("action")) and (bool(present) or bool(item.get("records"))))
            if item["id"] == "database":
                item["can_clear"] = item.get("records", 0) > 1 and not item.get("db_error")
            if item["id"] == "preferences":
                # The preferences daemon may hold values that haven't been flushed to disk.
                item["can_clear"] = True
        database = next(item for item in items if item["id"] == "database")
        limit_gb = 1.0
        try:
            configuration = json.loads((self.data / "config.json").read_text())
            candidate = float(configuration.get("scan_history_max_gb", 1))
            if math.isfinite(candidate):
                limit_gb = min(100, max(0.01, candidate))
        except (OSError, ValueError, TypeError, AttributeError):
            pass
        history = {"bytes": database["bytes"], "limit_bytes": int(limit_gb * 1_000_000_000),
                   "records": database.get("records", 0), "earliest_ts": database.get("earliest_ts"),
                   "latest_ts": database.get("latest_ts"), "minimum_retained": True}
        return {"ok": True, "items": items, "bytes": total, "partial": any(i["partial"] for i in items),
                "scan_history": history,
                "cache_bytes": sum(i["bytes"] for i in items if i["group"] == "cache"),
                "scope": "统计已知的 MacPulse 文件，按文件分配空间估算；硬链接在合计中去重，系统共享空间可能与实际释放量不同。",
                "external": "macOS 统一日志、权限记录和共享编译缓存由系统或对应应用管理，无法准确归属或在这里清除。"}

    def _engine_paths(self):
        """应用卸载扫描程序目录里的内容。编译锁不算在内：保留同一个锁文件，清理才能和正在进行的编译互斥。"""
        try:
            return [p for p in sorted((self.cache / ENGINE_DIR).iterdir()) if p.name != ENGINE_LOCK]
        except OSError:
            return []

    def _build_paths(self):
        """构建时可重新生成的 Swift 模块等缓存。"""
        return [self.project / ".build"]

    def _unlink(self, path):
        if not self._exists(path):
            return
        self._check_path(path)
        if not path.is_file():
            raise ValueError("不是普通文件，已跳过：%s" % path)
        path.unlink()

    def _remove_directory(self, path):
        if not self._exists(path):
            return
        self._check_path(path)
        if not path.is_dir():
            raise ValueError("不是目录，已跳过：%s" % path)
        shutil.rmtree(path)

    def _clear_temporary(self):
        cutoff = time.time() - 86400
        def stale(path):
            try:
                if path.is_symlink():
                    return False
                if path.stat().st_mtime >= cutoff:
                    return False
                if path.is_dir():
                    owner = path / ".macpulse-owner.json"
                    if owner.exists():
                        info = json.loads(owner.read_text())
                        pid = int(info.get("pid", 0))
                        if pid <= 0:
                            return False
                        try:
                            os.kill(pid, 0)
                            return False
                        except ProcessLookupError:
                            pass
                        except PermissionError:
                            return False
                    else:
                        return False  # Only directories created by our temporary-directory helper.
                return True
            except (OSError, ValueError, TypeError):
                return False
        for path in self._temporary_paths():
            candidates = list(path.iterdir()) if path == self.temporary and path.is_dir() and not path.is_symlink() else [path]
            for candidate in candidates:
                if stale(candidate):
                    if candidate.is_dir():
                        self._remove_directory(candidate)
                    else:
                        self._unlink(candidate)

    @staticmethod
    def _compact_database(con, messages):
        try:
            con.execute("VACUUM")
            checkpoint = con.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()
            if checkpoint and checkpoint[0]:
                messages.append("有进程正在读取数据库，部分空间将在连接释放后回收。")
        except sqlite3.Error:
            messages.append("记录已清除；数据库正在使用，空闲页面将供后续记录复用。")

    def _clear_history(self, keep_days, messages):
        cutoff = time.time() - keep_days * 86400 if keep_days else None
        with self.database(write=True) as con:
            if con is not None:
                with con:
                    if cutoff is None:
                        for table in ("sizes", "snapshots", "disk", "ai_cache", "ai_usage_log"):
                            con.execute("DELETE FROM " + table)
                    else:
                        con.execute("DELETE FROM sizes WHERE snap IN (SELECT id FROM snapshots WHERE ts<?)", (cutoff,))
                        con.execute("DELETE FROM snapshots WHERE ts<?", (cutoff,))
                        for table in ("disk", "ai_cache", "ai_usage_log"):
                            con.execute("DELETE FROM " + table + " WHERE ts IS NULL OR ts<?", (cutoff,))
                    con.execute("DELETE FROM paths WHERE id NOT IN (SELECT DISTINCT pid FROM sizes)")
                    con.execute("DELETE FROM state WHERE k LIKE 'alert_%'")
                    if not con.execute("SELECT 1 FROM snapshots LIMIT 1").fetchone():
                        # 没有任何扫描记录了：目录索引和文件事件位置也随之失效，下次从完整扫描重新建立。
                        con.execute("DELETE FROM state WHERE k IN ('last_full_scan', 'last_incremental', 'event_cursor', 'incremental_failures')")
                        if con.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='dir_index'").fetchone():
                            con.execute("DELETE FROM dir_index")
                self._compact_database(con, messages)
        # 性能数据库正被 App 写入时可能暂时打不开或被锁住。扫描历史这时已经清掉了，如实说明这一步没做成，
        # 而不是整体报失败（那样界面不会刷新，看起来像什么都没发生）。
        try:
            with self.database(write=True, path=self.data / "performance.db") as con:
                if con is not None:
                    tables = {row[0] for row in con.execute("SELECT name FROM sqlite_master WHERE type='table'")}
                    with con:
                        # 新版的性能历史表，以及旧版留下、尚未迁移的表。应用名称编号表（app_names）由 App 维护：
                        # 运行中的 App 在内存里缓存了编号，这里删掉会让之后写入的记录找不到名称。
                        for table, time_column in (("perf_10s", "bucket"), ("perf_1m", "bucket"), ("app_1m", "minute"), ("storage_1m", "minute"),
                                                   ("samples", "last"), ("application_samples", "last"), ("events", "ts")):
                            if table in tables:
                                con.execute("DELETE FROM " + table + ("" if cutoff is None else " WHERE " + time_column + "<?"),
                                            () if cutoff is None else (cutoff,))
                        if "alert_state" in tables:
                            con.execute("DELETE FROM alert_state")
                    self._compact_database(con, messages)
        except sqlite3.Error as error:
            messages.append("性能历史未能清除（%s），可稍后重试。" % error)
        usage = self.data / "resource-history.json"
        if self._exists(usage):
            self._check_path(usage)
            if not usage.is_file() or usage.stat().st_nlink != 1:
                raise ValueError("资源历史不是独立的普通文件，已跳过。")
            if cutoff is None:
                self._unlink(usage)
            else:
                rows = json.loads(usage.read_text())
                if not isinstance(rows, list):
                    raise ValueError("资源历史格式不正确。")
                kept = [row for row in rows if isinstance(row, dict)
                        and isinstance(row.get("t"), (int, float)) and row["t"] >= cutoff]
                # Native callers also prune their in-memory copy on their serial queue.
                temporary = usage.with_name("resource-history-clear.tmp")
                fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
                try:
                    with os.fdopen(fd, "w") as handle:
                        json.dump(kept, handle, ensure_ascii=False)
                    os.replace(temporary, usage)
                finally:
                    if temporary.exists():
                        temporary.unlink()
        self._unlink_reports()

    def _unlink_reports(self):
        """历史变更后移除派生界面数据及旧版网页报告。"""
        for name in ("report-data.json", "report.html"):
            self._unlink(self.cache / name)
        if self.data != self.cache:
            self._unlink(self.data / "report.html")

    def clear(self, category, *, confirmed=False, keep_days=0):
        allowed = {"report", "logs", "temporary", "build", "build-manifest", "app-engine", "bytecode", "crashes", "web-data", "database",
                   "ai-cache", "all-cache", "all-history"}
        if category not in allowed:
            raise ValueError("不支持清理此项目。")
        if confirmed is not True:
            raise ValueError("清理前需要确认。")
        if category == "all-history" and (isinstance(keep_days, bool) or not isinstance(keep_days, int)
                                           or not 0 <= keep_days <= 365):
            raise ValueError("保留天数必须为 0 到 365 的整数。")
        messages = []
        before = self.inventory()["bytes"]
        with self.maintenance(), self.build_maintenance(category), self.engine_maintenance(category):
            definitions = {item["id"]: item for item in self.definitions()}
            item = definitions.get(category)
            if category == "all-history":
                self._clear_history(keep_days, messages)
            elif category == "all-cache":
                for key in ("report", "logs", "temporary", "build", "build-manifest", "app-engine", "bytecode", "crashes", "web-data"):
                    self._clear_files(key, definitions[key])
            elif category in ("database", "ai-cache"):
                with self.database(write=True) as con:
                    if con is not None:
                        con.execute("BEGIN IMMEDIATE")
                        try:
                            if category == "ai-cache":
                                con.execute("DELETE FROM ai_cache")
                            else:
                                latest = con.execute("SELECT max(id) FROM snapshots").fetchone()[0]
                                if latest is not None:
                                    con.execute("DELETE FROM sizes WHERE snap!=?", (latest,))
                                    con.execute("DELETE FROM snapshots WHERE id!=?", (latest,))
                                con.execute("DELETE FROM disk WHERE ts!=(SELECT max(ts) FROM disk)")
                                con.execute("DELETE FROM paths WHERE id NOT IN (SELECT DISTINCT pid FROM sizes)")
                                con.execute("DELETE FROM state WHERE k LIKE 'alert_grow:%'")
                            con.commit()
                        except Exception:
                            con.rollback()
                            raise
                        self._compact_database(con, messages)
                # Remove generated views containing old history/AI results; the App rebuilds them on demand.
                self._unlink_reports()
            else:
                self._clear_files(category, item)
        inventory = self.inventory()
        message = ("已清空所有缓存，历史记录已保留。" if category == "all-cache" else
                   ("已清除所有历史数据。" if not keep_days else "已清除较早历史，保留最近 %d 天的数据。" % keep_days)
                   if category == "all-history" else "已完成清理。")
        return {"ok": True, "id": category, "keep_days": keep_days,
                "freed_bytes": max(0, before - inventory["bytes"]),
                "message": message + "".join(messages), "inventory": inventory}

    def _clear_files(self, category, item):
        if category == "logs":
            for name in item["paths"]:
                path = Path(name)
                if not self._exists(path):
                    continue
                self._check_path(path)
                fd = os.open(path, os.O_WRONLY | os.O_NOFOLLOW)
                try:
                    st = os.fstat(fd)
                    if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
                        raise ValueError("日志不是独立的普通文件，已跳过。")
                    os.ftruncate(fd, 0)
                finally:
                    os.close(fd)
        elif category == "temporary":
            self._clear_temporary()
        elif category == "build-manifest":
            self._unlink(self.cache / "build/agent-build.json")
        elif category in ("build", "app-engine", "bytecode", "web-data"):
            for name in item["paths"]:
                path = Path(name)
                if self._exists(path) and not path.is_dir():
                    self._unlink(path)
                else:
                    self._remove_directory(path)
        else:
            for name in item["paths"]:
                self._unlink(Path(name))
