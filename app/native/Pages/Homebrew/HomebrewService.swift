// 单一 Homebrew 会话：操作跨页面切换与关窗继续，串行执行，结束后归还维护锁。
import AppKit

final class HomebrewService {
    static let shared = HomebrewService()
    let changed = Observers<Void>()
    private(set) var installation: BrewInstallation?
    private(set) var packages: [BrewPackage] = []
    private(set) var searchResults: [BrewPackage] = []
    private(set) var taps: [String] = []
    private(set) var loaded = false
    private(set) var busy = false
    private(set) var mutating = false
    private(set) var status = ""
    private(set) var failed = false
    private(set) var log = ""
    private(set) var outdated: [String: String]?
    private(set) var checkedAt: Date?
    private(set) var searchNote = "输入包名后通过 Homebrew 搜索。"
    private let queue = DispatchQueue(label: "local.macpulse.homebrew", qos: .userInitiated)
    private let logLock = NSLock()
    private var pendingLog = ""
    private var logScheduled = false

    private init() {}

    func latest(_ package: BrewPackage) -> String? {
        outdated?[package.id] ?? outdated?[package.kind.rawValue + ":" + package.shortName]
    }

    func installedPackage(_ package: BrewPackage) -> BrewPackage? { packages.first { $0.id == package.id } }

    private func begin(_ title: String, mutating: Bool, delegate: AppDelegate?) -> Bool {
        guard !busy else { return false }
        guard delegate?.maintenanceBusy != true, delegate?.scanProcess == nil, !TrashActions.busy else {
            status = "正在扫描或清理，请结束后重试。"; failed = true; changed.notify(()); return false
        }
        busy = true
        self.mutating = mutating
        delegate?.maintenanceBusy = true
        status = title + "…"
        failed = false
        changed.notify(())
        return true
    }

    private func finish(_ message: String, error: Bool = false, delegate: AppDelegate?) {
        flushLog()
        busy = false; mutating = false
        delegate?.maintenanceBusy = false
        status = message; failed = error
        changed.notify(())
    }

    func refresh(delegate: AppDelegate?) {
        guard begin("读取 Homebrew", mutating: false, delegate: delegate) else { return }
        queue.async { [self] in
            let detected = BrewInstallation.detect()
            do {
                let fresh = try detected.map { try BrewRepository(installation: $0).installed() } ?? []
                let sources = detected.map(Self.localTaps) ?? []
                DispatchQueue.main.async { [self] in
                    if installation != detected { searchResults = [] }
                    outdated = nil; checkedAt = nil
                    installation = detected; packages = fresh; taps = sources; loaded = true
                    finish(detected == nil ? "未检测到 Homebrew。" : "已读取 \(fresh.count) 个软件包 · \(sources.count) 个软件源", delegate: delegate)
                }
            } catch {
                DispatchQueue.main.async { [self] in finish(error.localizedDescription, error: true, delegate: delegate) }
            }
        }
    }

    private static func localTaps(_ installation: BrewInstallation) -> [String] {
        // 标准布局：<prefix>/Homebrew/Library/Taps 或 <prefix>/Library/Taps。
        let fm = FileManager.default
        let roots = [installation.prefix + "/Library/Taps", installation.prefix + "/Homebrew/Library/Taps"]
        guard let root = roots.first(where: { fm.fileExists(atPath: $0) }) else { return [] }
        var result: [String] = []
        for owner in (try? fm.contentsOfDirectory(atPath: root)) ?? [] where !owner.hasPrefix(".") {
            for repo in (try? fm.contentsOfDirectory(atPath: root + "/" + owner)) ?? [] where repo.hasPrefix("homebrew-") {
                let tap = owner + "/" + repo.dropFirst("homebrew-".count)
                if BrewCommand.validTap(tap) { result.append(tap) }
            }
        }
        return result.sorted()
    }

