"""Cleanup rule patterns: invalid wildcards are refused on save and skipped while matching."""
import fnmatch
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest import mock

SPEC = importlib.util.spec_from_file_location("macpulse_cleanup_rules", Path(__file__).resolve().parents[1] / "macpulse.py")
mp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mp)


class CleanupRuleTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix="macpulse-rules-")
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.hints = self.root / "hints.json"
        patch = mock.patch.multiple(mp, APP_DIR=folder.name, HINTS_PATH=str(self.hints))
        patch.start()
        self.addCleanup(patch.stop)

    def test_reversed_bracket_range_is_refused_on_save(self):
        for path in ("~/x[z-a]", "*/cache[9-0]/tmp", "/data/[b-a]*"):
            with self.subTest(path=path), self.assertRaisesRegex(RuntimeError, "路径写法无效"):
                mp.save_hint_rules({"rules": [{"path": "~/fine", "name": "正常"}, {"path": path, "name": "坏规则"}]})
            self.assertFalse(self.hints.exists(), "nothing is written when one rule is refused")
        # Ranges in the right order, negation and an unclosed bracket (a literal character) are all valid.
        accepted = ["~/cache[0-9]", "*/[!a]tmp", "~/odd[", "/data/a[]b"]
        mp.save_hint_rules({"rules": [{"path": path, "name": "规则 %d" % index} for index, path in enumerate(accepted)]})
        self.assertEqual([rule["path"] for rule in mp.load_hint_rules()[0]], accepted)

    def test_invalid_pattern_already_on_disk_is_skipped_instead_of_breaking_every_report(self):
        self.hints.write_text(json.dumps({"version": 1, "rules": [
            {"path": "/fixture/x[z-a]", "name": "坏规则", "enabled": True},
            {"path": "/fixture/cache*", "name": "缓存", "note": "可删", "enabled": True}]}))
        cur = {"/fixture/cache-a": (500000, 0), "/fixture/xa": (500000, 0), "/fixture/cache-file": (900000, 1),
               "/fixture/cache-small": (10, 0)}
        self.assertEqual(mp.match_hints(cur, 1000), [["/fixture/cache-a", 500000, "缓存", "可删", "其他"]])
        self.assertIsNone(mp.hint_matcher("/fixture/x[z-a]"))

    def test_matching_agrees_with_fnmatch_and_the_first_matching_rule_wins(self):
        home = os.path.expanduser("~")
        patterns = ["~/Library/Caches/*", "*/node_modules", "~/.cache", "/opt/data[0-9]", "*/[!.]build", "~/Lib*"]
        paths = [home + "/Library/Caches/com.example", home + "/Library/Caches", home + "/.cache", home + "/.cachex",
                 "/opt/data7", "/opt/datax", "/src/app/build", "/src/app/.build", home + "/project/node_modules",
                 home + "/Library", "/Users/Shared/x"]
        for pattern in patterns:
            match = mp.hint_matcher(pattern)
            for path in paths:
                with self.subTest(pattern=pattern, path=path):
                    self.assertEqual(bool(match(path)), fnmatch.fnmatchcase(path, os.path.expanduser(pattern)))
        self.hints.write_text(json.dumps({"version": 1, "rules": [
            {"path": "~/Library/Caches/*", "name": "应用缓存", "category": "应用"},
            {"path": "~/Lib*", "name": "资源库", "category": "系统与个人"},
            {"path": "*/node_modules", "name": "依赖", "category": "开发工具"},
            {"path": "~/hidden", "name": "已停用", "enabled": False}]}))
        cur = {home + "/Library/Caches/com.example": (300000, 0), home + "/Library": (900000, 0),
               home + "/project/node_modules": (400000, 0), home + "/.tool/node_modules": (700000, 0),
               home + "/hidden": (800000, 0)}
        with mock.patch.object(mp, "is_project_node_modules", side_effect=lambda path: "/.tool/" not in path):
            hits = mp.match_hints(cur, 1000)
        self.assertEqual(hits, [[home + "/Library", 900000, "资源库", "", "系统与个人"],
                                [home + "/project/node_modules", 400000, "依赖", "", "开发工具"],
                                [home + "/Library/Caches/com.example", 300000, "应用缓存", "", "应用"]])


if __name__ == "__main__":
    unittest.main()
