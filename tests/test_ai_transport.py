"""Complete analysis evidence survives compression and gateway compatibility."""
import gzip
import io
import json
from pathlib import Path
import sqlite3
import tempfile
from types import SimpleNamespace
import unittest
import urllib.error
from unittest.mock import Mock, patch

import macpulse


class AITransportTests(unittest.TestCase):
    endpoint = {"base_url": "https://fixture.invalid/v1", "model": "fixture"}

    def response(self):
        return io.BytesIO(b'{"output_text":"complete"}')

    def test_large_document_is_losslessly_uploaded_as_one_gzip_stream(self):
        payload = {"messages": [{"role": "user", "content": "目录元数据" * 600}]}
        opener = Mock()
        opener.open.return_value = self.response()
        with patch("urllib.request.build_opener", return_value=opener):
            result = macpulse.ai_open_json(self.endpoint, "fixture-key", "https://fixture.invalid/v1/responses", payload)
        self.assertEqual(result["output_text"], "complete")
        opener.open.assert_called_once()
        request = opener.open.call_args.args[0]
        self.assertEqual(request.get_header("Content-encoding"), "gzip")
        self.assertEqual(json.loads(gzip.decompress(request.data)), payload)
        self.assertLess(len(request.data), len(json.dumps(payload).encode()))

    def test_unsupported_encoding_retries_the_same_complete_document_once(self):
        payload = {"messages": [{"role": "user", "content": "完整证据" * 600}]}
        opener = Mock()
        opener.open.side_effect = [
            urllib.error.HTTPError("https://fixture.invalid", 415, "Unsupported", {}, io.BytesIO(b"")),
            self.response(),
        ]
        with patch("urllib.request.build_opener", return_value=opener):
            macpulse.ai_open_json(self.endpoint, "", "https://fixture.invalid/v1/responses", payload)
        self.assertEqual(opener.open.call_count, 2)
        first, second = [call.args[0] for call in opener.open.call_args_list]
        self.assertEqual(gzip.decompress(first.data), second.data)
        self.assertIsNone(second.get_header("Content-encoding"))
        self.assertEqual(json.loads(second.data), payload)

    def test_rate_limit_does_not_repeat_the_request_or_expose_server_body(self):
        opener = Mock()
        opener.open.side_effect = urllib.error.HTTPError(
            "https://fixture.invalid", 429, "limited", {}, io.BytesIO(b"private request echo"))
        with patch("urllib.request.build_opener", return_value=opener):
            with self.assertRaisesRegex(RuntimeError, "HTTP 429") as failure:
                macpulse.ai_open_json(self.endpoint, "", "https://fixture.invalid/v1/responses", {"data": "x" * 2000})
        self.assertNotIn("private", str(failure.exception))
        opener.open.assert_called_once()

    def test_application_analysis_submits_all_items_without_paging(self):
        items = [{"id": str(index), "path": "/fixture/cache/%d" % index, "kind": "cache", "bytes": 100,
                  "size_partial": False, "mtime": 1, "confidence": "high", "evidence": [],
                  "shared": index == 0, "protected": False, "children": []} for index in range(45)]
        scan = {"items": items, "app": {"name": "Editor"}, "mode": "fixture", "warnings": []}
        reply = {"summary": "建议核对应用缓存。", "suggestions": [
            {"id": item["id"], "verdict": "safe", "confidence": "high", "reason": "可重建缓存"} for item in items]}
        with patch.object(macpulse, "application_cleaner", return_value=SimpleNamespace(load=lambda _: scan)), \
                patch.object(macpulse, "ai_load", return_value={}), \
                patch.object(macpulse, "ai_call", return_value=(json.dumps(reply), {"model": "fixture"}, 0, [])) as call:
            result = macpulse.ai_app_residue({"scan_id": "fixture", "offset": 20, "limit": 20}, None)
        call.assert_called_once()
        self.assertIn('"id": "44"', call.call_args.args[0][1]["content"])
        self.assertEqual(result["analyzed_count"], 45)
        self.assertIsNone(result["next_offset"])
        self.assertEqual(result["suggestions"][0]["verdict"], "keep")


