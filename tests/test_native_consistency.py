"""Constants that the native app mirrors from the Python backend must stay in step."""
import importlib.util
import json
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("macpulse_consistency", ROOT / "macpulse.py")
mp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mp)
NATIVE = ROOT / "app" / "native"


def swift_string_list(source, declaration):
    """The string literals of `declaration = [ ... ]` in a Swift source."""
    match = re.search(re.escape(declaration) + r"\s*=\s*\[(.*?)\]", source, re.S)
    if not match:
        raise AssertionError("declaration not found: " + declaration)
    return json.loads("[" + match.group(1) + "]")


class NativeConsistencyTests(unittest.TestCase):
    def test_cleanup_categories_are_listed_in_the_backend_order(self):
        source = (NATIVE / "Pages/Cleanup/CleanupModel.swift").read_text()
        self.assertEqual(swift_string_list(source, "static let categoryOrder"), mp.RULE_CATEGORIES)

    def test_the_app_only_calls_backend_commands_that_exist(self):
        source = (NATIVE / "Core/Backend.swift").read_text()
        allowed = swift_string_list(source, "static let allowed: Set<String>")
        parser = mp.build_parser() if hasattr(mp, "build_parser") else None
        commands = set()
        if parser is not None:
            for action in parser._subparsers._group_actions:
                commands.update(action.choices)
        else:
            commands = set(re.findall(r'sub\.add_parser\("([a-z-]+)"', (ROOT / "macpulse.py").read_text()))
        self.assertTrue(commands, "no backend commands found")
        self.assertFalse(set(allowed) - commands, "the app allows commands the backend does not have")

    def test_monitor_cards_match_the_backend_list(self):
        source = (NATIVE / "Core/Samples.swift").read_text() + (NATIVE / "Core/Config.swift").read_text()
        cases = re.search(r"enum Metric: String, CaseIterable[^{]*\{\s*case ([^\n]+)", source)
        self.assertIsNotNone(cases, "Metric enum not found")
        names = [name.strip() for name in cases.group(1).split(",")]
        self.assertEqual(sorted(names), sorted(mp.PERF_CARDS))


if __name__ == "__main__":
    unittest.main()
