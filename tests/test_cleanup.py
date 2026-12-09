"""Cache discovery, app attribution and rule upgrades use isolated fixtures."""
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import macpulse
from macpulse_cleanup import CleanupApplicationIndex, cleanup_application_category, cleanup_hints, ordinary_hints


class CleanupDetectionTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.home = Path(self.temporary.name).resolve()
        self.app = {"path": "/Applications/Chat.app", "name": "聊天", "bundle_id": "com.example.chat"}
        self.cache = str(self.home / "Library/Caches/com.example.chat")
        self.sandbox = str(self.home / "Library/Containers/com.example.chat/Data/Library/Caches")

    def test_detects_small_app_sandbox_system_caches_and_logs(self):
        caches = str(self.home / "Library/Caches")
        logs = str(self.home / "Library/Logs/com.example.chat")
        cur = {caches: (100_000, 0), self.cache: (12_000, 0), self.cache + "/files": (11_000, 0),
               self.sandbox: (15_000, 0), self.sandbox + "/files": (14_000, 0), logs: (13_000, 0),
               "/Library/Caches/com.example.daemon": (16_000, 0),
               "/Library/Logs/service.log": (17_000, 1), "/private/var/log/system.log": (18_000, 1),
               "/private/var/log/data.db": (20_000, 1), caches + "/small": (9_000, 0)}
        rows = cleanup_hints(cur, 10_000, self.home, [], [[caches, 100_000, "应用缓存", "", "系统与个人"]], [self.app])
        found = {row[0]: row for row in rows}
        self.assertEqual(set(found), {self.cache, self.sandbox, logs, "/Library/Caches/com.example.daemon",
                                     "/Library/Logs/service.log", "/private/var/log/system.log"})
        self.assertEqual(found[self.cache][5]["name"], "聊天")
        self.assertEqual(found[self.sandbox][5]["path"], self.app["path"])
        self.assertTrue(found["/Library/Logs/service.log"][6])

    def test_respects_disabled_rules_own_paths_spotify_and_symlinks(self):
        caches = self.home / "Library/Caches"
        caches.mkdir(parents=True)
        destination = self.home / "personal-data"
        destination.mkdir()
        (caches / "linked").symlink_to(destination, target_is_directory=True)
        paths = [self.cache, str(caches / "MacPulse"), str(caches / "com.spotify.client"), str(caches / "linked")]
        cur = {path: (20_000, 0) for path in paths}
        rules = [{"path": self.cache, "name": "聊天缓存", "enabled": False}]
        rows, _ = ordinary_hints(cur, 10_000, self.home, rules, excluded=[str(caches / "MacPulse")])
        self.assertEqual(rows, {})

    def test_specific_legacy_rules_get_app_labels_and_keep_their_description(self):
        path = self.sandbox + "/WebCache"
        cur = {self.sandbox: (30_000, 0), path: (20_000, 0)}
        matched = [[path, 20_000, "旧版 AI 网页缓存", "退出聊天后清理", "应用"]]
        rows = cleanup_hints(cur, 10_000, self.home, [{"path": path, "name": "旧版 AI 网页缓存"}], matched, [self.app])
        row = next(row for row in rows if row[0] == path)
        self.assertEqual(row[2:4], ["旧版 AI 网页缓存", "退出聊天后清理"])
        self.assertEqual(row[5]["bundle_id"], self.app["bundle_id"])

    def test_handles_invalid_saved_patterns_and_ambiguous_app_names(self):
        apps = [dict(self.app, name="Editor"), {"path": "/Applications/Other.app", "name": "Editor", "bundle_id": "org.other.editor"}]
        path = str(self.home / "Library/Caches/Editor")
        rows = cleanup_hints({path: (20_000, 0)}, 10_000, self.home,
                             [{"path": "*/[z-a]", "name": "bad"}, {"path": "*/[z-a]", "name": "disabled bad", "enabled": False}], [], apps)
        self.assertEqual(rows[0][5], {})

    def test_vendor_paths_helper_names_and_saved_ai_ownership(self):
        apps = [{"path": "/Applications/Microsoft Edge.app", "name": "Microsoft Edge", "bundle_id": "com.microsoft.edgemac"},
                {"path": "/Applications/Lark.app", "name": "飞书", "bundle_id": "com.electron.lark"}, self.app]
        index = CleanupApplicationIndex(apps, self.home)
        support = str(self.home / "Library/Application Support")
        self.assertEqual(index.resolve(support + "/Microsoft/EdgeUpdater/crx_cache")["name"], "Microsoft Edge")
        self.assertEqual(index.resolve(support + "/LarkShell/sdk_storage/log")["name"], "飞书")
        self.assertEqual(index.resolve(self.cache + ".ShipIt/files")["bundle_id"], "com.example.chat")
        self.assertEqual(index.resolve(support + "/Unknown/Cache", {"app_bundle_id": "com.example.chat"})["path"], self.app["path"])
        self.assertIsNone(index.resolve(support + "/Unknown/Cache", {"app_bundle_id": "invented.id"}))
        group = str(self.home / "Library/Group Containers/ABCDEFGHIJ.com.example.chat/Library/Caches")
        self.assertEqual(index.resolve(group)["path"], self.app["path"])

    def test_splits_vendor_cache_by_application(self):
        parent = str(self.home / "Library/Caches/Google")
        app = {"path": "/Applications/Google Chrome.app", "name": "Google Chrome", "bundle_id": "com.google.Chrome"}
        cur = {parent: (40_000, 0), parent + "/Chrome": (30_000, 0), parent + "/Other": (10_000, 0)}
        rows = cleanup_hints(cur, 10_000, self.home, [], [], [app])
        self.assertEqual({row[0] for row in rows}, {parent + "/Chrome", parent + "/Other"})
        self.assertEqual(rows[0][5]["name"], "Google Chrome")

    def test_electron_detection_stays_in_cache_layouts_and_honors_disabled_children(self):
        support = str(self.home / "Library/Application Support/Chat")
        paths = [support + "/Cache", support + "/Default/GPUCache", support + "/Service Worker/CacheStorage",
                 support + "/User/Cache", support + "/IndexedDB", self.cache]
        cur = {path: (20_000, 0) for path in paths}
        rules = [{"path": self.cache + "/protected", "name": "保留", "enabled": False}]
        rows, _ = ordinary_hints(cur, 10_000, self.home, rules)
        self.assertEqual(set(rows), set(paths[:3]))

    def test_code_caches_old_extensions_and_installers_keep_one_developer_owner(self):
        app = {"path": "/Applications/Visual Studio Code.app", "name": "Visual Studio Code", "bundle_id": "com.microsoft.VSCode"}
        root = self.home / ".vscode/extensions"
        root.mkdir(parents=True)
        names = ["openai.chatgpt-1.0.0-darwin-arm64", "openai.chatgpt-2.0.0-darwin-arm64",
                 "openai.chatgpt-1.0.0-linux-x64", "example.other-1.0.0", "example.other-2.0.0"]
        for name in names:
            (root / name).mkdir()
        # An explicitly registered older version is still in use and must stay out.
        (root / "extensions.json").write_text(json.dumps([{"relativeLocation": "example.other-1.0.0"}]))
        cache = str(self.home / "Library/Application Support/Code/Cache")
        packages = str(self.home / "Library/Application Support/Code/CachedExtensionVSIXs")
        cur = {str(root / name): (20_000, 0) for name in names}
        cur.update({cache: (30_000, 0), packages: (40_000, 0)})
        rows = cleanup_hints(cur, 10_000, self.home, [], [], [app])
        self.assertEqual({row[0] for row in rows}, {str(root / names[0]), cache, packages})
        self.assertTrue(all(row[4] == "开发工具" and row[5]["bundle_id"] == app["bundle_id"] for row in rows))
        self.assertEqual(cleanup_application_category(app), "开发工具")
        self.assertEqual(cleanup_application_category(self.app), "应用")

    def test_old_extensions_respect_newer_unmeasured_versions_disabled_rules_and_links(self):
        root = self.home / ".vscode/extensions"
        root.mkdir(parents=True)
        old = root / "example.extension-1.0.0"
        old.mkdir()
        (root / "example.extension-2.0.0").mkdir()
        linked = root / "example.extension-3.0.0"
        linked.symlink_to(old, target_is_directory=True)
        current = {str(old): (20_000, 0), str(linked): (30_000, 0)}
        rows = cleanup_hints(current, 10_000, self.home, [], [], [])
        self.assertEqual([row[0] for row in rows], [str(old)])
        self.assertEqual(rows[0][5]["name"], "Code")
        disabled = [{"path": str(old), "enabled": False}]
        self.assertEqual(cleanup_hints(current, 10_000, self.home, disabled, [], []), [])


class CleanupRuleTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name)
        self.hints = self.directory / "hints.json"
        self.patches = [patch.object(macpulse, "HINTS_PATH", str(self.hints)),
                        patch.object(macpulse, "APP_DIR", str(self.directory))]
        for item in self.patches:
            item.start()
            self.addCleanup(item.stop)

    def test_upgrades_system_rules_once_and_preserves_ownership_on_save(self):
        rule = {"path": "~/Library/Caches/example", "name": "缓存", "note": "", "category": "应用", "source": "ai",
                "app_name": "Example", "app_bundle_id": "com.example.app", "enabled": False}
        self.hints.write_text(json.dumps({"version": 2, "rules": [rule]}))
        rules, custom = macpulse.load_hint_rules()
        self.assertTrue(custom)
        self.assertEqual(rules[0], rule)
        self.assertEqual(len([r for r in rules if r["category"] == "系统缓存与日志"]), 3)
        macpulse.save_hint_rules({"rules": rules})
        saved, _ = macpulse.load_hint_rules()
        self.assertEqual(saved, rules)
        # A user may remove the new defaults after upgrading.
        macpulse.save_hint_rules({"rules": [rule]})
        self.assertEqual(macpulse.load_hint_rules()[0], [rule])

    def test_lower_default_is_migrated_once_and_custom_values_are_kept(self):
        config = self.directory / "config.json"
        with patch.object(macpulse, "CONFIG_PATH", str(config)):
            config.write_text(json.dumps({"cleanup_min_mb": 100}))
            self.assertEqual(macpulse.load_config()["cleanup_min_mb"], 10)
            cfg = macpulse.load_config()
            cfg["cleanup_min_mb"] = 100
            macpulse.save_config(cfg)
            self.assertEqual(macpulse.load_config()["cleanup_min_mb"], 100)
            config.write_text(json.dumps({"cleanup_min_mb": 25}))
            self.assertEqual(macpulse.load_config()["cleanup_min_mb"], 25)

    def test_scan_retains_small_logs_and_invalidates_sparse_incremental_baseline(self):
        cfg = dict(macpulse.DEFAULT_CONFIG, min_dir_mb=50, min_file_mb=100, cleanup_min_mb=10)
        self.assertEqual(macpulse.scan_thresholds(cfg), (macpulse.mb2kb(10), macpulse.mb2kb(10)))
        with patch.object(macpulse, "resolve_roots", return_value=["/fixture"]):
            self.assertNotEqual(macpulse.scan_signature(cfg), macpulse.scan_signature(dict(cfg, cleanup_min_mb=25)))

    def test_report_entry_point_emits_app_metadata_for_automatic_and_existing_rules(self):
        home = str(self.directory.resolve())
        cache = home + "/Library/Caches/com.example.chat"
        path = cache + "/WebCache"
        app = {"path": "/Applications/Chat.app", "name": "聊天", "bundle_id": "com.example.chat"}
        rules = [{"path": path, "name": "网页缓存", "note": "退出后清理", "category": "应用"}]
        with patch.object(macpulse, "HOME", home), patch.object(macpulse, "cleanup_applications", return_value=[app]), \
                patch.object(macpulse, "load_hint_rules", return_value=(rules, True)), \
                patch.object(macpulse, "own_directories", return_value=()):
            rows = macpulse.detected_cleanup_hints({cache: (30_000, 0), path: (20_000, 0)}, dict(macpulse.DEFAULT_CONFIG))
        self.assertEqual(len(rows), 2)
        self.assertTrue(all(row[5]["path"] == app["path"] for row in rows))
        json.dumps(rows)

    def test_ai_uses_confirmed_app_ids_discards_parent_child_duplicates_and_saves_metadata(self):
        app = {"path": "/Applications/Chat.app", "name": "聊天", "bundle_id": "com.example.chat"}
        parent = os.path.expanduser("~/Library/Caches/com.example.chat")
        candidates = [{"path": parent, "kb": 30_000, "delta": 10_000},
                      {"path": parent + "/WebCache", "kb": 20_000, "delta": 5_000},
                      {"path": os.path.expanduser("~/Library/Application Support/Unknown/Cache"), "kb": 15_000, "delta": None}]
        reply = [{"id": "1", "name": "缓存", "app_id": "invented-app"},
                 {"id": "2", "name": "网页缓存"}, {"id": "3", "name": "渲染缓存", "app_id": "app-1"}]
        with patch.object(macpulse, "load_config", return_value=dict(macpulse.DEFAULT_CONFIG)), \
                patch.object(macpulse, "ai_rule_candidates", return_value=candidates), \
                patch.object(macpulse, "cleanup_applications", return_value=[app]), \
                patch.object(macpulse, "ai_call", return_value=(json.dumps(reply), {"model": "fixture"}, 0, [])) as call:
            result = macpulse.ai_suggest_rules(None)
        self.assertEqual(len(result["suggestions"]), 2)
        for item in result["suggestions"]:
            self.assertEqual(item["app_bundle_id"], app["bundle_id"])
            self.assertEqual(item["app_path"], app["path"])
        self.assertIn("真实应用清单", call.call_args.args[0][1]["content"])
        macpulse.add_hint_rules(result["suggestions"])
        saved, _ = macpulse.load_hint_rules()
        self.assertEqual(len([r for r in saved if r.get("app_bundle_id") == app["bundle_id"]]), 2)


if __name__ == "__main__":
    unittest.main()
