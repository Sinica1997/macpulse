// Homebrew integration through its public command-line JSON interface.
// MacPulse asks brew to resolve packages, dependencies, upgrades and removal.
import Foundation

enum BrewKind: String, CaseIterable {
    case formula, cask
    var title: String { self == .formula ? "Formula" : "Cask" }
}

struct BrewInstallation: Equatable {
    let executable: String
    let prefix: String

    static func detect(environment: [String: String] = ProcessInfo.processInfo.environment) -> BrewInstallation? {
        var paths: [String] = []
        if let configured = environment["HOMEBREW_PREFIX"], configured.hasPrefix("/") {
            paths.append(configured + "/bin/brew")
        }
        #if arch(arm64)
        paths.append(contentsOf: ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"])
        #else
        paths.append(contentsOf: ["/usr/local/bin/brew", "/opt/homebrew/bin/brew"])
        #endif
        for directory in (environment["PATH"] ?? "").split(separator: ":") where directory.hasPrefix("/") {
            paths.append(String(directory) + "/brew")
        }
        var visited = Set<String>()
        for path in paths where visited.insert(path).inserted && FileManager.default.isExecutableFile(atPath: path) {
            let provisional = BrewInstallation(executable: path, prefix: URL(fileURLWithPath: path).deletingLastPathComponent().deletingLastPathComponent().path)
            guard let result = try? BrewProcess.run(provisional, arguments: ["--prefix"]), result.status == 0 else { continue }
            let prefix = String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard prefix.hasPrefix("/"), !prefix.contains("\n"), !prefix.contains("\r") else { continue }
            return BrewInstallation(executable: path, prefix: prefix)
        }
        return nil
    }
}

struct BrewPackage {
    let name: String
    let kind: BrewKind
    var displayName = ""
    var description = ""
    var version = ""
    var availableVersion = ""
    var installedVersions: [String] = []
    var pinned = false
    var installedOnRequest = true
    var tap = ""
    var path = ""
    var appPath = ""
    var dependencies: [String] = []
    var metadata: [String: Any] = [:]

    var id: String { kind.rawValue + ":" + name }
    var shortName: String { String(name.split(separator: "/").last ?? Substring(name)) }
    var title: String { displayName.isEmpty ? shortName : displayName }
    var installed: Bool { !installedVersions.isEmpty }

    static func from(_ json: [String: Any], kind: BrewKind) -> BrewPackage? {
        let nameKeys = kind == .formula ? ["full_name", "name"] : ["full_token", "token"]
        guard let name = nameKeys.compactMap({ json[$0] as? String }).first, BrewCommand.validPackage(name) else { return nil }
        var package = BrewPackage(name: name, kind: kind)
        package.metadata = json
        package.description = json["desc"] as? String ?? ""
        package.tap = json["tap"] as? String ?? ""
        if kind == .formula {
            let versions = json["versions"] as? [String: Any] ?? [:]
            var offered = versions["stable"] as? String ?? ""
            if let revision = json["revision"] as? Int, revision > 0, !offered.isEmpty { offered += "_" + String(revision) }
            let records = json["installed"] as? [[String: Any]] ?? []
            package.installedVersions = records.compactMap { $0["version"] as? String }
            let linked = json["linked_keg"] as? String
            let selected = records.first { ($0["version"] as? String) == linked } ?? records.last
            package.version = selected?["version"] as? String ?? offered
            package.availableVersion = offered
            package.pinned = json["pinned"] as? Bool ?? false
            package.installedOnRequest = selected?["installed_on_request"] as? Bool ?? true
            package.dependencies = json["dependencies"] as? [String] ?? []
        } else {
            package.displayName = (json["name"] as? [String])?.first ?? ""
            package.availableVersion = json["version"] as? String ?? ""
            if let installed = json["installed"] as? String, !installed.isEmpty { package.installedVersions = [installed] }
            else if let installed = json["installed"] as? [String] { package.installedVersions = installed.filter { !$0.isEmpty } }
            package.version = package.installedVersions.last ?? package.availableVersion
            package.installedOnRequest = json["installed_on_request"] as? Bool ?? true
            package.dependencies = (json["depends_on"] as? [String: Any])?["formula"] as? [String] ?? []
        }
        return package
    }
}

enum BrewFailure: LocalizedError {
    case message(String)
    var errorDescription: String? { switch self { case .message(let value): return value } }
}

enum BrewCommand {
    case install(BrewPackage), upgrade(BrewPackage), uninstall(BrewPackage, zap: Bool)
    case pin(BrewPackage, pinned: Bool), upgradeAll, update, outdated
    case tap(String), untap(String), cleanup(preview: Bool), autoremove(preview: Bool), doctor

