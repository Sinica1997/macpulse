#!/usr/bin/env python3
"""开发辅助：构建原生 App 的开发副本，在隔离的数据目录里运行，或把界面离屏渲染成图片。

开发副本使用独立的包名（local.macpulse.dev）和 .build/dev 下的数据目录，
不会读写正式安装的 MacPulse 的数据，也不影响它的完全磁盘访问授权。

  python3 tools/dev.py build [--release]         编译到 .build/dev/MacPulseDev.app
  python3 tools/dev.py seed                      把正式数据只读拷贝到开发数据目录（便于看到真实内容）
  python3 tools/dev.py snapshot <目标> [选项]     离屏渲染：panel、overview、perf、perf:apps…
        选项：--dark --full --width N --height N --expand cpu,mem,self --wait 秒 -o 输出.png
  python3 tools/dev.py run [参数…]               运行开发副本
        例如 run --background（只留菜单栏）、run --measure perf:monitor --seconds 60（按页面可见的节奏运行并每秒整窗重绘，用于测量占用）、
        run --measure-release（不上屏打开主窗口、把各页面显示一遍再关闭，报告关闭前后的内存占用和未释放的页面数；加 --panel 改测菜单栏面板）、
        run --background --handover-test（轻量模式下关闭主窗口后的进程交接自检：本进程应退出，由带 --takeover 参数的新进程接手）
  python3 tools/dev.py sources                   列出参与构建的源文件
"""
import glob
import json
import os
import plistlib
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# 并行开发：--variant 名字（或环境变量 MACPULSE_DEV_VARIANT）使用独立的构建与数据目录（.build/dev-名字），互不覆盖；
# --pages Common,Performance,Storage（或 MACPULSE_DEV_PAGES）只编译 app/native/Pages 下列出的子目录，其余页面显示占位页。
def _option(flag, env):
    """取 `--flag 值`（并从参数表中移除）；没有时读环境变量。"""
    if flag in sys.argv:
        index = sys.argv.index(flag)
        if index + 1 < len(sys.argv):
            value = sys.argv[index + 1]
            del sys.argv[index:index + 2]
            return value
    return os.environ.get(env, "")


VARIANT = _option("--variant", "MACPULSE_DEV_VARIANT").strip()
PAGES = [name.strip() for name in _option("--pages", "MACPULSE_DEV_PAGES").split(",") if name.strip()]
DEV = os.path.join(ROOT, ".build", "dev" + ("-" + VARIANT if VARIANT else ""))
APP = os.path.join(DEV, "MacPulseDev.app")
EXE = os.path.join(APP, "Contents", "MacOS", "MacPulseDev")
DATA, CACHE, LOGS = (os.path.join(DEV, name) for name in ("data", "cache", "logs"))
REAL_DATA = os.path.expanduser("~/Library/Application Support/MacPulse")
REAL_CACHE = os.path.expanduser("~/Library/Caches/MacPulse")


def sources():
    files = sorted(glob.glob(os.path.join(ROOT, "app", "native", "**", "*.swift"), recursive=True))
    if PAGES:
        pages = os.path.join(ROOT, "app", "native", "Pages") + os.sep
        allowed = tuple(os.path.join(pages, name) + os.sep for name in PAGES)
        files = [path for path in files if not path.startswith(pages) or path.startswith(allowed)]
    return [os.path.join(ROOT, "app", "HardwareSensors.swift")] + files


