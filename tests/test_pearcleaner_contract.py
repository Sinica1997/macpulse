"""Audit MacPulse's candidate contract against the real upstream Swift scanner.

The fixtures only redirect search locations and unsigned-app metadata. Discovery
is never mocked: every comparison executes Pearcleaner's findPathsCLI(). No real
Spotlight index, installed application, AI endpoint or trash operation is used.
"""
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from macpulse_apps import ApplicationCleaner
from macpulse_pearcleaner import REVISION, discover


@unittest.skipUnless(sys.platform == "darwin", "Original Swift engine requires macOS")
class PearcleanerCandidateContractTests(unittest.TestCase):
    def setUp(self):
        (ROOT / ".build").mkdir(exist_ok=True)
        temporary = tempfile.TemporaryDirectory(prefix="pearcleaner-contract-", dir=ROOT / ".build")
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name) / "Home"
        self.applications = self.home / "Applications"
        self.applications.mkdir(parents=True)
        self.library = self.home / "Library"
        self.library.mkdir()
        self.system_library = self.home / "SystemLibrary"
        self.system_library.mkdir()
        # ensure_engine appends pearcleaner-engine itself; all suites share it.
        self.cache = ROOT / ".build"

    def plist(self, relative, body):
        path = self.home / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(plistlib.dumps(body))
        return path

    def app(self, *, name="Widget", bundle_id="net.fixturevendor.Orion",
            relative="Applications/Launcher.app", **metadata):
        path = self.home / relative
        self.plist(path.relative_to(self.home) / "Contents/Info.plist", {
            "CFBundleIdentifier": bundle_id, "CFBundleName": name,
            "CFBundleExecutable": "FixtureExecutable", "CFBundleShortVersionString": "1.0"})
        return dict(path=str(path), name=name, bundle_id=bundle_id, **metadata)

    def file(self, relative, content="isolated fixture"):
        path = self.home / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
        return str(path)

    def directory(self, relative):
        path = self.home / relative
        path.mkdir(parents=True, exist_ok=True)
        (path / "fixture-data").write_text("isolated fixture")
        return str(path)

    def assert_contract(self, app, *, sensitivity="strict", locations=None,
                        excluded=(), search_text_content=False):
        locations = locations if locations is not None else [self.library]
        fixture = {"apps": [str(path) for path in locations], "reverse": []}
        original = discover(app, cache_dir=self.cache, home=self.home,
                            sensitivity=sensitivity, search_text_content=search_text_content,
                            test_locations=fixture)
        cleaner = ApplicationCleaner(
            self.home, self.home / "MacPulseData", app_roots=[self.applications],
            system_library=self.system_library, engine_cache=self.cache,
            discovery_locations=fixture, excluded=excluded)
        inventory = cleaner.inventory()
        installed = next(item for item in inventory["apps"] if item["path"] == app["path"])
        # Synthetic apps have no signatures. Supply only fixture metadata that
        # production obtains from the original signed-app metadata reader.
        for key in ("team_id", "steam", "web_app", "wrapped"):
            if key in app:
                installed[key] = app[key]
        with mock.patch.object(cleaner, "inventory", return_value=inventory), \
                mock.patch.object(cleaner, "_entitlements", return_value=app.get("entitlements", [])):
            result = cleaner.scan(app["path"], sensitivity=sensitivity,
                                  search_text_content=search_text_content)
        paths = original["paths"]
        self.assertFalse(original["spotlight_enabled"], "fixtures must never query real Spotlight")
        self.assertEqual(original["revision"], REVISION)
        self.assertEqual(result["engine"]["revision"], REVISION)
        self.assertEqual(result["engine"]["sensitivity"], sensitivity)
        self.assertEqual(set(result["engine_paths"]), set(paths), "bridge must preserve upstream candidates")
        self.assertEqual({item["path"] for item in result["items"]}, set(paths),
                         "metadata, protection and snapshots must not add or drop candidate paths")
        self.assertEqual(len(result["items"]), len(paths), "each upstream path has exactly one visible row")
        self.assertEqual(len(paths), len(set(paths)), "original output must remain deduplicated")
        self.assertTrue(all(Path(path).is_relative_to(self.home) for path in paths))
        return result

    def test_all_sensitivities_preserve_original_identifiers_and_skip_table(self):
        app = self.app(team_id="TEAM99999", entitlements=["group.net.fixture.Shared"])
        exact = self.file("Library/Caches/Widget.log")
        full_bundle_substring = self.file("Library/Caches/prefix-net.fixturevendor.Orion-backup.plist")
        last_two = self.file("Library/Caches/backup-fixturevendor.Orion-state.plist")
        partial_name = self.file("Library/Caches/WidgetHelper.log")
        company = self.file("Library/Caches/fixturevendor-license.json")
        team = self.file("Library/Caches/TEAM99999-state.json")
        entitlement = self.file("Library/Caches/group.net.fixture.Shared.plist")
        entitlement_partial = self.file("Library/Caches/prefix-group.net.fixture.Shared-backup.plist")
        skipped = self.file("Library/Caches/reminders-net.fixturevendor.Orion.plist")
        for sensitivity in ("strict", "enhanced", "deep"):
            with self.subTest(sensitivity=sensitivity):
                result = self.assert_contract(app, sensitivity=sensitivity)
                paths = set(result["engine_paths"])
                self.assertTrue({app["path"], exact, full_bundle_substring, entitlement} <= paths)
                self.assertNotIn(skipped, paths)
                self.assertEqual(last_two in paths, sensitivity != "strict")
                self.assertEqual(partial_name in paths, sensitivity != "strict")
                self.assertEqual(entitlement_partial in paths, sensitivity != "strict")
                self.assertEqual(company in paths, sensitivity == "deep")
                self.assertEqual(team in paths, sensitivity == "deep")

    def test_original_forced_directories_and_vscode_insiders_exclusion(self):
        cases = [
            ("Visual Studio Code", "com.microsoft.VSCode", ["Application Support/Code"],
             "vscode-extra.plist", "vscodeinsiders.plist"),
            ("Arc", "company.thebrowser.Browser", ["Application Support/Arc", "Caches/Arc"],
             "firestore-state.plist", None),
            ("IntelliJ IDEA", "com.jetbrains.intellij", ["Application Support/JetBrains", "Caches/JetBrains", "Logs/JetBrains"],
             "jcef-state.plist", None),
        ]
        for index, (name, bundle_id, forced, include, exclude) in enumerate(cases):
            with self.subTest(application=name):
                app = self.app(name=name, bundle_id=bundle_id, relative=f"Applications/Fixture{index}.app")
                expected = {self.directory("Library/" + relative) for relative in forced}
                search = self.home / f"Search{index}"
                expected.add(self.file(f"Search{index}/" + include))
                outsider = self.file(f"Search{index}/" + exclude) if exclude else None
                result = self.assert_contract(app, locations=[search])
                self.assertTrue(expected <= set(result["engine_paths"]))
                if outsider:
                    self.assertNotIn(outsider, result["engine_paths"])

    def test_base_helper_bundle_and_version_suffix_use_original_rules(self):
        app = self.app(name="Glider 6", bundle_id="com.objectivesee.BlockBlock.helper")
        base_id = self.file("Library/LaunchDaemons/com.objectivesee.BlockBlock.plist")
        version_stripped = self.file("Library/Caches/Glider-old.config")
        for sensitivity in ("strict", "enhanced", "deep"):
            with self.subTest(sensitivity=sensitivity):
                result = self.assert_contract(app, sensitivity=sensitivity)
                self.assertIn(base_id, result["engine_paths"])
                self.assertEqual(version_stripped in result["engine_paths"], sensitivity != "strict")
                item = next(item for item in result["items"] if item["path"] == base_id)
                self.assertTrue(item["protected"], "background-service guards only change selectability")
                self.assertFalse(item["can_select"])

    def test_library_depth_two_promotion_metadata_containers_and_protection(self):
        app = self.app()
        nested = self.file("Library/Meridian/Subfolder/Widget.config")
        promoted = str(Path(nested).parent)
        skipped = self.file("Library/Developer/Subfolder/Widget.config")
        uuid = "A1B2C3D4-1111-2222-3333-AABBCCDDEEFF"
        container = self.directory("Library/Containers/" + uuid)
        self.plist(Path(container).relative_to(self.home) / ".com.apple.containermanagerd.metadata.plist",
                   {"MCMMetadataIdentifier": app["bundle_id"]})
        owned = self.directory("Library/Caches/net.fixturevendor.Orion")
        result = self.assert_contract(app, locations=[self.library, self.library], excluded=[owned])
        paths = set(result["engine_paths"])
        self.assertTrue({promoted, container, owned} <= paths)
        self.assertNotIn(nested, paths, "depth-two vendor matches promote the parent upstream")
        self.assertNotIn(skipped, paths)
        owned_item = next(item for item in result["items"] if item["path"] == owned)
        self.assertTrue(owned_item["protected"])
        self.assertFalse(owned_item["can_select"], "MacPulse-owned files stay visible and protected")
        container_item = next(item for item in result["items"] if item["path"] == container)
        self.assertTrue(any("MCMMetadataIdentifier" in text for text in container_item["evidence"]))

    def test_steam_desktop_shortcut_game_folder_and_matching_manifest(self):
        app = self.app(name="Space Game", bundle_id="com.fixture.SpaceGame", steam=True)
        self.file("Applications/Launcher.app/Contents/MacOS/run.sh", 'open "steam://run/1289310"')
        shortcut = self.app(name="Space Game", bundle_id="com.fixture.Shortcut",
                            relative="Desktop/Space Game.app")["path"]
        common = self.directory("Library/Application Support/Steam/steamapps/common/Space Game")
        manifest = self.file("Library/Application Support/Steam/steamapps/appmanifest_1289310.acf")
        wrong_manifest = self.file("Library/Application Support/Steam/steamapps/appmanifest_999999.acf")
        result = self.assert_contract(app, locations=[self.home / "Desktop", Path(manifest).parent,
                                                    Path(common).parent])
        self.assertTrue({shortcut, common, manifest} <= set(result["engine_paths"]))
        self.assertNotIn(wrong_manifest, result["engine_paths"])


if __name__ == "__main__":
    unittest.main()
