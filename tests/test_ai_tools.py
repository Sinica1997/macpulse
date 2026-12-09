import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import macpulse
from macpulse_ai_tools import AIToolDiscovery, analyze_storage
from macpulse_cleanup import cleanup_hints, installer_hints


class AIToolDiscoveryTests(unittest.TestCase):
    def test_user_requested_discovery_refreshes_the_installed_software_inventory(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(macpulse, "HOME", temporary), \
                patch.object(macpulse, "cleanup_applications", return_value=[]) as inventory, patch.object(macpulse, "ai_call") as call:
            result = macpulse.ai_tools_manage("tools-discover", {"known_tools": []}, None)
        self.assertTrue(result["ok"])
        inventory.assert_called_once_with(refresh=True)
        call.assert_not_called()

    def test_model_inspects_actual_directories_and_discovers_an_unlisted_application(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary).resolve()
            root = home / "Library/Application Support/NewAI"
            (root / "models").mkdir(parents=True)
            (root / "models/model.gguf").write_text("private model body")
            (home / ".ssh").mkdir()
            (home / ".ssh/private-key").write_text("private key body")
            app = {"path": "/Applications/NewAI.app", "name": "NewAI", "bundle_id": "example.newai"}
            discovery = AIToolDiscovery(home, [app], [])
            calls = []

            def invoke(messages, purpose):
                calls.append(messages[:])
                self.assertEqual(purpose, "ai-tools-discovery")
                text = json.dumps(messages)
                self.assertNotIn("private model body", text)
                self.assertNotIn("private key body", text)
                if len(calls) == 1:
                    catalog = json.loads(messages[1]["content"].rsplit("\n", 1)[1])
                    self.assertFalse(any(row["path"].startswith(str(home / ".ssh")) for row in catalog["roots"]))
                    identity = next(row["root_id"] for row in catalog["roots"] if row["path"] == str(root))
                    return json.dumps({"inspect_ids": [identity], "tools": []}), {"model": "fixture"}
                observation = json.loads(messages[-1]["content"].split("\n", 1)[1])[0]
                self.assertEqual(observation["children"][0]["name"], "models")
                self.assertTrue(observation["children"][0]["root_id"])
                return json.dumps({"tools": [{"name": "NewAI", "app_id": "app-1", "root_ids": [observation["root_id"], "invented-root"], "reason": "本地 AI 推理工具"}]}), {"model": "fixture"}

            result = discovery.discover(invoke)
            self.assertEqual(len(calls), 2)
            self.assertEqual(result["tools"][0]["roots"], [str(root)])
            self.assertEqual(result["tools"][0]["app_path"], app["path"])
            self.assertEqual(result["inspected"], 1)

    def test_links_and_invented_paths_are_never_discovered(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary).resolve()
            (home / ".linked-ai").symlink_to("/Applications", target_is_directory=True)
            discovery = AIToolDiscovery(home, [{"path": "/Applications/A.app", "name": "A"}], [])
            result = discovery.discover(lambda *_: (json.dumps({"tools": [{"name": "A", "root_ids": ["root-999"], "roots": ["/System"]}]}), {}))
            self.assertEqual(result["tools"], [])
            self.assertEqual(discovery.roots, {})


class AIToolClassificationTests(unittest.TestCase):
    def items(self, count):
        return [{"id": str(i), "tool": "NewAI", "path": "/fixture/data/%d" % i,
                 "bytes": 200_000, "complete": True, "local_category": "cache", "local_cleanable": True,
                 "note": "缓存", "children": [{"name": "Cache_Data", "type": "directory"}]} for i in range(count)]

    def test_classifies_every_item_in_one_request_and_keeps_custom_labels(self):
        batches, events = [], []

        def invoke(messages, purpose):
            rows = json.loads(messages[1]["content"].split("\n", 1)[1])
            batches.append(rows)
            self.assertEqual(purpose, "ai-tools-analysis")
            return json.dumps([{"id": row["id"], "category": "cache", "label": "推理缓存", "verdict": "clean",
                                "reason": "可重新生成", "impact": "首次推理需要重新编译", "action": "退出工具后清理"} for row in rows]), {"model": "fixture"}

        result = analyze_storage({"items": self.items(83)}, invoke, events.append)
        self.assertEqual([len(batch) for batch in batches], [83])
        self.assertEqual(result["analyzed"], 83)
        self.assertEqual(len(result["assessments"]), 83)
        self.assertEqual(result["assessments"][0]["label"], "推理缓存")
        self.assertEqual(events[-1]["analyzed"], 83)

    def test_model_cannot_override_incomplete_data_or_local_retention(self):
        items = self.items(3)
        items[0]["local_cleanable"] = False
        items[1]["complete"] = False
        result = analyze_storage({"items": items}, lambda *_: (json.dumps([
            {"id": "0", "category": "cache", "verdict": "clean", "reason": "缓存"},
            {"id": "1", "category": "cache", "verdict": "clean", "reason": "缓存"},
            {"id": "2", "category": "history", "verdict": "clean", "reason": "历史记录"},
            {"id": "invented", "category": "cache", "verdict": "clean", "reason": "虚构"},
            {"id": "0", "category": "cache", "verdict": "clean", "reason": "重复"}]), {}))
        self.assertEqual([row["verdict"] for row in result["assessments"]], ["review"] * 3)

    def test_invalid_response_finishes_the_single_request_without_partial_results(self):
        count = 0

        def invoke(messages, _):
            nonlocal count
            count += 1
            if count == 1:
                return "truncated", {}
            rows = json.loads(messages[1]["content"].split("\n", 1)[1])
            return json.dumps([{"id": row["id"], "category": "models", "reason": "模型权重", "verdict": "keep"} for row in rows]), {}

        result = analyze_storage({"items": self.items(41)}, invoke)
        self.assertFalse(result["ok"])
        self.assertEqual(result["analyzed"], 0)
        self.assertEqual(count, 1)
        missing = analyze_storage({"items": self.items(2)}, lambda *_: ('[{"id":"0"}]', {}))
        self.assertFalse(missing["ok"])
        self.assertEqual(missing["analyzed"], 0)

    def test_backend_entry_point_uses_the_configured_ai_transport(self):
        with patch.object(macpulse, "ai_call", return_value=('[{"id":"0","category":"cache","reason":"可重建","verdict":"clean"}]', {"model": "fixture"}, 0, [])) as call:
            result = macpulse.ai_tools_manage("tools-analyze", {"items": self.items(1)}, None)
        self.assertTrue(result["ok"])
        self.assertEqual(call.call_args.kwargs["purpose"], "ai-tools-analysis")


class InstallerDetectionTests(unittest.TestCase):
    def test_detects_installers_disk_images_and_archives_without_claiming_their_contents(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary).resolve()
            files = ["App.DMG", "App.pkg", "App.mpkg", "Xcode.xip", "system.iso", "device.ipsw", "App.exe", "App.msi",
                     "App.msix", "App.appx", "App.msixbundle", "App.appxbundle", "App.apk", "App.apks", "App.xapk", "App.aab",
                     "App.ipa", "App.deb", "App.rpm", "App.AppImage", "App.zip", "App.7z", "App.rar", "App.tar.gz", "App.tar.xz", "App.tar.zst"]
            cur = {str(home / "Downloads" / name): (20_000, 1) for name in files}
            cur[str(home / "Downloads/source/main.py")] = (20_000, 1)
            cur[str(home / "Library/Caches/installer.pkg")] = (20_000, 1)
            cur[str(home / "Downloads/App.app/Contents/embedded.pkg")] = (20_000, 1)
            cur[str(home / "Desktop/App.app")] = (30_000, 0)
            rows = installer_hints(cur, 10_000, home)
            self.assertEqual(len(rows), len(files) + 1)
            self.assertIn("可能包含安装文件或个人资料", rows[str(home / "Downloads/App.zip")][3])
            self.assertFalse(rows[str(home / "Desktop/App.app")][6])
            self.assertTrue(rows[str(home / "Downloads/App.DMG")][6])
            disabled = installer_hints(cur, 10_000, home, rules=[{"path": str(home / "Downloads/App.DMG"), "enabled": False}])
            self.assertNotIn(str(home / "Downloads/App.DMG"), disabled)
            combined = cleanup_hints(cur, 10_000, home, [], [], [])
            self.assertTrue(any(row[4] == "安装包与归档" for row in combined))


if __name__ == "__main__":
    unittest.main()
