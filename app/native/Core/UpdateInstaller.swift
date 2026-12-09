import Foundation
import Security
import CryptoKit
import Darwin

enum UpdateFailure: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(text) = self { return text }; return nil }
}

enum UpdateInstaller {
    struct Request: Codable {
        let destination: URL
        let workspace: URL
        let scanLock: URL
        let receipt: URL
        let pid: Int32
        var ready: URL { workspace.appendingPathComponent("ready") }
        var stagedApp: URL { workspace.appendingPathComponent("MacPulse.app") }
    }

    static func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateFailure.message("更新包验证失败（\(URL(fileURLWithPath: executable).lastPathComponent)）。请重试下载。") }
    }

    static func verifyArchive(_ archive: URL, digest: String, size: Int64) throws {
        let stream = try FileHandle(forReadingFrom: archive)
        defer { try? stream.close() }
        var hash = SHA256()
        var bytes: Int64 = 0
        while let data = try stream.read(upToCount: 1_048_576), !data.isEmpty {
            bytes += Int64(data.count)
            hash.update(data: data)
        }
        let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard bytes == size, actual == digest else { throw UpdateFailure.message("更新包大小或 SHA-256 校验不符，请重新检查更新。") }
    }

    static func team(_ app: URL) throws -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else {
            throw UpdateFailure.message("无法读取应用签名。")
        }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess else {
            throw UpdateFailure.message("更新包的应用签名无效。")
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else {
            throw UpdateFailure.message("无法验证应用签名信息。")
        }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    static func validate(_ app: URL, version: String, architecture: String, destination: URL) throws {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        let data = try Data(contentsOf: plist)
        guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == Bundle(url: destination)?.bundleIdentifier,
              info["MacPulseVersion"] as? String == version,
              info["MacPulseReleaseArchitecture"] as? String == architecture,
              info["MacPulseBundledBackend"] as? Bool == true,
              info["CFBundleExecutable"] as? String == "MacPulse" else {
            throw UpdateFailure.message("更新包的应用标识、版本或芯片架构不匹配。")
        }
        if let minimum = info["LSMinimumSystemVersion"] as? String {
            let parts = minimum.split(separator: ".").compactMap { Int($0) }
            guard !parts.isEmpty, ProcessInfo.processInfo.isOperatingSystemAtLeast(
                OperatingSystemVersion(majorVersion: parts[0], minorVersion: parts.count > 1 ? parts[1] : 0, patchVersion: parts.count > 2 ? parts[2] : 0)) else {
                throw UpdateFailure.message("此版本需要 macOS \(minimum) 或更高版本。")
            }
        }
        let newTeam = try team(app)
        if let oldTeam = try team(destination), newTeam != oldTeam { throw UpdateFailure.message("更新包的开发者签名与当前应用不一致。") }
        try run("/usr/bin/lipo", [app.appendingPathComponent("Contents/MacOS/MacPulse").path, "-verify_arch", architecture])
    }

    static func prepare(app: URL, destination: URL, scanLock: URL, receipt: URL) throws -> Request {
        let manager = FileManager.default
        let workspace = destination.deletingLastPathComponent().appendingPathComponent(".macpulse-update-" + UUID().uuidString)
        try manager.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let request = Request(destination: destination, workspace: workspace, scanLock: scanLock, receipt: receipt, pid: getpid())
            try run("/usr/bin/ditto", [app.path, request.stagedApp.path])
            // A copy of the running native executable survives replacement of its app bundle.
            let helper = workspace.appendingPathComponent("installer")
            try manager.copyItem(at: Bundle.main.executableURL!, to: helper)
            try JSONEncoder().encode(request).write(to: workspace.appendingPathComponent("request.json"), options: .atomic)
            return request
        } catch {
            try? manager.removeItem(at: workspace)
            throw error
        }
    }

    /// Runs before AppKit initialization in the detached helper process.
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard args.count == 3, args[1] == "--macpulse-install-update" else { return }
        do {
            let request = try JSONDecoder().decode(Request.self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
            try install(request)
            exit(0)
        } catch {
            NSLog("MacPulse 更新安装失败：\(error.localizedDescription)")
            exit(1)
        }
    }

    static func install(_ request: Request, reopen: (URL) throws -> Void = { try run("/usr/bin/open", [$0.path]) }) throws {
        let manager = FileManager.default
        let lock = open(request.scanLock.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw UpdateFailure.message("无法锁定后台扫描，请稍后重试。") }
        defer { flock(lock, LOCK_UN); close(lock) }
        // Serialize with scheduled scans, including scans started outside the GUI.
        let deadline = Date().addingTimeInterval(60)
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard Date() < deadline else { throw UpdateFailure.message("后台扫描仍在进行，请结束后重新安装更新。") }
            Thread.sleep(forTimeInterval: 0.2)
        }
        // Another instance may have completed an update while this helper waited.
        let oldInfo = try Data(contentsOf: request.destination.appendingPathComponent("Contents/Info.plist"))
        let newInfo = try Data(contentsOf: request.stagedApp.appendingPathComponent("Contents/Info.plist"))
        let old = try PropertyListSerialization.propertyList(from: oldInfo, format: nil) as? [String: Any]
        let new = try PropertyListSerialization.propertyList(from: newInfo, format: nil) as? [String: Any]
        guard let oldVersion = (old?["MacPulseVersion"] as? String).flatMap(UpdateVersion.init),
              let newVersion = (new?["MacPulseVersion"] as? String).flatMap(UpdateVersion.init), newVersion > oldVersion else {
            throw UpdateFailure.message("当前应用已更新或更新版本无效，请重新检查更新。")
        }
        try Data().write(to: request.ready)
        while kill(request.pid, 0) == 0 || errno == EPERM {
            guard Date() < deadline else { throw UpdateFailure.message("应用尚未退出，已保留原应用。") }
            Thread.sleep(forTimeInterval: 0.2)
        }
        var exchanged = false
        do {
            // Both bundles are on the same volume. RENAME_SWAP keeps the install
            // path present even if power is lost during replacement.
            try exchange(request.stagedApp, request.destination)
            exchanged = true
            try reopen(request.destination)
        } catch {
            var detail = "更新安装失败。"
            if exchanged {
                do {
                    try exchange(request.stagedApp, request.destination)
                    exchanged = false
                    detail += "已恢复原应用。"
                } catch { detail += "原应用保留在 \(request.stagedApp.path)，请手动恢复。" }
            }
            try? manager.createDirectory(at: request.receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data((detail + error.localizedDescription).utf8).write(to: request.receipt, options: .atomic)
            if !exchanged {
                try? reopen(request.destination)
                try? manager.removeItem(at: request.workspace)
            }
            throw error
        }
        try? manager.removeItem(at: request.workspace)
    }

    private static func exchange(_ lhs: URL, _ rhs: URL) throws {
        guard renamex_np(lhs.path, rhs.path, UInt32(RENAME_SWAP)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
}