    func search(_ query: String, kind: BrewKind?, delegate: AppDelegate?) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let installation = installation else { return }
        guard !text.isEmpty, text.count <= 120, !text.hasPrefix("-") else {
            status = "请输入包名或描述，搜索词不能以 - 开头。"; failed = true; changed.notify(()); return
        }
        guard begin("搜索软件包", mutating: false, delegate: delegate) else { return }
        queue.async { [self] in
            do {
                let repository = BrewRepository(installation: installation)
                let cached = autoreleasepool { repository.searchCatalog(text, kinds: kind.map({ [$0] }) ?? BrewKind.allCases) }
                var results = cached.packages
                var usedCommand = false
                for type in cached.missing {
                    usedCommand = true
                    let result = try BrewProcess.run(installation, arguments: ["search", "--" + type.rawValue, text])
                    guard result.status == 0 else { throw BrewFailure.message(result.errorText.isEmpty ? "未找到匹配的软件包。" : result.errorText) }
                    results += String(decoding: result.output, as: UTF8.self).split(whereSeparator: \.isWhitespace).compactMap {
                        let name = String($0)
                        return BrewCommand.validPackage(name) ? BrewPackage(name: name, kind: type) : nil
                    }
                }
                var ids = Set<String>()
                let sorted = results.filter { ids.insert($0.id).inserted }.sorted {
                    let left = $0.shortName.lowercased() == text.lowercased(), right = $1.shortName.lowercased() == text.lowercased()
                    return left != right ? left : $0.title.localizedStandardCompare($1.title) == .orderedAscending
                }
                DispatchQueue.main.async { [self] in
                    searchResults = Array(sorted.prefix(300))
                    searchNote = "找到 \(sorted.count) 项" + (sorted.count > 300 ? " · 显示前 300 项，请缩小搜索范围" : "") + (usedCommand ? " · Homebrew 搜索" : " · 本地软件目录，更新软件源可获取最新内容")
                    finish(searchNote, delegate: delegate)
                }
            } catch {
                DispatchQueue.main.async { [self] in
                    searchResults = []; searchNote = "搜索失败，请查看状态后重试。"
                    finish(error.localizedDescription, error: true, delegate: delegate)
                }
            }
        }
    }

    func details(_ package: BrewPackage, delegate: AppDelegate?, completion: @escaping (BrewPackage?) -> Void) {
        guard let installation = installation, BrewCommand.validPackage(package.name),
              begin("读取 \(package.shortName) 详情", mutating: false, delegate: delegate) else { return }
        queue.async { [self] in
            do {
                let result = try BrewProcess.run(installation, arguments: ["info", "--json=v2", "--" + package.kind.rawValue, package.name])
                guard result.status == 0 else { throw BrewFailure.message(result.errorText) }
                guard let json = try JSONSerialization.jsonObject(with: result.output) as? [String: Any],
                      let info = (json[package.kind == .cask ? "casks" : "formulae"] as? [[String: Any]])?.first,
                      var detail = BrewPackage.from(info, kind: package.kind) else { throw BrewFailure.message("无法解析软件包详情。") }
                detail.metadata = info
                if package.installed {
                    if detail.availableVersion.isEmpty { detail.availableVersion = detail.version }
                    detail.version = package.version
                }
                detail.installedVersions = package.installedVersions
                detail.path = package.path
                detail.appPath = package.appPath
                detail.pinned = package.pinned
                detail.installedOnRequest = package.installedOnRequest
                DispatchQueue.main.async { [self] in
                    completion(detail)
                    finish("已读取 \(package.shortName) 详情", delegate: delegate)
                }
            } catch {
                DispatchQueue.main.async { [self] in completion(nil); finish(error.localizedDescription, error: true, delegate: delegate) }
            }
        }
    }

    func perform(_ command: BrewCommand, delegate: AppDelegate?) {
        guard let installation = installation else { return }
        let arguments: [String]
        do { arguments = try command.arguments() }
        catch { status = error.localizedDescription; failed = true; changed.notify(()); return }
        guard begin(command.title, mutating: command.mutates, delegate: delegate) else { return }
        if case .outdated = command { outdated = nil; checkedAt = nil }
        log = "$ brew " + arguments.joined(separator: " ") + "\n\n"
        changed.notify(())
        let askpass = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.executableURL?.path : nil
        queue.async { [self] in
            do {
                let result = try BrewProcess.run(installation, arguments: arguments, askpass: askpass) { [weak self] chunk in self?.appendLog(chunk) }
                // 所有操作（包括失败后的部分安装）都重新读取实际状态，不假装已经回滚。
                let fresh = try? BrewRepository(installation: installation).installed()
                let sources = Self.localTaps(installation)
                var available: [String: String]?
                if case .outdated = command, result.status == 0 { available = try BrewRepository.outdated(result.output) }
                DispatchQueue.main.async { [self] in
                    if let fresh = fresh { packages = fresh }
                    taps = sources
                    if command.mutates { outdated = nil; checkedAt = nil }
                    if let available = available { outdated = available; checkedAt = Date() }
                    let message: String
                    if case .outdated = command, let available = available {
                        message = available.isEmpty ? "所有软件包均为最新版本。" : "发现 \(available.count) 个可更新的软件包。"
                    } else { message = result.status == 0 ? command.title + "完成" : command.title + "未完成（退出码 \(result.status)），请查看操作日志。" }
                    finish(message + (fresh == nil ? " 软件包列表读取失败，请刷新。" : ""), error: result.status != 0 || fresh == nil, delegate: delegate)
                }
            } catch {
                let fresh = try? BrewRepository(installation: installation).installed()
                appendLog("\n" + error.localizedDescription + "\n")
                DispatchQueue.main.async { [self] in
                    if let fresh = fresh { packages = fresh }
                    if command.mutates { outdated = nil; checkedAt = nil }
                    finish(error.localizedDescription, error: true, delegate: delegate)
                }
            }
        }
    }

    private func appendLog(_ chunk: String) {
        logLock.lock()
        pendingLog += chunk
        if pendingLog.count > 128_000 { pendingLog = String(pendingLog.suffix(128_000)) }
        let schedule = !logScheduled
        logScheduled = true
        logLock.unlock()
        if schedule { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.flushLog() } }
    }

    private func flushLog() {
        logLock.lock()
        let text = pendingLog
        pendingLog = ""; logScheduled = false
        logLock.unlock()
        guard !text.isEmpty else { return }
        log += text
        if log.count > 128_000 { log = "（仅保留最近的操作输出）\n" + log.suffix(128_000) }
        changed.notify(())
    }
}

/// sudo 只在 Homebrew 请求授权时启动这一分支；密码只经独立管道返回给 sudo，不进入日志或设置。
enum HomebrewAuthorization {
    static func runIfRequested() {
        guard ProcessInfo.processInfo.environment["MACPULSE_BREW_ASKPASS"] == "1" else { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Homebrew 需要管理员授权"
        alert.informativeText = "输入当前账户的登录密码，以完成你在 MacPulse 中启动的软件包操作。"
        let password = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        password.placeholderString = "登录密码"
        alert.accessoryView = password
        alert.addButton(withTitle: "授权")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = password
        guard alert.runModal() == .alertFirstButtonReturn else { exit(1) }
        let value = password.stringValue + "\n"
        password.stringValue = ""
        FileHandle.standardOutput.write(Data(value.utf8))
        exit(0)
    }
}