    static func validPackage(_ name: String) -> Bool {
        let pieces = name.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...3).contains(pieces.count) else { return false }
        let alphanumeric = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".utf8)
        let allowed = alphanumeric.union(Set("@+_.-".utf8))
        return pieces.allSatisfy { piece in
            guard let first = piece.utf8.first, alphanumeric.contains(first) else { return false }
            return piece.utf8.allSatisfy { allowed.contains($0) }
        }
    }

    static func validTap(_ name: String) -> Bool { validPackage(name) && name.split(separator: "/").count == 2 }

    var mutates: Bool {
        switch self {
        case .outdated, .doctor, .cleanup(preview: true), .autoremove(preview: true): return false
        default: return true
        }
    }

    var title: String {
        switch self {
        case .install(let package): return "安装 " + package.shortName
        case .upgrade(let package): return "更新 " + package.shortName
        case .uninstall(let package, let zap): return "卸载 " + package.shortName + (zap ? "及其配置" : "")
        case .pin(let package, let enabled): return (enabled ? "固定 " : "取消固定 ") + package.shortName
        case .upgradeAll: return "更新全部未固定的软件包"
        case .update: return "更新 Homebrew 与软件源"
        case .outdated: return "检查软件包更新"
        case .tap(let tap): return "添加软件源 " + tap
        case .untap(let tap): return "移除软件源 " + tap
        case .cleanup(let preview): return preview ? "预览可清理缓存与旧版本" : "清理缓存与旧版本"
        case .autoremove(let preview): return preview ? "预览无用依赖" : "移除无用依赖"
        case .doctor: return "检查 Homebrew 环境"
        }
    }

    var impact: String {
        switch self {
        case .uninstall(let package, let zap):
            return "Homebrew 将卸载 " + package.name + " 并检查依赖。" + (zap && package.kind == .cask ? "同时执行 zap 规则，可能移除用户配置和数据。" : "保留卸载规则以外的用户配置。") + "此操作不能通过 MacPulse 的清理历史撤销。"
        case .cleanup: return "由 Homebrew 清理下载缓存和软件包旧版本；MacPulse 无法撤销。"
        case .autoremove: return "由 Homebrew 卸载不再需要的依赖；MacPulse 无法撤销。"
        case .untap: return "请求 Homebrew 移除软件源；仍有软件包依赖该源时，由 Homebrew 拒绝。"
        default: return "操作交给 Homebrew 执行，结果与进度显示在下方日志。"
        }
    }

    func arguments() throws -> [String] {
        func target(_ verb: String, _ package: BrewPackage, options: [String] = []) throws -> [String] {
            guard Self.validPackage(package.name) else { throw BrewFailure.message("软件包名称无效。") }
            return [verb, "--" + package.kind.rawValue] + options + [package.name]
        }
        switch self {
        case .install(let package): return try target("install", package)
        case .upgrade(let package): return try target("upgrade", package)
        case .uninstall(let package, let zap): return try target("uninstall", package, options: zap && package.kind == .cask ? ["--zap"] : [])
        case .pin(let package, let enabled):
            guard package.kind == .formula, Self.validPackage(package.name) else { throw BrewFailure.message("请选择有效的 Formula 以固定版本。") }
            return [enabled ? "pin" : "unpin", package.name]
        case .upgradeAll: return ["upgrade"]
        case .update: return ["update"]
        case .outdated: return ["outdated", "--json=v2"]
        case .tap(let name):
            guard Self.validTap(name) else { throw BrewFailure.message("软件源应为 owner/repository。") }
            return ["tap", name]
        case .untap(let name):
            guard Self.validTap(name) else { throw BrewFailure.message("软件源应为 owner/repository。") }
            return ["untap", name]
        case .cleanup(let preview): return preview ? ["cleanup", "--dry-run"] : ["cleanup"]
        case .autoremove(let preview): return preview ? ["autoremove", "--dry-run"] : ["autoremove"]
        case .doctor: return ["doctor"]
        }
    }
}

