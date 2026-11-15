"""Responses compatibility, model discovery and private per-endpoint metering."""
import importlib.util
import io
import json
from pathlib import Path
import sqlite3
import tempfile
import time
import unittest
from unittest import mock
import urllib.error

SPEC = importlib.util.spec_from_file_location("macpulse_ai_endpoints", Path(__file__).resolve().parents[1] / "macpulse.py")
mp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mp)


class AIEndpointsTests(unittest.TestCase):
    def setUp(self):
        self.con = sqlite3.connect(":memory:")
        self.con.executescript(mp.SCHEMA)
        self.ep = dict(mp.AI_BUILTIN)

    def tearDown(self):
        self.con.close()

    def test_responses_payload_parses_text_and_token_details_without_storage(self):
        response = {"status": "completed", "output": [{"type": "reasoning", "summary": []},
            {"type": "message", "content": [{"type": "output_text", "text": '{"what":"缓存"}'}]}],
            "usage": {"input_tokens": 35, "output_tokens": 12, "total_tokens": 47, "input_tokens_details": {"cached_tokens": 10}}}
        usage = {}
        messages = [{"role": "user", "content": "metadata fixture"}]
        with mock.patch.object(mp, "ai_open_json", return_value=response) as request:
            text = mp.ai_request(self.ep, "fixture-private-key", messages, usage=usage)
        self.assertEqual(text, '{"what":"缓存"}')
        args = request.call_args.args
        self.assertTrue(args[2].endswith('/v1/responses'))
        self.assertEqual(args[3], {"model": self.ep["model"], "store": False, "input": messages})
        self.assertEqual(usage, {"input_tokens": 35, "output_tokens": 12, "total_tokens": 47, "cached_input_tokens": 10})
        headers = mp.ai_headers(self.ep, "fixture-private-key")
        self.assertEqual(headers["x-openai-actor-authorization"], "local-image-extension")
        self.assertEqual(headers["Authorization"], "Bearer fixture-private-key")

    def test_chat_compatibility_and_absent_token_usage_remain_unknown(self):
        ep = dict(self.ep, wire_api="chat_completions")
        usage = {}
        with mock.patch.object(mp, "ai_open_json", return_value={"choices": [{"message": {"content": "ok"}}]}):
            self.assertEqual(mp.ai_request(ep, "", [], usage=usage), "ok")
        self.assertTrue(mp.ai_request_url(ep).endswith('/v1/chat/completions'))
        self.assertIsNone(usage["total_tokens"])
        self.assertEqual(mp.ai_api_url('https://example.test/v1/responses', 'models'), 'https://example.test/v1/models')

    def test_model_catalog_returns_all_ids_and_preserves_choice(self):
        ep = dict(self.ep, model="user-selected-model")
        with mock.patch.object(mp, "key_get", return_value="fixture"), mock.patch.object(mp, "ai_open_json", return_value={"data": [
                {"id": "gpt-6.1-sol"}, {"id": "gpt-6-luna"}, {"id": "gpt-6.1-sol"}, {"id": "custom-model"}]}):
            result = mp.ai_models(ep)
        self.assertEqual(result["models"], ["custom-model", "gpt-6-luna", "gpt-6.1-sol"])
        self.assertEqual(ep["model"], "user-selected-model")

    def test_generic_default_label_preserves_custom_names(self):
        self.assertEqual(mp.AI_BUILTIN["name"], "默认 API")
        with tempfile.TemporaryDirectory(prefix="macpulse-api-label-") as directory:
            config = Path(directory) / "ai.json"
            with mock.patch.object(mp, "AI_CONFIG_PATH", str(config)):
                config.write_text(json.dumps({"endpoints": [dict(self.ep, name="内置 OpenAI")]}))
                self.assertEqual(mp.ai_load()["endpoints"][0]["name"], "默认 API")
                config.write_text(json.dumps({"endpoints": [dict(self.ep, name="我自己的 API")]}))
                self.assertEqual(mp.ai_load()["endpoints"][0]["name"], "我自己的 API")

    def test_editor_save_persists_vendor_url_and_preserves_blank_key(self):
        with tempfile.TemporaryDirectory(prefix="macpulse-api-save-") as directory:
            config = Path(directory) / "ai.json"
            endpoint = dict(self.ep, name="自选服务", base_url="https://vendor.example/api/v1", has_key=True)
            original = {"strategy": "failover", "endpoints": [endpoint], "prompt": {"system": "保留我的提示词"}}
            config.write_text(json.dumps(original))
            with mock.patch.object(mp, "APP_DIR", directory), mock.patch.object(mp, "AI_CONFIG_PATH", str(config)), \
                    mock.patch.object(mp, "key_set") as set_key, mock.patch.object(mp, "key_del") as delete_key:
                saved = mp.ai_save_config({"strategy": "round_robin", "endpoints": [dict(endpoint, api_key="", model="vendor-model")]})
                self.assertTrue(saved["ok"])
                again = mp.ai_load()
                self.assertEqual(again["endpoints"][0]["base_url"], "https://vendor.example/api/v1")
                self.assertEqual(again["endpoints"][0]["name"], "自选服务")
                self.assertEqual(again["endpoints"][0]["model"], "vendor-model")
                self.assertTrue(again["endpoints"][0]["has_key"])
                self.assertNotIn("api_key", again["endpoints"][0])
                self.assertEqual(again["prompt"], original["prompt"])
                set_key.assert_not_called()
                delete_key.assert_not_called()

    def test_configured_state_change_marks_interface_data_for_regeneration(self):
        with tempfile.TemporaryDirectory(prefix="macpulse-api-flag-") as directory:
            config, stamp = Path(directory) / "ai.json", Path(directory) / "scan-stamp.json"
            endpoint = dict(self.ep, name="自选服务", base_url="https://vendor.example/api/v1", has_key=True)
            config.write_text(json.dumps({"strategy": "failover", "endpoints": [endpoint]}))

            def save(*endpoints):
                return mp.ai_save_config({"strategy": "failover", "endpoints": list(endpoints)})

            with mock.patch.object(mp, "APP_DIR", directory), mock.patch.object(mp, "AI_CONFIG_PATH", str(config)), \
                    mock.patch.object(mp, "SCAN_STAMP_PATH", str(stamp)), \
                    mock.patch.object(mp, "key_set"), mock.patch.object(mp, "key_del"):
                save(dict(endpoint, model="other-model"))
                self.assertFalse(stamp.exists(), "editing an endpoint does not change whether AI is configured")
                save(dict(endpoint, enabled=False))
                self.assertTrue(stamp.exists(), "disabling the only endpoint makes the recorded state stale")
                stamp.unlink()
                save(dict(endpoint, enabled=False, model="other-model"))
                self.assertFalse(stamp.exists())
                save(dict(endpoint, enabled=True))
                self.assertTrue(stamp.exists(), "enabling it again does too")
                stamp.unlink()
                save()
                self.assertTrue(stamp.exists(), "so does removing the last endpoint")

    def test_upstream_http_error_cannot_echo_credential_to_log(self):
        error = urllib.error.HTTPError('https://fixture.test', 401, 'fixture-private-key', {}, io.BytesIO(b'fixture-private-key'))
        opener = mock.Mock()
        opener.open.side_effect = error
        with mock.patch('urllib.request.build_opener', return_value=opener):
            with self.assertRaisesRegex(RuntimeError, 'HTTP 401') as raised:
                mp.ai_invoke(self.ep, 'fixture-private-key', [], self.con)
        self.assertNotIn('fixture-private-key', str(raised.exception))
        output = mp.ai_usage(self.con, {})
        self.assertEqual(output['stats'][0]['requests'], 1)
        self.assertEqual(output['stats'][0]['successes'], 0)
        self.assertNotIn('fixture-private-key', json.dumps(output))

    def test_failover_records_each_attempt_and_endpoint_filter(self):
        a = dict(self.ep, id='a', name='first')
        b = dict(self.ep, id='b', name='fallback', model='second-model')
        def request(ep, key, messages, timeout, usage):
            if ep['id'] == 'a':
                raise RuntimeError('请求超时（90 秒）')
            usage.update(input_tokens=20, output_tokens=5, total_tokens=25)
            return 'ok'
        with mock.patch.object(mp, 'ai_load', return_value={'strategy': 'failover', 'endpoints': [a, b]}), \
                mock.patch.object(mp, 'key_get', return_value='fixture'), mock.patch.object(mp, 'ai_request', side_effect=request):
            result = mp.ai_call([], self.con)
        self.assertEqual(result[1]['id'], 'b')
        self.assertEqual(len(mp.ai_usage(self.con, {})['records']), 2)
        stats = mp.ai_usage(self.con, {'endpoint_id': 'b'})['stats']
        self.assertEqual(len(stats), 1)
        self.assertEqual(stats[0]['total_tokens'], 25)
        self.assertEqual(stats[0]['successes'], 1)

    def test_public_config_hides_key_and_rejects_credentials_in_urls(self):
        cfg = {'strategy': 'round_robin', 'endpoints': [dict(self.ep, api_key='fixture-private-key')]}
        with mock.patch.object(mp, 'ai_load', return_value=cfg):
            public = mp.ai_public_config()
        self.assertNotIn('fixture-private-key', json.dumps(public))
        for url in ['https://user:pass@example.test/v1', 'https://example.test/v1?key=secret', 'https://example.test/#secret']:
            with self.assertRaises(RuntimeError):
                mp.ai_valid_url(url)
        with self.assertRaises(RuntimeError):
            mp.ai_endpoint_fields({'http_headers': {'Authorization': 'secret'}})


if __name__ == '__main__':
    unittest.main()