def build(release=False):
    os.makedirs(os.path.dirname(EXE), exist_ok=True)
    for directory in (DATA, CACHE, LOGS):
        os.makedirs(directory, exist_ok=True)
    command = ["swiftc", "-module-cache-path", os.path.join(ROOT, ".build", "module-cache"),
               "-O" if release else "-Onone", "-swift-version", "5", "-module-name", "MacPulse",
               "-target", "%s-apple-macos13.0" % os.uname().machine, "-o", EXE] + sources()
    if not release:
        command.insert(1, "-g")
    result = subprocess.run(command, capture_output=True, text=True)
    lines = [line for line in (result.stderr or "").splitlines() if "error" in line or "warning" in line]
    if result.returncode:
        print("\n".join(lines[:60]) or result.stderr[-3000:])
        return result.returncode
    for line in lines[:20]:
        print(line)
    info = {
        "CFBundleIdentifier": "local.macpulse.dev" + ("." + VARIANT if VARIANT else ""), "CFBundleName": "MacPulseDev", "CFBundleDisplayName": "MacPulse（开发副本）",
        "CFBundleExecutable": "MacPulseDev", "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "3.0-dev",
        "CFBundleVersion": "1", "LSMinimumSystemVersion": "13.0", "NSHighResolutionCapable": True, "LSUIElement": True,
        "MacPulseDataDirectory": DATA, "MacPulseCacheDirectory": CACHE, "MacPulseLogDirectory": LOGS,
    }
    icon = os.path.join(ROOT, "assets", "AppIcon.icns")
    if os.path.isfile(icon):
        os.makedirs(os.path.join(APP, "Contents", "Resources"), exist_ok=True)
        shutil.copyfile(icon, os.path.join(APP, "Contents", "Resources", "AppIcon.icns"))
        info["CFBundleIconFile"] = "AppIcon"
    with open(os.path.join(APP, "Contents", "Info.plist"), "wb") as stream:
        plistlib.dump(info, stream, sort_keys=True)
    with open(os.path.join(DATA, "app.json"), "w", encoding="utf-8") as stream:
        json.dump({"python": "/usr/bin/python3", "script": os.path.join(ROOT, "macpulse.py")}, stream, ensure_ascii=False, indent=2)
    subprocess.run(["codesign", "--force", "--sign", "-", APP], capture_output=True)
    print("built", EXE)
    return 0


def seed():
    """只读拷贝正式数据：SQLite 用 .backup 取一致快照，其余文件直接复制。"""
    for directory in (DATA, CACHE, LOGS):
        os.makedirs(directory, exist_ok=True)
    for name in ("history.db", "performance.db"):
        source = os.path.join(REAL_DATA, name)
        if not os.path.isfile(source):
            continue
        target = os.path.join(DATA, name)
        for suffix in ("", "-wal", "-shm"):
            if os.path.exists(target + suffix):
                os.remove(target + suffix)
        subprocess.run(["sqlite3", "file:%s?mode=ro" % source, ".backup '%s'" % target], check=True)
    for name in ("config.json", "hints.json", "resource-history.json"):
        source = os.path.join(REAL_DATA, name)
        if os.path.isfile(source):
            shutil.copyfile(source, os.path.join(DATA, name))
    config_path = os.path.join(DATA, "config.json")
    if os.path.isfile(config_path):
        with open(config_path, encoding="utf-8") as stream:
            config = json.load(stream)
        config["notify"] = False     # 开发副本不弹系统通知
        with open(config_path, "w", encoding="utf-8") as stream:
            json.dump(config, stream, ensure_ascii=False, indent=2)
    stale = os.path.join(CACHE, "report-data.json")
    if os.path.exists(stale):
        os.remove(stale)
    print("seeded", DATA)
    return 0


def environment():
    env = dict(os.environ)
    env.update(MACPULSE_DIR=DATA, MACPULSE_CACHE_DIR=CACHE, MACPULSE_LOG_DIR=LOGS)
    return env


def snapshot(arguments):
    if not arguments:
        print(__doc__)
        return 2
    target, rest = arguments[0], arguments[1:]
    # 目标里可能带路径（例如 browse:/opt/homebrew）或对话框的选项（a|b）：换成能做文件名的写法
    name = "".join(ch if ch.isalnum() or ch in "-_." else "-" for ch in target).strip("-") or "shot"
    output = os.path.join(DEV, "shots", name + ("-dark" if "--dark" in rest else "") + ".png")
    if "-o" in rest:
        index = rest.index("-o")
        output = os.path.abspath(rest[index + 1])
        rest = rest[:index] + rest[index + 2:]
    os.makedirs(os.path.dirname(output), exist_ok=True)
    result = subprocess.run([EXE, "--snapshot", target, "--out", output] + rest, env=environment(), capture_output=True, text=True, timeout=120)
    print((result.stdout or "").strip() or (result.stderr or "").strip()[-800:] or "exit %s" % result.returncode)
    return result.returncode


def main():
    arguments = sys.argv[1:]
    command = arguments[0] if arguments else ""
    if command == "build":
        return build("--release" in arguments)
    if command == "seed":
        return seed()
    if command == "snapshot":
        return snapshot(arguments[1:])
    if command == "run":
        return subprocess.run([EXE] + arguments[1:], env=environment()).returncode
    if command == "sources":
        print("\n".join(os.path.relpath(path, ROOT) for path in sources()))
        return 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())
