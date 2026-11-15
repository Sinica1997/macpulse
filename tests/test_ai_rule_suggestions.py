"""AI rule previews agree with cleanup visibility and never save generated rules."""
import importlib.util
import json
from pathlib import Path
import unittest
from unittest import mock

SPEC = importlib.util.spec_from_file_location("macpulse_rule_preview", Path(__file__).resolve().parents[1] / "macpulse.py")
mp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mp)


class RulePreviewTests(unittest.TestCase):
    def test_preview_only_includes_new_visible_folders_and_deduplicates_sizes(self):
        cur = {
            "/fixture/cache": (500000, 0), "/fixture/cache/child": (200000, 0),
            "/fixture/small-cache": (100, 0), "/fixture/cache.bin": (800000, 1),
            "/fixture/existing-cache": (900000, 0),
        }
        generated = [{"path": "/fixture/*", "name": "新缓存", "reason": "可重新生成"},
                     {"path": "/fixture/cache.bin", "name": "文件规则"},
                     {"path": "/fixture/small-cache", "name": "太小"},
                     {"path": "/fixture/existing-*", "name": "已有覆盖"}]
        with mock.patch.object(mp, "load_config", return_value={"cleanup_min_mb": 100}), \
                mock.patch.object(mp, "ai_rule_candidates", return_value=[{"path": "/fixture/cache", "kb": 500000, "file": False, "delta": None}]), \
                mock.patch.object(mp, "load_hint_rules", return_value=([{"path": "/fixture/existing-cache", "name": "已有规则"}], True)), \
                mock.patch.object(mp, "active_hints", return_value=[("/fixture/existing-cache", "已有规则", "", "其他")]), \
                mock.patch.object(mp, "ai_shared", return_value={"cur": cur}), \
                mock.patch.object(mp, "ai_call", return_value=(json.dumps(generated), {"model": "fixture"}, 1, [])), \
                mock.patch.object(mp, "save_hint_rules") as save:
            result = mp.ai_suggest_rules(None)
        save.assert_not_called()
        self.assertTrue(result["ok"])
        self.assertEqual(len(result["suggestions"]), 1)
        rule = result["suggestions"][0]
        self.assertEqual(rule["hits"], 2)
        self.assertEqual(rule["kb"], 500000)
        self.assertEqual(rule["examples"], ["/fixture/cache"])


if __name__ == "__main__":
    unittest.main()
