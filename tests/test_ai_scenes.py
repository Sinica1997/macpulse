import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import macpulse


class AISceneTests(unittest.TestCase):
    def test_legacy_prompts_remain_independent_after_storage_edit(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(macpulse, "AI_CONFIG_PATH", str(Path(directory) / "ai.json")):
            macpulse.ai_save({"prompt": {"system": "原有提示词"}, "endpoints": []})
            macpulse.ai_save_prompt({"system": "新的存储提示词", "user": "{context}"})
            scenes = macpulse.ai_public_config()["scenes"]
            self.assertEqual(scenes["storage"]["prompt"]["system"], "新的存储提示词")
            self.assertEqual(scenes["cleanup"]["prompt"]["system"], "原有提示词")
            macpulse.ai_save_scene({"scope": "cleanup_rules", "system": "单独生成规则", "user": "{context}"})
            scenes = macpulse.ai_public_config()["scenes"]
            self.assertEqual(scenes["cleanup_rules"]["prompt"]["system"], "单独生成规则")
            self.assertEqual(scenes["cleanup"]["prompt"]["system"], "原有提示词")
            macpulse.ai_save_scene({"scope": "cleanup_rules", "system": "", "user": ""})
            self.assertFalse(macpulse.ai_public_config()["scenes"]["cleanup_rules"]["prompt"]["custom_system"])

    def test_each_scene_routes_to_its_selected_model(self):
        endpoints = [{"id": "one", "model": "first", "enabled": True}, {"id": "two", "model": "second", "enabled": True}]
        config = {"strategy": "failover", "endpoints": endpoints,
                  "scenes": {"cleanup": {"endpoint_id": "two"}, "perf": {"endpoint_id": "one"}}}
        with patch.object(macpulse, "ai_load", return_value=config), patch.object(macpulse, "key_get", return_value=""), \
                patch.object(macpulse, "ai_invoke", return_value="ok") as invoke:
            macpulse.ai_call([], None, purpose="cleanup")
            self.assertEqual(invoke.call_args.args[0]["id"], "two")
            macpulse.ai_call([], None, purpose="performance")
            self.assertEqual(invoke.call_args.args[0]["id"], "one")
            endpoints[1]["enabled"] = False
            with self.assertRaisesRegex(RuntimeError, "已停用或删除"):
                macpulse.ai_call([], None, purpose="cleanup")
            self.assertEqual(invoke.call_count, 2)

    def test_single_and_batch_path_analysis_keep_scene_caches_separate(self):
        with tempfile.TemporaryDirectory() as directory:
            path = str(Path(directory) / "cache")
            Path(path).mkdir()
            con = macpulse.sqlite3.connect(":memory:")
            con.executescript(macpulse.SCHEMA)
            reply = {"what": "缓存", "verdict": "safe", "confidence": "high"}
            ep = {"model": "fixture"}
            with patch.object(macpulse, "ai_load", return_value={"endpoints": []}), patch.object(macpulse, "ai_context", return_value=("元数据", {})), \
                    patch.object(macpulse, "ai_shared", return_value={}), \
                    patch.object(macpulse, "ai_call", return_value=(json.dumps(reply), ep, 0, [])) as call:
                macpulse.ai_explain(path, False, con)
                macpulse.ai_explain(path, False, con, "cleanup")
                self.assertEqual(call.call_count, 2)
                self.assertEqual(call.call_args.kwargs["purpose"], "cleanup")
                cached = macpulse.ai_explain_batch({"scope": "cleanup", "paths": [path]}, con)
                self.assertIn(path, cached["results"])
                self.assertEqual(call.call_count, 2)
                self.assertEqual(len(macpulse.ai_summary(con)["cache"]), 1)
            con.close()

    def test_application_growth_uses_its_own_prompt_and_keeps_unknown_data(self):
        snapshot = {"period": {"seconds": None}, "candidates": [
            {"id": 1, "path": "/Applications/Editor.app", "growth_mb": None, "partial": True,
             "parts": [{"path": "~/Library/Caches/Editor", "growth_mb": None}]}]}
        config = {"scenes": {"app_growth": {"system": "应用增长专属提示词", "user": "{context}"},
                             "growth": {"system": "排行专属提示词"}}}
        reply = {"summary": "缺少可比数据。", "leaders": [{"id": 1, "summary": "先建立可比扫描。"}, {"id": 2, "summary": "无效项目"}]}
        with patch.object(macpulse, "ai_load", return_value=config), \
                patch.object(macpulse, "ai_call", return_value=(json.dumps(reply), {"model": "fixture"}, 0, [])) as call:
            result = macpulse.ai_app_growth_analyze({"snapshot": snapshot}, None)
            messages = call.call_args.args[0]
            self.assertEqual(messages[0]["content"], "应用增长专属提示词")
            self.assertEqual(call.call_args.kwargs["purpose"], "app_growth")
            payload = json.loads(messages[1]["content"].split("\n\n")[0])
            self.assertIsNone(payload["candidates"][0]["growth_mb"])
            self.assertEqual([row["id"] for row in result["result"]["leaders"]], [1])
            snapshot["candidates"].append({"id": 2, "path": "/Applications/Other.app"})
            combined = macpulse.ai_app_growth_analyze({"snapshot": snapshot}, None)
            self.assertEqual([row["id"] for row in combined["result"]["leaders"]], [1, 2])
            self.assertEqual(call.call_count, 2)
            snapshot["candidates"].append({"id": 2, "path": "/Applications/Duplicate.app"})
            with self.assertRaisesRegex(RuntimeError, "重复标识"):
                macpulse.ai_app_growth_analyze({"snapshot": snapshot}, None)


if __name__ == "__main__":
    unittest.main()
