import datetime as dt
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import macpulse


class SelfPerformanceTests(unittest.TestCase):
    def snapshot(self):
        return {"scope": "macpulse", "current": {"cpu_percent": 12, "memory_mb": 300},
                "diagnostics": {"native_tasks": [{"task": "进程遍历", "thread_cpu_ms": 200}]},
                "last_5_minutes": [{"cpu_percent": 10}], "backend_resources": [{"task": "app report-data"}],
                "top_apps": [{"name": "private unrelated application"}]}

    def test_uses_builtin_prompt_and_performance_endpoint(self):
        custom = {"perf": {"system": "custom system", "user": "custom user", "process": "custom process"}}
        reply = {"summary": "占用主要来自扫描。", "tasks": [{"task": "定时任务", "resources": "CPU 12%"}]}
        with patch.object(macpulse, "ai_load", return_value=custom), \
                patch.object(macpulse, "self_perf_scan_evidence", return_value={"events": []}), \
                patch.object(macpulse, "ai_call", return_value=(json.dumps(reply), {"model": "fixture"}, 0.1, [])) as call:
            result = macpulse.ai_self_perf_analyze({"snapshot": self.snapshot()}, None)
        messages = call.call_args.args[0]
        self.assertEqual(messages[0]["content"], macpulse.SELF_PERF_AI_SYSTEM)
        self.assertEqual(call.call_args.kwargs["purpose"], "performance")
        self.assertIn("thread_cpu_ms", messages[1]["content"])
        self.assertNotIn("private unrelated application", messages[1]["content"])
        self.assertEqual(result["result"]["tasks"][0]["resources"], "CPU 12%")
        self.assertNotIn("self", macpulse.perf_ai_public(custom))

    def test_respects_existing_sharing_controls(self):
        with patch.object(macpulse, "ai_load", return_value={"perf": {"send": {"processes": False}}}), \
                patch.object(macpulse, "self_perf_scan_evidence") as evidence, patch.object(macpulse, "ai_call") as call:
            with self.assertRaisesRegex(RuntimeError, "程序与进程"):
                macpulse.ai_self_perf_analyze({"snapshot": self.snapshot()}, None)
            evidence.assert_not_called()
            call.assert_not_called()
        with patch.object(macpulse, "ai_load", return_value={"perf": {"send": {"trend": False}}}), \
                patch.object(macpulse, "self_perf_scan_evidence", return_value={"events": []}), \
                patch.object(macpulse, "ai_call", return_value=('{"summary":"正常"}', {"model": "fixture"}, 0, [])) as call:
            macpulse.ai_self_perf_analyze({"snapshot": self.snapshot()}, None)
        body = call.call_args.args[0][1]["content"]
        self.assertNotIn("last_5_minutes", body)
        self.assertNotIn("backend_resources", body)
        self.assertIn("native_tasks", body)

    def test_only_known_recent_scan_events_leave_machine(self):
        now = dt.datetime(2026, 12, 9, 12).timestamp()
        with tempfile.TemporaryDirectory() as temporary:
            log = Path(temporary) / "macpulse.log"
            log.write_text("x" * 70000 + "\n[2026-12-09 10:00:00] 完整扫描完成，用时 30 秒\n"
                           "[2026-12-09 11:59:00] 完整扫描完成，用时 12 秒，可用 100 GB\n"
                           "[2026-12-09 11:59:10] 增量更新失败（第 1 次）：/private/project API_KEY=secret\n"
                           "[2026-12-09 11:59:20] unknown content /private/document\n"
                           "[2026-12-09 12:01:00] 增量更新完成，用时 1 秒\n")
            with patch.object(macpulse, "LOG_PATH", str(log)):
                evidence = macpulse.self_perf_scan_evidence(None, now)
            self.assertEqual(len(evidence["events"]), 2)
            self.assertEqual(evidence["events"][0]["seconds"], 12)
            text = json.dumps(evidence)
            self.assertNotIn("secret", text)
            self.assertNotIn("private", text)
            log.unlink()
            with patch.object(macpulse, "LOG_PATH", str(log)):
                self.assertFalse(macpulse.self_perf_scan_evidence(None, now)["log_available"])

    def test_scan_history_reads_metadata_without_loading_paths(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(macpulse, "APP_DIR", temporary), \
                patch.object(macpulse, "DB_PATH", str(Path(temporary) / "fixture.db")), \
                patch.object(macpulse, "LOG_PATH", str(Path(temporary) / "absent.log")):
            con = macpulse.open_db()
            try:
                con.execute("INSERT INTO snapshots(ts, seconds, kind) VALUES (?,?,?)", (1000, 12, "full"))
                evidence = macpulse.self_perf_scan_evidence(con, 1100)
                self.assertEqual(evidence["recent_scan_records"], [{"recorded_at": 1000, "seconds": 12, "kind": "full"}])
            finally:
                con.close()

    def test_malformed_and_oversized_results_fail_cleanly(self):
        for snapshot in (None, {}, {"scope": "macpulse", "current": "invalid"}):
            with self.subTest(snapshot=snapshot), self.assertRaisesRegex(RuntimeError, "自身资源快照"):
                macpulse.ai_self_perf_analyze({"snapshot": snapshot}, None)
        for reply in ('{"tasks":[]}', '{"summary":{}}', 'invalid'):
            with self.subTest(reply=reply), patch.object(macpulse, "ai_load", return_value={}), \
                    patch.object(macpulse, "self_perf_scan_evidence", return_value={}), \
                    patch.object(macpulse, "ai_call", return_value=(reply, {"model": "fixture"}, 0, [])), self.assertRaises(RuntimeError):
                macpulse.ai_self_perf_analyze({"snapshot": self.snapshot()}, None)
        with self.assertRaisesRegex(RuntimeError, "过大"):
            macpulse.ai_self_perf_analyze({"snapshot": {**self.snapshot(), "large": "x" * 100000}}, None)


if __name__ == "__main__":
    unittest.main()
