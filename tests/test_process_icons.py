"""Exercise production legacy-event application lookup without current PID attribution."""
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest


PROJECT = Path(__file__).resolve().parents[1]


class ProcessIconTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which("swiftc"), "requires macOS Swift")
    def test_installed_app_aliases_helper_roles_ambiguity_and_cache(self):
        source = (PROJECT / "app/main.swift").read_text()
        helpers = source[source.index("final class ProcessApplicationIndex {"):source.index("final class AppDelegate:")]
        with tempfile.TemporaryDirectory(prefix="macpulse-icons-") as directory:
            root = Path(directory).resolve()
            applications = root / "Applications"
            applications.mkdir()

            def app(name, **info):
                bundle = applications / name
                contents = bundle / "Contents"
                contents.mkdir(parents=True)
                (contents / "Info.plist").write_bytes(plistlib.dumps(info))
                return bundle

            app("ChatGPT.app", CFBundleName="ChatGPT")
            lark = app("Vendor/Lark.app", CFBundleDisplayName="飞书", CFBundleName="Feishu", CFBundleExecutable="Lark")
            app("Visual Studio Code.app", CFBundleName="Code")
            app("Microsoft Edge.app", CFBundleName="Microsoft Edge")
            app("Code Helper.app", CFBundleName="Code Helper")
            app("Other One.app", CFBundleName="Duplicate")
            app("Other Two.app", CFBundleName="Duplicate")
            # Embedded helpers carry the outer app's icon, even when their names differ.
            nested = lark / "Contents/Frameworks/Private Helper.app/Contents"
            nested.mkdir(parents=True)
            (nested / "Info.plist").write_bytes(plistlib.dumps({"CFBundleName": "Private Helper"}))
            framework = applications / "ChatGPT.app/Contents/Frameworks/Codex Framework.framework"
            framework.mkdir(parents=True)
            # Real frameworks expose Resources/Helpers through symlinks alongside Versions.
            # Skipping descendants on a symlink can incorrectly skip the next real directory.
            (framework / "Resources").symlink_to("Versions/Current/Resources")
            codex = framework / "Versions/123/Helpers/Codex (Renderer).app/Contents"
            codex.mkdir(parents=True)
            (codex / "Info.plist").write_bytes(plistlib.dumps({"CFBundleName": "Codex (Renderer)"}))
            (framework / "Versions/123/Resources").mkdir()
            (framework / "Versions/Current").symlink_to("123")
            (framework / "Helpers").symlink_to("Versions/Current/Helpers")

            fixture = r'''
import Foundation
''' + helpers + r'''
let root = URL(fileURLWithPath: CommandLine.arguments[1])
let index = ProcessApplicationIndex(roots: [root])
let now = Date(timeIntervalSince1970: 1_800_000_000)
func expect(_ name: String, _ path: String?) {
    let result = index.applicationPath(for: name, at: now)
    assert(result == path.map { root.appendingPathComponent($0).path }, "\(name): \(String(describing: result))")
}
expect("Codex (Renderer)", "ChatGPT.app")
expect("Lark Helper (Renderer)", "Vendor/Lark.app")
expect("Code Helper (Renderer)", "Visual Studio Code.app")
expect("Microsoft Edge Helper (Aperitif Renderer)", "Microsoft Edge.app")
expect("飞书", "Vendor/Lark.app")
expect("Feishu", "Vendor/Lark.app")
expect("  lArK  ", "Vendor/Lark.app")
expect("Visual Studio Code", "Visual Studio Code.app")
expect("Code Helper", "Code Helper.app") // exact alias takes priority over role stripping
expect("Duplicate", nil) // ambiguous aliases cannot choose an unrelated app
expect("Private Helper", "Vendor/Lark.app") // embedded helpers use the outer app's icon
expect("VTDecoderXPCService", nil)
expect("LarkSomething", nil) // no arbitrary prefix matching
expect(String(repeating: "x", count: 257), nil)
let fresh = root.appendingPathComponent("Fresh.app/Contents")
try! FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
try! PropertyListSerialization.data(fromPropertyList: ["CFBundleName": "Fresh"], format: .xml, options: 0)
    .write(to: fresh.appendingPathComponent("Info.plist"))
assert(index.applicationPath(for: "Fresh", at: now.addingTimeInterval(59)) == nil)
assert(index.applicationPath(for: "Fresh", at: now.addingTimeInterval(61)) == root.appendingPathComponent("Fresh.app").path)
print("legacy application icons passed")
'''
            swift, binary = root / "main.swift", root / "icon-test"
            swift.write_text(fixture)
            build = subprocess.run(["swiftc", "-swift-version", "5", "-module-cache-path", str(root / "cache"),
                                    "-o", str(binary), str(swift)], capture_output=True, text=True, timeout=120)
            self.assertEqual(build.returncode, 0, build.stderr)
            result = subprocess.run([str(binary), str(applications)], capture_output=True, text=True, timeout=20)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("legacy application icons passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
