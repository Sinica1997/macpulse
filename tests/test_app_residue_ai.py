"""AI can annotate a real scan, but cannot introduce targets or lift protection."""
import argparse
import contextlib
import copy
import importlib.util
import io
import json
from pathlib import Path
import unittest
from unittest import mock

SPEC = importlib.util.spec_from_file_location("macpulse_residue_ai", Path(__file__).resolve().parents[1] / "macpulse.py")
mp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mp)


class ResidueAITests(unittest.TestCase):
    def setUp(self):
        self.scan = {"app": {"name": "Example", "path": "/Applications/Example.app", "bundle_id": "org.example.Example"},
            "mode": "application", "warnings": [], "items": []}
        for index in range(25):
            self.scan["items"].append({"id": str(index), "path": "/fixture/" + str(index), "kind": "缓存", "bytes": 4096,
                "size_partial": False, "mtime": 123, "confidence": "high", "evidence": ["完整 Bundle ID 匹配"],
                "shared": False, "protected": False, "children": [{"name": "cache.db", "bytes": 123}]})
        self.cleaner = mock.Mock()
        self.cleaner.load.side_effect = lambda key: copy.deepcopy(self.scan)
        patch = mock.patch.object(mp, "application_cleaner", return_value=self.cleaner)
        patch.start()
        self.addCleanup(patch.stop)

    def invoke(self, suggestions, **params):
        text = json.dumps({"summary": "归属检查", "suggestions": suggestions})
        with mock.patch.object(mp, "ai_call", return_value=(text, {"model": "fixture"}, .5, [])) as api:
            result = mp.ai_app_residue({"scan_id": "fixture", **params}, None)
        return result, api

    def test_metadata_context_and_pagination_do_not_send_file_content(self):
        result, api = self.invoke([{"id": "0", "verdict": "safe", "reason": "专用缓存"}])
        self.assertEqual(result["analyzed_count"], 20)
        self.assertEqual(result["next_offset"], 20)
        messages = api.call_args[0][0]
        context = json.loads(messages[1]["content"])
        self.assertEqual(len(context["items"]), 20)
        self.assertEqual(context["items"][0]["children"][0]["name"], "cache.db")
        self.assertNotIn("content", context["items"][0])
        self.assertEqual(result["suggestions"][0]["verdict"], "safe")
        last, _ = self.invoke([], offset=20)
        self.assertEqual(last["analyzed_count"], 5)
        self.assertIsNone(last["next_offset"])

    def test_model_cannot_introduce_targets_or_lift_local_protection(self):
        self.scan["items"][0]["shared"] = True
        self.scan["items"][1]["protected"] = True
        self.scan["items"][2]["confidence"] = "low"
        generated = [{"id": str(i), "verdict": "safe", "confidence": "high"} for i in range(3)]
        generated += [{"id": "invented", "path": "/Documents", "verdict": "safe"}, {"id": ["malformed"]}]
        result, _ = self.invoke(generated)
        by_id = {s["id"]: s for s in result["suggestions"]}
        self.assertNotIn("invented", by_id)
        self.assertEqual([by_id[str(i)]["verdict"] for i in range(3)], ["keep", "keep", "caution"])
        self.assertEqual(by_id["3"]["verdict"], "caution")
        self.assertFalse(any("path" in item for item in result["suggestions"]))

    def test_invalid_output_or_pagination_fails_without_changing_scan(self):
        for value in ("nonsense", "[]", '{"summary":"nothing"}'):
            with self.subTest(value=value), mock.patch.object(mp, "ai_call", return_value=(value, {"model": "fixture"}, 1, [])):
                with self.assertRaises(RuntimeError):
                    mp.ai_app_residue({"scan_id": "fixture"}, None)
        for params in ({"offset": -1}, {"offset": True}, {"limit": 21}, {"limit": 0}):
            with self.subTest(params=params), self.assertRaises(ValueError):
                mp.ai_app_residue({"scan_id": "fixture", **params}, None)
        self.assertEqual(len(self.scan["items"]), 25)

    def test_empty_batch_does_not_call_model(self):
        with mock.patch.object(mp, "ai_call") as api:
            result = mp.ai_app_residue({"scan_id": "fixture", "offset": 25}, None)
        api.assert_not_called()
        self.assertEqual(result["analyzed_count"], 0)

    def test_apps_cli_does_not_open_history_and_never_trashes_files(self):
        with mock.patch.object(mp, "open_db", side_effect=AssertionError("no history needed")), \
                mock.patch.object(mp, "read_stdin_json", return_value={}), \
                contextlib.redirect_stdout(io.StringIO()) as stream:
            result = mp.cmd_app(argparse.Namespace(action="apps-trash"))
        self.assertEqual(result, 1)
        self.assertFalse(json.loads(stream.getvalue())["ok"])
        self.cleaner.validate.assert_not_called()


if __name__ == "__main__":
    unittest.main()
