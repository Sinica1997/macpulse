// Homebrew 元数据与操作。参考 Pearcleaner 7724df7 的本地读取和原生 brew 执行方式；
// 不解释 Ruby、不自行删除 Cellar，也不复写 Homebrew 的依赖和 Cask 卸载规则。
import Foundation

enum BrewKind: String, CaseIterable {
    case formula, cask
    var title: String { self == .formula ? "Formula" : "Cask" }
}

struct BrewInstallation: Equatable {
    let executable: String
    let prefix: String

    static func detect(environment: [String: String] = ProcessInfo.processInfo.environment) -> BrewInstallation? {
        #if arch(arm64)
        var candidates = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
        #else
        var candidates = ["/usr/local/bin/brew", "/opt/homebrew/bin/brew"]
        #endif
        if let prefix = environment["HOMEBREW_PREFIX"], prefix.hasPrefix("/") {
            candidates.insert(prefix + "/bin/brew", at: 0)
        }
        candidates += (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }.map { String($0) + "/brew" }
        guard let executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        return BrewInstallation(executable: executable, prefix: URL(fileURLWithPath: executable).deletingLastPathComponent().deletingLastPathComponent().path)
    }
}

struct BrewPackage {
    let name: String
    let kind: BrewKind
    var displayName = ""
    var description = ""
    var version = ""
    var installedVersions: [String] = []
    var pinned = false
    var installedOnRequest = true
    var tap = ""
    var path = ""
    var dependencies: [String] = []
    var metadata: [String: Any] = [:]

    var id: String { kind.rawValue + ":" + name }
    var shortName: String { name.components(separatedBy: "/").last ?? name }
    var title: String { displayName.isEmpty ? shortName : displayName }
    var installed: Bool { !installedVersions.isEmpty }

    static func from(_ json: [String: Any], kind: BrewKind) -> BrewPackage? {
        guard let name = (kind == .cask ? json["full_token"] ?? json["token"] : json["full_name"] ?? json["name"]) as? String,
              BrewCommand.validPackage(name) else { return nil }
        var package = BrewPackage(name: name, kind: kind)
        package.displayName = (json["name"] as? [String])?.first ?? ""
        package.description = json["desc"] as? String ?? ""
        package.version = kind == .cask ? json["version"] as? String ?? "" : (json["versions"] as? [String: Any])?["stable"] as? String ?? ""
        package.tap = json["tap"] as? String ?? ""
        package.dependencies = kind == .cask ? ((json["depends_on"] as? [String: Any])?["formula"] as? [String] ?? []) : (json["dependencies"] as? [String] ?? [])
        return package
    }
}

enum BrewFailure: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

enum BrewCommand {
    case install(BrewPackage), upgrade(BrewPackage), uninstall(BrewPackage, zap: Bool)
    case pin(BrewPackage, pinned: Bool), upgradeAll, update, outdated
    case tap(String), untap(String), cleanup(preview: Bool), autoremove(preview: Bool), doctor

