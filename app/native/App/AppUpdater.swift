import AppKit

/// All state and observations are delivered on the main thread.
final class AppUpdater: NSObject {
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
    /// 元数据请求用；安装包走单独的带代理会话，这样能收到下载进度。
    private let session: URLSession
    private var downloadSession: URLSession?
    /// 等待当前安装包下载结束的续体（只会有一个下载任务）。
    private var downloadContinuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var downloadFinished = false
    /// 下载进度（已下载字节 / 安装包总字节）。总大小未知时为 nil；只在下载阶段有值。
    private(set) var downloadedBytes: Int64 = 0
    private(set) var downloadTotalBytes: Int64?
    /// 下载完成，正在校验安装包并准备重启；此时进度条走满，等待校验结束。
    private(set) var verifying = false
    /// 进度回调很密集：最多每 0.2 秒通知一次界面，最后一次一定通知。
    private var lastProgressNotify: TimeInterval = 0
    /// 应用安装位置；测试里注入临时目录。nil 表示当前运行的 App。
    private let destinationOverride: URL?
    private var destination: URL { destinationOverride ?? Bundle.main.bundleURL }
    let currentVersion: String
    let architecture: String
    private let receipt = cacheDir.appendingPathComponent("update-result.txt")

    init(defaults: UserDefaults = .standard, session: URLSession? = nil,
         currentVersion: String? = nil, architecture: String? = nil, destination: URL? = nil) {
        self.defaults = defaults
        self.destinationOverride = destination
        let configuration = session?.configuration ?? Self.makeConfiguration()
        self.session = session ?? URLSession(configuration: configuration)
        self.currentVersion = currentVersion ?? bundleInfo["MacPulseVersion"] as? String ?? bundleInfo["CFBundleShortVersionString"] as? String ?? "0.0.0"
        #if arch(arm64)
        let nativeArchitecture = "arm64"
        #else
        let nativeArchitecture = "x86_64"
        #endif
        self.architecture = architecture ?? bundleInfo["MacPulseReleaseArchitecture"] as? String ?? nativeArchitecture
        super.init()
    }

    private static func makeConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        // GitHub 的安装包下载服务器在部分网络下很慢：单次等待 60 秒、整体 1 小时，约 30 MB 的安装包不低于 9 KB/s 即可下完。
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        return config
    }

    /// 下载进度占安装包大小的比例（0…1）；不在下载阶段或总大小未知时为 nil。
    var downloadFraction: Double? {
        guard phase == .downloading, let total = downloadTotalBytes, total > 0 else { return nil }
        return min(1, max(0, Double(downloadedBytes) / Double(total)))
    }

    // MARK: 安装包下载

    /// 安装包下载的代理：下载会话会强引用代理，代理只弱引用更新器，避免更新器被自己的下载会话留住。
    /// 回调都在主线程执行。
    private final class DownloadObserver: NSObject, URLSessionDownloadDelegate {
        weak var updater: AppUpdater?

        init(updater: AppUpdater?) {
            self.updater = updater
            super.init()
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            updater?.downloadProgress(written: totalBytesWritten, expected: totalBytesExpectedToWrite)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            updater?.downloadFinished(at: location, response: downloadTask.response)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            updater?.downloadCompleted(error: error)
        }
    }

    fileprivate func downloadProgress(written: Int64, expected: Int64) {
        downloadedBytes = written
        downloadTotalBytes = expected > 0 ? expected : nil
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastProgressNotify >= 0.2 || written >= expected else { return }
        lastProgressNotify = now
        changed.notify(())
    }

    fileprivate func downloadFinished(at location: URL, response: URLResponse?) {
        guard !downloadFinished else { return }
        downloadFinished = true
        // 先把系统临时文件挪到固定位置，再让等待的下载流程继续。
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("macpulse-download-" + UUID().uuidString + ".zip")
        do {
            try FileManager.default.moveItem(at: location, to: target)
            guard let response else { throw UpdateFailure.message("下载更新失败。") }
            downloadContinuation?.resume(returning: (target, response))
        } catch {
            downloadContinuation?.resume(throwing: error)
        }
        downloadContinuation = nil
    }

    fileprivate func downloadCompleted(error: Error?) {
        guard !downloadFinished else { return }
        downloadFinished = true
        downloadContinuation?.resume(throwing: error ?? UpdateFailure.message("下载更新失败。"))
        downloadContinuation = nil
    }

    /// 下载安装包到临时文件，返回文件位置。进度通过 `changed` 通知。
    private func downloadArchive(_ url: URL) async throws -> (URL, URLResponse) {
        if downloadSession == nil {
            downloadSession = URLSession(configuration: session.configuration, delegate: DownloadObserver(updater: self), delegateQueue: .main)
        }
        downloadFinished = false
        downloadedBytes = 0
        downloadTotalBytes = nil
        lastProgressNotify = 0
        return try await withCheckedThrowingContinuation { continuation in
            downloadContinuation = continuation
            downloadSession?.downloadTask(with: request(url)).resume()
        }
    }

    var busy: Bool { [.checking, .downloading, .installing].contains(phase) }
    var preventsHandover: Bool { busy || (phase == .ready && enabled(.automaticInstall)) }
    var showIndicator: Bool { enabled(.prompts) && release != nil }
    var installBlockReason: String? {
        let destination = self.destination.standardizedFileURL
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
        downloadSession?.invalidateAndCancel()
        downloadSession = nil
        if !downloadFinished {
            downloadFinished = true
            downloadContinuation?.resume(throwing: CancellationError())
            downloadContinuation = nil
        }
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
        downloadedBytes = 0
        downloadTotalBytes = nil
        verifying = false
        changed.notify(())
        clearDownload()
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            var temporary: URL?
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
                let (file, response) = try await downloadArchive(asset.browser_download_url)
                temporary = file
                try validateResponse(response)
                try Task.checkCancellation()
                let directory = file.deletingLastPathComponent()
                    .appendingPathComponent("macpulse-download-" + UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                downloadDirectory = directory
                let archive = directory.appendingPathComponent("update.zip")
                try FileManager.default.moveItem(at: file, to: archive)
                temporary = nil
                if let total = downloadTotalBytes { downloadedBytes = total }
                verifying = true
                message = "正在校验并准备更新…"
                changed.notify(())
                let app = directory.appendingPathComponent("expanded/MacPulse.app")
                let destination = self.destination
                let architecture = self.architecture
                try await Task.detached(priority: .utility) {
                    try UpdateInstaller.verifyArchive(archive, digest: digest, size: asset.size)
                    try UpdateInstaller.run("/usr/bin/ditto", ["-x", "-k", archive.path, app.deletingLastPathComponent().path])
                    try UpdateInstaller.validate(app, version: fresh.version, architecture: architecture, destination: destination)
                }.value
                try Task.checkCancellation()
                preparedApp = app
                self.release = fresh
                verifying = false
                phase = .ready
                message = "\(fresh.version) 已就绪，重启后完成更新"
                changed.notify(())
                if !automatic || (enabled(.automaticInstall) && canInstall?(true) == true) { install(automatic: automatic) }
            } catch {
                if let temporary { try? FileManager.default.removeItem(at: temporary) }
                clearDownload()
                verifying = false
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
                let destination = self.destination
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
