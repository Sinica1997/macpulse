"""No-change installs preserve the signed bundle; failed builds never replace it."""
import argparse
import concurrent.futures
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import types
import unittest
from unittest import mock

SPEC = importlib.util.spec_from_file_location('macpulse_app_build', Path(__file__).resolve().parents[1] / 'macpulse.py')
mp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mp)


class AppBuildTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='macpulse-app-build-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.source = self.root / 'source'
        self.source.mkdir()
        # The app is built from every Swift file under app/native plus the shared hardware sensors.
        self.native = self.source / 'app' / 'native'
        (self.native / 'App').mkdir(parents=True)
        (self.native / 'Core').mkdir()
        self.swift = self.native / 'App' / 'main.swift'
        self.swift.write_text('print("fixture GUI")')
        self.core = self.native / 'Core' / 'Store.swift'
        self.core.write_text('let fixtureCore = 1')
        self.hardware = self.source / 'app' / 'HardwareSensors.swift'
        self.hardware.write_text('let fixtureSensors = 1')
        self.script = self.source / 'macpulse.py'
        self.script.write_text('# fixture python')
        self.icon = self.source / 'AppIcon.icns'
        self.icon.write_bytes(b'fixture icon')
        self.notice = self.source / 'THIRD_PARTY_NOTICES.txt'
        self.notice.write_text('fixture notices')
        self.app = self.root / 'Applications' / 'MacPulse.app'
        self.exe = self.app / 'Contents' / 'MacOS' / 'MacPulse'
        self.cache = self.root / 'Caches'
        self.data = self.root / 'Data'
        self.data.mkdir()
        self.signing_config = self.data / 'signing.json'
        self.signing_config.write_text('{"identity":"fixture"}')
        self.version = 'Apple Swift fixture version 1'
        self.identity = {'certificate_sha256': 'fixture-identity', 'policy': 1}
        self.verify_success = True
        self.events = []
        self.signing = types.ModuleType('macpulse_signing')
        self.signing.prepare_signing = mock.Mock()
        self.signing.signing_fingerprint = mock.Mock(side_effect=lambda **kwargs: dict(self.identity))
        self.signing.sign_app = mock.Mock(side_effect=self.sign)
        patchers = [mock.patch.multiple(mp, APP_SRC=str(self.swift), APP_SRC_DIR=str(self.native), HARDWARE_SRC=str(self.hardware),
            SCRIPT_PATH=str(self.script), ICON_ICNS=str(self.icon),
            AGENT_APP=str(self.app), AGENT_EXE=str(self.exe), CACHE_DIR=str(self.cache), APP_DIR=str(self.data),
            APP_PATHS_FILE=str(self.data / 'app.json'), PLIST_PATH=str(self.root / 'LaunchAgents' / 'scan.plist'),
            WATCH_PLIST_PATH=str(self.root / 'LaunchAgents' / 'watch.plist'), LSREGISTER='/fixture/lsregister'),
            mock.patch.dict(sys.modules, {'macpulse_signing': self.signing}),
            mock.patch.object(mp.shutil, 'which', return_value='/fixture/swiftc'),
            mock.patch.object(mp.subprocess, 'run', side_effect=self.run_process),
            mock.patch.object(mp, '_agent_swap_bundle', side_effect=self.swap)]
        for patcher in patchers:
            patcher.start()
            self.addCleanup(patcher.stop)
        self.compile = mock.patch.object(mp, 'compile_app_binary', side_effect=self.compile_binary)
        self.compiler = self.compile.start()
        self.addCleanup(self.compile.stop)
        self.env = mock.patch.dict(os.environ)
        self.env.start()
        self.addCleanup(self.env.stop)
        for key in ('MACPULSE_DIR', 'MACPULSE_CACHE_DIR', 'MACPULSE_LOG_DIR'):
            os.environ.pop(key, None)

    def run_process(self, args, **kwargs):
        if args[0] == '/fixture/swiftc':
            return subprocess.CompletedProcess(args, 0, self.version, '')
        if args[:2] == ['/usr/bin/codesign', '--verify']:
            self.events.append(('verify', args[-1]))
            return subprocess.CompletedProcess(args, 0 if self.verify_success else 1, '', '')
        return subprocess.CompletedProcess(args, 0, '', '')

    def compile_binary(self, python, out):
        self.events.append(('compile', out))
        Path(out).write_bytes(self.swift.read_bytes())
        Path(out).chmod(0o755)
        return True

    def sign(self, app, existing_app=None):
        self.events.append(('sign', app))
        signature = Path(app) / 'Contents' / '_CodeSignature'
        signature.mkdir()
        (signature / 'CodeResources').write_text('fixture signature')
        if existing_app:
            self.assertTrue(self.exe.exists(), 'existing app remains intact during staging/signing')

    def swap(self, candidate, installed):
        self.events.append(('swap', candidate))
        backup = str(installed) + '.test-backup'
        os.replace(installed, backup)
        os.replace(candidate, installed)
        os.replace(backup, candidate)

    def build(self):
        return mp.build_agent_app('/usr/bin/python3')

    def manifest(self):
        return self.cache / 'build' / 'agent-build.json'

    def test_parallel_installers_serialize_the_entire_build_and_release_after_failure(self):
        entered, release, second_entered = threading.Event(), threading.Event(), threading.Event()
        calls = []
        def locked(python):
            calls.append(python)
            if python == 'first':
                entered.set()
                if not release.wait(2):
                    raise AssertionError('fixture did not release the first installer')
                raise RuntimeError('fixture build failed')
            second_entered.set()
            return 'second result'
        with mock.patch.object(mp, '_build_agent_app_locked', side_effect=locked), concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            first = pool.submit(mp.build_agent_app, 'first')
            self.assertTrue(entered.wait(1))
            second = pool.submit(mp.build_agent_app, 'second')
            try:
                self.assertFalse(second_entered.wait(.05), 'second installer must wait until preparation/build/commit finishes')
            finally:
                release.set()
            with self.assertRaises(RuntimeError):
                first.result(timeout=2)
            self.assertEqual(second.result(timeout=2), 'second result')
        self.assertEqual(calls, ['first', 'second'])
        self.assertTrue((self.cache / 'build' / 'agent-build.lock').is_file())

    def test_unchanged_install_skips_compile_sign_and_bundle_writes(self):
        self.assertEqual(self.build(), str(self.exe))
        before = mp._agent_bundle_digest(str(self.app))
        modified = self.exe.stat().st_mtime_ns
        self.events.clear()
        self.assertEqual(self.build(), str(self.exe))
        self.assertEqual(self.compiler.call_count, 1)
        self.assertEqual(self.signing.sign_app.call_count, 1)
        self.assertEqual(mp._agent_bundle_digest(str(self.app)), before)
        self.assertEqual(self.exe.stat().st_mtime_ns, modified)
        self.assertEqual(self.events, [('verify', str(self.app))])
        self.assertEqual(self.signing_config.read_text(), '{"identity":"fixture"}')

    def test_python_html_and_interpreter_changes_do_not_rebuild(self):
        self.build()
        self.script.write_text('# changed python implementation')
        (self.source / 'report_template.html').write_text('<p>changed HTML</p>')
        mp.build_agent_app('/different/python')
        self.assertEqual(self.compiler.call_count, 1)
        self.assertEqual(self.signing.sign_app.call_count, 1)

    def test_native_resources_compiler_info_and_identity_invalidate_cache(self):
        self.build()
        changes = [lambda: self.swift.write_text('print("changed GUI")'),
            lambda: self.core.write_text('let fixtureCore = 2'),
            lambda: self.hardware.write_text('let fixtureSensors = 2'),
            lambda: (self.native / 'Core' / 'Added.swift').write_text('let fixtureAdded = 1'),
            lambda: (self.native / 'Core' / 'Added.swift').rename(self.native / 'Core' / 'Renamed.swift'),
            lambda: self.icon.write_bytes(b'changed icon'), lambda: self.notice.write_text('changed notice'),
            lambda: setattr(self, 'version', 'Apple Swift fixture version 2'),
            lambda: self.identity.update(certificate_sha256='different-identity'),
            lambda: os.environ.update(MACPULSE_DIR=str(self.data))]
        for count, change in enumerate(changes, 2):
            change()
            with self.subTest(change=count):
                self.build()
                self.assertEqual(self.compiler.call_count, count)
                self.assertEqual(self.signing.sign_app.call_count, count)

    def test_corrupted_bundle_is_rebuilt_instead_of_trusting_manifest(self):
        self.build()
        self.exe.write_text('corrupted executable')
        self.build()
        self.assertEqual(self.compiler.call_count, 2)
        self.assertEqual(self.exe.read_text(), self.swift.read_text())

    def test_compile_failure_or_headless_result_preserves_existing_app_and_manifest(self):
        self.build()
        original, manifest = mp._agent_bundle_digest(str(self.app)), self.manifest().read_bytes()
        self.swift.write_text('changed source')
        for failure in (None, False, RuntimeError('compiler fixture failed')):
            with self.subTest(failure=failure):
                if isinstance(failure, Exception):
                    self.compiler.side_effect = failure
                else:
                    self.compiler.side_effect = None
                    self.compiler.return_value = failure
                with self.assertRaises(RuntimeError):
                    self.build()
                self.assertEqual(mp._agent_bundle_digest(str(self.app)), original)
                self.assertEqual(self.manifest().read_bytes(), manifest)

    def test_signing_prepare_sign_and_verify_failures_preserve_existing_app(self):
        self.build()
        original = mp._agent_bundle_digest(str(self.app))
        self.swift.write_text('changed source')
        self.signing.prepare_signing.side_effect = RuntimeError('identity missing')
        with self.assertRaises(RuntimeError):
            self.build()
        self.signing.prepare_signing.side_effect = None
        self.signing.sign_app.side_effect = RuntimeError('signing failed')
        with self.assertRaises(RuntimeError):
            self.build()
        self.signing.sign_app.side_effect = self.sign
        self.verify_success = False
        with self.assertRaises(RuntimeError):
            self.build()
        self.assertEqual(mp._agent_bundle_digest(str(self.app)), original)
        self.assertFalse(any(event[0] == 'swap' for event in self.events))

    def test_cache_commit_failure_rolls_back_the_bundle_exchange(self):
        self.build()
        original, manifest = mp._agent_bundle_digest(str(self.app)), self.manifest().read_bytes()
        self.swift.write_text('changed source')
        actual_replace = os.replace
        def replace(source, destination):
            if str(destination) == str(self.manifest()):
                raise OSError('fixture manifest commit failed')
            actual_replace(source, destination)
        with mock.patch.object(mp.os, 'replace', side_effect=replace), self.assertRaises(OSError):
            self.build()
        self.assertEqual(mp._agent_bundle_digest(str(self.app)), original)
        self.assertEqual(self.manifest().read_bytes(), manifest)

    def test_install_failure_leaves_paths_and_launchd_configuration_untouched(self):
        paths = self.data / 'app.json'
        paths.write_text('{"script":"old script"}')
        plist = Path(mp.PLIST_PATH)
        plist.parent.mkdir()
        plist.write_text('existing launchd configuration')
        args = argparse.Namespace(hours=None, python='/usr/bin/python3', link_cli=False)
        with mock.patch.object(mp, 'migrate_storage', return_value=[]), mock.patch.object(mp, 'migrate_old_install', return_value=[]), \
                mock.patch.object(mp, 'relocate_derived_files'), mock.patch.object(mp, 'load_config', return_value=dict(mp.DEFAULT_CONFIG)), \
                mock.patch.object(mp, 'build_agent_app', return_value=None), mock.patch.object(mp, 'build_monitor') as monitor, \
                mock.patch.object(mp, 'build_watcher') as watcher, contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(mp.cmd_install(args), 1)
        monitor.assert_not_called()
        watcher.assert_not_called()
        self.assertEqual(paths.read_text(), '{"script":"old script"}')
        self.assertEqual(plist.read_text(), 'existing launchd configuration')