/// Uses brew's supported JSON instead of interpreting Cellar receipts or Ruby.
struct BrewRepository {
    let installation: BrewInstallation
    var home = FileManager.default.homeDirectoryForCurrentUser

    static func packages(_ data: Data) throws -> [BrewPackage] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let formulae = object["formulae"] as? [[String: Any]], let casks = object["casks"] as? [[String: Any]] else {
            throw BrewFailure.message("Homebrew 返回的软件包信息格式不正确。")
        }
        return formulae.compactMap { BrewPackage.from($0, kind: .formula) } + casks.compactMap { BrewPackage.from($0, kind: .cask) }
    }

    func installed() throws -> [BrewPackage] {
        let result = try BrewProcess.run(installation, arguments: ["info", "--installed", "--json=v2"])
        guard result.status == 0 else { throw BrewFailure.message(result.errorText.isEmpty ? "无法读取 Homebrew 已安装软件包。" : result.errorText) }
        return try Self.packages(result.output).filter(\.installed).map { original in
            var package = original
            package.path = installation.prefix + (package.kind == .formula ? "/Cellar/" : "/Caskroom/") + package.shortName
            if package.kind == .cask {
                let artifacts = package.metadata["artifacts"] as? [[String: Any]] ?? []
                for artifact in artifacts {
                    guard let app = artifact["app"] as? [Any], let source = app.first as? String else { continue }
                    let target = app.compactMap { $0 as? [String: Any] }.compactMap { $0["target"] as? String }.first ?? source
                    let candidates = target.hasPrefix("/") ? [target] : ["/Applications/" + target, home.appendingPathComponent("Applications").appendingPathComponent(target).path]
                    if let existing = candidates.first(where: { $0.hasSuffix(".app") && FileManager.default.fileExists(atPath: $0) }) {
                        package.appPath = existing
                        break
                    }
                }
            }
            return package
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    // The service already queries `brew search` for every missing kind. Keeping
    // this interface avoids caching or parsing Homebrew's private cache formats.
    func searchCatalog(_ query: String, kinds: [BrewKind]) -> (packages: [BrewPackage], missing: [BrewKind]) {
        ([], kinds)
    }

    static func outdated(_ data: Data) throws -> [String: String] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let formulae = root["formulae"] as? [[String: Any]], let casks = root["casks"] as? [[String: Any]] else {
            throw BrewFailure.message("Homebrew 返回的更新信息格式不正确。")
        }
        var versions: [String: String] = [:]
        for (kind, rows) in [(BrewKind.formula, formulae), (BrewKind.cask, casks)] {
            for row in rows {
                guard let name = row["name"] as? String, BrewCommand.validPackage(name), let current = row["current_version"] as? String else { continue }
                versions[kind.rawValue + ":" + name] = current
            }
        }
        return versions
    }

    static func detail(_ package: BrewPackage) -> String {
        var rows = [String]()
        if !package.description.isEmpty { rows.append(package.description) }
        rows.append("类型：" + package.kind.title + "\n包名：" + package.name + "\n版本：" + (package.version.isEmpty ? "未知" : package.version))
        if !package.availableVersion.isEmpty && package.availableVersion != package.version { rows.append("可用版本：" + package.availableVersion) }
        if !package.installedVersions.isEmpty { rows.append("已安装版本：" + package.installedVersions.joined(separator: "、")) }
        if !package.tap.isEmpty { rows.append("软件源：" + package.tap) }
        if package.kind == .formula && package.installed { rows.append(package.installedOnRequest ? "由用户主动安装" : "作为依赖安装") }
        if !package.dependencies.isEmpty { rows.append("依赖：" + package.dependencies.joined(separator: "、")) }
        if let homepage = package.metadata["homepage"] as? String, !homepage.isEmpty { rows.append("主页：" + homepage) }
        if package.kind == .cask {
            let rules = (package.metadata["artifacts"] as? [[String: Any]] ?? []).filter { $0.keys.contains("uninstall") || $0.keys.contains("zap") }
            if !rules.isEmpty, let data = try? JSONSerialization.data(withJSONObject: rules, options: [.prettyPrinted, .sortedKeys]) {
                rows.append("Homebrew 卸载与残留清理规则\n" + String(decoding: data, as: UTF8.self))
            } else { rows.append("没有可显示的卸载或 zap 规则；可读取完整详情。") }
        }
        return rows.joined(separator: "\n\n")
    }
}

