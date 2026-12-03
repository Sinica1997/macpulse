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
