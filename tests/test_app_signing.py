"""Update identity, trust boundaries, and failures without touching real keychains."""
import base64
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


SPEC = importlib.util.spec_from_file_location("macpulse_signing_test", Path(__file__).resolve().parents[1] / "macpulse_signing.py")
signing = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(signing)


class SigningTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="macpulse-signing-test-")
        self.addCleanup(temporary.cleanup)
        self.path = Path(temporary.name) / "signing.json"
        patch = mock.patch.object(signing, "config_path", return_value=self.path)
        patch.start()
        self.addCleanup(patch.stop)
        certificate = b"public certificate fixture"
        self.config = {"schema": 1, "identifier": signing.IDENTIFIER,
                       "identity": hashlib.sha1(certificate).hexdigest().upper(),
                       "certificate": base64.b64encode(certificate).decode(),
                       "keychain": "/fixture/login.keychain-db", "ready": True}

    def save(self, **changes):
        config = dict(self.config, **changes)
        self.path.write_text(json.dumps(config))
        return config

    def test_install_does_not_implicitly_create_or_trust_identity(self):
        with mock.patch.object(signing, "_run") as run:
            with self.assertRaisesRegex(RuntimeError, "signing setup --trust"):
                signing.prepare_signing()
        run.assert_not_called()
        self.assertFalse(self.path.exists())

    def test_lost_private_key_never_regenerates_identity(self):
        self.save()
        before = self.path.read_bytes()
        with mock.patch.object(signing, "_available", return_value=False), \
                mock.patch.object(signing, "_run") as run:
            with self.assertRaisesRegex(RuntimeError, "不会自动生成新身份"):
                signing.prepare_signing(allow_create=True, allow_trust=True)
        run.assert_not_called()
        self.assertEqual(self.path.read_bytes(), before)

    def test_dangling_config_link_cannot_trigger_identity_creation(self):
        self.path.symlink_to(self.path.parent / "missing.json")
        with mock.patch.object(signing, "_run") as run:
            with self.assertRaisesRegex(RuntimeError, "符号链接"):
                signing.prepare_signing(allow_create=True, allow_trust=True)
        run.assert_not_called()

    def test_status_reports_conflict_with_installed_identity(self):
        self.save()
        with mock.patch.object(signing, "_existing_identity", return_value={"identity": "B" * 40}), \
                mock.patch.object(signing, "_available", return_value=True):
            result = signing.status("/fixture/MacPulse.app")
        self.assertFalse(result["available"])
        self.assertIn("证书不一致", result["error"])

    def test_pinned_identity_remains_readable_without_certificate_chain_service(self):
        display = 'Authority=(unavailable)\ndesignated => ' + signing._requirement(self.config["identity"]) + '\n'
        with tempfile.TemporaryDirectory() as app, mock.patch.object(signing, "_run", return_value=subprocess.CompletedProcess([], 0, "", display)) as run:
            identity = signing._existing_identity(app)
        self.assertEqual(identity["identity"], self.config["identity"])
        self.assertEqual(run.call_count, 1, "explicit pinned DR needs no certificate export")

    def test_untrusted_identity_does_not_count_as_ready(self):
        self.save()
        output = f'  1) {self.config["identity"]} "MacPulse Local Updates" (CSSMERR_TP_NOT_TRUSTED)\n  0 valid identities found\n'
        def run(args, **kwargs):
            return subprocess.CompletedProcess(args, 0, "0 valid identities found" if "-v" in args else output, "")
        with mock.patch.object(signing, "_run", side_effect=run) as calls:
            self.assertFalse(signing.status()["available"])
            with self.assertRaisesRegex(RuntimeError, "一次代码签名信任确认"):
                signing.prepare_signing()
        self.assertTrue(all(call.args[0][1] == "find-identity" for call in calls.call_args_list))

    def test_restored_wrong_config_cannot_replace_installed_signer(self):
        self.save()
        with mock.patch.object(signing, "_existing_identity", return_value={"identity": "B" * 40}), \
                mock.patch.object(signing, "_available") as available:
            with self.assertRaisesRegex(RuntimeError, "证书不一致"):
                signing.prepare_signing(existing_app="/fixture/MacPulse.app")
        available.assert_not_called()

    def test_explicit_trust_is_limited_to_user_code_signing(self):
        config = self.save(ready=False)
        commands = []
        def run(args, **kwargs):
            commands.append(args)
            if args[1] == "add-trusted-cert":
                self.assertEqual(Path(args[-1]).read_bytes(), base64.b64decode(config["certificate"]))
            return subprocess.CompletedProcess(args, 0, "", "")
        with mock.patch.object(signing, "_run", side_effect=run):
            signing._trust_for_signing(config)
        self.assertEqual(len(commands), 1)
        self.assertEqual(commands[0][1:-1], ["add-trusted-cert", "-r", "trustRoot", "-p", "codeSign", "-k", config["keychain"]])
        self.assertNotIn("-d", commands[0])
        self.assertNotIn("ssl", commands[0])

    def test_wrong_certificate_cannot_change_trust(self):
        config = self.save(certificate=base64.b64encode(b"another certificate").decode())
        with mock.patch.object(signing, "_run") as run:
            with self.assertRaisesRegex(RuntimeError, "指纹不一致"):
                signing._trust_for_signing(config)
        run.assert_not_called()

    def test_failed_private_key_probe_does_not_mark_setup_ready(self):
        self.save(ready=False)
        with mock.patch.object(signing, "_available", return_value=True), \
                mock.patch.object(signing, "_sign", side_effect=RuntimeError("user canceled")):
            with self.assertRaisesRegex(RuntimeError, "user canceled"):
                signing.prepare_signing(allow_create=True)
        self.assertFalse(json.loads(self.path.read_text())["ready"])

    def test_successful_probe_persists_same_identity(self):
        self.save(ready=False)
        with mock.patch.object(signing, "_available", return_value=True), mock.patch.object(signing, "_sign") as sign:
            signing.prepare_signing(allow_create=True)
        self.assertEqual(sign.call_count, 1)
        saved = json.loads(self.path.read_text())
        self.assertTrue(saved["ready"])
        self.assertEqual(saved["identity"], self.config["identity"])

    def test_two_native_versions_share_certificate_requirement(self):
        self.save()
        with mock.patch.object(signing, "_available", return_value=True), \
                mock.patch.object(signing, "_run", return_value=subprocess.CompletedProcess([], 0, "", "")) as run:
            signing.sign_app("/fixture/first.app")
            signing.sign_app("/fixture/second.app")
        commands = [call.args[0] for call in run.call_args_list]
        signs = [command for command in commands if "--sign" in command]
        self.assertEqual(len(signs), 2)
        self.assertEqual(signs[0][signs[0].index("--requirements") + 1], signs[1][signs[1].index("--requirements") + 1])
        for command in signs:
            self.assertEqual(command[command.index("--sign") + 1], self.config["identity"])
            self.assertIn('certificate leaf = H"' + self.config["identity"] + '"', command[command.index("--requirements") + 1])
        self.assertEqual(sum("--verify" in command for command in commands), 2)

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS codesign")
    def test_reads_installed_certificate_signature_without_modifying_app(self):
        app = Path.home() / "Applications/MacPulse.app"
        binary = app / "Contents/MacOS/MacPulse"
        if not binary.is_file():
            self.skipTest("requires an installed MacPulse certificate build")
        before = hashlib.sha256(binary.read_bytes()).hexdigest()
        identity = signing._existing_identity(str(app))
        if identity is None:
            self.skipTest("installed MacPulse uses an ad-hoc signature")
        self.assertEqual(identity["mode"], "existing")
        self.assertRegex(identity["identity"], r"^[A-F0-9]{40}$")
        self.assertTrue(identity["requirement"])
        self.assertEqual(hashlib.sha256(binary.read_bytes()).hexdigest(), before)


if __name__ == "__main__":
    unittest.main()
