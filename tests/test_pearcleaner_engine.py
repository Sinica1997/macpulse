"""Execute the original Swift CLI against isolated application/residue fixtures."""
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import plistlib
import sys
import tempfile
import threading
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import macpulse_pearcleaner as engine


@unittest.skipUnless(sys.platform == "darwin", "Original engine requires macOS Foundation/AppKit")
class OriginalPearcleanerEngineTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build_root = engine.ROOT / ".build" / "pearcleaner-engine-tests"
        cls.build_root.mkdir(parents=True, exist_ok=True)
        cls.cache_root = engine.ROOT / ".build"
        cls.executable = engine.ensure_engine(cls.cache_root)

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="fixture-", dir=str(self.build_root))
        self.addCleanup(self.temporary.cleanup)
        self.home = Path(self.temporary.name) / "Home"
        self.home.mkdir()
        self.library = self.home / "Library"
        self.library.mkdir()
        self.app_path = self.home / "Applications" / "Widget.app"
        self.app = self.make_app(self.app_path)

    def make_app(self, path, name="Widget", bundle_id="com.meridian.Widget", **extra):
        contents = path / "Contents"
        contents.mkdir(parents=True, exist_ok=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": bundle_id,
                                                              "CFBundleName": name}))
        return dict(path=str(path), name=name, bundle_id=bundle_id, **extra)

    def file(self, relative, contents="fixture"):
        path = self.home / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(contents)
        return str(path)

    def scan(self, sensitivity="strict", app=None, locations=None, **options):
        return engine.discover(app or self.app, cache_dir=self.cache_root, home=self.home,
                               sensitivity=sensitivity,
                               test_locations={"apps": [str(path) for path in (locations or [self.library])],
                                               "reverse": []}, **options)

    def test_original_three_sensitivity_levels_and_identifiers(self):
        bundle = self.file("Library/Caches/com.meridian.Widget.plist")
        exact = self.file("Library/Caches/Widget.log")
        partial = self.file("Library/Caches/WidgetHelper.log")
        company = self.file("Library/Caches/meridian-license.json")
        team = self.file("Library/Caches/TEAM99999-state.json")
        self.app["team_id"] = "TEAM99999"
        strict = self.scan()
        enhanced = self.scan("enhanced")
        deep = self.scan("deep")
        self.assertTrue({bundle, exact, str(self.app_path)}.issubset(strict["paths"]))
        self.assertNotIn(partial, strict["paths"])
        self.assertIn(partial, enhanced["paths"])
        self.assertNotIn(company, enhanced["paths"])
        self.assertNotIn(team, enhanced["paths"])
        self.assertTrue({company, team}.issubset(deep["paths"]))
        self.assertEqual(strict["revision"], engine.REVISION)
        self.assertEqual(strict["engine"], "pearcleaner-swift")
        self.assertFalse(strict["spotlight_enabled"])
        self.assertEqual(deep["app"]["team_id"], "TEAM99999")

    def test_entitlement_and_version_stripping_use_upstream_modes(self):
        self.app["name"] = "Widget 6"
        self.app["entitlements"] = ["group.com.meridian.Shared"]
        entitlement = self.file("Library/Caches/group.com.meridian.Shared.plist")
        partial = self.file("Library/Caches/prefix-group.com.meridian.Shared-backup.plist")
        stripped = self.file("Library/Caches/Widget.config")
        strict = self.scan()["paths"]
        enhanced = self.scan("enhanced")["paths"]
        self.assertIn(entitlement, strict)
        self.assertNotIn(partial, strict)
        # The original path stem also matches Widget; test a non-exact stripped name.
        stripped_partial = self.file("Library/Caches/Widget-old.config")
        enhanced = self.scan("enhanced")["paths"]
        self.assertIn(partial, enhanced)
        self.assertIn(stripped, enhanced)
        self.assertIn(stripped_partial, enhanced)

    def test_upstream_custom_include_exclude_and_forced_paths(self):
        chrome = self.make_app(self.home / "Applications" / "Chrome.app", "Chrome", "com.google.chrome")
        included = self.file("Library/Caches/google-service.plist")
        excluded = self.file("Library/Caches/monochrome.plist")
        paths = self.scan(app=chrome)["paths"]
        self.assertIn(included, paths)
        self.assertNotIn(excluded, paths)
        vscode = self.make_app(self.home / "Applications" / "VSCode.app", "Visual Studio Code", "com.microsoft.VSCode")
        forced = self.home / "Library" / "Application Support" / "Code"
        forced.mkdir(parents=True)
        (forced / "settings.json").write_text("{}")
        outsider = self.file("Library/Caches/vscodeinsiders.plist")
        paths = self.scan(app=vscode, locations=[self.library / "Caches"])["paths"]
        self.assertIn(str(forced), paths)
        self.assertNotIn(outsider, paths)

    def test_original_library_traversal_parent_dedup_and_skip_rules(self):
        nested = self.file("Library/Meridian/Subfolder/Widget.config")
        skipped = self.file("Library/Developer/Subfolder/Widget.config")
        paths = self.scan()["paths"]
        self.assertIn(str(Path(nested).parent), paths)
        self.assertNotIn(nested, paths)
        self.assertNotIn(skipped, paths)
        self.assertFalse(any("/Developer/" in path for path in paths))
        # The final upstream Set removes duplicate locations/results.
        repeated = self.scan(locations=[self.library, self.library])["paths"]
        self.assertEqual(paths, repeated)

    def test_uuid_container_discovery_uses_fixture_home(self):
        container = self.home / "Library" / "Containers" / "A1B2C3D4-1111-2222-3333-AABBCCDDEEFF"
        container.mkdir(parents=True)
        metadata = container / ".com.apple.containermanagerd.metadata.plist"
        metadata.write_bytes(plistlib.dumps({"MCMMetadataIdentifier": self.app["bundle_id"]}))
        paths = self.scan(locations=[self.library / "Caches"])["paths"]
        self.assertIn(str(container), paths)

    def test_steam_manifest_and_web_app_paths(self):
        steam = self.make_app(self.home / "Applications" / "SpaceGame.app", "SpaceGame", "com.meridian.SpaceGame", steam=True)
        run_sh = Path(steam["path"]) / "Contents" / "MacOS" / "run.sh"
        run_sh.parent.mkdir()
        run_sh.write_text('open "steam://run/1289310"')
        manifest = self.file("Library/Application Support/Steam/steamapps/appmanifest_1289310.acf")
        wrong = self.file("Library/Application Support/Steam/steamapps/appmanifest_999999.acf")
        paths = self.scan(app=steam, locations=[Path(manifest).parent])["paths"]
        self.assertIn(manifest, paths)
        self.assertNotIn(wrong, paths)
        self.app["web_app"] = True
        residue = self.file("Library/Caches/com.meridian.Widget.plist")
        self.assertNotIn(residue, self.scan()["paths"])

    def test_original_exclusions_apply_to_all_candidates(self):
        residue = self.file("Library/Caches/com.meridian.Widget.plist")
        paths = self.scan(excluded_paths=[residue])["paths"]
        self.assertNotIn(residue, paths)
        self.assertIn(str(self.app_path), paths)
        paths = self.scan(excluded_paths=[str(self.app_path)])["paths"]
        self.assertNotIn(str(self.app_path), paths)

    def test_cache_reuses_built_engine_and_has_source_fingerprint(self):
        original = os.stat(self.executable).st_mtime_ns
        executable = engine.ensure_engine(self.cache_root)
        self.assertEqual(original, os.stat(executable).st_mtime_ns)
        manifest = json.loads((Path(executable).parent / "source.json").read_text())
        self.assertEqual(engine.source_fingerprint(), manifest["fingerprint"])
        self.assertEqual(engine._binary_digest(executable), manifest["binary_sha256"])

    def test_fixture_cannot_scan_a_real_home_or_external_location(self):
        with self.assertRaises(ValueError):
            self.scan(locations=[Path.home()])
        external = dict(self.app, path="/Applications/Example.app")
        with self.assertRaises(ValueError):
            self.scan(app=external)

    def test_build_adapter_preserves_matching_traversal_and_spotlight_bodies(self):
        original = (engine.UPSTREAM / "AppPathsFetch.swift").read_text()
        adapted = engine.adapted_finder_source()
        for start, end in [
            ("private func processLocation(_ location: String,", "// Asynchronous collection"),
            ("private func shouldSkipItem", "// Check spotlight index"),
            ("// Spotlight enabled for all levels", "// Finalize the collection for GUI usage"),
            ("private func finalizeCollectionCLI", "// Post-processing: calculate file details"),
        ]:
            self.assertEqual(original[original.index(start):original.index(end)],
                             adapted[adapted.index(start):adapted.index(end)])