@unittest.skipUnless(sys.platform == 'darwin', 'macOS atomic directory exchange')
class AtomicBundleSwapTests(unittest.TestCase):
    def test_actual_swap_exchanges_complete_directories(self):
        with tempfile.TemporaryDirectory(prefix='macpulse-swap-') as temporary:
            old, new = Path(temporary) / 'old.app', Path(temporary) / 'new.app'
            old.mkdir()
            new.mkdir()
            (old / 'identity').write_text('old signing identity')
            (new / 'identity').write_text('new signing identity')
            mp._agent_swap_bundle(str(new), str(old))
            self.assertEqual((old / 'identity').read_text(), 'new signing identity')
            self.assertEqual((new / 'identity').read_text(), 'old signing identity')

    def test_failed_actual_swap_preserves_installed_directory(self):
        with tempfile.TemporaryDirectory(prefix='macpulse-swap-') as temporary:
            installed = Path(temporary) / 'installed.app'
            installed.mkdir()
            (installed / 'identity').write_text('old signing identity')
            with self.assertRaises(OSError):
                mp._agent_swap_bundle(str(Path(temporary) / 'missing.app'), str(installed))
            self.assertEqual((installed / 'identity').read_text(), 'old signing identity')


class StrictCompilerTests(unittest.TestCase):
    def test_missing_swift_compiler_fails_without_trying_clang(self):
        with mock.patch.object(mp.shutil, 'which', return_value=None), mock.patch.object(mp.subprocess, 'run') as run:
            with self.assertRaises(RuntimeError):
                mp.compile_app_binary('/usr/bin/python3', '/fixture/output')
        run.assert_not_called()


if __name__ == '__main__':
    unittest.main()
