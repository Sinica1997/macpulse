import AppKit

/// All state and observations are delivered on the main thread.
final class AppUpdater {
    enum Phase { case idle, checking, available, downloading, ready, installing, failed }
    enum Preference: String {
        case automaticChecks, automaticInstall, prompts
        var key: String { "MacPulseUpdate." + rawValue }
    }

    let changed = Observers<Void>()
    private(set) var phase = Phase.idle
    private(set) var release: UpdateRelease?
    private(set) var message = ""
    private(set) var lastChecked: Date?
    var canInstall: ((_ automatic: Bool) -> Bool)?
    /// 检查更新时发现了新版本（每次检查到都会调用；是否发横幅由调用方按 UpdateBanner 判断）。
    var onAvailable: ((UpdateRelease) -> Void)?
    /// 启动时已经知道有新版本（上次检查的结果）：用于启动时的更新横幅。
    var onLaunchReminder: ((UpdateRelease) -> Void)?
    var onRestart: (() -> Void)?
    private let defaults: UserDefaults
    private var timer: Timer?
    private var task: Task<Void, Never>?
    private var preparedApp: URL?
    private var downloadDirectory: URL?
    private var helper: Process?
    private var installWasAutomatic = false
    private var restarting = false
    private let session: URLSession
    let currentVersion: String
    let architecture: String
    private let receipt = cacheDir.appendingPathComponent("update-result.txt")

