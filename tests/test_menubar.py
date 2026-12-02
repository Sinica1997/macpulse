"""Menu bar power settings must survive backend validation and serialization."""
import argparse
import contextlib
import io
import unittest
from unittest.mock import patch

import macpulse


class MenuBarTests(unittest.TestCase):
    def test_old_order_gains_power_without_changing_monitoring_cards(self):
        config = {"menubar_order": ["mem", "cpu"], "perf_order": ["mem", "cpu"]}
        self.assertEqual(macpulse.perf_order(config, "menubar_order")[:2], ["mem", "cpu"])
        self.assertEqual(macpulse.perf_order(config, "menubar_order")[-1], "power")
        self.assertNotIn("power", macpulse.perf_order(config))

    def test_power_supports_order_hiding_and_cycling(self):
        args = argparse.Namespace(items=["menubar_order=power,cpu", "menubar_off=power",
                                         "menubar_cycle_items=power"], json=True, no_report=True)
        with patch.object(macpulse, "load_config", return_value={}), \
                patch.object(macpulse, "save_config") as save, contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(macpulse.cmd_config(args), 0)
        config = save.call_args.args[0]
        self.assertEqual(config["menubar_order"][:2], ["power", "cpu"])
        self.assertEqual(config["menubar_off"], ["power"])
        self.assertEqual(config["menubar_cycle_items"], ["power"])
