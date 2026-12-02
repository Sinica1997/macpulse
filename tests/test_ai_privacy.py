"""A fresh checkout must not offer or invoke an undisclosed AI provider."""
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import macpulse


class AIPrivacyTests(unittest.TestCase):
    def test_performance_power_respects_hardware_and_trend_switches(self):
        snapshot = {
            "now": {"cpu": {"total_percent": 25}, "system_power_watts": 18.5},
            "last_5_minutes": {"cpu_percent": {"avg": 20},
                               "system_power_watts": {"avg": 17, "max": 23}},
        }
        filtered = macpulse.perf_filter(snapshot, {"hardware": False})
        self.assertNotIn("system_power_watts", filtered["now"])
        self.assertNotIn("system_power_watts", filtered["last_5_minutes"])
        self.assertEqual(filtered["now"]["cpu"]["total_percent"], 25)
        self.assertEqual(snapshot["now"]["system_power_watts"], 18.5)
        enabled = macpulse.perf_filter(snapshot, {"hardware": True, "trend": False})
        self.assertEqual(enabled["now"]["system_power_watts"], 18.5)
        self.assertNotIn("last_5_minutes", enabled)

    def test_fresh_configuration_cannot_send_analysis(self):
        with tempfile.TemporaryDirectory() as temporary, \
                patch.object(macpulse, "AI_CONFIG_PATH", str(Path(temporary) / "ai.json")), \
                patch.object(macpulse, "ai_invoke") as invoke, \
                patch.object(macpulse, "key_get") as key_get:
            public = macpulse.ai_public_config()
            self.assertEqual(public["endpoints"], [])
            self.assertIsNone(public["builtin"])
            with self.assertRaisesRegex(RuntimeError, "还没有可用"):
                macpulse.ai_call([{"role": "user", "content": "private path"}], None)
            invoke.assert_not_called()
            key_get.assert_not_called()
            self.assertEqual(list(Path(temporary).iterdir()), [])

    def test_saved_custom_endpoint_remains_an_explicit_user_choice(self):
        with patch.object(macpulse, "ai_load", return_value={"strategy": "failover", "endpoints": [
            {"id": "user-service", "enabled": False, "base_url": "https://example.com/v1", "model": "custom"}
        ]}), patch.object(macpulse, "ai_invoke") as invoke:
            public = macpulse.ai_public_config()
            self.assertEqual(public["endpoints"][0]["base_url"], "https://example.com/v1")
            with self.assertRaisesRegex(RuntimeError, "还没有可用"):
                macpulse.ai_call([], None)
            invoke.assert_not_called()


if __name__ == "__main__":
    unittest.main()
