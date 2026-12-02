import json
import unittest
from unittest.mock import patch

import macpulse


class AIAnalysisTests(unittest.TestCase):
    def test_memory_checks_apply_to_custom_prompts_and_trends_respect_privacy(self):
        snapshot = {"top_apps": [{"name": "Editor", "last_5_minutes": {"memory_first_gb": 1, "memory_latest_gb": 2}}],
                    "last_5_minutes": {"cpu_percent": {"avg": 10}}}
        with patch.object(macpulse, "ai_load", return_value={"perf": {"system": "自定义要求"}}):
            messages = macpulse.perf_messages(snapshot, send={"trend": False})
        self.assertIn("自定义要求", messages[0]["content"])
        self.assertIn(macpulse.PERF_AI_MEMORY_GUIDANCE, messages[0]["content"])
        self.assertNotIn("memory_first_gb", messages[1]["content"])
        self.assertIn("last_5_minutes", snapshot["top_apps"][0])

    def test_application_analysis_sends_only_selected_application_and_enabled_fields(self):
        snapshot = {"application": {"name": "Editor", "memory_gb": 2}, "processes": [{"name": "Editor Helper"}],
                    "last_5_minutes": {"memory_gb": {"first": 1, "latest": 2}}, "top_apps": [{"name": "Other App"}]}
        reply = {"headline": "Editor 内存持续增长", "summary": "短时观察，疑似泄漏需继续验证。",
                 "resources": [{"resource": "内存", "evidence": "从 1 GB 增至 2 GB"}],
                 "actions": [{"title": "继续观察", "priority": "invalid"}]}
        with patch.object(macpulse, "ai_load", return_value={"perf": {"send": {"trend": False}}}), \
                patch.object(macpulse, "ai_call", return_value=(json.dumps(reply), {"model": "fixture"}, 0.1, [])) as call:
            response = macpulse.ai_app_perf_analyze({"snapshot": snapshot}, None)
        messages = call.call_args.args[0]
        self.assertIn("Editor Helper", messages[1]["content"])
        self.assertNotIn("Other App", messages[1]["content"])
        self.assertNotIn("last_5_minutes", messages[1]["content"])
        self.assertIn(macpulse.PERF_AI_MEMORY_GUIDANCE, messages[0]["content"])
        self.assertEqual(response["result"]["actions"][0]["priority"], "medium")

    def test_disabled_process_sharing_blocks_application_request(self):
        with patch.object(macpulse, "ai_load", return_value={"perf": {"send": {"processes": False}}}), \
                patch.object(macpulse, "ai_call") as call:
            with self.assertRaisesRegex(RuntimeError, "程序与进程"):
                macpulse.ai_app_perf_analyze({"snapshot": {"application": {"name": "Editor"}}}, None)
        call.assert_not_called()

    def test_growth_summary_preserves_range_and_rejects_invented_file_ids(self):
        snapshot = {"period": {"from": "2026-11-25", "to": "2026-12-02", "seconds": 604800},
                    "coverage": {"growing_sources": 125, "source_growth_kb": 9000000},
                    "candidates": [{"id": 1, "path": "~/Library/Logs/example.log", "growth_kb": 300000}]}
        reply = {"headline": "日志增长最快", "summary": "7 天累计增长，建议检查日志轮转。",
                 "leaders": [{"id": 1, "what": "日志", "why": "可能未轮转", "action": "检查轮转设置"},
                             {"id": 999, "what": "模型新增路径"}, {"id": 1, "what": "重复项目"},
                             {"id": True, "what": "错误ID类型"}]}
        with patch.object(macpulse, "ai_call", return_value=(json.dumps(reply), {"model": "fixture"}, 0.1, [])) as call:
            response = macpulse.ai_growth_analyze({"snapshot": snapshot}, None)
        body = call.call_args.args[0][1]["content"]
        self.assertIn("604800", body)
        self.assertIn('"growing_sources": 125', body)
        self.assertEqual([row["id"] for row in response["result"]["leaders"]], [1])

    def test_malformed_results_are_recoverable_errors(self):
        for analyze, snapshot in ((macpulse.ai_app_perf_analyze, {"application": {"name": "Editor"}}),
                                  (macpulse.ai_growth_analyze, {"period": {}, "candidates": []})):
            with self.subTest(analyze=analyze.__name__), patch.object(macpulse, "ai_load", return_value={}), \
                    patch.object(macpulse, "ai_call", return_value=("unparseable", {"model": "fixture"}, 0, [])):
                with self.assertRaisesRegex(RuntimeError, "格式无法解析"):
                    analyze({"snapshot": snapshot}, None)


if __name__ == "__main__":
    unittest.main()