    static func validPackage(_ name: String) -> Bool {
        name.range(of: #"\A[A-Za-z0-9][A-Za-z0-9@+_.-]*(/[A-Za-z0-9][A-Za-z0-9@+_.-]*){0,2}\z"#, options: .regularExpression) != nil
    }
    static func validTap(_ name: String) -> Bool { validPackage(name) && name.split(separator: "/").count == 2 }

    var mutates: Bool {
        switch self { case .outdated, .doctor, .cleanup(preview: true), .autoremove(preview: true): return false; default: return true }
    }
    var title: String {
        switch self {
        case .install(let p): return "安装 \(p.shortName)"
        case .upgrade(let p): return "更新 \(p.shortName)"
        case .uninstall(let p, let zap): return "卸载 \(p.shortName)" + (zap ? "及其配置" : "")
        case .pin(let p, let pinned): return (pinned ? "固定 " : "取消固定 ") + p.shortName
        case .upgradeAll: return "更新全部未固定的软件包"
        case .update: return "更新 Homebrew 与软件源"
        case .outdated: return "检查软件包更新"
        case .tap(let name): return "添加软件源 \(name)"
        case .untap(let name): return "移除软件源 \(name)"
        case .cleanup(let preview): return preview ? "预览可清理缓存与旧版本" : "清理缓存与旧版本"
        case .autoremove(let preview): return preview ? "预览无用依赖" : "移除无用依赖"
        case .doctor: return "检查 Homebrew 环境"
        }
    }
    var impact: String {
        switch self {
        case .uninstall(let p, let zap):
            return "由 Homebrew 卸载 \(p.name)，并检查其他包是否依赖它。" + (zap ? "同时执行 Cask 的 zap 规则，可能删除配置和用户数据。" : "保留未被卸载规则指定的用户配置。") + "此操作不支持在 MacPulse 清理历史中撤销。"
        case .cleanup: return "由 Homebrew 按自身规则清理下载缓存和已安装包的旧版本，不能在 MacPulse 中撤销。"
        case .autoremove: return "由 Homebrew 判断并卸载不再被需要的依赖，不能在 MacPulse 中撤销。"
        case .untap: return "移除这个 Tap；仍有软件包使用时由 Homebrew 拒绝操作。"
        default: return "由 Homebrew 执行此操作，进度与结果显示在操作日志中。"
        }
    }
    func arguments() throws -> [String] {
        func packageArgs(_ verb: String, _ p: BrewPackage) throws -> [String] {
            guard Self.validPackage(p.name) else { throw BrewFailure.message("无效的软件包名称。") }
            return [verb, "--" + p.kind.rawValue, p.name]
        }
        switch self {
        case .install(let p): return try packageArgs("install", p)
        case .upgrade(let p): return try packageArgs("upgrade", p)
        case .uninstall(let p, let zap):
            var args = try packageArgs("uninstall", p)
            if zap && p.kind == .cask { args.insert("--zap", at: 1) }
            return args
        case .pin(let p, let pinned):
            guard p.kind == .formula, Self.validPackage(p.name) else { throw BrewFailure.message("只有 Formula 支持固定版本。") }
            return [pinned ? "pin" : "unpin", p.name]
        case .upgradeAll: return ["upgrade"]
        case .update: return ["update"]
        case .outdated: return ["outdated", "--json=v2"]
        case .tap(let name), .untap(let name):
            guard Self.validTap(name) else { throw BrewFailure.message("软件源格式应为 owner/repository。") }
            if case .tap = self { return ["tap", name] }; return ["untap", name]
        case .cleanup(let preview): return ["cleanup"] + (preview ? ["--dry-run"] : [])
        case .autoremove(let preview): return ["autoremove"] + (preview ? ["--dry-run"] : [])
        case .doctor: return ["doctor"]
        }
    }
}

/// 本地元数据读取在后台调用。只读安装记录，不按名称猜测可删除文件。
struct BrewRepository {
    let installation: BrewInstallation
    var home = FileManager.default.homeDirectoryForCurrentUser
    private let fm = FileManager.default