    init(defaults: UserDefaults = .standard, session: URLSession? = nil,
         currentVersion: String? = nil, architecture: String? = nil) {
        self.defaults = defaults
        self.session = session ?? Self.makeSession()
        self.currentVersion = currentVersion ?? bundleInfo["MacPulseVersion"] as? String ?? bundleInfo["CFBundleShortVersionString"] as? String ?? "0.0.0"
        #if arch(arm64)
        let nativeArchitecture = "arm64"
        #else
        let nativeArchitecture = "x86_64"
        #endif
        self.architecture = architecture ?? bundleInfo["MacPulseReleaseArchitecture"] as? String ?? nativeArchitecture
    }

    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        // GitHub 的安装包下载服务器在部分网络下很慢：单次等待 60 秒、整体 1 小时，约 30 MB 的安装包不低于 9 KB/s 即可下完。
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        return URLSession(configuration: config)
    }

    var busy: Bool { [.checking, .downloading, .installing].contains(phase) }
    var preventsHandover: Bool { busy || (phase == .ready && enabled(.automaticInstall)) }
    var showIndicator: Bool { enabled(.prompts) && release != nil }
    var installBlockReason: String? {
        let destination = Bundle.main.bundleURL.standardizedFileURL
        let parent = destination.deletingLastPathComponent()
        let userApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").standardizedFileURL
        guard parent.path == "/Applications" || parent == userApps else {
            return "请先将 MacPulse 移到 /Applications 或 ~/Applications，然后重新打开以启用应用内更新。"
        }
        guard FileManager.default.isWritableFile(atPath: parent.path), FileManager.default.isWritableFile(atPath: destination.path) else {
            return "当前应用目录不可写，请将 MacPulse 移到 ~/Applications 后重新打开，或从 GitHub 下载新版安装。"
        }
        return nil
    }

    func enabled(_ preference: Preference) -> Bool {
        if let value = defaults.object(forKey: preference.key) as? Bool { return value }
        switch preference {
        case .automaticChecks, .prompts: return true
        case .automaticInstall: return false
        }
    }

    func set(_ preference: Preference, _ value: Bool) {
        defaults.set(value, forKey: preference.key)
        changed.notify(())
        if preference == .automaticInstall, value, !busy, release != nil { check(); return }
        if preference == .automaticChecks || preference == .automaticInstall { tick() }
    }

    func start() {
        lastChecked = defaults.object(forKey: "MacPulseUpdate.lastChecked") as? Date
        let cached = defaults.data(forKey: "MacPulseUpdate.release")
        if let cached, let release = try? JSONDecoder().decode(UpdateRelease.self, from: cached) {
            self.release = UpdateRelease.newest([release], current: currentVersion, architecture: architecture)
            if self.release != nil { phase = .available }
        }
        if let error = try? String(contentsOf: receipt, encoding: .utf8) {
            message = error
            phase = .failed
            try? FileManager.default.removeItem(at: receipt)
        }
        changed.notify(())
        if let release, phase == .available, enabled(.prompts) { onLaunchReminder?(release) }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.tick() }
        timer?.tolerance = 5
        tick()
    }

    func stop() {
        timer?.invalidate()
        task?.cancel()
        session.invalidateAndCancel()
        clearDownload()
    }

    private func tick() {
        guard !busy else { return }
        let attempt = defaults.object(forKey: "MacPulseUpdate.lastAttempt") as? Date ?? .distantPast
        if enabled(.automaticChecks), Date().timeIntervalSince(attempt) >= 6 * 3600 { check(); return }
        if phase == .available, enabled(.automaticChecks), enabled(.automaticInstall), installBlockReason == nil {
            download(automatic: true)
            return
        }
        if phase == .ready, enabled(.automaticInstall), canInstall?(true) == true { install(automatic: true) }
    }

    func check() {
        guard !busy else { return }
        phase = .checking
        message = "正在检查 GitHub Releases…"
        defaults.set(Date(), forKey: "MacPulseUpdate.lastAttempt")
        changed.notify(())
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let url = URL(string: "https://api.github.com/repos/\(UpdateRelease.repository)/releases?per_page=100")!
                let data = try await fetch(url)
                let releases = try JSONDecoder().decode([UpdateRelease].self, from: data)
                try Task.checkCancellation()
                let candidate = UpdateRelease.newest(releases, current: currentVersion, architecture: architecture)
                if candidate?.tag_name != release?.tag_name { clearDownload() }
                release = candidate
                lastChecked = Date()
                defaults.set(lastChecked, forKey: "MacPulseUpdate.lastChecked")
                defaults.set(candidate.flatMap { try? JSONEncoder().encode($0) }, forKey: "MacPulseUpdate.release")
                phase = candidate == nil ? .idle : preparedApp == nil ? .available : .ready
                message = candidate.map { "发现新版本 \($0.version)" } ?? "当前已是最新版本"
                changed.notify(())
                if let candidate {
                    if enabled(.prompts) { onAvailable?(candidate) }
                    if enabled(.automaticChecks), enabled(.automaticInstall), installBlockReason == nil { download(automatic: true) }
                }
            } catch {
                if Task.isCancelled { return }
                fail("检查更新失败。" + error.localizedDescription)
            }
        }
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("MacPulse/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue(url.host == "api.github.com" ? "application/vnd.github+json" : "application/octet-stream", forHTTPHeaderField: "Accept")
        if url.host == "api.github.com" { request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version") }
        return request
    }

    private func validateResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw UpdateFailure.message("GitHub 返回了无效响应。") }
        guard (200...299).contains(http.statusCode) else {
            throw UpdateFailure.message(http.statusCode == 403 || http.statusCode == 429 ? "GitHub 请求暂时受限，请稍后重试。" : "GitHub 请求失败（HTTP \(http.statusCode)）。")
        }
    }

    private func fetch(_ url: URL) async throws -> Data {
        let (data, response) = try await session.data(for: request(url))
        try validateResponse(response)
        return data
    }

    func download(automatic: Bool = false) {
        guard !busy, let release else { return }
        if let reason = installBlockReason { fail(reason); return }
        if preparedApp != nil { install(automatic: automatic); return }
        phase = .downloading
        message = "正在下载 \(release.version)…"
        changed.notify(())
        clearDownload()
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                // Re-read this tag so withdrawn releases and replaced assets are never installed from cached metadata.
                let metadata = try await fetch(URL(string: "https://api.github.com/repos/\(UpdateRelease.repository)/releases/tags/\(release.tag_name)")!)
                let fresh = try JSONDecoder().decode(UpdateRelease.self, from: metadata)
                guard UpdateRelease.newest([fresh], current: currentVersion, architecture: architecture) != nil,
                      let asset = fresh.archive(architecture: architecture) else { throw UpdateFailure.message("该版本已撤回或没有适用的安装包，请重新检查更新。") }
                let digest: String
                if let value = asset.digest.flatMap(UpdateRelease.sha256) { digest = value }
                else if let sums = fresh.checksums,
                        let value = UpdateRelease.checksum(in: try await fetch(sums.browser_download_url), filename: asset.name) { digest = value }
                else { throw UpdateFailure.message("此 Release 缺少 SHA-256 校验信息，请从发布页下载安装。") }
                let (temporary, response) = try await session.download(for: request(asset.browser_download_url))
                try validateResponse(response)
                try Task.checkCancellation()
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("macpulse-download-" + UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                downloadDirectory = directory
                let archive = directory.appendingPathComponent("update.zip")
                try FileManager.default.moveItem(at: temporary, to: archive)
                message = "正在校验并准备更新…"
                changed.notify(())
                let app = directory.appendingPathComponent("expanded/MacPulse.app")
                let destination = Bundle.main.bundleURL
                let architecture = self.architecture
                try await Task.detached(priority: .utility) {
                    try UpdateInstaller.verifyArchive(archive, digest: digest, size: asset.size)
                    try UpdateInstaller.run("/usr/bin/ditto", ["-x", "-k", archive.path, app.deletingLastPathComponent().path])
                    try UpdateInstaller.validate(app, version: fresh.version, architecture: architecture, destination: destination)
                }.value
                try Task.checkCancellation()
                preparedApp = app
                self.release = fresh
                phase = .ready
                message = "\(fresh.version) 已就绪，重启后完成更新"
                changed.notify(())
                if !automatic || (enabled(.automaticInstall) && canInstall?(true) == true) { install(automatic: automatic) }
            } catch {
                clearDownload()
                if !Task.isCancelled { fail("下载更新失败。" + error.localizedDescription) }
            }
        }
    }

    func install(automatic: Bool) {
        guard !busy, let app = preparedApp else { return }
        if let reason = installBlockReason { fail(reason); return }
        guard canInstall?(automatic) == true else {
            message = "更新已就绪，等待扫描、清理或其他任务结束后重启。"
            changed.notify(())
            return
        }
        phase = .installing
        installWasAutomatic = automatic
        message = "正在等待后台扫描结束并准备重启…"
        changed.notify(())
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            var request: UpdateInstaller.Request?
            do {
                let destination = Bundle.main.bundleURL
                let scanLock = dataDir.appendingPathComponent("scan.lock")
                let receipt = self.receipt
                request = try await Task.detached(priority: .utility) {
                    try UpdateInstaller.prepare(app: app, destination: destination, scanLock: scanLock, receipt: receipt)
                }.value
                guard let request else { return }
                let process = Process()
                process.executableURL = request.workspace.appendingPathComponent("installer")
                process.arguments = ["--macpulse-install-update", request.workspace.appendingPathComponent("request.json").path]
                process.currentDirectoryURL = URL(fileURLWithPath: "/")
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                helper = process
                try process.run()
                let deadline = Date().addingTimeInterval(65)
                while !FileManager.default.fileExists(atPath: request.ready.path) {
                    guard process.isRunning, Date() < deadline else { throw UpdateFailure.message("后台任务尚未结束或安装助手启动失败，请稍后重试。") }
                    try await Task.sleep(nanoseconds: 200_000_000)
                }
                guard canInstall?(automatic) == true, !automatic || enabled(.automaticInstall) else {
                    throw UpdateFailure.message("有任务正在进行，更新已准备好，请稍后重启安装。")
                }
                restarting = true
                onRestart?()
                throw UpdateFailure.message("重启暂时被其他任务阻止，请稍后重试。")
            } catch {
                restarting = false
                if helper?.isRunning == true { helper?.terminate() }
                helper = nil
                if let request { try? FileManager.default.removeItem(at: request.workspace) }
                phase = .ready
                message = error.localizedDescription
                changed.notify(())
            }
        }
    }

    /// Called by NSApplication's termination delegate immediately before quitting.
    var restartAllowed: Bool { restarting && phase == .installing && canInstall?(installWasAutomatic) == true }

    private func clearDownload() {
        preparedApp = nil
        if let directory = downloadDirectory { try? FileManager.default.removeItem(at: directory) }
        downloadDirectory = nil
    }

    private func fail(_ text: String) {
        phase = .failed
        message = text
        changed.notify(())
    }
}
