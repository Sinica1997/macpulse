// Compile with HomebrewModel.swift; uses a temporary fake brew, never a real installation.
import Foundation

@main
struct HomebrewModelTests {
    static func check(_ condition: Bool, _ message: String) {
        if !condition { fatalError(message) }
    }

    static func main() throws {
        let metadata: [String: Any] = [
            "formulae": [["name": "alpha", "full_name": "example/tools/alpha", "tap": "example/tools",
                          "versions": ["stable": "2.0"], "revision": 1, "pinned": true,
                          "dependencies": ["openssl@3"], "linked_keg": "1.5",
                          "installed": [["version": "1.0", "installed_on_request": true],
                                        ["version": "1.5", "installed_on_request": false]]]],
            "casks": [["token": "beta", "full_token": "beta", "name": ["Beta App"],
                       "version": "3.0", "installed": "2.0", "artifacts": [["app": ["Beta.app"]]]]]
        ]
        let encoded = try JSONSerialization.data(withJSONObject: metadata)
        let parsed = try BrewRepository.packages(encoded)
        check(parsed.count == 2, "Both supported package kinds must be decoded")
        let formula = parsed.first { $0.kind == .formula }!
        check(formula.name == "example/tools/alpha", "Tap-qualified names must be retained")
        check(formula.version == "1.5" && formula.availableVersion == "2.0_1", "Installed and available versions must remain distinct")
        check(formula.installedVersions == ["1.0", "1.5"] && formula.pinned && !formula.installedOnRequest, "Formula installation metadata must come from JSON")
        let cask = parsed.first { $0.kind == .cask }!
        check(cask.title == "Beta App" && cask.version == "2.0", "Casks must use brew's installed version")
        check(cask.installedVersions == ["2.0"], "Cask content directories must not become versions")

        let available = BrewPackage.from(["name": "gamma", "versions": ["stable": "1.0"], "installed": []], kind: .formula)!
        check(!available.installed && available.version == "1.0", "Uninstalled search results must remain uninstalled")
        for invalid in ["--force", "../alpha", "owner//alpha", "alpha;touch", "alpha\nbeta", "alpha beta", "$(id)"] {
            check(!BrewCommand.validPackage(invalid), "Unsafe package argument accepted: " + invalid)
        }
        check(BrewCommand.validPackage("example/tools/openssl@3"), "Valid fully qualified package rejected")
        check(BrewCommand.validTap("example/tools") && !BrewCommand.validTap("example/tools/alpha"), "Tap validation must require two components")
        check(try BrewCommand.uninstall(cask, zap: true).arguments() == ["uninstall", "--cask", "--zap", "beta"], "Zap must remain an explicit Cask option")
        check(try BrewCommand.cleanup(preview: true).arguments() == ["cleanup", "--dry-run"], "Cleanup preview must be non-mutating")
        check(!BrewCommand.cleanup(preview: true).mutates && BrewCommand.cleanup(preview: false).mutates, "Preview and execution have different effects")

        let outdated = try JSONSerialization.data(withJSONObject: ["formulae": [["name": "alpha", "current_version": "2.0"]], "casks": [["name": "beta", "current_version": "3.0"]]])
        let versions = try BrewRepository.outdated(outdated)
        check(versions["formula:alpha"] == "2.0" && versions["cask:beta"] == "3.0", "Updates must keep package kind identity")
        do {
            _ = try BrewRepository.packages(Data("{}".utf8))
            fatalError("Malformed installed-package JSON was accepted")
        } catch BrewFailure.message { }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("macpulse-homebrew-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try encoded.write(to: root.appendingPathComponent("packages.json"))
        let executable = root.appendingPathComponent("brew")
        let fixture = """
        #!/bin/sh
        if [ "$1" != info ] || [ "$2" != --installed ] || [ "$3" != --json=v2 ] || [ "$#" != 3 ]; then
          echo 'Unexpected command' >&2
          exit 9
        fi
        exec /bin/cat "${0%/*}/packages.json"
        """
        try fixture.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let repository = BrewRepository(installation: BrewInstallation(executable: executable.path, prefix: root.path))
        let installed = try repository.installed()
        check(installed.count == 2, "Repository must retrieve installed packages through one public brew info command")
        check(installed.first { $0.kind == .formula }?.path == root.path + "/Cellar/alpha", "Display location must respect the installation prefix")
        check(repository.searchCatalog("alpha", kinds: [.formula, .cask]).missing.count == 2, "Search must delegate both kinds to brew search")
        print("Homebrew JSON and command tests passed")
    }
}
