#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
macpulse —— Mac 系统监控（原名 DiskWatch）

定期记录各目录的大小，帮你找出是谁在悄悄吃掉磁盘空间；图形界面里还能实时查看 CPU、内存、网络、GPU 和磁盘读写。
只用 Python 标准库和系统自带的 du，不需要安装依赖，也不会删除任何文件。

常用命令：
  macpulse                   等同于 macpulse status
  macpulse scan              立即完整扫描一次（约 1 分钟）
  macpulse status            磁盘与监控状态概览
  macpulse top [目录]        查看某个目录下各子项的大小和变化
  macpulse growth [-p 7d]    一段时间内增长最多的目录
  macpulse open              打开图形界面（~/Applications/MacPulse.app）
  macpulse perf              查看一次 CPU、内存、网络、GPU 和磁盘读写数据
  macpulse report            在浏览器中打开图表报告
  macpulse install           开启后台自动监控（launchd）
  macpulse uninstall         关闭后台自动监控
"""
from __future__ import annotations

import argparse
import base64
import concurrent.futures
import datetime as dt
import fcntl
import fnmatch
import json
import os
import plistlib
import re
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
import zlib
# urllib / socket / uuid 只在 AI 功能里用到，放到函数里再导入，扫描和生成报告时少占约 5 MB 内存

HOME = os.path.expanduser("~")
APP_DIR = os.path.expanduser(os.environ.get("MACPULSE_DIR", "~/.macpulse"))
DB_PATH = os.path.join(APP_DIR, "history.db")
CONFIG_PATH = os.path.join(APP_DIR, "config.json")
REPORT_PATH = os.path.join(APP_DIR, "report.html")
LOCK_PATH = os.path.join(APP_DIR, "scan.lock")
LOG_PATH = os.path.join(APP_DIR, "macpulse.log")
FORCE_PATH = os.path.join(APP_DIR, "scan_now")
SCRIPT_PATH = os.path.realpath(__file__)
TEMPLATE_PATH = os.path.join(os.path.dirname(SCRIPT_PATH), "report_template.html")
LABEL = "local.macpulse"
PLIST_PATH = os.path.join(HOME, "Library", "LaunchAgents", LABEL + ".plist")
AGENT_APP = os.path.join(HOME, "Applications", "MacPulse.app")   # 图形界面 + 后台扫描启动器
AGENT_EXE = os.path.join(AGENT_APP, "Contents", "MacOS", "MacPulse")
APP_PATHS_FILE = os.path.join(HOME, ".macpulse", "app.json")  # App 从这里读取脚本和 Python 的位置
APP_SRC = os.path.join(os.path.dirname(SCRIPT_PATH), "app", "main.swift")
MONITOR_SRC = os.path.join(os.path.dirname(SCRIPT_PATH), "app", "mpmon.swift")
MONITOR_BIN = os.path.join(os.path.dirname(SCRIPT_PATH), "bin", "mpmon")   # 性能监控组件
ASSETS_DIR = os.path.join(os.path.dirname(SCRIPT_PATH), "assets")
ICON_ICNS = os.path.join(ASSETS_DIR, "AppIcon.icns")
ICON_PNG = os.path.join(ASSETS_DIR, "icon-128.png")
FDA_URL = "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
LINK_PATH = "/usr/local/bin/macpulse"

# 改名前（DiskWatch）使用的位置，macpulse install 会把它们迁移过来
OLD_APP_DIR = os.path.join(HOME, ".diskwatch")
OLD_LABEL = "local.diskwatch"
OLD_PLIST_PATH = os.path.join(HOME, "Library", "LaunchAgents", OLD_LABEL + ".plist")
OLD_APPS = [os.path.join(HOME, "Applications", "DiskWatch.app"),
            os.path.join(os.path.dirname(SCRIPT_PATH), "DiskWatch.app")]   # 后者是更早版本只含启动器的位置
OLD_LINK_PATH = "/usr/local/bin/diskwatch"
OLD_KEYCHAIN_SERVICE = "DiskWatch AI"
LSREGISTER = ("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/"
              "Support/lsregister")

DEFAULT_CONFIG = {
    "roots": ["/Users", "/Applications", "/Library", "/opt", "/usr/local", "/private",
              "/System/Volumes/Data/System"],
    "min_dir_mb": 10,
    "min_file_mb": 50,
    "scan_interval_hours": 6,
    "alert_free_gb": 20,
    "alert_growth_gb": 2,
    "min_growth_mb": 50,
    "notify": True,
    "scan_workers": 3,
    "cleanup_min_mb": 100,
    "perf_order": ["cpu", "mem", "disk", "net", "gpu"],
    "perf_off": [],
    "menubar_order": ["cpu", "mem", "disk", "net", "gpu"],
    "menubar_off": [],
}

OLD_DEFAULT_ROOTS = [["/Users", "/Applications", "/Library", "/opt", "/usr/local", "/private"]]

# (键, 显示名, 秒数)；None 表示与最早一次扫描比较
PERIODS = [("1d", "24 小时", 86400), ("7d", "7 天", 7 * 86400),
           ("30d", "30 天", 30 * 86400), ("all", "全部", None)]
PERIOD_KEYS = [p[0] for p in PERIODS]

# 常见的“可清理”位置：(匹配模式, 名称, 建议)。只给建议，程序本身不会删除任何东西。
HINTS = [
    ("~/.Trash", "废纸篓", "在 Finder 中清倒废纸篓"),
    ("~/Library/Caches", "应用缓存", "各应用的缓存，退出对应应用后删除其子目录一般是安全的，应用会自动重建"),
    ("~/Library/Caches/Homebrew", "Homebrew 下载缓存", "运行 brew cleanup --prune=all"),
    ("~/Library/Caches/pip", "pip 缓存", "运行 pip cache purge"),
    ("~/Library/Caches/Yarn", "Yarn 缓存", "运行 yarn cache clean"),
    ("~/Library/Caches/ms-playwright", "Playwright 浏览器", "删除不用的浏览器版本，需要时 npx playwright install 重新下载"),
    ("~/Library/pnpm", "pnpm 存储", "运行 pnpm store prune"),
    ("~/.npm", "npm 缓存", "运行 npm cache clean --force"),
    ("~/.cache", "命令行工具缓存", "pip、huggingface 等工具的缓存，可按子目录删除"),
    ("~/.cache/huggingface", "Hugging Face 模型缓存", "删除不再使用的模型，或运行 huggingface-cli delete-cache"),
    ("~/Library/Developer/Xcode/DerivedData", "Xcode 编译缓存", "可直接删除，Xcode 会重新生成"),
    ("~/Library/Developer/Xcode/iOS DeviceSupport", "iOS 设备调试符号", "删除旧 iOS 版本对应的子目录"),
    ("~/Library/Developer/Xcode/Archives", "Xcode 归档", "在 Xcode → Organizer 中删除旧归档"),
    ("~/Library/Developer/CoreSimulator", "iOS 模拟器", "运行 xcrun simctl delete unavailable"),
    ("~/Library/Application Support/MobileSync/Backup", "iPhone / iPad 备份", "Finder 中选中设备 → 管理备份，删除旧备份"),
    ("~/Library/Containers/com.tencent.xinWeChat", "微信数据", "在微信「设置 → 存储空间」中清理聊天文件和缓存"),
    ("~/Library/Containers/com.docker.docker", "Docker Desktop 磁盘", "运行 docker system prune -a 清理不用的镜像和容器"),
    ("~/.colima", "Colima 虚拟机（Docker）", "运行 docker system prune -a 清理不用的镜像和容器"),
    ("~/.gradle/caches", "Gradle 缓存", "可删除，下次构建会重新下载"),
    ("~/.m2/repository", "Maven 本地仓库", "可删除不用的依赖，下次构建会重新下载"),
    ("~/.nvm/versions/node", "nvm 安装的 Node 版本", "nvm ls 查看，nvm uninstall <版本> 删除不用的"),
    ("~/Library/Application Support/Code/CachedData", "VS Code 缓存", "退出 VS Code 后可删除"),
    ("~/Library/Application Support/Code/User/workspaceStorage", "VS Code 工作区缓存", "可删除旧项目对应的子目录"),
    ("~/Library/Logs", "日志", "可删除旧日志"),
    ("~/Downloads", "下载", "检查不再需要的安装包（.dmg / .pkg / .zip）和视频"),
    ("/private/var/folders", "系统临时目录", "由系统管理，重启后会部分清理"),
    ("/System/Volumes/Data/System/Library/AssetsV2", "系统下载的资源",
     "Siri、听写、字体、语言模型等，由 macOS 自动管理，不建议手动删除；关闭不用的 Siri / 听写功能后系统会逐步清理"),
    ("/private/var/vm", "虚拟内存 / 休眠文件", "由系统管理，退出占内存大的应用或重启后会变小"),
    ("*/miniforge*/pkgs", "conda 包缓存", "运行 conda clean --all"),
    ("*/miniconda*/pkgs", "conda 包缓存", "运行 conda clean --all"),
    ("*/anaconda*/pkgs", "conda 包缓存", "运行 conda clean --all"),
    ("*/node_modules", "node_modules", "项目依赖，可删除后用 npm install 重建（不用的旧项目尤其值得删）"),
]

DENIED_RE = re.compile(r"^du: (.+): (Operation not permitted|Permission denied)$")


# ───────────────────────────── 格式化 ─────────────────────────────

def b2s(b, signed=False):
    """字节数 → 可读字符串（十进制单位，与“系统设置 → 储存空间”一致）。"""
    sign = ""
    if signed:
        sign = "+" if b > 0 else ("-" if b < 0 else "")
    a = abs(b)
    for unit, div in (("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("KB", 1e3)):
        if a >= div:
            v = a / div
            num = "%.0f" % v if v >= 100 else ("%.1f" % v if v >= 10 else "%.2f" % v)
            return "%s%s %s" % (sign, num, unit)
    return "%s%d B" % (sign, a)


def kb2s(kb, signed=False):
    return b2s(kb * 1024, signed)


def mb2kb(mb):
    return int(mb * 1e6 / 1024)


DATA_VOL = "/System/Volumes/Data"


def short(p):
    if p.startswith(DATA_VOL + "/"):
        p = p[len(DATA_VOL):]  # 数据卷里的路径和根目录下的同名路径是同一个位置（firmlink）
    if p == HOME:
        return "~"
    if p.startswith(HOME + "/"):
        return "~" + p[len(HOME):]
    return p


def tstr(ts):
    return dt.datetime.fromtimestamp(ts).strftime("%Y-%m-%d %H:%M")


def span_text(sec):
    if sec < 5400:
        return "%d 分钟" % max(1, round(sec / 60))
    if sec < 1.5 * 86400:
        return "%d 小时" % round(sec / 3600)
    return "%d 天" % round(sec / 86400)


def interval_text(hours):
    hours = float(hours or 0)
    return "不自动完整扫描（只手动扫描）" if hours <= 0 else "每 %g 小时完整扫描一次" % hours


def log(msg):
    print("[%s] %s" % (dt.datetime.now().strftime("%Y-%m-%d %H:%M:%S"), msg), flush=True)


# ───────────────────────────── 配置与数据库 ─────────────────────────────

def load_config():
    cfg = dict(DEFAULT_CONFIG)
    if os.path.exists(CONFIG_PATH):
        try:
            with open(CONFIG_PATH, encoding="utf-8") as f:
                user = json.load(f)
            cfg.update({k: v for k, v in user.items() if not k.startswith("_")})
            if cfg.get("roots") in OLD_DEFAULT_ROOTS:  # 用户没改过扫描范围：升级到新的默认值
                cfg["roots"] = DEFAULT_CONFIG["roots"]
                save_config(cfg)
        except (OSError, ValueError) as e:
            print("⚠️  配置文件 %s 读取失败（%s），本次使用默认配置" % (CONFIG_PATH, e), file=sys.stderr)
    else:
        save_config(DEFAULT_CONFIG)
    return cfg


def save_config(cfg):
    os.makedirs(APP_DIR, exist_ok=True)
    with open(CONFIG_PATH, "w", encoding="utf-8") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=2)


def resolve_roots(cfg):
    out = []
    for r in cfg["roots"]:
        p = os.path.realpath(os.path.expanduser(r))
        if os.path.isdir(p) and p not in out:
            out.append(p)
    # 去掉嵌套在其他根目录里的，避免重复统计
    return [p for p in out if not any(p != q and p.startswith(q.rstrip("/") + "/") for q in out)]


SCHEMA = """
CREATE TABLE IF NOT EXISTS snapshots (
    id INTEGER PRIMARY KEY, ts INTEGER NOT NULL, total INTEGER, free INTEGER,
    seconds REAL, roots TEXT, denied TEXT, tm_snapshots INTEGER
);
CREATE TABLE IF NOT EXISTS paths (
    id INTEGER PRIMARY KEY, path TEXT UNIQUE NOT NULL, is_file INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS sizes (
    snap INTEGER NOT NULL, pid INTEGER NOT NULL, kb INTEGER NOT NULL,
    PRIMARY KEY (snap, pid)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS disk (ts INTEGER PRIMARY KEY, total INTEGER, free INTEGER);
CREATE TABLE IF NOT EXISTS state (k TEXT PRIMARY KEY, v TEXT);
CREATE TABLE IF NOT EXISTS ai_cache (path TEXT PRIMARY KEY, ts INTEGER, endpoint TEXT, model TEXT, result TEXT);
"""


def open_db():
    os.makedirs(APP_DIR, exist_ok=True)
    con = sqlite3.connect(DB_PATH, timeout=60)
    con.execute("PRAGMA journal_mode=WAL")
    con.executescript(SCHEMA)
    cols = [r[1] for r in con.execute("PRAGMA table_info(snapshots)")]
    if "volumes" not in cols:
        con.execute("ALTER TABLE snapshots ADD COLUMN volumes TEXT")
    return con


def state_get(con, k, default=None):
    row = con.execute("SELECT v FROM state WHERE k=?", (k,)).fetchone()
    return row[0] if row else default


def state_set(con, k, v):
    with con:
        con.execute("INSERT OR REPLACE INTO state(k, v) VALUES (?, ?)", (k, str(v)))


def acquire_lock():
    os.makedirs(APP_DIR, exist_ok=True)
    f = open(LOCK_PATH, "w")
    try:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        f.close()
        return None
    return f


# ───────────────────────────── 扫描 ─────────────────────────────

def disk_usage():
    """返回 (总容量, 可用) 字节数。可用空间不含系统可自动清除的 purgeable 空间。"""
    path = "/System/Volumes/Data" if os.path.isdir("/System/Volumes/Data") else "/"
    st = os.statvfs(path)
    return st.f_blocks * st.f_frsize, st.f_bavail * st.f_frsize


def record_disk(con, total, free, ts=None):
    with con:
        con.execute("INSERT OR REPLACE INTO disk(ts, total, free) VALUES (?, ?, ?)",
                    (int(ts or time.time()), total, free))


def apfs_volumes():
    """数据卷所在 APFS 容器里各卷的占用：{"Data": 字节, "System": …, "VM": …, "Preboot": …}。"""
    try:
        info = plistlib.loads(subprocess.run(["/usr/sbin/diskutil", "info", "-plist", "/System/Volumes/Data"],
                                             capture_output=True, timeout=30).stdout)
        ref = info.get("APFSContainerReference")
        lst = plistlib.loads(subprocess.run(["/usr/sbin/diskutil", "apfs", "list", "-plist"],
                                            capture_output=True, timeout=30).stdout)
        for c in lst.get("Containers", []):
            if c.get("ContainerReference") == ref:
                out = {}
                for v in c.get("Volumes", []):
                    role = (v.get("Roles") or ["Other"])[0]
                    out[role] = out.get(role, 0) + int(v.get("CapacityInUse", 0))
                return out
    except (OSError, subprocess.SubprocessError, ValueError, plistlib.InvalidFileException):
        pass
    return None


def count_tm_snapshots():
    try:
        out = subprocess.run(["/usr/bin/tmutil", "listlocalsnapshots", "/"],
                             capture_output=True, text=True, timeout=30).stdout
        return sum(1 for line in out.splitlines() if line.startswith("com.apple"))
    except (OSError, subprocess.SubprocessError):
        return None


# 并行扫描参数：实测在 APFS + 内存紧张的情况下，3～4 路、每个 du 合并多个小目录效果最好（3 路内存更省）；
# 拆得太细（上千个 du）反而更慢，所以只拆大于 5 GB 的目录，最多往下拆 3 层。
SCAN_WORKERS = 3
SPLIT_MIN_KB = 5 * 1000 * 1000 * 1000 // 1024
SPLIT_MAX_DEPTH = 3
SOLO_UNIT_KB = 1000 * 1000 * 1000 // 1024   # 大于 1 GB 的单元单独用一个 du
BATCH_SIZE = 16                               # 小单元每 16 个合并成一个 du


def du_batch(paths, min_dir_kb, min_file_kb):
    """
    用一个 du 进程扫描若干目录。返回 (大项目[(路径, KB, 是否文件)], 各目录总大小{路径: KB}, 无权限路径)。
    只保留超过阈值的项目，其余行读完即丢，内存占用与目录里的文件数无关。
    """
    targets = {os.fsencode(p): p for p in paths}
    min_kb = min(min_dir_kb, min_file_kb)
    cands, totals = [], {}
    with tempfile.TemporaryFile() as err:
        proc = subprocess.Popen(["/usr/bin/du", "-a", "-x", "-k"] + list(paths), stdout=subprocess.PIPE, stderr=err)
        for line in proc.stdout:
            tab = line.find(b"\t")
            if tab <= 0:
                continue
            try:
                kb = int(line[:tab])
            except ValueError:
                continue
            raw = line[tab + 1:-1] if line.endswith(b"\n") else line[tab + 1:]
            target = targets.get(raw)
            if target is not None:
                totals[target] = kb
            elif kb >= min_kb:
                cands.append((raw, kb))
        proc.wait()
        err.seek(0)
        err_text = err.read().decode("utf-8", "replace")
    entries = []
    for raw, kb in cands:
        try:
            is_dir = stat.S_ISDIR(os.lstat(raw).st_mode)
        except OSError:
            continue  # 扫描过程中已被删除
        if (is_dir and kb >= min_dir_kb) or (not is_dir and kb >= min_file_kb):
            entries.append((raw.decode("utf-8", "replace"), kb, 0 if is_dir else 1))
    denied = [m.group(1) for m in map(DENIED_RE.match, err_text.splitlines()) if m]
    return entries, totals, denied


def plan_scan(roots, prev):
    """
    规划扫描单元：每个根目录拆到下一层；上次扫描大于 5 GB 的目录继续往下拆（最多 3 层）。
    被拆开的目录记下自身占用和直接包含的文件，它的总大小 = 自身 + 子目录总和 + 直接文件。
    """
    units, splits = [], {}

    def visit(path, depth, dev):
        est = prev.get(path, (None,))[0]
        if depth == 0 or (est is not None and est >= SPLIT_MIN_KB and depth < SPLIT_MAX_DEPTH):
            try:
                own = os.lstat(path).st_blocks // 2
                with os.scandir(path) as it:
                    children = list(it)
            except OSError:
                units.append((path, est or 0))   # 读不了就整体交给 du（它会报告无权限）
                return
            node = {"depth": depth, "own_kb": own, "files": [], "dirs": []}
            splits[path] = node
            for e in children:
                try:
                    st = e.stat(follow_symlinks=False)
                except OSError:
                    continue
                if stat.S_ISDIR(st.st_mode):
                    if st.st_dev != dev:
                        continue                 # 其他文件系统，与 du -x 一致
                    node["dirs"].append(e.path)
                    visit(e.path, depth + 1, dev)
                else:
                    node["files"].append((e.path, st.st_blocks // 2))
        else:
            units.append((path, est or 0))

    for r in roots:
        visit(r, 0, os.lstat(r).st_dev)
    return units, splits


def parallel_scan(roots, prev, min_dir_kb, min_file_kb, workers=SCAN_WORKERS):
    """并行扫描所有根目录，返回 (found{路径: (KB, 是否文件)}, 无权限路径, 各根目录 KB, 单元数)。"""
    units, splits = plan_scan(roots, prev)
    units.sort(key=lambda u: -u[1])                      # 大的先开始，避免最后只剩一个大单元在跑
    solo = [[p] for p, kb in units if kb >= SOLO_UNIT_KB]
    small = [p for p, kb in units if kb < SOLO_UNIT_KB]
    jobs = solo + [small[i:i + BATCH_SIZE] for i in range(0, len(small), BATCH_SIZE)]
    found, totals, denied = {}, {}, []
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        for entries, tot, den in pool.map(lambda j: du_batch(j, min_dir_kb, min_file_kb), jobs):
            for p, kb, f in entries:
                found[p] = (kb, f)
            totals.update(tot)
            denied += den
    # 被拆开的目录：自下而上汇总
    for path in sorted(splits, key=lambda p: -splits[p]["depth"]):
        node = splits[path]
        kb = node["own_kb"] + sum(totals.get(d, 0) for d in node["dirs"]) + sum(f[1] for f in node["files"])
        totals[path] = kb
        for fp, fkb in node["files"]:
            if fkb >= min_file_kb:
                found[fp] = (fkb, 1)
    root_set = set(roots)
    for path, kb in totals.items():
        if kb >= min_dir_kb or path in root_set:
            found[path] = (kb, 0)
    return found, denied, {r: totals.get(r, 0) for r in roots}, len(units)


def pack_denied(paths):
    """无权限目录列表压缩存储（通常几百条，压缩后只有几 KB）。"""
    return zlib.compress(json.dumps(paths[:5000], ensure_ascii=False).encode("utf-8"), 9)


def parse_denied(v):
    if not v:
        return []
    if isinstance(v, bytes):
        v = zlib.decompress(v).decode("utf-8")
    return json.loads(v)


def minimize_paths(paths):
    out = []
    for p in sorted(set(paths)):
        if not any(p.startswith(q.rstrip("/") + "/") for q in out):
            out.append(p)
    return out


def full_scan(con, cfg, verbose=False):
    roots = resolve_roots(cfg)
    min_dir_kb, min_file_kb = mb2kb(cfg["min_dir_mb"]), mb2kb(cfg["min_file_mb"])
    t0 = time.monotonic()  # 不计入睡眠时间
    last = con.execute("SELECT id FROM snapshots ORDER BY ts DESC LIMIT 1").fetchone()
    # 只需要上次扫描里够大的目录来决定怎么拆分（几十个），不必载入全部记录
    prev = {p: (kb, f) for p, kb, f in con.execute(
        "SELECT p.path, s.kb, p.is_file FROM sizes s JOIN paths p ON p.id = s.pid WHERE s.snap = ? AND s.kb >= ?",
        (last[0], SPLIT_MIN_KB))} if last else {}
    workers = max(1, min(4, int(cfg.get("scan_workers") or SCAN_WORKERS)))
    if verbose:
        print("  并行扫描中（%d 路）…" % workers, flush=True)
    found, denied, root_kb, n_units = parallel_scan(roots, prev, min_dir_kb, min_file_kb, workers)
    seconds = time.monotonic() - t0
    if verbose:
        for r in roots:
            print("  %-34s%10s" % (short(r), kb2s(root_kb[r])))
        print("  共 %d 个扫描单元，用时 %.0f 秒" % (n_units, seconds))
    total, free = disk_usage()
    ts = int(time.time())
    tm = count_tm_snapshots()
    vols = apfs_volumes()
    denied = minimize_paths(denied)

    with con:
        cur = con.execute(
            "INSERT INTO snapshots(ts, total, free, seconds, roots, denied, tm_snapshots, volumes) "
            "VALUES (?,?,?,?,?,?,?,?)",
            (ts, total, free, seconds, json.dumps(roots, ensure_ascii=False),
             pack_denied(denied), tm, json.dumps(vols) if vols else None))
        sid = cur.lastrowid
        con.executemany(
            "INSERT INTO paths(path, is_file) VALUES (?, ?) "
            "ON CONFLICT(path) DO UPDATE SET is_file = excluded.is_file",
            [(p, f) for p, (kb, f) in found.items()])
        ids = dict(con.execute("SELECT path, id FROM paths"))
        con.executemany("INSERT OR REPLACE INTO sizes(snap, pid, kb) VALUES (?, ?, ?)",
                        [(sid, ids[p], kb) for p, (kb, f) in found.items()])
        con.execute("INSERT OR REPLACE INTO disk(ts, total, free) VALUES (?, ?, ?)", (ts, total, free))
    thin_snapshots(con, ts)
    return sid


def thin_snapshots(con, now):
    """保留策略：3 天内全部保留；3–90 天每天保留最后一次；更早的每周保留一次。"""
    rows = con.execute("SELECT id, ts FROM snapshots ORDER BY ts").fetchall()
    keep, buckets = set(), {}
    for sid, ts in rows:
        age = now - ts
        if age < 3 * 86400:
            keep.add(sid)
            continue
        d = dt.datetime.fromtimestamp(ts)
        key = d.strftime("%Y-%m-%d") if age < 90 * 86400 else d.strftime("W%G-%V")
        buckets[key] = sid  # 按时间升序遍历，同一桶里最后一个胜出
    keep.update(buckets.values())
    drop = [sid for sid, _ in rows if sid not in keep]
    if not drop:
        return
    with con:
        con.executemany("DELETE FROM sizes WHERE snap = ?", [(s,) for s in drop])
        con.executemany("DELETE FROM snapshots WHERE id = ?", [(s,) for s in drop])
        con.execute("DELETE FROM paths WHERE id NOT IN (SELECT DISTINCT pid FROM sizes)")
        con.execute("DELETE FROM state WHERE k LIKE 'alert_grow:%' AND CAST(v AS REAL) < ?", (now - 7 * 86400,))
    if now - float(state_get(con, "last_vacuum", 0)) > 7 * 86400:
        con.execute("VACUUM")
        state_set(con, "last_vacuum", now)


# ───────────────────────────── 分析 ─────────────────────────────

def get_snapshots(con):
    return con.execute(
        "SELECT id, ts, total, free, seconds, roots, denied, tm_snapshots, volumes FROM snapshots ORDER BY ts"
    ).fetchall()


def load_sizes(con, sid):
    return {p: (kb, f) for p, kb, f in con.execute(
        "SELECT p.path, s.kb, p.is_file FROM sizes s JOIN paths p ON p.id = s.pid WHERE s.snap = ?", (sid,))}


def pick_base(snaps, seconds):
    """挑选用来对比的历史快照：时间上最接近“最新扫描 − seconds”的那一次。"""
    prev = snaps[:-1]
    if not prev:
        return None
    if seconds is None:
        return prev[0]
    target = snaps[-1][1] - seconds
    return min(prev, key=lambda s: abs(s[1] - target))


def compute_delta(cur, base, cur_denied, base_denied, roots, base_roots=None):
    """
    计算各路径大小变化，并剔除“读取权限变化”造成的假增长/假减少：
    某个目录这次能读、上次不能读（例如刚授予了完全磁盘访问权限），它的大小跳变不算增长。
    """
    changed = set(minimize_paths(set(cur_denied) ^ set(base_denied)))
    if base_roots is not None:
        changed |= set(roots) - set(base_roots)  # 新加入的扫描范围：没有历史可比，不算增长
    memo = {}

    def under_changed(p):  # 每个目录只判断一次，结果缓存（原来每个路径都要逐级往上找）
        r = memo.get(p)
        if r is None:
            if p in changed:
                r = True
            else:
                q = os.path.dirname(p)
                r = False if q == p else under_changed(q)
            memo[p] = r
        return r

    delta = {}
    for p in set(cur) | set(base):
        if changed and under_changed(p):
            continue
        delta[p] = cur.get(p, (0, 0))[0] - base.get(p, (0, 0))[0]
    root_set = set(roots)
    for x in changed:
        jump = cur.get(x, (0, 0))[0] - base.get(x, (0, 0))[0]
        q = x
        while jump and q not in root_set:
            nq = os.path.dirname(q)
            if nq == q:
                break
            q = nq
            if q in delta:
                delta[q] -= jump
    return delta


def find_culprits(delta, cur, roots, min_kb, limit=300):
    """
    找出“真正在增长”的目录：从根目录往下钻，
    如果增长主要（≥60%）来自几个子目录，就继续往下找；否则这个目录本身就是增长来源。
    """
    children = {}
    for p in delta:
        if p not in roots:
            children.setdefault(os.path.dirname(p), []).append(p)
    out = []

    def visit(p):
        d = delta.get(p, 0)
        if d < min_kb:
            return
        kids = [c for c in children.get(p, ()) if delta[c] >= min_kb]
        if kids and sum(delta[c] for c in kids) >= 0.6 * d:
            for c in kids:
                visit(c)
        else:
            out.append((p, cur.get(p, (0, 0))[0], d))

    for r in roots:
        visit(r)
    out.sort(key=lambda x: -x[2])
    return out[:limit]


def analyze(con, cfg, keys=PERIOD_KEYS):
    snaps = get_snapshots(con)
    if not snaps:
        return None
    latest = snaps[-1]
    cur = load_sizes(con, latest[0])
    roots = json.loads(latest[5])
    min_kb = mb2kb(cfg["min_growth_mb"])
    cache, periods = {}, {}
    for key, label, secs in PERIODS:
        if key not in keys:
            continue
        b = pick_base(snaps, secs)
        if b is None:
            periods[key] = None
            continue
        if b[0] not in cache:
            cache[b[0]] = load_sizes(con, b[0])
        delta = compute_delta(cur, cache[b[0]], parse_denied(latest[6]), parse_denied(b[6]), roots,
                              json.loads(b[5]))
        periods[key] = {"label": label, "base_ts": b[1], "span": latest[1] - b[1], "delta": delta,
                        "culprits": find_culprits(delta, cur, roots, min_kb)}
    return {"snaps": snaps, "latest": latest, "cur": cur, "roots": roots, "periods": periods}


FDA_ONLY = ["/.Trash", "/Library/Safari", "/Library/Mail", "/Library/Messages", "/Library/Cookies",
            "/Library/Containers/com.apple.mail", "/Library/Containers/com.apple.Safari",
            "/Library/Containers/com.apple.MobileSMS", "/Library/Containers/com.apple.Notes",
            "/Library/Calendars", "/Pictures/Photos Library.photoslibrary"]


def access_limited(denied):
    """
    扫描是否缺少完全磁盘访问权限。除了文稿/桌面/下载、其他应用的数据，
    还检查只有“完全磁盘访问权限”才能读的位置（邮件、信息、Safari、废纸篓等）——
    逐个弹窗允许过的权限不包括这些。
    """
    keys = {HOME + "/Desktop", HOME + "/Documents", HOME + "/Downloads"} | {HOME + p for p in FDA_ONLY}
    return any(p in keys or (p.startswith(HOME + "/Library/Containers/") and p.endswith("/Data")) for p in denied)


def is_project_node_modules(p):
    """
    只提示自己项目里最外层的 node_modules。以下情况都不能随便删：
    全局安装的命令行工具（…/lib/node_modules）、App 包内部、隐藏目录里工具自带的运行环境（~/.cache、~/.npm 等）。
    """
    parent = os.path.dirname(p)
    segs = parent.split("/")
    return (p.startswith("/Users/")
            and "node_modules" not in segs
            and "Library" not in segs  # ~/Library 里是 pnpm 存储、应用内置运行环境等
            and os.path.basename(parent) != "lib"
            and not any(seg.startswith(".") or seg.endswith(".app") for seg in segs))


# 用户可以在「设置 → 清理规则」里增删改规则，保存在 hints.json；没有这个文件时使用上面的内置规则。
HINTS_PATH = os.path.join(APP_DIR, "hints.json")
HINTS_MAX = 300
RULE_CATEGORIES = ["系统与个人", "应用", "开发工具", "包管理器", "Xcode", "容器与虚拟机", "其他"]
# 内置规则的分类（按路径）
HINT_CATEGORY = {
    "~/.Trash": "系统与个人", "~/Library/Caches": "系统与个人", "~/Library/Logs": "系统与个人", "~/Downloads": "系统与个人",
    "/private/var/folders": "系统与个人", "/System/Volumes/Data/System/Library/AssetsV2": "系统与个人",
    "/private/var/vm": "系统与个人", "~/Library/Application Support/MobileSync/Backup": "系统与个人",
    "~/Library/Containers/com.tencent.xinWeChat": "应用", "~/Library/Application Support/Code/CachedData": "应用",
    "~/Library/Application Support/Code/User/workspaceStorage": "应用",
    "~/Library/Caches/Homebrew": "包管理器", "~/Library/Caches/pip": "包管理器", "~/Library/Caches/Yarn": "包管理器",
    "~/Library/pnpm": "包管理器", "~/.npm": "包管理器", "~/.gradle/caches": "包管理器", "~/.m2/repository": "包管理器",
    "*/miniforge*/pkgs": "包管理器", "*/miniconda*/pkgs": "包管理器", "*/anaconda*/pkgs": "包管理器",
    "~/.cache": "开发工具", "~/.cache/huggingface": "开发工具", "~/Library/Caches/ms-playwright": "开发工具",
    "~/.nvm/versions/node": "开发工具", "*/node_modules": "开发工具",
    "~/Library/Developer/Xcode/DerivedData": "Xcode", "~/Library/Developer/Xcode/iOS DeviceSupport": "Xcode",
    "~/Library/Developer/Xcode/Archives": "Xcode", "~/Library/Developer/CoreSimulator": "Xcode",
    "~/Library/Containers/com.docker.docker": "容器与虚拟机", "~/.colima": "容器与虚拟机",
}


def rule_category(r):
    c = r.get("category") or HINT_CATEGORY.get(r.get("path", ""), "")
    return c if c in RULE_CATEGORIES else "其他"


def default_hint_rules():
    return [{"path": p, "name": t, "note": a, "category": HINT_CATEGORY.get(p, "其他"), "enabled": True} for p, t, a in HINTS]


def load_hint_rules():
    """完整规则列表（含停用的）及是否为用户自定义。"""
    try:
        with open(HINTS_PATH, encoding="utf-8") as f:
            data = json.load(f)
        rules = [r for r in data.get("rules", []) if isinstance(r, dict) and r.get("path") and r.get("name")]
        for r in rules:
            r["category"] = rule_category(r)
        return rules, True
    except (OSError, ValueError, AttributeError):
        return default_hint_rules(), False


def active_hints():
    """正在使用的规则：[(路径模式, 名称, 说明, 分类)]"""
    return [(r["path"], r["name"], r.get("note") or "", rule_category(r)) for r in load_hint_rules()[0] if r.get("enabled", True)]


def save_hint_rules(data):
    rules, seen = [], set()
    for r in data.get("rules") or []:
        path, name = str(r.get("path") or "").strip(), str(r.get("name") or "").strip()
        note = str(r.get("note") or "").strip()
        if not path and not name:
            continue  # 新增后没填写的空行
        if not name:
            raise RuntimeError("路径「%s」的规则缺少名称" % path)
        if not path:
            raise RuntimeError("规则「%s」缺少路径" % name)
        if not path.startswith(("/", "~", "*")):
            raise RuntimeError("规则「%s」的路径须以 /、~ 或 * 开头" % name)
        path = path.rstrip("/") or "/"
        if path in seen:
            raise RuntimeError("有两条规则的路径相同：%s" % path)
        seen.add(path)
        rule = {"path": path, "name": name[:60], "note": note[:300], "category": rule_category(r),
                "enabled": bool(r.get("enabled", True))}
        if r.get("source") == "ai":
            rule["source"] = "ai"
        rules.append(rule)
    if len(rules) > HINTS_MAX:
        raise RuntimeError("规则最多 %d 条" % HINTS_MAX)
    os.makedirs(APP_DIR, exist_ok=True)
    tmp = HINTS_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump({"version": 1, "rules": rules}, f, ensure_ascii=False, indent=2)
    os.replace(tmp, HINTS_PATH)


def hint_rules_public():
    rules, custom = load_hint_rules()
    return {"ok": True, "rules": rules, "custom": custom, "defaults": len(HINTS), "categories": RULE_CATEGORIES}


def add_hint_rules(new_rules):
    """追加规则（如 AI 生成的），路径已存在的跳过。返回实际新增的条数。"""
    rules = load_hint_rules()[0]
    have = {r["path"].rstrip("/") for r in rules}
    added = 0
    for r in new_rules or []:
        path = str(r.get("path") or "").strip().rstrip("/")
        if path and path not in have:
            rules.append(dict(r, path=path, enabled=True))
            have.add(path)
            added += 1
    save_hint_rules({"rules": rules})
    return added


def match_hints(cur, min_kb):
    pats = [(os.path.expanduser(p), t, a, c) for p, t, a, c in active_hints()]
    out = []
    for p, (kb, f) in cur.items():
        if f or kb < min_kb:
            continue
        for pat, title, adv, cat in pats:
            if fnmatch.fnmatchcase(p, pat):
                if pat.endswith("/node_modules") and not is_project_node_modules(p):
                    break
                out.append([p, kb, title, adv, cat])
                break
    out.sort(key=lambda r: -r[1])
    return out


# ───────────────────────────── 通知 ─────────────────────────────

def notify(title, msg):
    try:
        subprocess.run(["/usr/bin/osascript", "-e", "on run argv",
                        "-e", "display notification (item 2 of argv) with title (item 1 of argv) sound name \"Funk\"",
                        "-e", "end run", title, msg], capture_output=True, timeout=15)
    except (OSError, subprocess.SubprocessError):
        pass


def check_alerts(con, cfg, free, a):
    if not cfg.get("notify", True):
        return
    now = time.time()
    if free < cfg["alert_free_gb"] * 1e9:
        if now - float(state_get(con, "alert_free", 0)) > 12 * 3600:
            notify("磁盘空间不足", "可用空间只剩 %s，运行 macpulse report 查看是谁占用了空间" % b2s(free))
            state_set(con, "alert_free", now)
            log("已发送通知：可用空间 %s" % b2s(free))
    per = a["periods"].get("1d") if a else None
    if per:
        lim_kb = cfg["alert_growth_gb"] * 1e9 / 1024
        for p, kb, d in per["culprits"][:3]:
            if d < lim_kb:
                break
            key = "alert_grow:" + p
            if now - float(state_get(con, key, 0)) > 24 * 3600:
                notify("目录增长过快", "%s 在 %s内增长了 %s，现在 %s" % (short(p), span_text(per["span"]), kb2s(d), kb2s(kb)))
                state_set(con, key, now)
                log("已发送通知：%s 增长 %s" % (short(p), kb2s(d)))


# ───────────────────────────── 报告 ─────────────────────────────

def root_volume_name():
    """启动磁盘在 Finder 中显示的名称（通常是 Macintosh HD）。"""
    try:
        info = plistlib.loads(subprocess.run(["/usr/sbin/diskutil", "info", "-plist", "/"], capture_output=True, timeout=10).stdout)
        return info.get("VolumeName") or "Macintosh HD"
    except (OSError, subprocess.SubprocessError, ValueError, plistlib.InvalidFileException):
        return "Macintosh HD"


def build_report(con, cfg, a=None):
    a = a or analyze(con, cfg)
    if not a:
        return None
    snaps, latest, cur, roots, periods = a["snaps"], a["latest"], a["cur"], a["roots"], a["periods"]

    nodes = []
    for p, (kb, f) in cur.items():
        row = [p, kb, f]
        for key in PERIOD_KEYS:
            per = periods.get(key)
            row.append(None if per is None else per["delta"].get(p))
        nodes.append(row)
    nodes.sort(key=lambda r: -r[1])

    hints = match_hints(cur, mb2kb(cfg.get("cleanup_min_mb") or 100))

    # 需要画趋势线的路径：根目录、较大的目录、增长来源、可清理项
    hist_paths = set(roots)
    hist_paths.update(r[0] for r in nodes[:600] if r[1] >= mb2kb(100))
    for per in periods.values():
        if per:
            hist_paths.update(c[0] for c in per["culprits"])
    hist_paths.update(h[0] for h in hints)
    idx = {s[0]: i for i, s in enumerate(snaps)}
    pid2path = {pid: p for pid, p in con.execute("SELECT id, path FROM paths") if p in hist_paths}
    history = {p: [0] * len(snaps) for p in pid2path.values()}
    con.execute("CREATE TEMP TABLE IF NOT EXISTS hist_pids (pid INTEGER PRIMARY KEY)")
    con.execute("DELETE FROM hist_pids")
    con.executemany("INSERT INTO hist_pids(pid) VALUES (?)", [(pid,) for pid in pid2path])
    for snap, pid, kb in con.execute("SELECT s.snap, s.pid, s.kb FROM sizes s JOIN hist_pids h ON h.pid = s.pid"):
        i = idx.get(snap)
        if i is not None:
            history[pid2path[pid]][i] = kb

    disk = con.execute("SELECT ts, total, free FROM disk ORDER BY ts").fetchall()
    if len(disk) > 4000:
        step = len(disk) // 4000 + 1
        disk = disk[::step] + [disk[-1]]

    payload = {
        "generated": int(time.time()),
        "home": HOME,
        "roots": roots,
        "latest": {"ts": latest[1], "total": latest[2], "free": latest[3], "seconds": latest[4],
                   "denied": parse_denied(latest[6]), "tm": latest[7],
                   "volumes": json.loads(latest[8]) if latest[8] else None},
        "scan_count": len(snaps),
        "first_ts": snaps[0][1],
        "periods": {k: (None if v is None else {"label": v["label"], "base_ts": v["base_ts"], "span": v["span"]})
                    for k, v in periods.items()},
        "culprits": {k: (None if v is None else [list(c) for c in v["culprits"]]) for k, v in periods.items()},
        "nodes": nodes,
        "snap_ts": [s[1] for s in snaps],
        "history": history,
        "disk": [list(d) for d in disk],
        "hints": hints,
        "config": {"min_dir_mb": cfg["min_dir_mb"], "min_file_mb": cfg["min_file_mb"],
                   "min_growth_mb": cfg["min_growth_mb"], "interval_hours": cfg["scan_interval_hours"],
                   "alert_free_gb": cfg["alert_free_gb"], "alert_growth_gb": cfg["alert_growth_gb"],
                   "notify": bool(cfg.get("notify", True)), "scan_workers": int(cfg.get("scan_workers") or SCAN_WORKERS),
                   "cleanup_min_mb": cfg.get("cleanup_min_mb") or 100,
                   "perf_order": perf_order(cfg), "perf_off": perf_off(cfg),
                   "menubar_order": perf_order(cfg, "menubar_order"), "menubar_off": perf_off(cfg, "menubar_off"),
                   "config_path": short(CONFIG_PATH)},
        "protected_own": [APP_DIR, os.path.dirname(SCRIPT_PATH), AGENT_APP],
        "installed": os.path.exists(PLIST_PATH),
        "ai": ai_summary(con),
        "open_deleted": open_deleted_files(),
        "hint_rules": len(active_hints()),
        "volume_name": root_volume_name(),
        "limited": access_limited(parse_denied(latest[6])),
    }
    with open(TEMPLATE_PATH, encoding="utf-8") as f:
        tpl = f.read()
    icon = "data:image/gif;base64,R0lGODlhAQABAAAAACH5BAEKAAEALAAAAAABAAEAAAICTAEAOw=="
    if os.path.exists(ICON_PNG):
        with open(ICON_PNG, "rb") as f:
            icon = "data:image/png;base64," + base64.b64encode(f.read()).decode("ascii")
    head, tail = tpl.replace("__MACPULSE_ICON__", icon).split("__MACPULSE_DATA__", 1)
    tmp = REPORT_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        # 边编码边写入文件，不在内存里拼出整页 HTML（避免同一份数据复制好几遍）
        f.write(head)
        for chunk in json.JSONEncoder(ensure_ascii=False, separators=(",", ":")).iterencode(payload):
            f.write(chunk.replace("</", "<\\/"))
        f.write(tail)
    os.replace(tmp, REPORT_PATH)
    return REPORT_PATH


# ───────────────────────────── 命令 ─────────────────────────────

def need_data(a):
    if not a:
        print("还没有扫描数据，先运行：macpulse scan")
        return False
    return True


def print_disk_line():
    total, free = disk_usage()
    used = total - free
    print("磁盘：已用 %s / 共 %s（%d%%），可用 %s" % (b2s(used), b2s(total), round(used * 100 / total), b2s(free)))
    return total, free


def print_culprits(culprits, n):
    print("  %10s  %10s   %s" % ("增长", "现在大小", "路径"))
    for p, kb, d in culprits[:n]:
        print("  %10s  %10s   %s" % (kb2s(d, True), kb2s(kb), short(p)))


def agent_loaded():
    return subprocess.run(["launchctl", "print", "gui/%d/%s" % (os.getuid(), LABEL)],
                          capture_output=True).returncode == 0


def print_scan_summary(con, cfg):
    snaps = get_snapshots(con)
    if len(snaps) >= 2:
        prev, last = snaps[-2], snaps[-1]
        cur = load_sizes(con, last[0])
        roots = json.loads(last[5])
        delta = compute_delta(cur, load_sizes(con, prev[0]), parse_denied(last[6]),
                              parse_denied(prev[6]), roots, json.loads(prev[5]))
        cul = find_culprits(delta, cur, roots, mb2kb(cfg["min_growth_mb"]))
        print("\n与上次扫描（%s前）相比：" % span_text(last[1] - prev[1]))
        if cul:
            print_culprits(cul, 10)
        else:
            print("  没有目录增长超过 %g MB" % cfg["min_growth_mb"])
    elif snaps:
        print("\n这是第一次扫描，之后的扫描会显示各目录的增长情况。")
    if snaps and access_limited(parse_denied(snaps[-1][6])):
        print("\n⚠️  这次扫描没有完全磁盘访问权限，微信等应用的数据、文稿/桌面/下载可能没有统计到。")
        print("   运行 macpulse permission 查看如何授权。")


def scan_via_agent(cfg):
    """交给后台任务扫描，保证手动扫描和定时扫描使用同样的读取权限，结果才可比。"""
    con = open_db()
    before = con.execute("SELECT COALESCE(MAX(id), 0) FROM snapshots").fetchone()[0]
    con.close()
    open(FORCE_PATH, "w").close()
    r = subprocess.run(["launchctl", "kickstart", "gui/%d/%s" % (os.getuid(), LABEL)], capture_output=True, text=True)
    if r.returncode != 0:
        os.remove(FORCE_PATH)
        return False
    print("已交给后台任务扫描（与定时扫描使用相同权限），通常 1 分钟左右（期间可以正常使用电脑）…", flush=True)
    t0 = time.time()
    while time.time() - t0 < 1200:
        time.sleep(2)
        con = open_db()
        now = con.execute("SELECT COALESCE(MAX(id), 0) FROM snapshots").fetchone()[0]
        if now > before:
            # 等后台把报告和通知处理完（它释放锁即表示结束）
            lock = None
            for _ in range(60):
                lock = acquire_lock()
                if lock:
                    break
                time.sleep(1)
            if lock and os.path.exists(FORCE_PATH):
                os.remove(FORCE_PATH)  # 这次结果来自一次已在进行的扫描，不必再扫一遍
            row = con.execute("SELECT seconds FROM snapshots WHERE id = ?", (now,)).fetchone()
            print("扫描完成，用时 %.0f 秒。" % (row[0] or 0))
            print_disk_line()
            print_scan_summary(con, cfg)
            print("\n报告已更新，运行 macpulse report 查看图表。")
            return True
        con.close()
    print("后台扫描超过 20 分钟仍未完成，请查看日志 %s" % short(LOG_PATH))
    return True


def cmd_scan(args):
    cfg = load_config()
    if not args.auto and not args.here and agent_loaded():
        if scan_via_agent(cfg):
            return 0
    lock = acquire_lock()
    if lock is None:
        if not args.auto:
            print("已有一个扫描正在进行，请稍后再试。")
        return 1
    con = open_db()
    if args.auto:
        return auto_run(con, cfg)

    print("开始扫描（通常 1 分钟左右）…")
    full_scan(con, cfg, verbose=True)
    total, free = print_disk_line()
    print_scan_summary(con, cfg)
    a = analyze(con, cfg)
    check_alerts(con, cfg, free, a)
    build_report(con, cfg, a)
    print("\n报告已更新，运行 macpulse report 查看图表。")
    return 0


def set_scan_priority(background):
    """
    设置本进程（以及之后启动的 du 子进程）的优先级。
    - 定时扫描（background=True）：CPU 降低一档（nice 10），磁盘读取用 utility 等级——有别的程序读写磁盘时让路，
      电脑空闲时照常全速，不会像 launchd 的 Background 模式那样一直被压在最低档（实测会慢 10 倍）。
    - 手动扫描：正常优先级，尽快扫完。
    """
    try:
        import ctypes
        libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
        IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS = 0, 0
        IOPOL_IMPORTANT, IOPOL_UTILITY = 1, 4
        if background:
            os.nice(10)
            libc.setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_UTILITY)
        else:
            libc.setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_IMPORTANT)
    except (OSError, AttributeError):
        pass


def auto_run(con, cfg):
    """launchd 每小时调用一次：记录可用空间；距上次完整扫描超过设定间隔（或被要求立即扫描）时做一次完整扫描。"""
    try:
        if os.path.getsize(LOG_PATH) > 2_000_000:
            with open(LOG_PATH, "rb") as f:
                f.seek(-200_000, os.SEEK_END)
                tail = f.read()
            with open(LOG_PATH, "wb") as f:
                f.write(tail)
    except OSError:
        pass
    total, free = disk_usage()
    record_disk(con, total, free)
    last = con.execute("SELECT MAX(ts) FROM snapshots").fetchone()[0]
    forced = os.path.exists(FORCE_PATH)
    interval = float(cfg["scan_interval_hours"] or 0)
    due = forced or last is None or (interval > 0 and time.time() - last >= interval * 3600 - 600)
    if due:
        if forced:
            os.remove(FORCE_PATH)
        set_scan_priority(background=not forced)
        t = time.monotonic()
        full_scan(con, cfg)
        log("%s完整扫描完成，用时 %.0f 秒，可用 %s" % ("（手动触发）" if forced else "", time.monotonic() - t,
                                               b2s(disk_usage()[1])))
    a = analyze(con, cfg)
    check_alerts(con, cfg, free, a)
    build_report(con, cfg, a)
    return 0


def cmd_status(args):
    cfg = load_config()
    con = open_db()
    print_disk_line()
    snaps = get_snapshots(con)
    if not snaps:
        print("扫描记录：暂无，运行 macpulse scan 开始第一次扫描")
    else:
        last = snaps[-1]
        print("最近扫描：%s（%s前），用时 %.0f 秒；共保留 %d 次扫描，最早 %s" % (
            tstr(last[1]), span_text(time.time() - last[1]), last[4] or 0, len(snaps), tstr(snaps[0][1])))
    if agent_loaded():
        print("后台监控：已开启（每小时记录可用空间，%s）" % interval_text(cfg["scan_interval_hours"]))
    else:
        print("后台监控：未开启，运行 macpulse install 开启")
    if snaps and access_limited(parse_denied(snaps[-1][6])):
        print("读取权限：⚠️  缺少完全磁盘访问权限，邮件、信息、Safari、废纸篓等未统计，运行 macpulse permission 查看如何授权")
    if os.path.exists(DB_PATH):
        print("数据目录：%s（%s）" % (short(APP_DIR), b2s(os.path.getsize(DB_PATH))))
    a = analyze(con, cfg, keys=("1d", "7d"))
    if a:
        for key in ("7d", "1d"):
            per = a["periods"].get(key)
            if per and per["culprits"]:
                print("\n最近 %s增长最多：" % span_text(per["span"]))
                print_culprits(per["culprits"], 8)
                break
    return 0


def cmd_top(args):
    cfg = load_config()
    con = open_db()
    a = analyze(con, cfg, keys=(args.period,))
    if not need_data(a):
        return 1
    cur, per = a["cur"], a["periods"].get(args.period)

    def dstr(p, kb):
        d = per["delta"].get(p) if per else None
        return "—" if d is None or abs(d) < mb2kb(1) else kb2s(d, True)

    title = "变化" if not per else "%s变化" % span_text(per["span"])
    if not args.path:
        latest = a["latest"]
        total, free = latest[2], latest[3]
        rows = [(p, cur[p][0]) for p in a["roots"] if p in cur]
        scanned = sum(kb for _, kb in rows) * 1024
        print("扫描时间 %s，已用 %s / 共 %s\n" % (tstr(latest[1]), b2s(total - free), b2s(total)))
        print("  %10s  %12s   %s" % ("大小", title, "位置"))
        for p, kb in sorted(rows, key=lambda r: -r[1]):
            print("  %10s  %12s   %s" % (kb2s(kb), dstr(p, kb), short(p)))
        vols = json.loads(latest[8]) if latest[8] else None
        if vols and vols.get("Data"):
            system = sum(b for r, b in vols.items() if r != "Data")
            print("  %10s  %12s   %s" % (b2s(system), "", "（macOS 系统与虚拟内存）"))
            print("  %10s  %12s   %s" % (b2s(max(vols["Data"] - scanned, 0)), "", "（未统计：无权限读取的目录等）"))
        else:
            print("  %10s  %12s   %s" % (b2s(max(total - free - scanned, 0)), "", "（系统、虚拟内存、无权限目录及其他）"))
        print("\n用 macpulse top <目录> 继续查看下一层，例如：macpulse top ~/Library")
        return 0

    target = os.path.realpath(os.path.expanduser(args.path))
    if target not in cur:
        print("没有 %s 的记录（可能小于 %g MB、不在扫描范围内，或路径有误）" % (short(target), cfg["min_dir_mb"]))
        return 1
    kb = cur[target][0]
    children = sorted(((p, v[0], v[1]) for p, v in cur.items() if p != target and os.path.dirname(p) == target),
                      key=lambda r: -r[1])
    print("%s  共 %s%s\n" % (short(target), kb2s(kb), "" if per is None else "，%s：%s" % (title, dstr(target, kb))))
    print("  %10s  %12s   %s" % ("大小", title, "名称"))
    shown = 0
    for p, ckb, f in children[:args.n]:
        print("  %10s  %12s   %s%s" % (kb2s(ckb), dstr(p, ckb), os.path.basename(p), "" if f else "/"))
        shown += ckb
    rest = kb - sum(c[1] for c in children)
    if len(children) > args.n:
        print("  %10s  %12s   （另外 %d 项）" % (kb2s(sum(c[1] for c in children[args.n:])), "", len(children) - args.n))
    if rest > mb2kb(1):
        print("  %10s  %12s   （其他文件及小于 %g MB 的子目录）" % (kb2s(rest), "", cfg["min_dir_mb"]))
    return 0


def cmd_growth(args):
    cfg = load_config()
    con = open_db()
    a = analyze(con, cfg, keys=(args.period,))
    if not need_data(a):
        return 1
    per = a["periods"].get(args.period)
    if not per:
        print("只有 1 次扫描，至少需要 2 次扫描才能比较增长。")
        return 1
    print("对比 %s（%s前）与最新扫描 %s：\n" % (tstr(per["base_ts"]), span_text(per["span"]), tstr(a["latest"][1])))
    if not per["culprits"]:
        print("  没有目录增长超过 %g MB" % cfg["min_growth_mb"])
    else:
        print_culprits(per["culprits"], args.n)
    return 0


def cmd_report(args):
    cfg = load_config()
    con = open_db()
    path = build_report(con, cfg)
    if not path:
        print("还没有扫描数据，先运行：macpulse scan")
        return 1
    print("报告：%s" % path)
    if not args.no_open:
        subprocess.run(["open", path])
    return 0


def pick_python():
    # 优先用系统自带的 Python（不受 conda / brew 升级影响），没有则用当前解释器
    if os.path.exists("/Library/Developer/CommandLineTools/usr/bin/python3") or \
            subprocess.run(["xcode-select", "-p"], capture_output=True).returncode == 0:
        return "/usr/bin/python3"
    return sys.executable


LAUNCHER_C = r"""
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
extern char **environ;
/* 没有 Swift 编译器时的备用启动器（只有后台扫描，没有图形界面）。 */
int main(int argc, char *argv[]) {
    char *args[argc + 2];
    args[0] = PYTHON;
    args[1] = SCRIPT;
    for (int i = 1; i < argc; i++) args[i + 1] = argv[i];
    args[argc + 1] = NULL;
    pid_t pid;
    int rc = posix_spawn(&pid, PYTHON, NULL, NULL, args, environ);
    if (rc != 0) { fprintf(stderr, "MacPulse: 无法启动 %s: %s\n", PYTHON, strerror(rc)); return 1; }
    int status;
    while (waitpid(pid, &status, 0) < 0) {}
    return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}
"""


def c_string(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def compile_app_binary(python, out):
    """编译 MacPulse 主程序。优先用 Swift 编译带图形界面的版本，失败时退回只含后台启动器的 C 版本。"""
    if os.path.exists(APP_SRC) and shutil.which("swiftc"):
        arch = os.uname().machine
        r = subprocess.run(["swiftc", "-O", "-swift-version", "5", "-target", "%s-apple-macos13.0" % arch,
                            "-o", out, APP_SRC], capture_output=True, text=True)
        if r.returncode == 0:
            return True
        print("（编译图形界面失败，改用只含后台功能的版本：%s）" % r.stderr.strip()[:300])
    with tempfile.TemporaryDirectory() as td:
        c_path = os.path.join(td, "agent.c")
        with open(c_path, "w", encoding="utf-8") as f:
            f.write(LAUNCHER_C)
        r = subprocess.run(["/usr/bin/clang", "-O2", "-o", out, c_path,
                            "-DPYTHON=" + c_string(python), "-DSCRIPT=" + c_string(SCRIPT_PATH)],
                           capture_output=True, text=True)
        if r.returncode != 0:
            print("（编译启动器失败，将直接用 Python 运行后台任务：%s）" % r.stderr.strip()[:200])
            return False
    return False if not os.path.exists(out) else None  # None：只有后台功能


def build_monitor():
    """编译性能监控组件 mpmon（独立于 App，修改它不会影响 App 的签名和授权）。"""
    if not (os.path.exists(MONITOR_SRC) and shutil.which("swiftc")):
        return None
    os.makedirs(os.path.dirname(MONITOR_BIN), exist_ok=True)
    arch = os.uname().machine
    tmp = MONITOR_BIN + ".tmp"
    r = subprocess.run(["swiftc", "-O", "-swift-version", "5", "-target", "%s-apple-macos13.0" % arch, "-o", tmp,
                        MONITOR_SRC], capture_output=True, text=True)
    if r.returncode != 0:
        print("（编译性能监控组件失败：%s）" % r.stderr.strip()[:300])
        return None
    os.replace(tmp, MONITOR_BIN)
    return MONITOR_BIN


def cmd_perf(args):
    """在终端查看一次性能数据。"""
    if not os.access(MONITOR_BIN, os.X_OK):
        print("未找到性能监控组件，请先运行 macpulse install。")
        return 1
    out = subprocess.run([MONITOR_BIN, "--once"], capture_output=True, text=True, timeout=30).stdout
    d = json.loads(out)
    c, m, n, k = d["cpu"], d["mem"], d["net"], d["disk"]
    pressure = {1: "正常", 2: "警告", 4: "严重"}.get(m.get("pressure"), "未知")
    print("CPU      %.0f%%（用户 %.0f%%，系统 %.0f%%）· 平均负载 %s" % (
        c["total"], c["user"], c["system"], " / ".join("%.2f" % x for x in c["load"])))
    print("内存     已用 %s / %s · 压力：%s · 交换 %s / %s" % (b2s(m["used"]), b2s(m["total"]), pressure,
                                                          b2s(m["swap_used"]), b2s(m["swap_total"])))
    print("网络     %s %s · 下载 %s/s · 上传 %s/s" % (n["iface"], n["ip"], b2s(n["rx"]), b2s(n["tx"])))
    for g in d["gpu"]:
        print("GPU      %s · 利用率 %.0f%%" % (g.get("name", "GPU"), g.get("util", 0)))
    print("磁盘     读取 %s/s · 写入 %s/s" % (b2s(k["read"]), b2s(k["write"])))
    print("\n内存占用最多：" + "、".join("%s %s" % (p["name"], b2s(p["mem"])) for p in d["top"]["mem"][:5]))
    return 0


def build_agent_app(python):
    """
    生成 ~/Applications/MacPulse.app：双击打开是图形界面，带参数运行（launchd 调用）是后台扫描启动器。
    在“完全磁盘访问权限”里授权一次即可两用。失败返回 None。
    ad-hoc 签名是确定性的：内容不变，签名哈希就不变，已授予的权限也不会失效。
    """
    info = {
        "CFBundleIdentifier": "local.macpulse.agent",
        "CFBundleName": "MacPulse",
        "CFBundleDisplayName": "MacPulse",
        "CFBundleExecutable": "MacPulse",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "2.0",
        "CFBundleVersion": "3",
        "LSMinimumSystemVersion": "13.0",
        "LSApplicationCategoryType": "public.app-category.utilities",
        "NSHighResolutionCapable": True,
        "NSHumanReadableCopyright": "Mac 系统监控",
    }
    contents = os.path.join(AGENT_APP, "Contents")
    resources = os.path.join(contents, "Resources")
    with tempfile.TemporaryDirectory() as td:
        tmp_exe = os.path.join(td, "MacPulse")
        gui = compile_app_binary(python, tmp_exe)
        if gui is False:
            return None
        if gui is None:  # 备用版没有界面，不在 Dock 中显示
            info.update({"LSUIElement": True, "LSBackgroundOnly": True})
            os.makedirs(resources, exist_ok=True)
            open(os.path.join(resources, "nogui"), "w").close()
        elif os.path.exists(os.path.join(resources, "nogui")):
            os.remove(os.path.join(resources, "nogui"))
        os.makedirs(os.path.dirname(AGENT_EXE), exist_ok=True)
        if os.path.exists(ICON_ICNS):
            info["CFBundleIconFile"] = "AppIcon"
            os.makedirs(resources, exist_ok=True)
            shutil.copyfile(ICON_ICNS, os.path.join(resources, "AppIcon.icns"))
        with open(os.path.join(contents, "Info.plist"), "wb") as f:
            plistlib.dump(info, f)
        os.replace(tmp_exe, AGENT_EXE)  # 新文件替换，正在运行的旧进程不受影响
    subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--identifier", "local.macpulse.agent", AGENT_APP],
                   capture_output=True)
    subprocess.run(["/usr/bin/touch", AGENT_APP], capture_output=True)  # 让 Finder 刷新图标
    # 注册到启动台 / Spotlight
    subprocess.run([LSREGISTER, "-f", AGENT_APP], capture_output=True)
    return AGENT_EXE


def migrate_old_install():
    """
    把改名前（DiskWatch）的安装迁移过来：停止旧的后台任务、退出旧版 App、搬移数据目录、
    转移钥匙串里的 API Key、删除旧命令。可以重复运行。返回已完成事项的说明列表。
    旧版 App 本身在新 App 生成成功后才删除（见 remove_old_apps）。
    """
    done = []
    domain = "gui/%d" % os.getuid()
    old_job = subprocess.run(["launchctl", "print", "%s/%s" % (domain, OLD_LABEL)], capture_output=True).returncode == 0
    if old_job or os.path.exists(OLD_PLIST_PATH):
        subprocess.run(["launchctl", "bootout", "%s/%s" % (domain, OLD_LABEL)], capture_output=True)
        if os.path.exists(OLD_PLIST_PATH):
            os.remove(OLD_PLIST_PATH)
        done.append("已停止旧的后台任务（%s）" % OLD_LABEL)
    # 正在运行的旧版 App 还会读写旧数据目录，先让它退出
    old_exes = [os.path.join(a, "Contents", "MacOS", "DiskWatch") for a in OLD_APPS]
    pids = set()
    for exe in old_exes:
        r = subprocess.run(["pgrep", "-f", "^" + re.escape(exe)], capture_output=True, text=True)
        pids.update(int(x) for x in r.stdout.split())
    for pid in pids:
        try:
            os.kill(pid, 15)
        except OSError:
            pass
    for _ in range(50):
        if not any(subprocess.run(["kill", "-0", str(pid)], capture_output=True).returncode == 0 for pid in pids):
            break
        time.sleep(0.1)
    if pids:
        done.append("已退出正在运行的 DiskWatch")
    if os.path.isdir(OLD_APP_DIR) and not os.path.islink(OLD_APP_DIR):
        if os.path.exists(APP_DIR):
            print("⚠️  %s 和 %s 同时存在，保留后者，旧目录没有动。确认不需要后可以删除 %s。"
                  % (short(OLD_APP_DIR), short(APP_DIR), short(OLD_APP_DIR)))
        else:
            # 拿到扫描锁才搬，避免和仍在进行的扫描冲突
            with open(os.path.join(OLD_APP_DIR, "scan.lock"), "a") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except OSError:
                    raise RuntimeError("旧版 DiskWatch 正在扫描，等扫描结束（约 1 分钟）后再运行一次 macpulse install。")
                os.rename(OLD_APP_DIR, APP_DIR)
            old_log = os.path.join(APP_DIR, "diskwatch.log")
            if os.path.exists(old_log) and not os.path.exists(LOG_PATH):
                os.rename(old_log, LOG_PATH)
            done.append("数据目录 %s → %s（历史记录和设置都保留）" % (short(OLD_APP_DIR), short(APP_DIR)))
    moved = 0
    for e in ai_load()["endpoints"]:
        eid = e.get("id")
        if eid and keychain_find(OLD_KEYCHAIN_SERVICE, eid) is not None:
            key_get(eid)  # 读取时会自动转移到新的服务名下
            moved += 1
    if moved:
        done.append("钥匙串中的 %d 个 API Key 已转到「%s」名下" % (moved, KEYCHAIN_SERVICE))
    if os.path.islink(OLD_LINK_PATH) and os.path.basename(os.readlink(OLD_LINK_PATH)) == "diskwatch.py":
        try:
            os.remove(OLD_LINK_PATH)
            done.append("旧命令 diskwatch 已删除，请改用 macpulse")
        except OSError:
            print("⚠️  无法删除旧命令 %s，可以手动删除。" % OLD_LINK_PATH)
    return done


def remove_old_apps():
    removed = []
    for app in OLD_APPS:
        if os.path.isdir(app):
            subprocess.run([LSREGISTER, "-u", app], capture_output=True)
            shutil.rmtree(app, ignore_errors=True)
            removed.append(app)
    return removed


def cmd_permission(args):
    if os.path.exists(AGENT_EXE) and not os.path.exists(os.path.join(AGENT_APP, "Contents", "Resources", "nogui")):
        running = subprocess.run(["pgrep", "-f", AGENT_EXE + "$"], capture_output=True).returncode == 0
        if not running:
            # 打开 MacPulse 的授权引导窗口：一键打开系统设置、拖入图标、自动检测是否生效
            subprocess.run(["open", AGENT_APP, "--args", "--permission"])
            print("已打开 MacPulse 的授权引导窗口，按窗口里的提示操作即可。")
            return 0
        print("MacPulse 正在运行：在它的菜单栏选「文件 → 授予完全磁盘访问权限…」会打开授权引导。")
        print("也可以按下面的步骤手动操作：\n")
    print("为了统计邮件、信息、Safari、废纸篓，以及微信等应用的数据和文稿、桌面、下载文件夹，")
    print("需要给 MacPulse 授予「完全磁盘访问权限」（只用于读取大小，不会读取文件内容或修改文件）：\n")
    print("  1. 在打开的「系统设置 → 隐私与安全性 → 完全磁盘访问权限」中，点击列表下方的 +")
    print("  2. 选择 Finder 中已选中的 MacPulse.app（位于 %s），也可以直接把它拖进列表" % short(os.path.dirname(AGENT_APP)))
    print("  3. 确认 MacPulse 的开关已打开，然后运行 macpulse scan 重新扫描")
    print("  （如果列表里已经有 MacPulse，但更新过程序，请先选中它点 − 删除，再重新添加）\n")
    print("授权前后的扫描结果会自动校正，不会把“新能读到的目录”误报为增长。")
    if os.path.exists(AGENT_APP):
        subprocess.run(["open", "-R", AGENT_APP])
    else:
        print("\n⚠️  还没有生成 MacPulse.app，请先运行 macpulse install")
    subprocess.run(["open", FDA_URL])
    return 0


def cmd_install(args):
    try:
        migrated = migrate_old_install()   # 必须在读取设置之前：否则会先建出一个空的新数据目录
    except RuntimeError as e:
        print("❌ %s" % e)
        return 1
    for line in migrated:
        print("🔁 " + line)
    cfg = load_config()
    if args.hours:
        cfg["scan_interval_hours"] = args.hours
        save_config(cfg)
    python = args.python or pick_python()
    # 告诉 App 脚本在哪里（不写进 App 本身，项目搬家后重新运行 install 即可，App 的签名和授权不受影响）
    os.makedirs(os.path.dirname(APP_PATHS_FILE), exist_ok=True)
    monitor = build_monitor()
    with open(APP_PATHS_FILE, "w", encoding="utf-8") as f:
        json.dump({"python": python, "script": SCRIPT_PATH, "monitor": MONITOR_BIN}, f, ensure_ascii=False, indent=2)
    agent = build_agent_app(python)
    old_apps = remove_old_apps() if agent else []
    for app in old_apps:
        print("🔁 已删除旧版 %s" % short(app))
    program = [agent, "scan", "--auto"] if agent else [python, SCRIPT_PATH, "scan", "--auto"]
    plist = {
        "Label": LABEL,
        "ProgramArguments": program,
        "StartInterval": 3600,
        "RunAtLoad": True,
        # 不使用 launchd 的 Background / LowPriorityIO：它会把整个任务一直压在最低的磁盘等级，
        # 手动扫描也无法解除（实测比正常慢约 10 倍）。优先级改由程序自己按“定时 / 手动”设置。
        "ProcessType": "Standard",
        "StandardOutPath": LOG_PATH,
        "StandardErrorPath": LOG_PATH,
        "EnvironmentVariables": {"PYTHONIOENCODING": "utf-8", "LANG": "zh_CN.UTF-8"},
    }
    os.makedirs(os.path.dirname(PLIST_PATH), exist_ok=True)
    os.makedirs(APP_DIR, exist_ok=True)
    new_plist = plistlib.dumps(plist)
    old_plist = open(PLIST_PATH, "rb").read() if os.path.exists(PLIST_PATH) else None
    domain = "gui/%d" % os.getuid()
    if new_plist != old_plist or not agent_loaded():
        # 配置有变化才重新加载（重新加载会中断正在进行的扫描）
        with open(PLIST_PATH, "wb") as f:
            f.write(new_plist)
        subprocess.run(["launchctl", "bootout", "%s/%s" % (domain, LABEL)], capture_output=True)
        r = subprocess.run(["launchctl", "bootstrap", domain, PLIST_PATH], capture_output=True, text=True)
        if r.returncode != 0:
            print("❌ 加载后台任务失败：%s" % (r.stderr.strip() or r.returncode))
            return 1
    os.chmod(SCRIPT_PATH, 0o755)
    linked = ""
    stale = os.path.islink(LINK_PATH) and os.path.basename(os.readlink(LINK_PATH)) == "macpulse.py" \
        and os.path.realpath(LINK_PATH) != SCRIPT_PATH  # 指向旧位置（例如项目搬家后）
    if os.access(os.path.dirname(LINK_PATH), os.W_OK) and (stale or not os.path.lexists(LINK_PATH)):
        if stale:
            os.remove(LINK_PATH)
        os.symlink(SCRIPT_PATH, LINK_PATH)
        linked = "，命令 %s 已%s" % (LINK_PATH, "指向新位置" if stale else "创建")
    print("✅ 后台监控已开启%s" % linked)
    print("   · 每小时记录一次可用空间，%s（定时扫描会给其他程序让路，不影响使用）" % interval_text(cfg["scan_interval_hours"]))
    print("   · 可用空间低于 %g GB、或某个目录 24 小时内增长超过 %g GB 时会发系统通知"
          % (cfg["alert_free_gb"], cfg["alert_growth_gb"]))
    print("   · 使用的 Python：%s" % python)
    print("   · 日志：%s" % short(LOG_PATH))
    if agent:
        print("   · 图形界面：%s（可从启动台、Spotlight 打开，或运行 macpulse open）" % short(AGENT_APP))
        print("\n👉 下一步：给 MacPulse.app 授予「完全磁盘访问权限」，否则微信等应用的数据和文稿/桌面/下载无法统计。")
        print("   运行 macpulse permission，会打开系统设置并在 Finder 中选中 MacPulse.app。")
        if old_apps:
            print("   授权列表里旧的 DiskWatch 已经失效，可以选中它点 − 删除。")
    return 0


PERF_CARDS = ["cpu", "mem", "disk", "net", "gpu"]   # 性能监控卡片；开启的卡片按顺序显示在菜单栏


def perf_order(cfg, key="perf_order"):
    """卡片 / 菜单栏项目的顺序：保留用户的排列，缺少的项目按默认顺序补在末尾。"""
    order = [x for x in (cfg.get(key) or []) if x in PERF_CARDS]
    return list(dict.fromkeys(order + PERF_CARDS))


def perf_off(cfg, key="perf_off"):
    return [x for x in PERF_CARDS if x in (cfg.get(key) or [])]


CONFIG_RULES = {
    # 键: (类型, 最小值, 最大值, 说明)
    "scan_interval_hours": (float, 0, 168, "完整扫描间隔（小时，0 = 只手动扫描）"),
    "alert_free_gb": (float, 1, 2000, "可用空间低于多少 GB 时通知"),
    "alert_growth_gb": (float, 0.1, 2000, "单个目录 24 小时增长超过多少 GB 时通知"),
    "min_growth_mb": (float, 1, 100000, "增长排行只显示增长超过多少 MB 的项目"),
    "notify": (bool, None, None, "是否发送系统通知（on / off）"),
    "scan_workers": (float, 1, 4, "同时运行的扫描进程数（1 最省内存，3 最快）"),
    "cleanup_min_mb": (float, 10, 100000, "存储清理只显示不小于多少 MB 的项目（缓存、大文件、AI 规则建议）"),
    "perf_order": (list, None, None, "性能监控卡片的顺序，逗号分隔：%s" % ",".join(PERF_CARDS)),
    "perf_off": (list, None, None, "关闭的性能监控卡片，逗号分隔；none 表示全部开启"),
    "menubar_order": (list, None, None, "菜单栏项目的顺序，逗号分隔：%s" % ",".join(PERF_CARDS)),
    "menubar_off": (list, None, None, "不在菜单栏显示的项目，逗号分隔；none 表示全部显示"),
}


def cmd_config(args):
    cfg = load_config()
    as_json = getattr(args, "json", False)

    def fail(msg):
        print(json.dumps({"ok": False, "error": msg}, ensure_ascii=False) if as_json else "❌ " + msg)
        return 2

    if not args.items:
        if as_json:
            print(json.dumps({"ok": True, "config": {k: cfg.get(k) for k in CONFIG_RULES}}, ensure_ascii=False))
            return 0
        print("当前设置（%s）：\n" % short(CONFIG_PATH))
        for k, (_, _, _, desc) in CONFIG_RULES.items():
            print("  %-22s %-8s %s" % (k, cfg.get(k), desc))
        print("\n修改示例：macpulse config scan_interval_hours=12 alert_free_gb=30 notify=on")
        return 0
    changes = {}
    for item in args.items:
        key, sep, raw = item.partition("=")
        key = key.strip()
        if not sep or key not in CONFIG_RULES:
            return fail("无法识别的设置项：%s（可用的设置项：%s）" % (item, "、".join(CONFIG_RULES)))
        typ, lo, hi, desc = CONFIG_RULES[key]
        raw = raw.strip().lower()
        if typ is list:
            items = [x.strip() for x in raw.split(",") if x.strip() and x.strip() != "none"]
            bad = [x for x in items if x not in PERF_CARDS]
            if bad:
                return fail("%s 不支持：%s（可用：%s）" % (key, "、".join(bad), "、".join(PERF_CARDS)))
            changes[key] = perf_order({key: items}, key) if key.endswith("_order") else perf_off({key: items}, key)
        elif typ is bool:
            if raw not in ("on", "off", "true", "false", "1", "0", "yes", "no"):
                return fail("%s 的取值必须为 on 或 off。" % key)
            changes[key] = raw in ("on", "true", "1", "yes")
        else:
            try:
                v = float(raw)
            except ValueError:
                return fail("%s 的取值必须为数字：%s" % (key, raw))
            if not lo <= v <= hi:
                return fail("%s 的取值范围为 %g–%g。" % (key, lo, hi))
            changes[key] = int(v) if v == int(v) else v
    cfg.update(changes)
    save_config(cfg)
    if not getattr(args, "no_report", False):
        build_report(open_db(), cfg)  # 报告里显示的是最新设置
    if as_json:
        print(json.dumps({"ok": True, "config": {k: cfg.get(k) for k in CONFIG_RULES}}, ensure_ascii=False))
        return 0
    for k, v in changes.items():
        print("✅ %s = %s" % (k, v))
    if "scan_interval_hours" in changes:
        print("   后台%s" % interval_text(cfg["scan_interval_hours"]))
    return 0


# ───────────────────────────── AI 分析 ─────────────────────────────
# 兼容 OpenAI Chat Completions 格式的接口池。只发送路径、名称、大小等元数据，不发送文件内容。
# API Key 保存在 macOS 钥匙串（服务名 “MacPulse AI”），配置文件里只记录是否已配置。

AI_CONFIG_PATH = os.path.join(APP_DIR, "ai.json")
KEYCHAIN_SERVICE = "MacPulse AI"

AI_SYSTEM = ("你是熟悉 macOS 文件系统、常用应用及开发工具的磁盘清理顾问。回答须准确、审慎："
             "仅依据提供的路径、名称、大小及目录结构作出判断，不得臆测，无法确定时应明确说明；"
             "涉及用户文档、照片、聊天记录、项目源码、数据库、钥匙串或应用登录数据时，须提示风险。")

AI_SCHEMA = """{
  "what": "一句话说明这是什么",
  "detail": "2～4 句详细说明：里面通常存放什么、为什么会变大",
  "owner": "所属的应用或工具（不确定就写“不确定”）",
  "verdict": "safe、caution、keep 三选一：safe=可以放心删除；caution=可以删但有代价或需要先确认；keep=不建议删除",
  "impact": "删除后会发生什么",
  "how": "推荐的清理方式（应用内的设置路径或终端命令；没有特别方式就写“直接删除即可”或“不建议清理”）",
  "confidence": "high、medium、low 三选一"
}"""


AI_USER_DEFAULT = "分析以下 macOS 文件或文件夹，说明其用途并判断能否删除。\n\n{context}"
AI_FORMAT = "请只输出一个 JSON 对象，不要输出其他任何文字，格式如下：\n" + AI_SCHEMA
AI_FORMAT_BATCH = ("以上共 {n} 项，以【编号】区分。请只输出一个 JSON 数组，不要输出其他任何文字；"
                   "数组按编号顺序，每项一个对象（id 为对应的编号），格式如下：\n[\n  "
                   + AI_SCHEMA.replace("{\n", '{\n  "id": 1,\n', 1)
                   .replace("2～4 句详细说明", "1～2 句说明").replace("\n", "\n  ") + ",\n  …\n]")
AI_BATCH_MAX = 10   # 每次请求最多分析的项目数


def ai_prompts(cfg=None):
    """当前使用的提示词：用户修改过的优先，否则用默认值。"""
    p = (cfg or ai_load()).get("prompt") or {}
    return (p.get("system") or AI_SYSTEM), (p.get("user") or AI_USER_DEFAULT)


def ai_messages(ctx, system=None, user=None, fmt=AI_FORMAT):
    if system is None or user is None:
        s0, u0 = ai_prompts()
        system, user = system or s0, user or u0
    body = user.replace("{context}", ctx) if "{context}" in user else user.rstrip() + "\n\n" + ctx
    # 输出格式要求固定附加在最后，保证结果能被解析并显示成卡片
    return [{"role": "system", "content": system}, {"role": "user", "content": body.rstrip() + "\n\n" + fmt}]


def ai_load():
    try:
        with open(AI_CONFIG_PATH, encoding="utf-8") as f:
            cfg = json.load(f)
    except (OSError, ValueError):
        cfg = {}
    if cfg.get("strategy") not in ("round_robin", "failover"):
        cfg["strategy"] = "round_robin"
    cfg.setdefault("endpoints", [])
    return cfg


def ai_save(cfg):
    os.makedirs(APP_DIR, exist_ok=True)
    tmp = AI_CONFIG_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=2)
    os.chmod(tmp, 0o600)
    os.replace(tmp, AI_CONFIG_PATH)


def keychain_find(service, eid):
    r = subprocess.run(["/usr/bin/security", "find-generic-password", "-s", service, "-a", eid, "-w"],
                       capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def key_get(eid):
    key = keychain_find(KEYCHAIN_SERVICE, eid)
    if key is None:
        # 改名前保存在 “DiskWatch AI” 下：读到后转到新的服务名下
        key = keychain_find(OLD_KEYCHAIN_SERVICE, eid)
        if key and key_set(eid, key):
            subprocess.run(["/usr/bin/security", "delete-generic-password", "-s", OLD_KEYCHAIN_SERVICE, "-a", eid],
                           capture_output=True)
    return key or ""


def key_set(eid, key):
    r = subprocess.run(["/usr/bin/security", "add-generic-password", "-U", "-s", KEYCHAIN_SERVICE, "-a", eid,
                        "-l", "MacPulse AI 接口", "-w", key], capture_output=True, text=True)
    return r.returncode == 0


def key_del(eid):
    for service in (KEYCHAIN_SERVICE, OLD_KEYCHAIN_SERVICE):
        subprocess.run(["/usr/bin/security", "delete-generic-password", "-s", service, "-a", eid],
                       capture_output=True)


def ai_public_config():
    cfg = ai_load()
    system, user = ai_prompts(cfg)
    custom = cfg.get("prompt") or {}
    return {"ok": True, "strategy": cfg["strategy"],
            "endpoints": [{k: e.get(k) for k in ("id", "name", "base_url", "model", "proxy", "enabled", "has_key")}
                          for e in cfg["endpoints"]],
            "prompt": {"system": system, "user": user, "custom_system": bool(custom.get("system")),
                       "custom_user": bool(custom.get("user"))},
            "defaults": {"system": AI_SYSTEM, "user": AI_USER_DEFAULT}, "format": AI_FORMAT}


def ai_save_prompt(data):
    """保存提示词；与默认值相同或留空则视为使用默认值。"""
    system = (data.get("system") or "").strip()
    user = (data.get("user") or "").strip()
    for name, text in (("系统提示词", system), ("用户提示词", user)):
        if len(text) > 8000:
            raise RuntimeError("%s超出长度限制（最多 8000 字）。" % name)
    cfg = ai_load()
    prompt = {}
    if system and system != AI_SYSTEM:
        prompt["system"] = system
    if user and user != AI_USER_DEFAULT:
        prompt["user"] = user
    if prompt:
        cfg["prompt"] = prompt
    else:
        cfg.pop("prompt", None)
    ai_save(cfg)
    return ai_public_config()


def ai_preview(path, data, con):
    """预览分析某个路径时实际发送给 AI 的内容（可带上尚未保存的提示词）。"""
    path = os.path.abspath(os.path.expanduser(path or "~/Library/Caches"))
    if not os.path.lexists(path):
        return {"ok": False, "error": "路径不存在：%s" % short(path)}
    ctx, _ = ai_context(path, con)
    msgs = ai_messages(ctx, (data.get("system") or "").strip() or None, (data.get("user") or "").strip() or None)
    return {"ok": True, "path": short(path), "system": msgs[0]["content"], "user": msgs[1]["content"]}


def ai_summary(con):
    cfg = ai_load()
    usable = [e for e in cfg["endpoints"] if e.get("enabled", True)]
    cache = {}
    for path, ts, result in con.execute("SELECT path, ts, result FROM ai_cache"):
        try:
            r = json.loads(result)
            cache[path] = {"verdict": r.get("verdict"), "what": r.get("what", ""), "ts": ts}
        except ValueError:
            pass
    return {"configured": bool(usable), "endpoints": len(usable), "cache": cache}


def ai_save_config(data):
    old = ai_load()
    old_by_id = {e["id"]: e for e in old["endpoints"] if e.get("id")}
    endpoints = []
    for e in data.get("endpoints", []):
        name = (e.get("name") or "").strip()
        base = (e.get("base_url") or "").strip()
        model = (e.get("model") or "").strip()
        proxy = (e.get("proxy") or "").strip()
        label = name or base or "未命名接口"
        if not re.match(r"^https?://\S+$", base):
            raise RuntimeError("“%s”的 API Base URL 必须以 http:// 或 https:// 开头。" % label)
        if not model:
            raise RuntimeError("“%s”未填写模型名称。" % label)
        if proxy and not re.match(r"^https?://\S+$", proxy):
            raise RuntimeError("“%s”的代理地址必须以 http:// 或 https:// 开头。" % label)
        eid = e.get("id") if e.get("id") in old_by_id else __import__("uuid").uuid4().hex[:12]
        has_key = bool(old_by_id.get(eid, {}).get("has_key"))
        key = (e.get("api_key") or "").strip()
        if key:
            if not key_set(eid, key):
                raise RuntimeError("无法将“%s”的 API Key 保存至钥匙串。" % label)
            has_key = True
        endpoints.append({"id": eid, "name": name or model, "base_url": base.rstrip("/"), "model": model,
                          "proxy": proxy, "enabled": bool(e.get("enabled", True)), "has_key": has_key})
    for eid in set(old_by_id) - {e["id"] for e in endpoints}:
        key_del(eid)
    strategy = data.get("strategy") if data.get("strategy") in ("round_robin", "failover") else "round_robin"
    old.update({"strategy": strategy, "endpoints": endpoints})
    ai_save(old)
    return ai_public_config()


def chat_url(base):
    b = base.strip().rstrip("/")
    if b.endswith("/chat/completions"):
        return b
    if re.search(r"/v\d+[a-z0-9]*$", b):
        return b + "/chat/completions"
    return b + "/v1/chat/completions"


def ai_request(ep, key, messages, timeout=90):
    import socket
    import urllib.error
    import urllib.request
    body = json.dumps({"model": ep["model"], "messages": messages}).encode("utf-8")
    headers = {"Content-Type": "application/json", "Accept": "application/json", "User-Agent": "MacPulse/2.0"}
    if key:
        headers["Authorization"] = "Bearer " + key
    req = urllib.request.Request(chat_url(ep["base_url"]), data=body, headers=headers, method="POST")
    proxy = (ep.get("proxy") or "").strip()
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({"http": proxy, "https": proxy} if proxy else {}))
    try:
        with opener.open(req, timeout=timeout) as r:
            raw = r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        detail = e.read().decode("utf-8", "replace").strip()
        try:
            j = json.loads(detail)
            detail = (j.get("error") or {}).get("message") or j.get("message") or detail
        except (ValueError, AttributeError):
            pass
        raise RuntimeError("HTTP %d：%s" % (e.code, str(detail)[:300] or e.reason))
    except urllib.error.URLError as e:
        raise RuntimeError("无法连接至服务器：%s" % e.reason)
    except (socket.timeout, TimeoutError):
        raise RuntimeError("请求超时（%d 秒）" % timeout)
    try:
        data = json.loads(raw)
        content = data["choices"][0]["message"].get("content")
        if isinstance(content, list):
            content = "".join(c.get("text", "") for c in content if isinstance(c, dict))
        if not content:
            raise KeyError("content")
        return content
    except (ValueError, KeyError, IndexError, TypeError, AttributeError):
        raise RuntimeError("无法解析接口返回的内容：%s" % raw[:300])


def ai_call(messages, con, timeout=90):
    """按设置的策略依次尝试接口池里的接口，失败自动换下一个。"""
    cfg = ai_load()
    eps = [e for e in cfg["endpoints"] if e.get("enabled", True)]
    if not eps:
        raise RuntimeError("还没有可用的 AI 接口，请先在「设置 → AI 模型」中添加")
    start = 0
    if cfg["strategy"] == "round_robin":
        start = int(state_get(con, "ai_rr", 0) or 0) % len(eps)
        state_set(con, "ai_rr", start + 1)
    errors = []
    for i in range(len(eps)):
        ep = eps[(start + i) % len(eps)]
        t = time.time()
        try:
            return ai_request(ep, key_get(ep["id"]), messages, timeout), ep, time.time() - t, errors
        except RuntimeError as e:
            errors.append("%s：%s" % (ep.get("name") or ep["model"], e))
    raise RuntimeError("所有 AI 接口都失败了：\n" + "\n".join(errors))


def ai_test(params):
    ep = {"base_url": (params.get("base_url") or "").strip(), "model": (params.get("model") or "").strip(),
          "proxy": (params.get("proxy") or "").strip()}
    if not re.match(r"^https?://", ep["base_url"]) or not ep["model"]:
        return {"ok": False, "error": "请填写 API Base URL 与模型名称。"}
    key = (params.get("api_key") or "").strip() or (key_get(params["id"]) if params.get("id") else "")
    t = time.time()
    try:
        reply = ai_request(ep, key, [{"role": "user", "content": "This is a connection test. Reply with: OK"}], timeout=45)
    except RuntimeError as e:
        return {"ok": False, "error": str(e), "url": chat_url(ep["base_url"])}
    return {"ok": True, "latency_ms": int((time.time() - t) * 1000), "reply": reply.strip()[:200],
            "url": chat_url(ep["base_url"])}


def delete_guard(p):
    """与 App 中删除按钮的保护规则一致，提供给 AI 作为参考信息。"""
    exact = {"/", HOME, "/Users", "/Applications", "/Library", "/System", "/private", "/opt", "/usr", "/usr/local"}
    exact |= {HOME + x for x in ("/Library", "/Library/Containers", "/Library/Group Containers",
                                 "/Library/Application Support", "/Documents", "/Desktop", "/Downloads", "/Pictures")}
    if p in exact or p.startswith(("/System/", "/private/", "/usr/", "/bin/", "/sbin/")) and not p.startswith("/usr/local/"):
        return "系统或个人文件夹的基础位置"
    if ".app/" in p:
        return "应用程序内部的文件"
    return ""


def du_quick(path, timeout=20):
    try:
        r = subprocess.run(["/usr/bin/du", "-sk", path], capture_output=True, text=True, timeout=timeout)
        return int(r.stdout.split()[0])
    except (subprocess.SubprocessError, ValueError, IndexError):
        return None


def ai_shared(con):
    """各项目共用的数据：最新扫描的大小，以及最近 7 天的变化（计算一次即可）。"""
    snaps = get_snapshots(con)
    cur = load_sizes(con, snaps[-1][0]) if snaps else {}
    per = None
    if len(snaps) >= 2:
        a = analyze(con, load_config(), keys=("7d",))
        per = a and a["periods"].get("7d")
    return {"cur": cur, "per": per}


def ai_context(path, con, shared=None, brief=False):
    """brief：批量分析时使用，子项最多列 10 个，现场统计目录大小最多等 5 秒。"""
    shared = shared or ai_shared(con)
    st = os.lstat(path)
    is_link, is_dir = stat.S_ISLNK(st.st_mode), stat.S_ISDIR(st.st_mode)
    kind = "符号链接（替身）" if is_link else ("应用程序包" if path.endswith(".app") else ("文件夹" if is_dir else "文件"))
    cur, per = shared["cur"], shared["per"]
    wait = 5 if brief else 20
    kb = cur.get(path, (None, 0))[0]
    if kb is None:
        kb = du_quick(path, wait) if is_dir and not is_link else st.st_blocks * 512 // 1024
    lines = ["路径：%s" % short(path), "类型：%s" % kind,
             "占用空间：%s" % (kb2s(kb) if kb is not None else "未知（目录太大，未能在 %d 秒内统计完）" % wait)]
    d = per and per["delta"].get(path)
    if d and abs(d) >= mb2kb(1):
        lines.append("最近 %s的变化：%s" % (span_text(per["span"]), kb2s(d, True)))
    lines.append("最后修改：%s" % tstr(st.st_mtime))
    if is_dir and not is_link:
        children, nfiles, ndirs, exts = [], 0, 0, {}
        try:
            with os.scandir(path) as it:
                for i, e in enumerate(it):
                    if i >= 5000:
                        break
                    try:
                        es = e.stat(follow_symlinks=False)
                    except OSError:
                        continue
                    sub = os.path.join(path, e.name)
                    if e.is_dir(follow_symlinks=False):
                        ndirs += 1
                        ckb = cur.get(sub, (None,))[0]
                        children.append((ckb if ckb is not None else -1, e.name + "/", ckb))
                    else:
                        nfiles += 1
                        ckb = es.st_blocks * 512 // 1024
                        children.append((ckb, e.name, ckb))
                        ext = os.path.splitext(e.name)[1].lower() or "（无扩展名）"
                        exts[ext] = exts.get(ext, 0) + 1
        except OSError as e:
            lines.append("（无法列出内容：%s）" % e)
        lines.append("包含：%d 个子文件夹、%d 个文件" % (ndirs, nfiles))
        if exts:
            top = sorted(exts.items(), key=lambda x: -x[1])[:6]
            lines.append("常见文件类型：" + "、".join("%s × %d" % (k, v) for k, v in top))
        children.sort(key=lambda c: -c[0])
        limit = 10 if brief else 20
        if children:
            lines.append("主要内容（按大小，最多 %d 项）：" % limit)
            for _, name, ckb in children[:limit]:
                lines.append("  - %s  %s" % (name, kb2s(ckb) if ckb is not None and ckb >= 0 else "大小未统计（小于 10 MB）"))
    else:
        lines.append("扩展名：%s" % (os.path.splitext(path)[1] or "无"))
    for h in match_hints({path: (kb or 0, 0)}, 0):
        lines.append("MacPulse 清理规则：%s" % (h[2] + ("（%s）" % h[3] if h[3] else "")))
    guard = delete_guard(path)
    if guard:
        lines.append("MacPulse 保护规则：这是%s，界面里不提供删除" % guard)
    return "\n".join(lines), kb


def normalize_ai(obj):
    out = {k: str(obj.get(k) or "").strip() for k in ("what", "detail", "owner", "impact", "how", "confidence")}
    v = str(obj.get("verdict") or "").strip().lower()
    out["verdict"] = v if v in ("safe", "caution", "keep") else "caution"
    return out


def parse_ai_json(text):
    m = re.search(r"\{.*\}", text, re.S)
    obj = None
    if m:
        try:
            obj = json.loads(m.group(0))
        except ValueError:
            obj = None
    if not isinstance(obj, dict):
        return {"what": "", "detail": text.strip()[:2000], "owner": "", "verdict": "caution", "impact": "",
                "how": "", "confidence": "low", "raw": True}
    return normalize_ai(obj)


def parse_ai_json_list(text):
    """批量结果：优先解析整个 JSON 数组；格式不完整时退而逐个解析其中的对象。"""
    m = re.search(r"\[.*\]", text, re.S)
    if m:
        try:
            arr = json.loads(m.group(0))
            if isinstance(arr, list):
                return [o for o in arr if isinstance(o, dict)]
        except ValueError:
            pass
    out = []
    for frag in re.findall(r"\{[^{}]*\}", text, re.S):
        try:
            o = json.loads(frag)
        except ValueError:
            continue
        if isinstance(o, dict):
            out.append(o)
    return out


def ai_cache_save(con, path, ep, result):
    ts = int(time.time())
    with con:
        con.execute("INSERT OR REPLACE INTO ai_cache(path, ts, endpoint, model, result) VALUES (?, ?, ?, ?, ?)",
                    (path, ts, ep.get("name") or ep["model"], ep["model"], json.dumps(result, ensure_ascii=False)))
    return ts


def ai_explain_batch(data, con):
    """
    一次请求分析多个项目（最多 AI_BATCH_MAX 个），供页面上的「AI 分析建议」使用。
    已有缓存的项目直接返回缓存（除非 refresh）。结果按项目写入与单项分析相同的缓存。
    """
    paths, seen = [], set()
    for p in data.get("paths") or []:
        p = os.path.abspath(os.path.expanduser(str(p)))
        if p not in seen:
            seen.add(p)
            paths.append(p)
    paths = paths[:AI_BATCH_MAX]
    refresh = bool(data.get("refresh"))
    results, errors, todo = {}, {}, []
    for p in paths:
        if not os.path.lexists(p):
            errors[p] = "路径已不存在"
            continue
        row = None if refresh else con.execute("SELECT ts, result FROM ai_cache WHERE path = ?", (p,)).fetchone()
        if row:
            r = json.loads(row[1])
            results[p] = {"verdict": r.get("verdict"), "what": r.get("what", ""), "ts": row[0]}
        else:
            todo.append(p)
    if not todo:
        return {"ok": True, "results": results, "errors": errors}
    shared = ai_shared(con)
    ctx = "\n\n".join("【%d】\n%s" % (i, ai_context(p, con, shared, brief=True)[0]) for i, p in enumerate(todo, 1))
    fmt = AI_FORMAT_BATCH.replace("{n}", str(len(todo)))
    text, ep, secs, fallback = ai_call(ai_messages(ctx, fmt=fmt), con, timeout=180)
    by_id = {}
    for obj in parse_ai_json_list(text):
        try:
            by_id[int(obj.get("id"))] = obj
        except (TypeError, ValueError):
            continue
    for i, p in enumerate(todo, 1):
        obj = by_id.get(i)
        if not obj:
            errors[p] = "AI 未返回该项结果"
            continue
        result = normalize_ai(obj)
        results[p] = {"verdict": result["verdict"], "what": result["what"], "ts": ai_cache_save(con, p, ep, result)}
    return {"ok": True, "results": results, "errors": errors, "endpoint": ep.get("name") or ep["model"],
            "seconds": round(secs, 1), "fallback_errors": fallback}


def ai_explain(path, refresh, con):
    path = os.path.abspath(os.path.expanduser(path or ""))
    if not os.path.lexists(path):
        return {"ok": False, "error": "这个路径已经不存在了：%s" % short(path)}
    if not refresh:
        row = con.execute("SELECT ts, endpoint, model, result FROM ai_cache WHERE path = ?", (path,)).fetchone()
        if row:
            return {"ok": True, "cached": True, "ts": row[0], "endpoint": row[1], "model": row[2],
                    "result": json.loads(row[3])}
    ctx, _ = ai_context(path, con)
    text, ep, secs, errors = ai_call(ai_messages(ctx), con)
    result = parse_ai_json(text)
    ts = ai_cache_save(con, path, ep, result)
    return {"ok": True, "cached": False, "ts": ts, "endpoint": ep.get("name") or ep["model"], "model": ep["model"],
            "seconds": round(secs, 1), "result": result, "context": ctx, "fallback_errors": errors}


# 名称像缓存、临时文件、日志、构建产物的目录优先交给 AI 判断
CACHE_LIKE = re.compile(r"cache|tmp|temp|logs?$|derived|build|dist$|\.next|pkgs|backup|crash|diagnostic|"
                        r"download|shipit|snapshot|update|runtime|model|\.old$", re.I)
AI_RULE_SYSTEM = ("你是熟悉 macOS 文件系统、常用应用及开发工具的磁盘清理专家。只为能安全清理的位置生成规则："
                  "缓存、临时文件、日志、可重新生成的构建产物、可重新下载的安装包与模型等。"
                  "绝不为用户文档、照片、聊天记录、项目源码、数据库、虚拟机磁盘或应用核心数据生成规则；拿不准的不要生成。")


def ai_rule_candidates(con, cfg, limit=60):
    """上次扫描中不小于门槛、且没有被任何清理规则覆盖的目录和文件。"""
    shared = ai_shared(con)
    cur, per = shared["cur"], shared["per"]
    min_kb = mb2kb(cfg.get("cleanup_min_mb") or 100)
    covered = [h[0] for h in match_hints(cur, 0)]
    roots = set(cfg.get("roots") or [])
    cands = {}
    for p, (kb, f) in cur.items():
        if kb < min_kb or p in roots or p.count("/") < 3 or delete_guard(p) == "系统或个人文件夹的基础位置":
            continue
        if any(p == c or p.startswith(c + "/") for c in covered):
            continue
        cands[p] = (kb, f)
    # 父目录的大小几乎全部来自某个子目录时，只保留更具体的子目录
    for p in sorted(cands, key=lambda x: -x.count("/")):
        parent = os.path.dirname(p)
        if p in cands and parent in cands and cands[p][0] >= cands[parent][0] * 0.8:
            del cands[parent]
    items = sorted(cands.items(), key=lambda it: (not CACHE_LIKE.search(os.path.basename(it[0])), -it[1][0]))[:limit]
    out = []
    for p, (kb, f) in items:
        d = per and per["delta"].get(p)
        out.append({"path": p, "kb": kb, "file": bool(f), "delta": d})
    return out


def ai_suggest_rules(con):
    cfg = load_config()
    cands = ai_rule_candidates(con, cfg)
    if not cands:
        return {"ok": True, "suggestions": [], "candidates": 0, "min_mb": cfg.get("cleanup_min_mb") or 100}
    lines = []
    for c in cands:
        extra = (" · 7 天 %s" % kb2s(c["delta"], True)) if c["delta"] and abs(c["delta"]) >= mb2kb(1) else ""
        lines.append("%s%s · %s%s" % (short(c["path"]), "（文件）" if c["file"] else "", kb2s(c["kb"]), extra))
    existing = load_hint_rules()[0]
    user = ("以下是最近一次磁盘扫描中较大、且尚未被清理规则覆盖的文件夹和文件（不小于 %s MB），格式为“路径 · 大小 · 近期变化”。\n"
            "请找出其中可以安全清理的，为它们生成清理规则。规则路径可以是具体路径（主目录写成 ~），"
            "也可以用 * 匹配多个同类目录（例如 */node_modules）。\n已有规则（不要重复）：%s\n\n候选：\n%s\n\n"
            "请只输出一个 JSON 数组，不要输出其他任何文字；没有合适的就输出 []。格式：\n"
            '[{"path": "规则路径", "name": "简短名称", "category": "%s 之一", "note": "推荐的清理方式（一句话）", '
            '"reason": "为什么可以清理（一句话）"}]'
            % (cfg.get("cleanup_min_mb") or 100, "、".join(r["path"] for r in existing[:80]), "\n".join(lines),
               "、".join(RULE_CATEGORIES)))
    text, ep, secs, errors = ai_call([{"role": "system", "content": AI_RULE_SYSTEM}, {"role": "user", "content": user}],
                                     con, timeout=180)
    have = {r["path"].rstrip("/") for r in existing}
    cur = ai_shared(con)["cur"]
    out = []
    for o in parse_ai_json_list(text):
        path = str(o.get("path") or "").strip().rstrip("/")
        name = str(o.get("name") or "").strip()
        if not path or not name or path in have or not path.startswith(("/", "~", "*")):
            continue
        pat = os.path.expanduser(path)
        hits = [(p, kb) for p, (kb, f) in cur.items() if fnmatch.fnmatchcase(p, pat)]
        hits = [(p, kb) for p, kb in hits if not any(q != p and p.startswith(q + "/") for q, _ in hits)]
        if not hits:
            continue   # 没有命中任何扫描记录的规则不提供
        have.add(path)
        out.append({"path": path, "name": name[:60], "category": rule_category(o), "note": str(o.get("note") or "").strip()[:300],
                    "reason": str(o.get("reason") or "").strip()[:300], "source": "ai",
                    "hits": len(hits), "kb": sum(kb for _, kb in hits)})
    out.sort(key=lambda r: -r["kb"])
    return {"ok": True, "suggestions": out, "candidates": len(cands), "min_mb": cfg.get("cleanup_min_mb") or 100,
            "endpoint": ep.get("name") or ep["model"], "seconds": round(secs, 1), "fallback_errors": errors}


def cmd_ai(args):
    def out(obj):
        print(json.dumps(obj, ensure_ascii=False))
        return 0 if obj.get("ok") else 1

    stdin_json = read_stdin_json
    con = open_db()
    try:
        if args.action == "get-config":
            return out(ai_public_config())
        if args.action == "save-config":
            return out(ai_save_config(stdin_json()))
        if args.action == "test":
            return out(ai_test(stdin_json()))
        if args.action == "explain":
            return out(ai_explain(args.path, args.refresh, con))
        if args.action == "explain-batch":
            return out(ai_explain_batch(stdin_json(), con))
        if args.action == "suggest-rules":
            return out(ai_suggest_rules(con))
        if args.action == "save-prompt":
            return out(ai_save_prompt(stdin_json()))
        if args.action == "preview":
            return out(ai_preview(args.path, stdin_json(), con))
    except RuntimeError as e:
        return out({"ok": False, "error": str(e)})
    except Exception as e:  # 界面需要始终拿到 JSON
        return out({"ok": False, "error": "%s：%s" % (type(e).__name__, e)})
    return out({"ok": False, "error": "未知操作"})


# ───────────────────────────── 已删除但仍被占用的文件 ─────────────────────────────

def app_of_executable(path, fallback):
    """把可执行文件路径归到应用名：/Applications/Lark.app/Contents/... → Lark。"""
    # /System/Library 下的是系统组件（控制中心、各种扩展），用户无法退出；
    # /System/Applications 下的备忘录、系统设置等是可以退出的普通应用
    system = path.startswith(("/System/Library/", "/usr/", "/sbin/", "/bin/", "/Library/Apple/"))
    m = re.search(r"/([^/]+)\.app/", path + "/")
    if m:
        return m.group(1), system
    return (os.path.basename(path) or fallback), system


def open_deleted_files():
    """
    已经被删除、但还被程序打开着的文件：它们没有路径，du 和 Finder 都看不到，
    空间要等占用它的程序全部关闭后才会释放。只能看到当前用户自己的进程（系统进程需要管理员权限）。
    """
    try:
        out = subprocess.run(["/usr/sbin/lsof", "-nP", "+L1", "-F", "pcftsiDn"], capture_output=True,
                             timeout=30, env=dict(os.environ, LC_ALL="C")).stdout.decode("utf-8", "replace")
    except (OSError, subprocess.SubprocessError):
        return None
    files, cmds = {}, {}
    pid, cur = None, {}

    def flush():
        if pid is not None and cur.get("t") == "REG" and "i" in cur:
            f = files.setdefault((cur.get("D"), cur["i"]), {"size": int(cur.get("s") or 0), "name": cur.get("n", ""),
                                                             "pids": set()})
            f["pids"].add(pid)

    for line in out.splitlines():
        if not line:
            continue
        tag, val = line[0], line[1:]
        if tag == "p":
            flush()
            cur, pid = {}, int(val)
        elif tag == "c":
            cmds[pid] = val
        elif tag == "f":
            flush()
            cur = {}
        else:
            cur[tag] = val
    flush()

    exe = {}
    pids = sorted({p for f in files.values() for p in f["pids"]})
    if pids:
        r = subprocess.run(["/bin/ps", "-o", "pid=,comm=", "-p", ",".join(map(str, pids))], capture_output=True, text=True)
        for line in r.stdout.splitlines():
            parts = line.strip().split(None, 1)
            if len(parts) == 2 and parts[0].isdigit():
                exe[int(parts[0])] = parts[1]
    apps = {}
    for f in files.values():
        holders = {}
        for p in f["pids"]:
            name, system = app_of_executable(exe.get(p, ""), cmds.get(p, "?"))
            holders[name] = system
        for name, system in holders.items():
            g = apps.setdefault(name, {"name": name, "system": system, "size": 0, "files": 0, "shared": 0})
            g["size"] += f["size"]
            g["files"] += 1
            if len(holders) > 1:
                g["shared"] += f["size"]
    top = sorted(files.values(), key=lambda f: -f["size"])[:10]
    return {"ts": int(time.time()), "total": sum(f["size"] for f in files.values()), "count": len(files),
            "apps": sorted(apps.values(), key=lambda g: -g["size"])[:30],
            "top": [{"name": short(f["name"]), "size": f["size"]} for f in top]}


def read_stdin_json():
    raw = sys.stdin.read() if not sys.stdin.isatty() else ""
    return json.loads(raw) if raw.strip() else {}


# ───────────────────────────── 删除记录 ─────────────────────────────

def cmd_app(args):
    """图形界面专用的后台操作（通过 App 的通用通道调用，输出 JSON）。"""
    def out(obj):
        print(json.dumps(obj, ensure_ascii=False))
        return 0 if obj.get("ok") else 1

    con = open_db()
    try:
        if args.action == "open-deleted":
            data = open_deleted_files()
            return out(dict(data, ok=True) if data else {"ok": False, "error": "无法运行 lsof"})
        if args.action == "hints-get":
            return out(hint_rules_public())
        if args.action == "hints-add":
            added = add_hint_rules(read_stdin_json().get("rules"))
            build_report(con, load_config())
            return out(dict(hint_rules_public(), added=added))
        if args.action in ("hints-save", "hints-reset"):
            if args.action == "hints-save":
                save_hint_rules(read_stdin_json())
            elif os.path.exists(HINTS_PATH):
                os.remove(HINTS_PATH)
            build_report(con, load_config())   # 清理建议页按新规则重新生成
            return out(hint_rules_public())
    except RuntimeError as e:
        return out({"ok": False, "error": str(e)})
    except (ValueError, TypeError) as e:
        return out({"ok": False, "error": "参数不正确：%s" % e})
    return out({"ok": False, "error": "未知操作"})


def cmd_open(args):
    if os.path.exists(AGENT_APP):
        subprocess.run(["open", AGENT_APP])
        return 0
    print("还没有安装 MacPulse.app，先运行 macpulse install；现在先在浏览器中打开报告。")
    args.no_open = False
    return cmd_report(args)


def cmd_uninstall(args):
    subprocess.run(["launchctl", "bootout", "gui/%d/%s" % (os.getuid(), LABEL)], capture_output=True)
    if os.path.exists(PLIST_PATH):
        os.remove(PLIST_PATH)
    if os.path.islink(LINK_PATH) and os.path.realpath(LINK_PATH) == SCRIPT_PATH:
        os.remove(LINK_PATH)
    print("✅ 后台监控已关闭。历史数据仍保存在 %s，不需要可直接删除该目录。" % short(APP_DIR))
    return 0


def main():
    ap = argparse.ArgumentParser(prog="macpulse", description="Mac 系统监控：记录各目录大小、追踪增长，查看 CPU、内存等性能数据。")
    sub = ap.add_subparsers(dest="cmd")
    p = sub.add_parser("scan", help="立即完整扫描一次")
    p.add_argument("--auto", action="store_true", help="供后台任务调用：按设定间隔决定是否完整扫描")
    p.add_argument("--here", action="store_true", help="在当前终端里直接扫描，不交给后台任务")
    sub.add_parser("status", help="磁盘与监控状态概览")
    p = sub.add_parser("top", help="查看某个目录下各子项的大小和变化")
    p.add_argument("path", nargs="?", help="目录，例如 ~/Library；不填则显示各扫描根目录")
    p.add_argument("-n", type=int, default=25, help="最多显示多少项（默认 25）")
    p.add_argument("-p", "--period", choices=PERIOD_KEYS, default="7d", help="变化的对比时段（默认 7d）")
    p = sub.add_parser("growth", help="一段时间内增长最多的目录")
    p.add_argument("-p", "--period", choices=PERIOD_KEYS, default="7d", help="对比时段：1d / 7d / 30d / all（默认 7d）")
    p.add_argument("-n", type=int, default=20, help="最多显示多少项（默认 20）")
    p = sub.add_parser("report", help="生成并打开图表报告")
    p.add_argument("--no-open", action="store_true", help="只生成，不打开")
    p = sub.add_parser("install", help="开启后台自动监控")
    p.add_argument("--hours", type=float, help="完整扫描的间隔小时数（默认 6）")
    p.add_argument("--python", help="后台任务使用的 Python 解释器路径")
    sub.add_parser("uninstall", help="关闭后台自动监控")
    sub.add_parser("permission", help="授予完全磁盘访问权限的步骤（打开系统设置）")
    sub.add_parser("open", help="打开 MacPulse 图形界面")
    sub.add_parser("perf", help="查看一次 CPU、内存、网络、GPU 和磁盘读写的性能数据")
    p = sub.add_parser("app", help="图形界面专用的后台操作（输出 JSON）")
    p.add_argument("action", choices=["open-deleted", "hints-get", "hints-save", "hints-reset", "hints-add"])
    p = sub.add_parser("ai", help="AI 分析（供图形界面调用，输出 JSON）")
    p.add_argument("action", choices=["get-config", "save-config", "test", "explain", "explain-batch", "suggest-rules",
                                      "save-prompt", "preview"])
    p.add_argument("path", nargs="?", help="explain 时要分析的路径")
    p.add_argument("--refresh", action="store_true", help="忽略缓存重新分析")
    p = sub.add_parser("config", help="查看或修改设置，例如 macpulse config scan_interval_hours=12")
    p.add_argument("--json", action="store_true", help="以 JSON 输出（供图形界面使用）")
    p.add_argument("--no-report", action="store_true", help="只保存设置，不重新生成报告")
    p.add_argument("items", nargs="*", help="键=值，不填则显示当前设置")
    args = ap.parse_args()
    handlers = {"scan": cmd_scan, "status": cmd_status, "top": cmd_top, "growth": cmd_growth,
                "report": cmd_report, "install": cmd_install, "uninstall": cmd_uninstall,
                "permission": cmd_permission, "open": cmd_open, "config": cmd_config, "ai": cmd_ai, "app": cmd_app, "perf": cmd_perf}
    return handlers.get(args.cmd or "status", cmd_status)(args)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("\n已取消")
        sys.exit(130)