struct BrewProcessResult {
    let status: Int32
    let output: Data
    let error: Data
    var errorText: String { String(decoding: error, as: UTF8.self) }
}

private final class BrewOutputBuffer {
    private(set) var data = Data()
    private(set) var exceededLimit = false

    func accept(_ bytes: Data) {
        let remaining = max(0, 32 * 1024 * 1024 - data.count)
        if bytes.count > remaining { exceededLimit = true }
        data.append(bytes.prefix(remaining))
    }
}

enum BrewProcess {
    static func run(_ installation: BrewInstallation, arguments: [String], askpass: String? = nil,
                    output: @escaping (String) -> Void = { _ in }) throws -> BrewProcessResult {
        let job = Process()
        job.executableURL = URL(fileURLWithPath: installation.executable)
        job.arguments = arguments
        var variables = ProcessInfo.processInfo.environment
        variables["PATH"] = [installation.prefix + "/bin", installation.prefix + "/sbin", variables["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"].joined(separator: ":")
        for key in ["HOMEBREW_NO_ANALYTICS", "HOMEBREW_NO_AUTO_UPDATE", "HOMEBREW_NO_INSTALL_CLEANUP", "HOMEBREW_NO_ENV_HINTS"] { variables[key] = "1" }
        variables["TERM"] = "dumb"
        variables.removeValue(forKey: "HOMEBREW_COLOR")
        if let askpass = askpass { variables["SUDO_ASKPASS"] = askpass; variables["MACPULSE_BREW_ASKPASS"] = "1" }
        job.environment = variables
        job.standardInput = FileHandle.nullDevice
        let channels = [Pipe(), Pipe()]
        let buffers = [BrewOutputBuffer(), BrewOutputBuffer()]
        job.standardOutput = channels[0]
        job.standardError = channels[1]
        try job.run()
        let drains = DispatchGroup()
        for index in channels.indices {
            drains.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { drains.leave() }
                var line = Data()
                let reader = channels[index].fileHandleForReading
                while true {
                    let bytes = reader.availableData
                    if bytes.isEmpty { break }
                    buffers[index].accept(bytes)
                    line.append(bytes)
                    if let newline = line.lastIndex(of: 10) {
                        output(String(decoding: line[...newline], as: UTF8.self))
                        line.removeSubrange(...newline)
                    }
                    if line.count >= 65536 { output(String(decoding: line, as: UTF8.self)); line.removeAll(keepingCapacity: true) }
                }
                if !line.isEmpty { output(String(decoding: line, as: UTF8.self)) }
            }
        }
        job.waitUntilExit()
        drains.wait()
        guard buffers.allSatisfy({ !$0.exceededLimit }) else { throw BrewFailure.message("Homebrew 的输出超过容量限制，请在终端检查。") }
        return BrewProcessResult(status: job.terminationStatus, output: buffers[0].data, error: buffers[1].data)
    }
}
