"""An executable update must refresh launchd even when its plist is unchanged."""
import argparse
import contextlib
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import macpulse


class InstallUpdateTests(unittest.TestCase):
    def test_updated_executable_reloads_job_but_unchanged_install_does_not(self):
        with tempfile.TemporaryDirectory() as temporary, contextlib.ExitStack() as stack:
            root = Path(temporary)
            app = root / "Applications/MacPulse.app"
            executable = app / "Contents/MacOS/MacPulse"
            executable.parent.mkdir(parents=True)
            executable.write_bytes(b"first build")
            script = root / "macpulse.py"
            script.write_text("# fixture\n")
            constants = {
                "AGENT_APP": str(app), "AGENT_EXE": str(executable),
                "APP_DIR": str(root / "data"), "APP_PATHS_FILE": str(root / "data/app.json"),
                "LOG_DIR": str(root / "logs"), "LOG_PATH": str(root / "logs/macpulse.log"),
                "PLIST_PATH": str(root / "local.macpulse.plist"), "SCRIPT_PATH": str(script),
                "LINK_PATH": str(root / "macpulse"),
            }
            for name, value in constants.items():
                stack.enter_context(patch.object(macpulse, name, value))
            for name, value in {
                "migrate_storage": [], "migrate_old_install": [], "relocate_derived_files": None,
                "build_monitor": False, "build_watcher": False, "remove_old_apps": [],
                "remove_watch_agent": None, "agent_loaded": True,
                "load_config": {"scan_interval_hours": 12, "alert_free_gb": 20, "alert_growth_gb": 2},
            }.items():
                stack.enter_context(patch.object(macpulse, name, return_value=value))
            builder = stack.enter_context(patch.object(macpulse, "build_agent_app", return_value=str(executable)))
            runner = stack.enter_context(patch.object(macpulse.subprocess, "run"))
            runner.return_value.returncode = 0
            args = argparse.Namespace(hours=None, python="/usr/bin/python3", link_cli=False)
            stack.enter_context(contextlib.redirect_stdout(io.StringIO()))

            self.assertEqual(macpulse.cmd_install(args), 0)  # Establish the existing plist.
            original_plist = Path(macpulse.PLIST_PATH).read_bytes()
            runner.reset_mock()

            def rebuild(_python):
                executable.write_bytes(b"updated build")
                return str(executable)

            builder.side_effect = rebuild
            self.assertEqual(macpulse.cmd_install(args), 0)
            self.assertEqual(Path(macpulse.PLIST_PATH).read_bytes(), original_plist)
            self.assertEqual([call.args[0][1] for call in runner.call_args_list], ["bootout", "bootstrap"])

            builder.side_effect = None
            runner.reset_mock()
            self.assertEqual(macpulse.cmd_install(args), 0)
            runner.assert_not_called()
