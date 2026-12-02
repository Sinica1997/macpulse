"""Fixture-only discovery and cleanup guard tests; never touch installed apps."""
import json
import os
from pathlib import Path
import plistlib
import tempfile
import time
import unittest

from macpulse_app_growth import ApplicationGrowth
from macpulse_apps import ApplicationCleaner
from macpulse_discovery import ENGINE, REVISION, discover


class DiscoveryTests(unittest.TestCase):
    def setUp(self):
        # A real path also makes ancestor-link assertions meaningful on macOS,
        # where /tmp and /var may themselves be symlinks.
        self.temporary = tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent)
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.home = self.root / "home"
        self.home.mkdir()
        self.system_library = self.root / "SystemLibrary"
        self.system_library.mkdir()
        self.app = self.application("Alpha.app", "org.example.alpha", "Alpha")

    def application(self, filename, identifier, name):
        path = self.home / "Applications" / filename
        (path / "Contents").mkdir(parents=True)
        with (path / "Contents/Info.plist").open("wb") as stream:
            plistlib.dump({"CFBundleIdentifier": identifier, "CFBundleName": name}, stream)
        return {"path": str(path), "name": name, "bundle_id": identifier}

    def directory(self, relative):
        path = self.home / relative
        path.mkdir(parents=True, exist_ok=True)
        return path

    def discover(self, **options):
        return discover(self.app, home=self.home, system_library=self.system_library, **options)

    def cleaner(self):
        cleaner = ApplicationCleaner(self.home, self.root / "data")
        cleaner.app_roots = [self.home / "Applications"]
        cleaner.system_library = self.system_library
        return cleaner

    def test_strict_only_claims_exact_bundle_identifier_in_known_locations(self):
        expected = self.directory("Library/Caches/org.example.alpha")
        self.directory("Library/Caches/org.example.alpha.beta")
        self.directory("Library/Caches/Alpha")
        self.directory("Documents/org.example.alpha")
        self.directory("Library/Group Containers/org.example.alpha")
        self.directory("Library/LaunchAgents/org.example.alpha")
        result = self.discover()
        self.assertEqual(set(result["paths"]), {self.app["path"], str(expected)})
        self.assertEqual(result["engine"], ENGINE)
        self.assertFalse(result["spotlight_enabled"])

    def test_enhanced_name_matches_remain_exact_and_require_review(self):
        named = self.directory("Library/Application Support/Alpha")
        self.directory("Library/Application Support/Alpha Beta")
        self.directory("Library/Application Support/Alph")
        result = self.discover(sensitivity="enhanced")
        self.assertIn(str(named), result["paths"])
        self.assertEqual(len(result["paths"]), 2)
        self.assertEqual(result["matches"][str(named)]["confidence"], "low")
        scan = self.cleaner().scan(self.app["path"], sensitivity="enhanced")
        item = next(item for item in scan["items"] if item["path"] == str(named))
        self.assertFalse(item["default_selected"])

    def test_deep_adds_only_exact_config_directories(self):
        config = self.directory(".config/Alpha")
        self.directory(".config/Alpha2")
        self.assertNotIn(str(config), self.discover(sensitivity="enhanced")["paths"])
        self.assertIn(str(config), self.discover(sensitivity="deep")["paths"])

    def test_symlinked_candidate_and_parent_are_not_followed(self):
        outside = self.directory("Documents/real-data")
        cache = self.directory("Library/Caches")
        (cache / "org.example.alpha").symlink_to(outside, target_is_directory=True)
        logs = self.home / "Library/Logs"
        logs.symlink_to(outside, target_is_directory=True)
        (outside / "org.example.alpha").mkdir()
        self.assertEqual(self.discover()["paths"], [self.app["path"]])

    def test_symlinked_application_and_metadata_are_rejected(self):
        alias = self.home / "Applications/Alias.app"
        alias.symlink_to(self.app["path"], target_is_directory=True)
        with self.assertRaises(ValueError):
            discover({"path": str(alias)}, home=self.home, system_library=self.system_library)
        plist = Path(self.app["path"]) / "Contents/Info.plist"
        original = plist.with_name("Original.plist")
        plist.rename(original)
        plist.symlink_to(original)
        with self.assertRaises(ValueError):
            self.discover()

    def test_non_regular_metadata_does_not_block_or_get_read(self):
        if not hasattr(os, "mkfifo"):
            self.skipTest("FIFO unavailable")
        plist = Path(self.app["path"]) / "Contents/Info.plist"
        plist.unlink()
        os.mkfifo(plist)
        with self.assertRaises(ValueError):
            self.discover()

    def test_untrusted_identifier_cannot_escape_application_locations(self):
        plist = Path(self.app["path"]) / "Contents/Info.plist"
        with plist.open("wb") as stream:
            plistlib.dump({"CFBundleIdentifier": "../../Documents", "CFBundleName": "Alpha"}, stream)
        self.directory("Library/Caches/Alpha")
        result = self.discover(sensitivity="deep")
        self.assertEqual(result["paths"], [self.app["path"]])
        self.assertTrue(result["warnings"])

    def test_old_content_search_preference_is_ignored(self):
        result = self.discover(sensitivity="deep", search_text_content=True)
        self.assertFalse(result["search_text_content"])
        self.assertTrue(any("停用" in message for message in result["warnings"]))

    def test_excluded_paths_and_their_parents_are_not_claimed(self):
        cache = self.directory("Library/Caches/org.example.alpha")
        result = self.discover(excluded_paths=[cache / "MacPulse-data"])
        self.assertNotIn(str(cache), result["paths"])

    def test_identical_application_names_keep_name_data_shared(self):
        shared = self.directory("Library/Application Support/Alpha")
        self.application("Other.app", "org.example.other", "Alpha")
        scan = self.cleaner().scan(self.app["path"], sensitivity="enhanced")
        item = next(item for item in scan["items"] if item["path"] == str(shared))
        self.assertTrue(item["shared"])
        self.assertFalse(item["can_select"])

    def test_cached_old_engine_plan_cannot_be_used_for_cleanup(self):
        cleaner = self.cleaner()
        scan = cleaner.scan(self.app["path"])
        stored = cleaner.sessions / (scan["scan_id"] + ".json")
        body = json.loads(stored.read_text())
        body["engine"] = {"identifier": "pearcleaner-swift", "revision": "legacy"}
        stored.write_text(json.dumps(body))
        with self.assertRaisesRegex(ValueError, "重新扫描"):
            cleaner.load(scan["scan_id"])

    def test_cleanup_revalidation_detects_changed_directory_contents(self):
        cache = self.directory("Library/Caches/org.example.alpha")
        file = cache / "cache.bin"
        file.write_bytes(b"one")
        cleaner = self.cleaner()
        scan = cleaner.scan(self.app["path"])
        item = next(item for item in scan["items"] if item["path"] == str(cache))
        self.assertTrue(item["can_select"])
        file.write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "变化"):
            cleaner.validate(scan["scan_id"], [item["id"]])

    def test_cleanup_revalidation_rechecks_new_applications_with_same_name(self):
        cache = self.directory("Library/Caches/Alpha")
        cleaner = self.cleaner()
        scan = cleaner.scan(self.app["path"], sensitivity="enhanced")
        item = next(item for item in scan["items"] if item["path"] == str(cache))
        self.assertTrue(item["can_select"])
        self.application("Other.app", "org.example.other", "Alpha")
        with self.assertRaisesRegex(ValueError, "同名应用"):
            cleaner.validate(scan["scan_id"], [item["id"]])

    def test_growth_does_not_reuse_legacy_cleaner_associations(self):
        data = self.root / "data"
        scans = data / "app-cleaner"
        scans.mkdir(parents=True)
        candidate = str(self.home / "Library/Application Support/Unexpected")
        body = {"created": time.time(), "app": self.app,
                "engine": {"identifier": "pearcleaner-swift", "revision": "legacy"},
                "items": [{"path": candidate, "confidence": "high", "identity": {"ino": 1}}]}
        (scans / "old.json").write_text(json.dumps(body))
        growth = ApplicationGrowth(self.home, data, self.root / "history.db", lambda: {})
        exclusive, _ = growth.associations([self.app], [])
        self.assertNotIn(candidate, {item["path"] for item in exclusive[self.app["path"]]})
        body["engine"] = {"identifier": ENGINE, "revision": REVISION}
        (scans / "old.json").write_text(json.dumps(body))
        exclusive, _ = growth.associations([self.app], [])
        self.assertIn(candidate, {item["path"] for item in exclusive[self.app["path"]]})


if __name__ == "__main__":
    unittest.main()
