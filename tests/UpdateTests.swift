import Foundation
import Darwin

@main
struct UpdateTests {
    static func main() throws {
        UpdateInstaller.runIfRequested()
        try checkVersionsAndReleases()
        try checkArchiveIntegrity()
        try checkInstall(rollback: false)
        try checkInstall(rollback: true)
        try checkNoDowngrade()
        try checkDetachedHelper()
        checkBannerThrottle()
        print("GitHub release selection, integrity, scan locking, atomic installation, rollback and banner checks passed")
    }

    /// 启动横幅：新版本第一次必发；同一版本只在启动时、隔 20 小时以上再发；运行中重复检查不再打扰。
    private static func checkBannerThrottle() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        precondition(UpdateBanner.shouldPost(tag: "v0.2.0", atLaunch: false, lastTag: nil, lastDate: nil, now: now))
        precondition(UpdateBanner.shouldPost(tag: "v0.2.0", atLaunch: false, lastTag: "v0.1.1", lastDate: now, now: now))
        precondition(!UpdateBanner.shouldPost(tag: "v0.2.0", atLaunch: false, lastTag: "v0.2.0", lastDate: now.addingTimeInterval(-86_400 * 3), now: now))
        precondition(!UpdateBanner.shouldPost(tag: "v0.2.0", atLaunch: true, lastTag: "v0.2.0", lastDate: now.addingTimeInterval(-3600), now: now))
        precondition(UpdateBanner.shouldPost(tag: "v0.2.0", atLaunch: true, lastTag: "v0.2.0", lastDate: now.addingTimeInterval(-21 * 3600), now: now))
        precondition(UpdateBanner.shouldPost(tag: "v0.2.0", atLaunch: true, lastTag: "v0.2.0", lastDate: nil, now: now),
                     "Banners recorded by earlier builds without a date must still remind at launch")
    }

    private static func checkVersionsAndReleases() throws {
        let ordered = ["0.1.0-beta.1", "0.1.0-beta.2", "0.1.0-beta.10", "0.1.0-rc.1", "0.1.0", "0.1.1", "0.10.0", "1.0.0"]
        for (a, b) in zip(ordered, ordered.dropFirst()) { precondition(UpdateVersion(a)! < UpdateVersion(b)!, "SemVer order failed for \(a), \(b)") }
        precondition(UpdateVersion("v1.2.3+build.8") == UpdateVersion("1.2.3"))
        for invalid in ["1.2", "01.2.3", "1.2.3-beta.01", "../1.2.3", "1.2.3-", "1.2.3\n"] {
            precondition(UpdateVersion(invalid) == nil, "Invalid version accepted: \(invalid)")
        }
        let releases = try [release("0.2.0-beta.10", beta: true), release("0.1.1"), release("0.3.0", draft: true),
                            release("0.4.0", architecture: "x86_64"), release("0.5.0", host: "example.com")]
        precondition(UpdateRelease.newest(releases, current: "0.1.0-beta.1", architecture: "arm64")?.version == "0.1.1")
        precondition(UpdateRelease.newest(releases, current: "0.1.0", architecture: "arm64")?.version == "0.1.1")
        precondition(UpdateRelease.newest(releases, current: "1.0.0", architecture: "arm64") == nil)
        let beta = try release("0.2.0-beta.10", beta: true)
        precondition(UpdateRelease.newest([beta], current: "0.1.0-beta.1", architecture: "arm64") == nil,
                     "Beta installations must also receive only stable releases")
        let mislabeled = try release("0.6.0-rc.1", beta: false)
        precondition(UpdateRelease.newest([mislabeled], current: "0.1.0", architecture: "arm64") == nil)
        let digest = String(repeating: "a", count: 64)
        precondition(UpdateRelease.checksum(in: Data("\(digest)  app.zip\n\(digest)  other.zip\n".utf8), filename: "app.zip") == digest)
        precondition(UpdateRelease.checksum(in: Data("\(digest) *app.zip\n".utf8), filename: "app.zip") == digest)
        precondition(UpdateRelease.checksum(in: Data("\(digest)  app.zip\n\(digest)  app.zip\n".utf8), filename: "app.zip") == nil)
        precondition(UpdateRelease.sha256("sha256:" + digest) == digest)
        precondition(UpdateRelease.sha256(String(repeating: "z", count: 64)) == nil)
    }

    private static func release(_ version: String, beta: Bool = false, draft: Bool = false, architecture: String = "arm64", host: String = "github.com") throws -> UpdateRelease {
        let object: [String: Any] = ["tag_name": "v" + version, "html_url": "https://github.com/Sinica1997/macpulse/releases/tag/v" + version,
            "body": "Release notes", "draft": draft, "prerelease": beta,
            "assets": [["name": "MacPulse-\(version)-\(architecture).zip", "size": 100,
                        "browser_download_url": "https://\(host)/Sinica1997/macpulse/releases/download/v\(version)/MacPulse-\(version)-\(architecture).zip"]]]
        return try JSONDecoder().decode(UpdateRelease.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private static func checkArchiveIntegrity() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("abc".utf8).write(to: file)
        let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        try UpdateInstaller.verifyArchive(file, digest: digest, size: 3)
        do { try UpdateInstaller.verifyArchive(file, digest: digest, size: 4); preconditionFailure("Truncated archive accepted") }
        catch UpdateFailure.message { }
        try Data("abd".utf8).write(to: file)
        do { try UpdateInstaller.verifyArchive(file, digest: digest, size: 3); preconditionFailure("Tampered archive accepted") }
        catch UpdateFailure.message { }
        do { _ = try UpdateInstaller.team(file); preconditionFailure("Unsigned package accepted") }
        catch UpdateFailure.message { }
    }

    private static func fixture() throws -> UpdateInstaller.Request {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("macpulse-update-test-" + UUID().uuidString)
        let destination = root.appendingPathComponent("Applications with spaces/MacPulse.app")
        let workspace = root.appendingPathComponent("Applications with spaces/.staging")
        for (app, version) in [(destination, "0.1.0"), (workspace.appendingPathComponent("MacPulse.app"), "0.2.0")] {
            try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["MacPulseVersion": version], format: .xml, options: 0)
                .write(to: app.appendingPathComponent("Contents/Info.plist"))
        }
        return UpdateInstaller.Request(destination: destination, workspace: workspace, scanLock: root.appendingPathComponent("scan.lock"), receipt: root.appendingPathComponent("receipt"), pid: Int32.max)
    }

    private static func version(_ app: URL) throws -> String {
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")), format: nil) as! [String: String]
        return info["MacPulseVersion"]!
    }

    private static func checkInstall(rollback: Bool) throws {
        let request = try fixture()
        let root = request.scanLock.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let lock = open(request.scanLock.path, O_CREAT | O_RDWR, 0o600)
        precondition(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
        defer { close(lock) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { flock(lock, LOCK_UN) }
        let started = Date()
        var opened = 0
        do {
            try UpdateInstaller.install(request) { app in
                opened += 1
                if opened == 1 {
                    let installed = try version(app)
                    precondition(installed == "0.2.0", "Installer must open the replacement at its original path")
                    precondition(Date().timeIntervalSince(started) >= 0.2, "Installer must wait for external scan lock")
                    if rollback { throw UpdateFailure.message("Simulated launch failure") }
                }
            }
            precondition(!rollback)
        } catch UpdateFailure.message { precondition(rollback) }
        let installed = try version(request.destination)
        precondition(installed == (rollback ? "0.1.0" : "0.2.0"), "Atomic installation or rollback failed")
        precondition(!FileManager.default.fileExists(atPath: request.workspace.path))
        precondition(FileManager.default.fileExists(atPath: request.receipt.path) == rollback)
        precondition(flock(lock, LOCK_EX | LOCK_NB) == 0, "Installer must release the scan lock")
        flock(lock, LOCK_UN)
    }

    private static func checkNoDowngrade() throws {
        let request = try fixture()
        defer { try? FileManager.default.removeItem(at: request.scanLock.deletingLastPathComponent()) }
        try FileManager.default.removeItem(at: request.destination.appendingPathComponent("Contents/Info.plist"))
        try PropertyListSerialization.data(fromPropertyList: ["MacPulseVersion": "0.3.0"], format: .xml, options: 0)
            .write(to: request.destination.appendingPathComponent("Contents/Info.plist"))
        do { try UpdateInstaller.install(request) { _ in preconditionFailure("Downgrade launched") }; preconditionFailure("Concurrent downgrade accepted") }
        catch UpdateFailure.message { }
        let installed = try version(request.destination)
        precondition(installed == "0.3.0")
    }

    private static func checkDetachedHelper() throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.scanLock.deletingLastPathComponent()) }
        let request = try UpdateInstaller.prepare(app: fixture.stagedApp, destination: fixture.destination,
                                                   scanLock: fixture.scanLock, receipt: fixture.receipt)
        defer { try? FileManager.default.removeItem(at: request.workspace) }
        let process = Process()
        process.executableURL = request.workspace.appendingPathComponent("installer")
        process.arguments = ["--macpulse-install-update", request.workspace.appendingPathComponent("request.json").path]
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let deadline = Date().addingTimeInterval(30)
        while !FileManager.default.fileExists(atPath: request.ready.path), process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        precondition(process.isRunning && FileManager.default.fileExists(atPath: request.ready.path), "Copied native helper must start and acknowledge its scan lock")
        let installed = try version(request.destination)
        precondition(installed == "0.1.0", "Helper must preserve the app until its owner exits")
    }
}