class AIStreamingTests(unittest.TestCase):
    endpoint = {"id": "fixture", "name": "Fixture", "base_url": "https://fixture.invalid/v1", "model": "fixture", "wire_api": "responses"}

    def stream(self, events, done=False):
        class StreamingResponse(io.BytesIO):
            def read(self, *_args):
                raise TimeoutError("A full-body read would wait past the old timeout")

        content = b": keepalive\r\n\r\n" + b"".join(
            ("data: " + json.dumps(event, ensure_ascii=False) + "\r\n\r\n").encode() for event in events)
        if done:
            content += b"data: [DONE]\n\n"
        response = StreamingResponse(content)
        response.headers = {"Content-Type": "text/event-stream; charset=utf-8"}
        return response

    def test_tool_analysis_streams_one_complete_request_and_records_usage(self):
        text = '[{"id":"0","category":"cache","reason":"可重建缓存","verdict":"clean"}]'
        events = [
            {"type": "response.created", "response": {"status": "in_progress"}},
            {"type": "response.output_text.delta", "delta": text[:25]},
            {"type": "response.output_text.delta", "delta": text[25:]},
            {"type": "response.completed", "response": {"status": "completed", "usage": {
                "input_tokens": 120, "output_tokens": 40, "total_tokens": 160, "input_tokens_details": {"cached_tokens": 10}}}},
        ]
        opener = Mock()
        opener.open.return_value = self.stream(events)
        progress = []
        con = sqlite3.connect(":memory:")
        self.addCleanup(con.close)
        con.executescript(macpulse.SCHEMA)
        items = [{"id": str(i), "path": "/fixture/cache/%d" % i, "note": "完整目录元数据" * 30} for i in range(83)]
        messages = [{"role": "user", "content": json.dumps(items, ensure_ascii=False)}]
        with patch("urllib.request.build_opener", return_value=opener):
            result = macpulse.ai_invoke(self.endpoint, "fixture-key", messages, con, timeout=180,
                                       purpose="ai-tools-analysis", progress=progress.append)
        self.assertEqual(result, text)
        opener.open.assert_called_once()
        request = opener.open.call_args.args[0]
        body = gzip.decompress(request.data) if request.get_header("Content-encoding") == "gzip" else request.data
        payload = json.loads(body)
        self.assertEqual(request.get_header("Accept"), "text/event-stream")
        self.assertTrue(payload["stream"])
        self.assertEqual(payload["input"], messages)
        self.assertTrue(any(event["stage"] == "generating" and event["received_characters"] > 0 for event in progress))
        row, = macpulse.ai_usage(con, {})["records"]
        self.assertEqual((row["success"], row["input_tokens"], row["output_tokens"]), (1, 120, 40))
        self.assertTrue(row["details"]["stream"])

    def test_every_ai_scene_uses_streaming_through_the_shared_entry_point(self):
        for purpose in ("cleanup", "growth", "storage", "files", "app_growth", "applications", "performance",
                        "cleanup_rules", "ai-tools-discovery", "ai-tools-analysis", "test"):
            with self.subTest(purpose=purpose):
                opener = Mock()
                opener.open.return_value = self.stream([
                    {"type": "response.output_text.delta", "delta": "complete"},
                    {"type": "response.completed", "response": {"status": "completed"}},
                ])
                with patch("urllib.request.build_opener", return_value=opener):
                    self.assertEqual(macpulse.ai_invoke(self.endpoint, "", [], None, timeout=180, purpose=purpose), "complete")
                request = opener.open.call_args.args[0]
                self.assertTrue(json.loads(request.data)["stream"])
                self.assertEqual(request.get_header("Accept"), "text/event-stream")
                opener.open.assert_called_once()

    def test_compact_batch_submits_all_72_items_once_and_caches_the_complete_reply(self):
        rows = [[i, "网页缓存", "caution", "退出应用后清理，下次打开需重新加载。", "high"] for i in range(1, 73)]
        reply = json.dumps(rows, ensure_ascii=False, separators=(",", ":"))
        opener = Mock()
        opener.open.return_value = self.stream([
            {"type": "response.output_text.delta", "delta": reply},
            {"type": "response.completed", "response": {"status": "completed"}},
        ])
        con = sqlite3.connect(":memory:")
        self.addCleanup(con.close)
        con.executescript(macpulse.SCHEMA)
        with tempfile.TemporaryDirectory() as directory:
            paths = [str(Path(directory) / ("cache-%03d" % i)) for i in range(72)]
            for path in paths:
                Path(path).mkdir()
            shared = {"cur": {path: (8, 0) for path in paths}, "per": None}
            config = {"endpoints": [self.endpoint], "strategy": "failover"}
            with patch.object(macpulse, "ai_load", return_value=config), \
                    patch.object(macpulse, "key_get", return_value="fixture-key"), \
                    patch.object(macpulse, "ai_shared", return_value=shared), \
                    patch("urllib.request.build_opener", return_value=opener):
                result = macpulse.ai_explain_batch({"scope": "cleanup", "paths": paths, "refresh": True}, con)
                cached = macpulse.ai_explain_batch({"scope": "cleanup", "paths": paths}, con)
        opener.open.assert_called_once()
        self.assertEqual(set(result["results"]), set(paths))
        self.assertEqual(result["errors"], {})
        self.assertEqual(cached["results"], result["results"])
        request = opener.open.call_args.args[0]
        body = gzip.decompress(request.data) if request.get_header("Content-encoding") == "gzip" else request.data
        payload = json.loads(body)
        context = payload["input"][1]["content"]
        for path in paths:
            self.assertIn(path, context)
        self.assertIn("固定五列", context)
        self.assertIn("以上共 72 项", context)
        self.assertEqual(result["results"][paths[-1]]["how"], rows[-1][3])
        self.assertEqual(result["results"][paths[-1]]["verdict"], "caution")
        self.assertEqual(con.execute("SELECT COUNT(*) FROM ai_cache").fetchone()[0], 72)

    def test_batch_parser_accepts_legacy_objects_and_skips_malformed_compact_rows(self):
        legacy = {"id": 2, "what": "个人文件", "detail": "保留旧版详细说明", "verdict": "keep"}
        rows = [[1, "缓存", "caution", "先退出应用", "high"], legacy,
                [3, "缺少列", "safe"], [4, "错误类型", "safe", {"invalid": True}, "high"]]
        parsed = macpulse.parse_ai_json_list(json.dumps(rows, ensure_ascii=False))
        self.assertEqual(len(parsed), 2)
        self.assertEqual(parsed[0]["id"], 1)
        self.assertEqual(parsed[0]["how"], "先退出应用")
        self.assertEqual(parsed[1], legacy)

    def test_stream_timeout_retains_safe_generation_diagnostics(self):
        response = Mock()
        response.headers = {"Content-Type": "text/event-stream"}
        response.__enter__ = Mock(return_value=response)
        response.__exit__ = Mock(return_value=False)
        response.readline.side_effect = [b'data: {"type":"response.output_text.delta","delta":"private text"}\n', b'\n', TimeoutError()]
        opener = Mock()
        opener.open.return_value = response
        con = sqlite3.connect(":memory:")
        self.addCleanup(con.close)
        con.executescript(macpulse.SCHEMA)
        with patch("urllib.request.build_opener", return_value=opener), self.assertRaisesRegex(RuntimeError, "请求超时"):
            macpulse.ai_invoke(self.endpoint, "fixture-key", [{"role": "user", "content": "private prompt"}], con, purpose="cleanup")
        row, = macpulse.ai_usage(con, {})["records"]
        self.assertEqual(row["details"]["failure_phase"], "streaming_response")
        self.assertEqual(row["details"]["stream_events"], 1)
        self.assertEqual(row["details"]["output_characters"], len("private text"))
        self.assertGreater(row["details"]["request_bytes"], 0)
        self.assertNotIn("private", json.dumps(row))

    def test_completed_response_text_is_not_duplicated_with_deltas(self):
        events = [{"type": "response.output_text.delta", "delta": "complete"},
                  {"type": "response.completed", "response": {"status": "completed", "output": [
                      {"type": "message", "content": [{"type": "output_text", "text": "complete"}]}]}}]
        opener = Mock()
        opener.open.return_value = self.stream(events)
        with patch("urllib.request.build_opener", return_value=opener):
            self.assertEqual(macpulse.ai_request(self.endpoint, "", [], stream=True), "complete")

    def test_chat_stream_retains_text_and_final_usage(self):
        events = [
            {"choices": [{"index": 0, "delta": {"role": "assistant"}, "finish_reason": None}]},
            {"choices": [{"index": 0, "delta": {"content": "完整"}, "finish_reason": None}]},
            {"choices": [{"index": 0, "delta": {"content": "结果"}, "finish_reason": "stop"}]},
            {"choices": [], "usage": {"prompt_tokens": 8, "completion_tokens": 4, "total_tokens": 12}},
        ]
        opener = Mock()
        opener.open.return_value = self.stream(events, done=True)
        usage = {}
        with patch("urllib.request.build_opener", return_value=opener):
            text = macpulse.ai_request(dict(self.endpoint, wire_api="chat_completions"), "", [], usage=usage, stream=True)
        self.assertEqual(text, "完整结果")
        self.assertEqual((usage["input_tokens"], usage["output_tokens"]), (8, 4))

    def test_chat_stream_preserves_supported_text_blocks(self):
        response = self.stream([{"choices": [{"index": 0, "delta": {"content": [
            {"type": "text", "text": "完整结果"}]}, "finish_reason": "stop"}]}], done=True)
        self.assertEqual(macpulse.ai_read_stream(response, responses=False)["choices"][0]["message"]["content"], "完整结果")

    def test_interrupted_or_incomplete_stream_never_succeeds_with_partial_json(self):
        delta = {"type": "response.output_text.delta", "delta": '[{"id":"0","reason":"结果"}]'}
        for ending, message in [([], "流式响应中断"),
                                ([{"type": "response.incomplete", "response": {"status": "incomplete"}}], "模型未完成")]:
            with self.subTest(ending=ending):
                opener = Mock()
                opener.open.return_value = self.stream([delta, *ending])
                with patch("urllib.request.build_opener", return_value=opener), self.assertRaisesRegex(RuntimeError, message):
                    macpulse.ai_request(self.endpoint, "", [], stream=True)

    def test_stream_error_does_not_expose_provider_message(self):
        opener = Mock()
        opener.open.return_value = self.stream([{"type": "error", "message": "private prompt fixture-key"}])
        with patch("urllib.request.build_opener", return_value=opener), self.assertRaises(RuntimeError) as error:
            macpulse.ai_request(self.endpoint, "", [], stream=True)
        self.assertNotIn("private", str(error.exception))
        self.assertNotIn("fixture-key", str(error.exception))

    def test_compatible_server_can_return_a_regular_json_response(self):
        opener = Mock()
        opener.open.return_value = io.BytesIO(b'{"output_text":"complete","status":"completed"}')
        with patch("urllib.request.build_opener", return_value=opener):
            self.assertEqual(macpulse.ai_request(self.endpoint, "", [], stream=True), "complete")


