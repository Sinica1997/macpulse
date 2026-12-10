import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import macpulse


class AIAnalysisTests(unittest.TestCase):
    def test_selected_period_and_historical_apps_reach_all_analysis_paths(self):
        period = {"seconds": 10800, "from": "2026-12-09 09:00", "to": "2026-12-09 12:00"}
        history = [{"name": "Exited Compiler", "cpu_percent": {"avg": 60, "peak": 95}}]
        reply = {"summary": "编译期间负载较高。", "anomalies": [
            {"title": "CPU 高负载", "time": "10:00–10:10", "evidence": "CPU 峰值 95%，可能与编译任务有关。",
             "confidence": "medium", "verification": "编译完成后观察 CPU 是否回落。"}]}
        for analyze, scope in ((macpulse.ai_perf_analyze, {"now": {}}),
                               (macpulse.ai_app_perf_analyze, {"scope": "hot_processes"}),
                               (macpulse.ai_app_perf_analyze, {"application": {"name": "Exited Compiler"}})):
            snapshot = dict(scope, period=period, historical_apps=history,
                            events=[{"kind": "application_cpu", "time": "10:00", "value": 95}])
            with self.subTest(scope=scope), patch.object(macpulse, "ai_load", return_value={}), \
                    patch.object(macpulse, "ai_call", return_value=(json.dumps(reply), {"model": "fixture"}, 0, [])) as call:
                result = analyze({"snapshot": snapshot}, None)["result"]
            messages = call.call_args.args[0]
            self.assertIn('"seconds": 10800', messages[1]["content"])
            self.assertIn("Exited Compiler", messages[1]["content"])
            self.assertIn("application_cpu", messages[1]["content"])
            self.assertIn(macpulse.PERF_AI_HISTORY_GUIDANCE, messages[0]["content"])
            self.assertEqual(result["anomalies"], reply["anomalies"])

    def test_history_privacy_filters_metrics_apps_events_and_preview(self):
        snapshot = {"period": {"seconds": 3600}, "now": {"cpu": {"total_percent": 10}},
                    "history": {"cpu_percent": {"avg": 20}, "gpu_percent": {"avg": 90},
                                "hottest_c": {"peak": 95}, "system_power_watts": {"avg": 50}},
                    "historical_apps": [{"name": "Exited App"}], "historical_app_count": 1,
                    "events": [{"kind": "application_cpu", "application": "Exited App"},
                               {"kind": "temperature", "value": 95}, {"kind": "cpu", "value": 90}]}
        filtered = macpulse.perf_filter(snapshot, {"processes": False, "hardware": False})
        self.assertNotIn("historical_apps", filtered)
        self.assertNotIn("historical_app_count", filtered)
        self.assertEqual(filtered["history"], {"cpu_percent": {"avg": 20}})
        self.assertEqual(filtered["events"], [{"kind": "cpu", "value": 90}])
        with patch.object(macpulse, "ai_load", return_value={}):
            preview = macpulse.ai_perf_preview({"snapshot": snapshot, "send": {"trend": False}})
        self.assertNotIn("Exited App", preview["user"])
        self.assertNotIn('"history":', preview["user"])
        self.assertNotIn('"events":', preview["user"])
        self.assertIn('"history_enabled": false', preview["user"])
        self.assertIn('"seconds": 3600', preview["user"])
        self.assertEqual(snapshot["history"]["gpu_percent"]["avg"], 90)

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

    def test_hot_process_analysis_includes_all_rankings_and_filters_trends(self):
        snapshot = {"scope": "hot_processes", "top_apps": [
            {"name": "Editor", "last_5_minutes": {"memory_first_gb": 1, "memory_latest_gb": 2}},
            {"name": "Browser"}], "top_processes_by_cpu": [{"name": "Compiler"}],
            "top_processes_by_memory": [{"name": "Editor Helper"}],
            "top_processes_by_disk": [{"name": "Indexer"}],
            "top_processes_by_network": [{"name": "Sync"}], "unrelated": "must stay local"}
        with patch.object(macpulse, "ai_load", return_value={"perf": {"send": {"trend": False}}}), \
                patch.object(macpulse, "ai_call", return_value=(json.dumps({"summary": "内存占用主要来自编辑器，建议关闭空闲项目。"}), {"model": "fixture"}, 0, [])) as call:
            result = macpulse.ai_app_perf_analyze({"snapshot": snapshot}, None)
        body = call.call_args.args[0][1]["content"]
        for name in ("Editor", "Browser", "Compiler", "Editor Helper", "Indexer", "Sync"):
            self.assertIn(name, body)
        self.assertNotIn("last_5_minutes", body)
        self.assertNotIn("must stay local", body)
        self.assertIn("last_5_minutes", snapshot["top_apps"][0])
        self.assertTrue(result["result"]["summary"])

    def test_hot_process_analysis_respects_process_sharing_and_empty_readings(self):
        with patch.object(macpulse, "ai_load", return_value={"perf": {"send": {"processes": False}}}), \
                patch.object(macpulse, "ai_call") as call:
            with self.assertRaisesRegex(RuntimeError, "程序与进程"):
                macpulse.ai_app_perf_analyze({"snapshot": {"scope": "hot_processes", "top_apps": [{"name": "Editor"}]}}, None)
            call.assert_not_called()
        with self.assertRaisesRegex(RuntimeError, "暂无热门进程"):
            macpulse.ai_app_perf_analyze({"snapshot": {"scope": "hot_processes", "top_apps": []}}, None)

    def test_performance_prompts_separate_plain_language_overview_and_advice(self):
        with patch.object(macpulse, "ai_load", return_value={}):
            messages = macpulse.perf_messages({"now": {}})
        self.assertIn(macpulse.PERF_AI_CONCISE_GUIDANCE, messages[0]["content"])
        self.assertIn('"explanation":""', messages[1]["content"])
        self.assertIn('"recommendation"', macpulse.APP_PERF_AI_FORMAT)
        self.assertIn("概括和建议", macpulse.PERF_AI_CONCISE_GUIDANCE)
        self.assertIn(macpulse.PERF_AI_CONCISE_GUIDANCE, macpulse.APP_PERF_AI_SYSTEM)

    def test_hot_process_result_requires_a_text_conclusion(self):
        with patch.object(macpulse, "ai_load", return_value={}), \
                patch.object(macpulse, "ai_call", return_value=(json.dumps({"resources": [{"resource": "内存"}]}), {"model": "fixture"}, 0, [])):
            with self.assertRaisesRegex(RuntimeError, "简短结论"):
                macpulse.ai_app_perf_analyze({"snapshot": {"scope": "hot_processes", "top_apps": [{"name": "Editor"}]}}, None)

    def test_process_descriptions_match_only_shared_process_identities(self):
        snapshot = {"scope": "hot_processes", "top_processes_by_cpu": [{"id": "42:100:1", "name": "Editor"}],
                    "top_processes_by_memory": [{"id": "42:100:1", "name": "Editor"}]}
        reply = {"summary": "当前运行平稳。", "process_descriptions": [
            {"id": "42:100:1", "description": "编辑器进程。\n当前 CPU 占用正常。"},
            {"id": "42:100:1", "description": "重复说明"},
            {"id": "42:200:1", "description": "复用 PID 的其他进程"},
            {"id": [42], "description": "无效标识"},
            {"id": "42:100:1", "description": {"invalid": True}}, None]}
        for analyze in (macpulse.ai_perf_analyze, macpulse.ai_app_perf_analyze):
            with self.subTest(analyze=analyze.__name__), patch.object(macpulse, "ai_load", return_value={}), \
                    patch.object(macpulse, "ai_call", return_value=(json.dumps(reply), {"model": "fixture"}, 0, [])) as call:
                result = analyze({"snapshot": snapshot}, None)["result"]
            self.assertEqual(result["process_descriptions"], [
                {"id": "42:100:1", "description": "编辑器进程。 当前 CPU 占用正常。"}])
            self.assertIn(macpulse.PERF_AI_PROCESS_DEFAULT, call.call_args.args[0][0]["content"])
            self.assertIn(macpulse.PERF_AI_PROCESS_FORMAT, call.call_args.args[0][1]["content"])

    def test_process_descriptions_respect_privacy_and_accept_legacy_results(self):
        snapshot = {"top_processes_by_cpu": [{"id": "42:100:1", "name": "Editor"}]}
        reply = {"summary": "当前运行平稳。", "process_descriptions": [{"id": "42:100:1", "description": "编辑器。"}]}
        with patch.object(macpulse, "ai_load", return_value={"perf": {"send": {"processes": False}}}), \
                patch.object(macpulse, "ai_call", return_value=(json.dumps(reply), {"model": "fixture"}, 0, [])) as call:
            result = macpulse.ai_perf_analyze({"snapshot": snapshot}, None)["result"]
        self.assertEqual(result["process_descriptions"], [])
        self.assertNotIn("Editor", call.call_args.args[0][1]["content"])
        for descriptions in (None, "invalid", {"id": "42:100:1"}):
            with self.subTest(descriptions=descriptions), patch.object(macpulse, "ai_load", return_value={}), \
                    patch.object(macpulse, "ai_call", return_value=(json.dumps({"summary": "正常", "process_descriptions": descriptions}), {"model": "fixture"}, 0, [])):
                result = macpulse.ai_perf_analyze({"snapshot": snapshot}, None)["result"]
            self.assertEqual(result["process_descriptions"], [])

    def test_saved_performance_prompts_apply_to_hot_process_analysis_and_preview(self):
        config = {"perf": {"system": "自定义系统要求", "user": "自定义分析要求 {context}", "process": "自定义进程用途说明"}}
        snapshot = {"scope": "hot_processes", "top_processes_by_cpu": [{"id": "42:100:1", "name": "Editor"}]}
        with patch.object(macpulse, "ai_load", return_value=config), \
                patch.object(macpulse, "ai_call", return_value=(json.dumps({"summary": "正常"}), {"model": "fixture"}, 0, [])) as call:
            macpulse.ai_app_perf_analyze({"snapshot": snapshot}, None)
            preview = macpulse.ai_perf_preview({"snapshot": snapshot})
            draft = macpulse.ai_perf_preview({"snapshot": snapshot, "process": "尚未保存的进程说明要求"})
        messages = call.call_args.args[0]
        self.assertIn("自定义系统要求", messages[0]["content"])
        self.assertIn("自定义进程用途说明", messages[0]["content"])
        self.assertIn("自定义分析要求", messages[1]["content"])
        self.assertIn("自定义进程用途说明", preview["system"])
        self.assertIn("尚未保存的进程说明要求", draft["system"])
        self.assertNotIn("自定义进程用途说明", draft["system"])

    def test_process_prompt_save_preserve_reset_and_length_limit(self):
        with tempfile.TemporaryDirectory() as directory, \
                patch.object(macpulse, "APP_DIR", directory), \
                patch.object(macpulse, "AI_CONFIG_PATH", str(Path(directory) / "ai.json")):
            fresh = macpulse.ai_save_perf_prompt({"process": "说明用途与当前占用"})["perf"]
            self.assertEqual(fresh["process"], "说明用途与当前占用")
            self.assertTrue(fresh["custom_process"])
            changed = macpulse.ai_save_perf_prompt({"send": {"trend": False}})["perf"]
            self.assertEqual(changed["process"], fresh["process"])
            self.assertFalse(changed["send"]["trend"])
            with self.assertRaisesRegex(RuntimeError, "进程说明提示词超出长度限制"):
                macpulse.ai_save_perf_prompt({"process": "字" * 8001})
            self.assertEqual(macpulse.perf_ai_public(macpulse.ai_load())["process"], fresh["process"])
            reset = macpulse.ai_save_perf_prompt({"process": ""})["perf"]
            self.assertEqual(reset["process"], macpulse.PERF_AI_PROCESS_DEFAULT)
            self.assertFalse(reset["custom_process"])
            self.assertFalse(reset["send"]["trend"])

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
        self.assertIn('"source_growth_mb": 9216.0', body)
        self.assertIn('"growth_mb": 307.2', body)
        self.assertNotIn('"source_growth_kb"', body)
        self.assertNotIn('"growth_kb"', body)
        self.assertEqual(snapshot["candidates"][0]["growth_kb"], 300000)
        self.assertEqual([row["id"] for row in response["result"]["leaders"]], [1])

    def test_growth_summary_uses_short_paragraphs_and_mb_units(self):
        snapshot = {"period": {"seconds": 3600}, "coverage": {"source_growth_mb": 1024},
                    "candidates": [{"id": 1, "growth_mb": 0.5, "growth_mb_per_hour": 0.5}]}
        reply = {"headline": "缓存增长", "summary": "缓存增加 0.5 MB。\n建议在应用内清理。",
                 "leaders": [{"id": 1, "summary": "这是可重建缓存。\n建议先检查应用内存储设置。"}]}
        with patch.object(macpulse, "ai_call", return_value=(json.dumps(reply), {"model": "fixture"}, 0, [])) as call:
            result = macpulse.ai_growth_analyze({"snapshot": snapshot}, None)["result"]
        messages = call.call_args.args[0]
        self.assertIn("概括和建议", messages[0]["content"])
        self.assertIn("普通 Mac 用户", messages[0]["content"])
        self.assertIn("禁止使用 KB", messages[0]["content"])
        payload = json.loads(messages[1]["content"].split("\n\n")[0])
        self.assertEqual(payload["coverage"]["source_growth_mb"], 1024)
        self.assertEqual(payload["candidates"][0]["growth_mb"], 0.5)
        self.assertNotIn("\n", result["summary"])
        self.assertNotIn("\n", result["leaders"][0]["summary"])

    def test_growth_overview_advice_and_friendly_titles_survive_response_validation(self):
        snapshot = {"period": {"seconds": 3600}, "candidates": [{"id": 1, "growth_mb": 10}]}
        reply = {"summary": "主要是编辑器的旧插件占用了更多空间。", "recommendation": "先退出编辑器，\n再核对不再使用的旧插件。",
                 "leaders": [{"id": 1, "title": "编辑器旧插件", "summary": "更新后留下的旧版本。",
                              "recommendation": "退出编辑器后，\n清理确认不用的旧版本。"},
                             {"id": 99, "title": "虚构项目", "recommendation": "不应出现"}]}
        with patch.object(macpulse, "ai_call", return_value=(json.dumps(reply), {"model": "fixture"}, 0, [])):
            result = macpulse.ai_growth_analyze({"snapshot": snapshot}, None)["result"]
        self.assertEqual(result["summary"], reply["summary"])
        self.assertEqual(result["recommendation"], "先退出编辑器， 再核对不再使用的旧插件。")
        self.assertEqual(len(result["leaders"]), 1)
        self.assertEqual(result["leaders"][0]["title"], "编辑器旧插件")
        self.assertEqual(result["leaders"][0]["recommendation"], "退出编辑器后， 清理确认不用的旧版本。")

    def test_performance_analysis_keeps_overview_and_recommendation_separate(self):
        reply = {"summary": "浏览器目前占用了较多内存。", "recommendation": "保存正在编辑的内容，再关闭不用的标签页。"}
        for analyze, snapshot in ((macpulse.ai_perf_analyze, {"now": {}}),
                                  (macpulse.ai_app_perf_analyze, {"application": {"name": "Browser"}})):
            with self.subTest(analyze=analyze.__name__), patch.object(macpulse, "ai_load", return_value={}), \
                    patch.object(macpulse, "ai_call", return_value=(json.dumps(reply), {"model": "fixture"}, 0, [])):
                result = analyze({"snapshot": snapshot}, None)["result"]
            self.assertEqual(result["summary"], reply["summary"])
            self.assertEqual(result["recommendation"], reply["recommendation"])

    def test_legacy_growth_rates_convert_to_mb_and_keep_unknown_values(self):
        snapshot = {"period": {"seconds": 7200}, "coverage": {"source_shrink_kb": 512},
                    "candidates": [{"id": 1, "growth_kb": -1024, "growth_kb_per_hour": 512,
                                    "current_kb": None, "baseline_kb": 2048}]}
        with patch.object(macpulse, "ai_call", return_value=(json.dumps({"summary": "占用有所减少。"}), {"model": "fixture"}, 0, [])) as call:
            macpulse.ai_growth_analyze({"snapshot": snapshot}, None)
        payload = json.loads(call.call_args.args[0][1]["content"].split("\n\n")[0])
        self.assertEqual(payload["coverage"]["source_shrink_mb"], 0.524288)
        row = payload["candidates"][0]
        self.assertEqual(row["growth_mb"], -1.048576)
        self.assertEqual(row["growth_mb_per_hour"], 0.524288)
        self.assertIsNone(row["current_mb"])
        self.assertEqual(row["baseline_mb"], 2.097152)

    def test_malformed_results_are_recoverable_errors(self):
        for analyze, snapshot in ((macpulse.ai_app_perf_analyze, {"application": {"name": "Editor"}}),
                                  (macpulse.ai_growth_analyze, {"period": {}, "candidates": []})):
            with self.subTest(analyze=analyze.__name__), patch.object(macpulse, "ai_load", return_value={}), \
                    patch.object(macpulse, "ai_call", return_value=("unparseable", {"model": "fixture"}, 0, [])):
                with self.assertRaisesRegex(RuntimeError, "格式无法解析"):
                    analyze({"snapshot": snapshot}, None)


if __name__ == "__main__":
    unittest.main()