    private func directories(_ url: URL) -> [URL] {
        ((try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])) ?? []).filter {
            guard let values = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
            return values.isDirectory == true && values.isSymbolicLink != true
        }.sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedAscending }
    }
    static func json(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url), let value = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return value as? [String: Any]
    }

    func installed() throws -> [BrewPackage] {
        var packages: [BrewPackage] = []
        for kind in BrewKind.allCases {
            let base = URL(fileURLWithPath: installation.prefix).appendingPathComponent(kind == .formula ? "Cellar" : "Caskroom")
            // 目录不存在代表该类还没有包；存在但不可读必须报告错误，不能显示“没有安装”。
            if fm.fileExists(atPath: base.path), !fm.isReadableFile(atPath: base.path) { throw BrewFailure.message("无法读取 \(base.path)") }
            for directory in directories(base) {
                let token = directory.lastPathComponent
                guard BrewCommand.validPackage(token) else { continue }
                let versions = directories(directory)
                guard let latest = versions.last else { continue }
                let receiptURL = kind == .formula ? latest.appendingPathComponent("INSTALL_RECEIPT.json") : directory.appendingPathComponent(".metadata/INSTALL_RECEIPT.json")
                let receipt = Self.json(receiptURL) ?? [:]
                let source = receipt["source"] as? [String: Any] ?? [:]
                let tap = source["tap"] as? String ?? receipt["tap"] as? String ?? ""
                let name = !tap.isEmpty && tap != "homebrew/core" && tap != "homebrew/cask" ? tap + "/" + token : token
                var p = BrewPackage(name: name, kind: kind)
                p.tap = tap
                p.path = directory.path
                p.installedVersions = versions.map(\.lastPathComponent)
                p.version = latest.lastPathComponent
                if kind == .formula {
                    p.pinned = fm.fileExists(atPath: installation.prefix + "/var/homebrew/pinned/" + token)
                    p.installedOnRequest = receipt["installed_on_request"] as? Bool ?? true
                    p.dependencies = (receipt["runtime_dependencies"] as? [[String: Any]] ?? []).compactMap { $0["full_name"] as? String }
                    let rb = latest.appendingPathComponent(".brew/\(token).rb")
                    if let text = try? String(contentsOf: rb, encoding: .utf8), let range = text.range(of: #"(?m)^\s*desc\s+"([^"\n]+)""#, options: .regularExpression) {
                        p.description = String(text[range]).components(separatedBy: "\"").dropFirst().first ?? ""
                    }
                } else {
                    // 优先当前版本的安装快照，其次其他版本；版本与 timestamp 均按数值排序。
                    let metadata = directory.appendingPathComponent(".metadata")
                    let versionDirs = directories(metadata).sorted { left, right in
                        if left.lastPathComponent == p.version { return false }
                        if right.lastPathComponent == p.version { return true }
                        return left.lastPathComponent.compare(right.lastPathComponent, options: .numeric) == .orderedAscending
                    }
                    var info: [String: Any]?
                    for v in versionDirs.reversed() {
                        for timestamp in directories(v).reversed() {
                            if let value = Self.json(timestamp.appendingPathComponent("Casks/\(token).json")) { info = value; break }
                        }
                        if info != nil { break }
                    }
                    p.metadata = info ?? ["artifacts": receipt["uninstall_artifacts"] ?? [], "auto_updates": receipt["auto_updates"] ?? false]
                    p.displayName = (info?["name"] as? [String])?.first ?? ""
                    p.description = info?["desc"] as? String ?? ""
                }
                packages.append(p)
            }
        }
        return packages.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// Homebrew 缓存不存在时返回 nil，由调用者选择 brew search。JWS 的 payload 是 JSON 字符串。
    func catalog(kind: BrewKind) -> [BrewPackage]? {
        let api = home.appendingPathComponent("Library/Caches/Homebrew/api")
        guard let wrapper = Self.json(api.appendingPathComponent(kind == .formula ? "formula.jws.json" : "cask.jws.json")),
              let payload = wrapper["payload"] as? String, let data = payload.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        return array.compactMap { BrewPackage.from($0, kind: kind) }
    }

    static func outdated(_ data: Data) throws -> [String: String] {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["formulae"] is [[String: Any]], json["casks"] is [[String: Any]] else { throw BrewFailure.message("Homebrew 返回的更新信息格式不正确。") }
        var result: [String: String] = [:]
        for (kind, key) in [(BrewKind.formula, "formulae"), (.cask, "casks")] {
            for item in json[key] as? [[String: Any]] ?? [] {
                if let name = item["name"] as? String, let version = item["current_version"] as? String {
                    result[kind.rawValue + ":" + name] = version
                }
            }
        }
        return result
    }

    static func detail(_ p: BrewPackage) -> String {
        var parts: [String] = []
        if !p.description.isEmpty { parts.append(p.description) }
        parts.append("类型：\(p.kind.title)\n包名：\(p.name)\n版本：\(p.version.isEmpty ? "未知" : p.version)")
        if !p.tap.isEmpty { parts.append("软件源：\(p.tap)") }
        if !p.installedVersions.isEmpty { parts.append("已安装版本：" + p.installedVersions.joined(separator: "、")) }
        if p.kind == .formula && p.installed { parts.append(p.installedOnRequest ? "主动安装的软件包" : "作为其他软件包的依赖安装") }
        if !p.dependencies.isEmpty { parts.append("依赖：" + p.dependencies.joined(separator: "、")) }
        if let homepage = p.metadata["homepage"] as? String { parts.append("主页：" + homepage) }
        let artifacts = p.metadata["artifacts"] as? [[String: Any]] ?? []
        if p.kind == .cask {
            let rules = artifacts.filter { $0["uninstall"] != nil || $0["zap"] != nil }
            if !rules.isEmpty, let data = try? JSONSerialization.data(withJSONObject: rules, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
                parts.append("Homebrew 卸载 / 残留清理规则\n" + String(decoding: data, as: UTF8.self))
            } else { parts.append("暂无可显示的 uninstall / zap 规则。可点击“完整详情”读取 Homebrew 元数据。") }
        }
        return parts.joined(separator: "\n\n")
    }
}