class EngineBuildContractTests(unittest.TestCase):
    def test_extracted_upstream_functions_keep_exact_original_bodies(self):
        references = engine.UPSTREAM / "dependencies"
        manifest = json.loads((references / "EXCERPTS.json").read_text())
        compiled = "\n".join((engine.ADAPTER / name).read_text()
                              for name in ("UpstreamHelpers.swift", "UpstreamMetadata.swift"))
        compiled = compiled.replace(
            "    // Test-only I/O isolation. The production branch below is the original code.\n"
            "    if let fixture = pearcleanerFixtureHome {\n"
            '        return (fixture.appendingPathComponent("Library/Caches").path, fixture.appendingPathComponent("tmp").path)\n'
            "    }\n", "")
        compiled = compiled.replace("let home = pearcleanerFixtureHome ?? fileManager.homeDirectoryForCurrentUser",
                                    "let home = fileManager.homeDirectoryForCurrentUser")
        for row in manifest["excerpts"]:
            with self.subTest(function=row["marker"]):
                original = (references / row["source"]).read_bytes()
                self.assertEqual(hashlib.sha256(original).hexdigest(), row["source_sha256"])
                excerpt = "\n".join(original.decode().splitlines()[row["start_line"]-1:row["end_line"]])
                self.assertEqual(hashlib.sha256(excerpt.encode()).hexdigest(), row["excerpt_sha256"])
                self.assertIn(excerpt, compiled)

    def test_failed_rebuild_preserves_existing_executable_and_manifest(self):
        with tempfile.TemporaryDirectory(prefix="pearcleaner-build-") as temporary:
            directory = Path(temporary) / "pearcleaner-engine"
            directory.mkdir()
            executable = directory / "pearcleaner-scan"
            executable.write_bytes(b"previous complete binary")
            executable.chmod(0o755)
            manifest = directory / "source.json"
            manifest.write_text('{"fingerprint":"previous"}')
            previous_manifest = manifest.read_bytes()
            failed = type("Build", (), {"returncode": 1, "stderr": "fixture compile failure"})()
            with mock.patch.object(engine.shutil, "which", return_value="/fixture/swiftc"), \
                    mock.patch.object(engine.subprocess, "run", return_value=failed):
                with self.assertRaisesRegex(RuntimeError, "fixture compile failure"):
                    engine.ensure_engine(temporary)
            self.assertEqual(executable.read_bytes(), b"previous complete binary")
            self.assertEqual(manifest.read_bytes(), previous_manifest)
            self.assertFalse(list(directory.glob("build-*")))

    def test_module_cache_lives_in_the_build_staging_directory_and_legacy_cache_is_removed(self):
        with tempfile.TemporaryDirectory(prefix="pearcleaner-cache-") as temporary:
            directory = Path(temporary) / "pearcleaner-engine"
            legacy = directory / "module-cache"
            legacy.mkdir(parents=True)
            (legacy / "Foundation.pcm").write_bytes(b"x" * 1024)
            seen = {}

            def compile_replacement(command, **options):
                cache = Path(command[command.index("-module-cache-path") + 1])
                seen["cache"] = cache
                cache.mkdir(parents=True)
                (cache / "Foundation.pcm").write_bytes(b"module")
                Path(command[command.index("-o") + 1]).write_bytes(b"engine")
                return type("Build", (), {"returncode": 0, "stderr": ""})()

            with mock.patch.object(engine.shutil, "which", return_value="/fixture/swiftc"), \
                    mock.patch.object(engine.subprocess, "run", side_effect=compile_replacement):
                engine.ensure_engine(temporary)
            self.assertFalse(legacy.exists())
            self.assertTrue(seen["cache"].name == "module-cache" and seen["cache"].parent.name.startswith("build-"))
            self.assertFalse(seen["cache"].exists())                  # removed with the staging directory
            self.assertEqual(sorted(p.name for p in directory.iterdir()), ["build.lock", "pearcleaner-scan", "source.json"])

    def test_corrupt_cached_binary_is_rebuilt_before_execution(self):
        with tempfile.TemporaryDirectory(prefix="pearcleaner-build-") as temporary:
            directory = Path(temporary) / "pearcleaner-engine"
            directory.mkdir()
            executable = directory / "pearcleaner-scan"
            executable.write_bytes(b"corrupted executable")
            executable.chmod(0o755)
            (directory / "source.json").write_text(json.dumps({
                "fingerprint": engine.source_fingerprint(), "binary_sha256": "incorrect"}))

            def compile_replacement(command, **options):
                Path(command[command.index("-o") + 1]).write_bytes(b"complete rebuilt executable")
                return type("Build", (), {"returncode": 0, "stderr": ""})()

            with mock.patch.object(engine.shutil, "which", return_value="/fixture/swiftc"), \
                    mock.patch.object(engine.subprocess, "run", side_effect=compile_replacement) as compiler:
                self.assertEqual(engine.ensure_engine(temporary), str(executable))
            self.assertEqual(compiler.call_count, 1)
            self.assertEqual(executable.read_bytes(), b"complete rebuilt executable")
            manifest = json.loads((directory / "source.json").read_text())
            self.assertEqual(manifest["binary_sha256"], engine._binary_digest(executable))

    def test_parallel_builds_wait_for_one_complete_cached_executable(self):
        entered, release, unexpected = threading.Event(), threading.Event(), threading.Event()
        with tempfile.TemporaryDirectory(prefix="pearcleaner-lock-") as temporary:
            def compile_replacement(command, **options):
                if entered.is_set():
                    unexpected.set()
                entered.set()
                if not release.wait(2):
                    raise RuntimeError("Fixture compiler was not released")
                Path(command[command.index("-o") + 1]).write_bytes(b"fully compiled engine")
                return type("Build", (), {"returncode": 0, "stderr": ""})()

            with mock.patch.object(engine.shutil, "which", return_value="/fixture/swiftc"), \
                    mock.patch.object(engine.subprocess, "run", side_effect=compile_replacement) as compiler, \
                    concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                first = pool.submit(engine.ensure_engine, temporary)
                self.assertTrue(entered.wait(1))
                second = pool.submit(engine.ensure_engine, temporary)
                try:
                    self.assertFalse(unexpected.wait(.05))
                    self.assertFalse(second.done())
                finally:
                    release.set()
                self.assertEqual(first.result(timeout=3), second.result(timeout=3))
            self.assertEqual(compiler.call_count, 1)


if __name__ == "__main__":
    unittest.main()
