"""Portable release contracts; fixtures never install jobs or change signatures."""
import argparse
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import macpulse


spec = importlib.util.spec_from_file_location("macpulse_release", Path(__file__).resolve().parents[1] / "scripts/build_release.py")
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


class ReleasePackagingTests(unittest.TestCase):
    def test_precompiled_release_retains_widget_and_shared_group_entitlements(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            native = root / "native.app"
            relatives = ("Contents/MacOS/MacPulse", "Contents/Resources/backend/bin/mpmon",
                         "Contents/Resources/backend/bin/mpwatch",
                         "Contents/PlugIns/MacPulseWidget.appex/Contents/MacOS/MacPulseWidget",
                         "Contents/PlugIns/MacPulseWidget.appex/Contents/Info.plist",
                         "Contents/PlugIns/MacPulseWidget.appex/Contents/Resources/MacPulseWidget.entitlements",
                         "Contents/Resources/MacPulseWidgetHost.entitlements")
            for relative in relatives:
                path = native / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(relative.encode())
            hashes = {"widget.swift": "fixture"}
            manifest = native / "Contents/Resources/NATIVE_SOURCE_SHA256.json"
            manifest.write_text(json.dumps({"architecture": "arm64", "sources": hashes}))

            def inspect_staged_bundle(app, _version, _arch):
                for relative in relatives:
                    self.assertEqual((app / relative).read_bytes(), relative.encode())
                raise RuntimeError("fixture inspection complete")

            with patch.object(release, "runtime_archive", return_value=root / "unused.tar.gz"), \
                    patch.object(release, "native_source_hashes", return_value=hashes), \
                    patch.object(release, "run"), \
                    patch.object(release, "populate_resources", side_effect=inspect_staged_bundle):
                with self.assertRaisesRegex(RuntimeError, "fixture inspection complete"):
                    release.build_release("1.0.1", "arm64", root / "output", native_app=native)

    def test_widget_builder_matches_host_group_version_and_sandbox_entitlements(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(macpulse.subprocess, "run") as runner:
            app = Path(temporary) / "MacPulse.app"
            group = "group.local.macpulse.development"
            macpulse.build_widget_extension(app, arch="x86_64", version="1.2.3", group=group)
            extension = app / "Contents/PlugIns/MacPulseWidget.appex/Contents"
            info = plistlib.loads((extension / "Info.plist").read_bytes())
            self.assertEqual(info["CFBundleShortVersionString"], "1.2.3")
            self.assertEqual(info["MacPulseWidgetGroup"], group)
            self.assertEqual(info["NSExtension"]["NSExtensionPointIdentifier"], "com.apple.widgetkit-extension")
            for path in (app / "Contents/Resources/MacPulseWidgetHost.entitlements",
                         extension / "Resources/MacPulseWidget.entitlements"):
                fields = plistlib.loads(path.read_bytes())
                self.assertEqual(fields["com.apple.security.application-groups"], [group])
            self.assertTrue(fields["com.apple.security.app-sandbox"])
            self.assertIn("x86_64-apple-macos13.0", runner.call_args.args[0])

    def test_changed_source_cannot_be_marked_as_a_completed_native_build(self):
        with tempfile.TemporaryDirectory() as temporary, contextlib.ExitStack() as stack:
            root = Path(temporary)
            gui = root / "app/main.swift"
            gui.parent.mkdir()
            gui.write_text("// original GUI source\n")
            hardware, monitor, watcher = (root / name for name in ("hardware.swift", "monitor.swift", "watcher.swift"))
            for path in (hardware, monitor, watcher):
                path.write_text("// fixture source\n")
            stack.enter_context(patch.object(release, "ROOT", root))
            stack.enter_context(patch.object(macpulse, "app_sources", return_value=[str(gui), str(hardware)]))
            stack.enter_context(patch.object(macpulse, "widget_sources", return_value=[]))
            stack.enter_context(patch.object(macpulse, "build_widget_extension"))
            for key, path in (("HARDWARE_SRC", hardware), ("MONITOR_SRC", monitor), ("WATCHER_SRC", watcher)):
                stack.enter_context(patch.object(macpulse, key, str(path)))
            stack.enter_context(patch.object(release.shutil, "which", return_value="/usr/bin/true"))
            changed = False

            def compiler(_command):
                nonlocal changed
                if not changed:
                    gui.write_text("// source changed while compiling\n")
                    changed = True

            stack.enter_context(patch.object(release, "run", side_effect=compiler))
            workspace = root / "build"
            workspace.mkdir()
            app = workspace / "MacPulse.app"
            with contextlib.redirect_stdout(io.StringIO()), self.assertRaisesRegex(RuntimeError, "source changed"):
                release.compile_native("arm64", app, workspace)
            self.assertFalse((app / "Contents/Resources/NATIVE_SOURCE_SHA256.json").exists())

    def test_stale_precompiled_binary_manifest_is_rejected_before_packaging(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            native = root / "native.app"
            manifest = native / "Contents/Resources/NATIVE_SOURCE_SHA256.json"
            manifest.parent.mkdir(parents=True)
            manifest.write_text(json.dumps({"architecture": "arm64", "sources": {"app/main.swift": "old"}}))
            output = root / "release"
            with patch.object(release, "runtime_archive", return_value=root / "unused-runtime.tar.gz"), \
                    patch.object(release, "native_source_hashes", return_value={"app/main.swift": "new"}), \
                    patch.object(release, "run") as runner:
                with self.assertRaisesRegex(RuntimeError, "do not match"):
                    release.build_release("0.1.0-beta.1", "arm64", output, native_app=native)
            runner.assert_not_called()
            self.assertEqual(list(output.iterdir()), [])

    def test_semantic_beta_label_stays_outside_apple_numeric_version_fields(self):
        fields = macpulse.bundle_version_fields("0.1.0-beta.1", "1")
        self.assertEqual(fields["CFBundleShortVersionString"], "0.1.0")
        self.assertEqual(fields["CFBundleVersion"], "1")
        self.assertEqual(fields["MacPulseVersion"], "0.1.0-beta.1")
        self.assertTrue(fields["MacPulsePrerelease"])
        stable = macpulse.bundle_version_fields("1.0.0", "2")
        self.assertEqual(stable["CFBundleShortVersionString"], "1.0.0")
        self.assertFalse(stable["MacPulsePrerelease"])

    def test_invalid_version_or_apple_build_number_is_rejected_before_packaging(self):
        for version in ("0.1", "0.1.0-beta..1", "01.1.0", "0.1.0-beta.01", "v0.1.0", "../beta"):
            with self.subTest(version=version), self.assertRaises(ValueError):
                macpulse.bundle_version_fields(version)
        for build in ("0", "1-beta", "1.2.3.4", "10000", True):
            with self.subTest(build=build), self.assertRaises(ValueError):
                macpulse.bundle_version_fields("0.1.0-beta.1", build)
        with tempfile.TemporaryDirectory() as temporary, patch.object(release, "runtime_archive") as runtime:
            output = Path(temporary) / "output"
            with self.assertRaises(ValueError):
                release.build_release("0.1.0-beta..1", "arm64", output)
            runtime.assert_not_called()
            self.assertFalse(output.exists())

    def test_bundle_detection_survives_relocation_and_requires_release_marker(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = root / "folder with spaces/MacPulse.app"
            script = app / "Contents/Resources/backend/macpulse.py"
            script.parent.mkdir(parents=True)
            script.write_text("# synthetic backend\n")
            binary = app / "Contents/MacOS/MacPulse"
            binary.parent.mkdir()
            binary.write_bytes(b"synthetic native launcher")
            info = app / "Contents/Info.plist"
            info.write_bytes(plistlib.dumps({"MacPulseBundledBackend": True}))
            self.assertEqual(macpulse.bundled_app_path(str(script)), str(app))
            moved = root / "another location/MacPulse.app"
            moved.parent.mkdir()
            app.rename(moved)
            self.assertEqual(macpulse.bundled_app_path(str(moved / "Contents/Resources/backend/macpulse.py")), str(moved))
            (moved / "Contents/Info.plist").write_bytes(plistlib.dumps({}))
            self.assertIsNone(macpulse.bundled_app_path(str(moved / "Contents/Resources/backend/macpulse.py")))
            self.assertIsNone(macpulse.bundled_app_path(str(root / "macpulse.py")))

    def test_release_registration_reuses_bundled_files_and_is_idempotent(self):
        with tempfile.TemporaryDirectory() as temporary, contextlib.ExitStack() as stack:
            root = Path(temporary)
            home = root / "home"
            app = home / "Applications/MacPulse.app"
            binary = app / "Contents/MacOS/MacPulse"
            python = app / "Contents/Resources/python/bin/python3"
            backend = app / "Contents/Resources/backend"
            for path in (binary, python, backend / "bin/mpmon", backend / "bin/mpwatch"):
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"synthetic executable")
                path.chmod(0o755)
            values = {
                "HOME": str(home), "BUNDLED_APP": str(app), "AGENT_APP": str(app), "AGENT_EXE": str(binary),
                "APP_DIR": str(home / "data"), "APP_PATHS_FILE": str(home / "data/app.json"),
                "LOG_DIR": str(home / "logs"), "LOG_PATH": str(home / "logs/macpulse.log"),
                "PLIST_PATH": str(home / "Library/LaunchAgents/local.macpulse.plist"),
                "SCRIPT_PATH": str(backend / "macpulse.py"), "MONITOR_BIN": str(backend / "bin/mpmon"),
                "WATCHER_BIN": str(backend / "bin/mpwatch"),
            }
            for name, value in values.items():
                stack.enter_context(patch.object(macpulse, name, value))
            stack.enter_context(patch.object(macpulse, "load_config", return_value=dict(macpulse.DEFAULT_CONFIG)))
            stack.enter_context(patch.object(macpulse, "agent_loaded", return_value=True))
            compile_app = stack.enter_context(patch.object(macpulse, "build_agent_app"))
            compile_monitor = stack.enter_context(patch.object(macpulse, "build_monitor"))
            compile_watcher = stack.enter_context(patch.object(macpulse, "build_watcher"))
            runner = stack.enter_context(patch.object(macpulse.subprocess, "run"))
            runner.return_value.returncode = 0
            stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
            args = argparse.Namespace(hours=None)
            self.assertEqual(macpulse.cmd_install(args), 0)
            self.assertEqual([item.args[0][1] for item in runner.call_args_list], ["bootout", "bootstrap"])
            job = plistlib.loads(Path(macpulse.PLIST_PATH).read_bytes())
            self.assertEqual(job["ProgramArguments"], [str(binary), "scan", "--auto"])
            runner.reset_mock()
            self.assertEqual(macpulse.cmd_install(args), 0)
            runner.assert_not_called()
            compile_app.assert_not_called()
            compile_monitor.assert_not_called()
            compile_watcher.assert_not_called()

    def test_opening_a_download_or_disk_image_cannot_register_a_job(self):
        with patch.object(macpulse, "AGENT_APP", "/Volumes/MacPulse/MacPulse.app"), \
                patch.object(macpulse.subprocess, "run") as runner, \
                patch.object(macpulse.os, "makedirs") as mkdir, \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(macpulse.install_bundled(argparse.Namespace(hours=None)), 1)
            runner.assert_not_called()
            mkdir.assert_not_called()

    def test_release_metadata_does_not_embed_developer_paths(self):
        with patch.object(macpulse, "agent_bundle_info", return_value={
            "CFBundleIdentifier": "local.macpulse.agent", "MacPulseDataDirectory": "/private/developer-data",
            "MacPulsePython": "/private/python", "MacPulseScript": "/private/checkout/macpulse.py"
        }):
            info = release.release_info("0.1.0-beta.1", "arm64")
        self.assertNotIn("MacPulseDataDirectory", info)
        self.assertNotIn("MacPulsePython", info)
        self.assertNotIn("MacPulseScript", info)
        self.assertTrue(info["MacPulseBundledBackend"])
        self.assertEqual(info["CFBundleShortVersionString"], "0.1.0")
        self.assertEqual(info["CFBundleVersion"], macpulse.BUILD_NUMBER)
        self.assertEqual(info["MacPulseVersion"], "0.1.0-beta.1")
        self.assertTrue(info["MacPulsePrerelease"])

    def test_runtime_extraction_rejects_paths_and_links_outside_archive_root(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            for name, link in (("../escape", None), ("python/lib/link", "/outside"), ("python/link", "../../outside")):
                with self.subTest(name=name, link=link):
                    archive = root / "runtime.tar.gz"
                    with tarfile.open(archive, "w:gz") as stream:
                        entry = tarfile.TarInfo(name)
                        if link:
                            entry.type = tarfile.SYMTYPE
                            entry.linkname = link
                        else:
                            entry.size = 4
                        stream.addfile(entry, None if link else io.BytesIO(b"data"))
                    with self.assertRaises(RuntimeError):
                        release.extract_runtime(archive, root / "destination")
            self.assertFalse((root / "escape").exists())


if __name__ == "__main__":
    unittest.main()