class AIUsageLoggingTests(unittest.TestCase):
    endpoint = {"id": "fixture", "name": "Fixture", "base_url": "https://fixture.invalid/v1", "model": "fixture"}

    def setUp(self):
        self.con = sqlite3.connect(":memory:")
        self.con.executescript(macpulse.SCHEMA)
        self.addCleanup(self.con.close)

    def records(self):
        return macpulse.ai_usage(self.con, {})["records"]

    def test_http_failure_persists_diagnostics_without_response_body_or_credentials(self):
        opener = Mock()
        opener.open.side_effect = urllib.error.HTTPError(
            "https://fixture.invalid", 401, "secret-key", {}, io.BytesIO(b"private prompt secret-key"))
        with patch("urllib.request.build_opener", return_value=opener):
            with self.assertRaisesRegex(RuntimeError, "HTTP 401"):
                macpulse.ai_invoke(self.endpoint, "secret-key", [{"role": "user", "content": "private prompt"}],
                                   self.con, purpose="growth")
        row, = self.records()
        self.assertEqual(row["success"], 0)
        self.assertEqual(row["purpose"], "growth")
        self.assertEqual(row["details"]["http_status"], 401)
        self.assertEqual(row["details"]["request_url"], "https://fixture.invalid/v1/chat/completions")
        self.assertNotIn("secret-key", json.dumps(row))
        self.assertNotIn("private prompt", json.dumps(row))

    def test_wrapped_timeout_and_connection_reset_are_recorded(self):
        for failure, kind in [(urllib.error.URLError(TimeoutError()), "timeout"),
                              (ConnectionResetError("sensitive server echo"), "connection")]:
            with self.subTest(kind=kind):
                opener = Mock()
                opener.open.side_effect = failure
                with patch("urllib.request.build_opener", return_value=opener):
                    with self.assertRaises(RuntimeError):
                        macpulse.ai_invoke(self.endpoint, "", [], self.con, timeout=180)
                row = self.records()[0]
                self.assertEqual(row["success"], 0)
                self.assertEqual(row["details"]["error_type"], kind)
                self.assertEqual(row["details"]["timeout_seconds"], 180)
                self.assertNotIn("sensitive", json.dumps(row))

    def test_failover_keeps_failed_and_successful_attempts(self):
        endpoints = [self.endpoint, dict(self.endpoint, id="backup", name="Backup")]
        with patch.object(macpulse, "ai_load", return_value={"strategy": "failover", "endpoints": endpoints}), \
                patch.object(macpulse, "key_get", return_value=""), \
                patch.object(macpulse, "ai_request", side_effect=[ConnectionResetError(), "complete"]):
            text, endpoint, _, errors = macpulse.ai_call([], self.con)
        self.assertEqual((text, endpoint["id"]), ("complete", "backup"))
        self.assertEqual(len(errors), 1)
        self.assertEqual([row["success"] for row in self.records()], [1, 0])

    def test_unexpected_exception_is_logged_without_echoing_its_message(self):
        with patch.object(macpulse, "ai_request", side_effect=ValueError("private response")):
            with self.assertRaisesRegex(RuntimeError, "ValueError"):
                macpulse.ai_invoke(self.endpoint, "", [], self.con)
        row, = self.records()
        self.assertEqual(row["details"]["exception_type"], "ValueError")
        self.assertNotIn("private response", json.dumps(row))

    def test_existing_database_is_migrated_without_losing_records(self):
        with tempfile.TemporaryDirectory() as temporary:
            database = str(Path(temporary) / "history.db")
            con = sqlite3.connect(database)
            con.executescript(macpulse.SCHEMA.replace(",\n    details TEXT NOT NULL DEFAULT '{}'", ""))
            con.execute("""INSERT INTO ai_usage_log(ts, endpoint_id, endpoint_name, model, wire_api, purpose,
                        success, latency_ms, error) VALUES (?, 'fixture', 'Fixture', 'model', 'responses', 'test', 0, 100, 'HTTP 500')""",
                        (int(macpulse.time.time()),))
            con.commit()
            con.close()
            with patch.object(macpulse, "APP_DIR", temporary), patch.object(macpulse, "DB_PATH", database):
                for _ in range(2):
                    migrated = macpulse.open_db()
                    try:
                        row, = macpulse.ai_usage(migrated, {})["records"]
                        self.assertEqual(row["error"], "HTTP 500")
                        self.assertEqual(row["details"], {})
                    finally:
                        migrated.close()


if __name__ == "__main__":
    unittest.main()