struct BrewProcessResult {
    let status: Int32
    let output: Data
    let error: Data
    var errorText: String { String(decoding: error, as: UTF8.self) }
}

/// 两个管道同时排空，避免 Homebrew 大量输出 stderr 时卡死；退出码是唯一成功依据。
enum BrewProcess {
    static func run(_ installation: BrewInstallation, arguments: [String], askpass: String? = nil,
                    output: @escaping (String) -> Void = { _ in }) throws -> BrewProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: installation.executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = installation.prefix + "/bin:" + installation.prefix + "/sbin:" + (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        environment["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        environment["HOMEBREW_NO_ANALYTICS"] = "1"
        environment["HOMEBREW_NO_INSTALL_CLEANUP"] = "1"
        environment["HOMEBREW_NO_ENV_HINTS"] = "1"
        environment["HOMEBREW_COLOR"] = nil
        environment["TERM"] = "dumb"
        if let askpass = askpass {
            environment["SUDO_ASKPASS"] = askpass
            environment["MACPULSE_BREW_ASKPASS"] = "1"
        }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout; process.standardError = stderr
        try process.run()
        let group = DispatchGroup()
        let capturedOutput = BrewCapture(), capturedError = BrewCapture()
        for (pipe, capture) in [(stdout, capturedOutput), (stderr, capturedError)] {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { group.leave() }
                var pending = Data()
                while true {
                    let data = pipe.fileHandleForReading.availableData
                    if data.isEmpty { break }
                    capture.append(data)
                    pending.append(data)
                    // 按行解码，不在 UTF-8 多字节字符中间截断。
                    if let end = pending.lastIndex(of: 10) {
                        output(String(decoding: pending[...end], as: UTF8.self))
                        pending.removeSubrange(...end)
                    }
                    if pending.count > 64 * 1024 { output(String(decoding: pending, as: UTF8.self)); pending.removeAll(keepingCapacity: true) }
                }
                if !pending.isEmpty { output(String(decoding: pending, as: UTF8.self)) }
            }
        }
        process.waitUntilExit()
        group.wait()
        if capturedOutput.overflow { throw BrewFailure.message("Homebrew 输出超过 32 MB，请在终端检查。") }
        return BrewProcessResult(status: process.terminationStatus, output: capturedOutput.data, error: capturedError.data)
    }
}

private final class BrewCapture {
    var data = Data()
    var overflow = false
    func append(_ chunk: Data) {
        let limit = 32 * 1024 * 1024
        if data.count + chunk.count > limit { overflow = true }
        data.append(chunk.prefix(max(0, limit - data.count)))
    }
}
