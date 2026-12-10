#!/usr/bin/env python3
"""Build a local development app without installing jobs or changing trust."""
import argparse
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
sys.dont_write_bytecode = True
import macpulse


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / ".build/MacPulse.app")
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("Native builds require macOS 13+ and Xcode Command Line Tools.")
    output = args.output.expanduser().absolute()
    if output.suffix != ".app" or output.exists() or output.is_symlink():
        parser.error("Choose a new .app output path; existing bundles are never overwritten.")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="macpulse-build-", dir=output.parent) as temporary:
        stage = Path(temporary) / "MacPulse.app"
        resources = stage / "Contents/Resources"
        executable = stage / "Contents/MacOS/MacPulse"
        executable.parent.mkdir(parents=True)
        resources.mkdir(parents=True)
        macpulse.TEMP_DIR = str(Path(temporary) / "temporary")
        macpulse.compile_app_binary(sys.executable, str(executable))
        for builder in (macpulse.build_monitor, macpulse.build_watcher):
            if not builder():
                raise RuntimeError("Failed to build a native helper.")
        info = macpulse.agent_bundle_info()
        dev_data = output.parent / "dev-data"
        info.update(MacPulseScript=str(ROOT / "macpulse.py"), MacPulsePython=sys.executable,
                    MacPulseWidgetGroup=macpulse.WIDGET_GROUP + ".development",
                    MacPulseDataDirectory=str(dev_data),
                    MacPulseCacheDirectory=str(dev_data / "Caches"),
                    MacPulseLogDirectory=str(dev_data / "Logs"))
        with (stage / "Contents/Info.plist").open("wb") as stream:
            plistlib.dump(info, stream, sort_keys=True)
        for name in ("LICENSE", "THIRD_PARTY_NOTICES.txt"):
            shutil.copy2(ROOT / name, resources / name)
        shutil.copy2(ROOT / "assets/AppIcon.icns", resources / "AppIcon.icns")
        macpulse.build_widget_extension(stage, group=info["MacPulseWidgetGroup"])
        macpulse.sign_widget_extension(stage)
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", "--entitlements",
                        str(resources / "MacPulseWidgetHost.entitlements"), str(stage)], check=True)
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(stage)], check=True)
        os.replace(stage, output)
    print("Built: %s" % output)
    print("Development app uses %s; keep this source checkout in place." % dev_data)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
