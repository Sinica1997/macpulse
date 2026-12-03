"""Complete rule evidence is submitted once, with validated ownership."""
import json
import unittest
from unittest.mock import patch

import macpulse


class AIRuleBatchTests(unittest.TestCase):
    def candidates(self, count):
        return [{"path": "/Users/fixture/Library/Caches/tool-%d" % index, "kb": 200_000,
                 "delta": 0, "growth_seconds": 3600} for index in range(count)]

    def analyze(self, count, reply):
        events, batches = [], []

        def call(messages, con, timeout, purpose="analysis"):
            payload = messages[1]["content"].split("扫描候选：\n", 1)[1].split("\n\n", 1)[0]
            batch = json.loads(payload)
            batches.append(batch)
            value = reply(len(batches), batch)
            if isinstance(value, Exception):
                raise value
            return value, {"model": "fixture"}, 0, []

        with patch.object(macpulse, "load_config", return_value=dict(macpulse.DEFAULT_CONFIG)), \
                patch.object(macpulse, "ai_rule_candidates", return_value=self.candidates(count)), \
                patch.object(macpulse, "cleanup_applications", return_value=[]), \
                patch.object(macpulse, "load_hint_rules", return_value=([], False)), \
                patch.object(macpulse, "ai_call", side_effect=call):
            result = macpulse.ai_suggest_rules(None, progress=events.append)
        return result, events, batches

    def test_candidate_collection_has_no_sixty_directory_cutoff(self):
        candidates = self.candidates(151)
        shared = {"cur": {row["path"]: (row["kb"], 0) for row in candidates},
                  "per": {"delta": {}, "span": 3600}}
        with patch.object(macpulse, "ai_shared", return_value=shared), \
                patch.object(macpulse, "load_hint_rules", return_value=([], False)), \
                patch.object(macpulse, "default_hint_rules", return_value=[]):
            result = macpulse.ai_rule_candidates(None, dict(macpulse.DEFAULT_CONFIG))
        self.assertEqual(len(result), 151)
        self.assertTrue(all(row["growth_seconds"] == 3600 for row in result))

    def test_all_directories_are_sent_in_one_complete_request(self):
        result, events, requests = self.analyze(151, lambda _, rows: json.dumps([
            {"id": row["id"], "name": "缓存", "category": "应用"} for row in rows]))
        self.assertEqual([len(rows) for rows in requests], [151])
        self.assertEqual(len({row["id"] for row in requests[0]}), 151)
        self.assertEqual(result["analyzed"], 151)
        self.assertEqual(result["uploaded"], 151)
        self.assertEqual(len(result["suggestions"]), 151)
        submitted = [event for event in events if event["stage"] == "submitted"]
        self.assertEqual([(row["uploaded"], row["analyzed"]) for row in submitted], [(151, 0)])
        self.assertEqual(events[-1]["analyzed"], 151)
        self.assertTrue(all(row["growth_seconds"] == 3600 for row in requests[0]))

    def test_failed_request_does_not_report_unanalyzed_candidates_as_complete(self):
        result, events, requests = self.analyze(121, lambda *_: RuntimeError("请求超时"))
        self.assertEqual(len(requests), 1)
        self.assertFalse(result["ok"])
        self.assertEqual(result["analyzed"], 0)
        self.assertEqual(result["uploaded"], 121)
        self.assertEqual(result["suggestions"], [])
        self.assertEqual(events[-1]["failed"], 121)

    def test_invalid_or_truncated_response_is_not_published(self):
        for response in ('[{"id":"1"', "invalid JSON", '[null]'):
            with self.subTest(response=response):
                result, _, requests = self.analyze(61, lambda *_: response)
                self.assertFalse(result["ok"])
                self.assertEqual(result["analyzed"], 0)
                self.assertEqual(len(requests), 1)

    def test_invented_and_duplicate_ids_cannot_create_rules(self):
        result, _, _ = self.analyze(61, lambda _, rows: json.dumps([
            {"id": rows[0]["id"], "name": "缓存"}, {"id": rows[-1]["id"], "name": "缓存"},
            {"id": rows[0]["id"], "name": "重复"}, {"id": "9999", "name": "虚构"}]))
        self.assertEqual(len(result["suggestions"]), 2)
        self.assertEqual(result["analyzed"], 61)

    def test_empty_candidates_never_invoke_an_ai_request(self):
        result, events, batches = self.analyze(0, lambda *_: self.fail("An empty scan must not make an AI request"))
        self.assertEqual(batches, [])
        self.assertTrue(result["ok"])
        self.assertEqual(events[0]["total"], 0)
        self.assertEqual(result["analyzed"], 0)


if __name__ == "__main__":
    unittest.main()
