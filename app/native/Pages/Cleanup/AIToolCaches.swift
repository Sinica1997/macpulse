// AI 工具占用检测与清理。按路径分类，文件正文和对话内容不参与检测。
// 类别参考：https://github.com/iliyami/MacSai；BSD-3-Clause 原文保留在仓库根目录 THIRD_PARTY_NOTICES.txt。
import AppKit

final class AIStorageScanControl {
    private let lock = NSLock()
    private var stopped = false
    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
    func cancel() {
        lock.lock()
        stopped = true
        lock.unlock()
    }
}

struct AIStorageIdentity: Equatable {
    let device: Int32
    let inode: UInt64
    let mode: UInt16
    let modifiedSeconds: Int64
    let modifiedNanos: Int64

    init(_ value: stat) {
        device = value.st_dev
        inode = value.st_ino
        mode = value.st_mode
        modifiedSeconds = Int64(value.st_mtimespec.tv_sec)
        modifiedNanos = Int64(value.st_mtimespec.tv_nsec)
    }
}

struct AIStorageItem {
    let path: String
    let bytes: Double
    let complete: Bool
    let note: String
    let identity: AIStorageIdentity?
    let blockedReason: String?
    var children: [[String: String]] = []
    var cleanable: Bool { complete && identity != nil && blockedReason == nil && bytes > 0 }
}

struct AICacheGroup {
    let key: String
    let category: AIStorageCategory
    let needsQuit: Bool
    var items: [AIStorageItem]
    var title: String { category.title }
    var note: String { category.note }
    var bytes: Double { items.reduce(0) { $0 + $1.bytes } }
    var complete: Bool { items.allSatisfy(\.complete) }
    var cleanableItems: [AIStorageItem] { category.cleanable ? items.filter(\.cleanable) : [] }
    var cleanableBytes: Double { cleanableItems.reduce(0) { $0 + $1.bytes } }
}

struct AIToolReport {
    let id: String
    let name: String
    let note: String
    let appPath: String?
    let running: Bool
    var groups: [AICacheGroup]
    var bytes: Double { groups.reduce(0) { $0 + $1.bytes } }
    var complete: Bool { groups.allSatisfy(\.complete) }
    var cleanableBytes: Double { groups.reduce(0) { $0 + $1.cleanableBytes } }
}

enum AIToolCaches {
    struct Environment {
        var home = NSHomeDirectory()
        var codexHome: String?
        var claudeHome: String?
        var runningBundles: Set<String> = []
        /// nil 时读取本机进程。测试可以传入空快照。
        var processes: [String]?
        var apps: [String: String] = [:]
        var managedTools: [AIManagedTool] = []
        var scanControl: AIStorageScanControl?
        var globalPrefixes = ["/opt/homebrew", "/usr/local"]
        var maxEntries = 500_000
        var maxSeconds: TimeInterval = 60
    }

    /// 检测和执行都拒绝路径任意一级的符号链接。
    static func safePath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains("//"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return false }
        var current = path
        while current != "/" {
            var info = stat()
            guard lstat(current, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else { return false }
            current = (current as NSString).deletingLastPathComponent
        }
        return true
    }

    static func mainThreadEnvironment() -> Environment {
        var env = Environment()
        let variables = ProcessInfo.processInfo.environment
        env.codexHome = variables["CODEX_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
        env.claudeHome = variables["CLAUDE_CONFIG_DIR"].flatMap { $0.hasPrefix("/") ? $0 : nil }
        env.runningBundles = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        for id in ["com.openai.codex", "com.openai.chat", "com.anthropic.claudefordesktop", "com.tencent.workbuddy.mac",
                   "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders"] {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { env.apps[id] = url.path }
        }
        return env
    }

    static func oldClaudeVersions(_ env: Environment) -> [String] {
        let directory = env.home + "/.local/share/claude/versions"
        let versions = childNames(directory).filter { $0.range(of: #"^\d+\.\d+\.\d+([-.][a-zA-Z0-9.]+)?$"#, options: .regularExpression) != nil }
            .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
        var keep = Set<String>()
        if let newest = versions.last { keep.insert(newest) }
        for link in [env.home + "/.local/bin/claude", (env.claudeHome ?? env.home + "/.claude") + "/local/claude"] {
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link) {
                keep.insert((target as NSString).lastPathComponent)
            }
        }
        let locks = env.home + "/.local/state/claude/locks"
        if FileManager.default.fileExists(atPath: locks),
           !safePath(locks) || (try? FileManager.default.contentsOfDirectory(atPath: locks)) == nil { return [] }
        for lock in childNames(locks) where lock.hasSuffix(".lock") {
            keep.insert(String(lock.dropLast(5).split(separator: "#").first ?? ""))
        }
        for process in env.processes ?? [] where process.hasPrefix(directory + "/") {
            keep.insert(String(process.dropFirst(directory.count + 1).split(separator: "/").first ?? ""))
        }
        return versions.filter { !keep.contains($0) }.map { directory + "/" + $0 }
    }

    static func targets(_ root: Root, environment: Environment, depth: Int = 0) -> [Target] {
        if editorCleanupPath(root.path, home: environment.home) { return [] }
        if case .fixed(let category, let note) = root.layout {
            return [Target(path: root.path, category: category, note: note)]
        }
        if case .managed = root.layout {
            let cacheRoot = root.path.hasPrefix(environment.home + "/Library/Caches/") || root.path.hasSuffix("/Library/Caches")
            if cacheRoot { return [Target(path: root.path, category: .cache, note: "该应用的标准缓存目录")] }
            let (kind, note) = category((root.path as NSString).lastPathComponent, layout: .managed)
            if kind.cleanable || kind == .models { return [Target(path: root.path, category: kind, note: note)] }
        }
        let names = childNames(root.path)
        // 无权限的根也显示为未完整读取，不能被解释为零占用。
        if names.isEmpty { return [Target(path: root.path, category: .other, note: "数据根目录，无法进一步分类或目录为空")] }
        if case .versions = root.layout {
            let old = Set(oldClaudeVersions(environment))
            return names.map { name in
                let path = root.path + "/" + name
                return Target(path: path, category: old.contains(path) ? .updates : .runtime,
                              note: old.contains(path) ? "闲置的 Claude Code 旧版本" : "保留的 CLI 安装文件或版本", needsQuit: false)
            }
        }
        var result: [Target] = []
        for name in names {
            let path = root.path + "/" + name
            if case .managed = root.layout, depth < 4,
               ["Data", "Library", "Application Support", "Default", "Service Worker", "Partitions"].contains(name) {
                result += targets(Root(path: path, layout: .managed), environment: environment, depth: depth + 1)
                continue
            }
            if case .electron = root.layout, depth < 4 {
                let wrapper = ["Default", "Network", "Service Worker", "app", "Partitions", "Data"].contains(name) || name.hasPrefix("Profile ")
                let partition = (root.path as NSString).lastPathComponent == "Partitions"
                if wrapper || partition {
                    result += targets(Root(path: path, layout: .electron), environment: environment, depth: depth + 1)
                    continue
                }
            }
            let (category, note) = category(name, layout: root.layout)
            result.append(Target(path: path, category: category, note: note))
        }
        return result
    }

    /// 编辑器的下载包和并存旧版本由缓存清理统一管理，兼容此前保存的 AI 发现结果。
    static func editorCleanupPath(_ path: String, home: String) -> Bool {
        for support in ["Code", "Code - Insiders"] {
            for name in ["CachedExtensionVSIXs", "CachedExtensions"] {
                let directory = home + "/Library/Application Support/" + support + "/" + name
                if path == directory || path.hasPrefix(directory + "/") { return true }
            }
        }
        for editor in [".vscode", ".vscode-insiders"] {
            let directory = home + "/" + editor + "/extensions"
            guard path.hasPrefix(directory + "/") else { continue }
            let name = String(path.dropFirst(directory.count + 1).split(separator: "/").first ?? "")
            guard let version = name.range(of: #"-\d+(?:\.\d+){1,3}"#, options: .regularExpression) else { continue }
            let prefix = String(name[..<version.lowerBound])
            return !currentEditorPackages(directory, prefixes: [prefix]).contains(name)
        }
        return false
    }

    private final class Measurement {
        var links = Set<String>()
        var entries = 0
        let deadline: Date
        let maximum: Int
        let targetPaths: Set<String>
        let home: String
        let control: AIStorageScanControl?

        init(_ environment: Environment, paths: Set<String>) {
            deadline = Date().addingTimeInterval(environment.maxSeconds)
            maximum = environment.maxEntries
            targetPaths = paths
            home = environment.home
            control = environment.scanControl
        }

        var exhausted: Bool { entries >= maximum || Date() >= deadline || control?.isCancelled == true }

        func item(_ target: Target) -> AIStorageItem? {
            var info = stat()
            guard lstat(target.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                return AIStorageItem(path: target.path, bytes: 0, complete: false, note: target.note,
                                     identity: nil, blockedReason: "没有读取权限或路径已变化")
            }
            let identity = AIStorageIdentity(info)
            if info.st_mode & S_IFMT == S_IFLNK {
                return AIStorageItem(path: target.path, bytes: Double(info.st_blocks) * 512, complete: true,
                                     note: target.note + "，仅统计符号链接自身", identity: identity,
                                     blockedReason: "符号链接保留，目标未跟随")
            }
            guard safePath(target.path) else {
                return AIStorageItem(path: target.path, bytes: 0, complete: false, note: target.note,
                                     identity: identity, blockedReason: "路径包含符号链接或上级目录无法读取，目标未统计")
            }
            var complete = !exhausted
            var blocked: String? = target.category.cleanable ? nil : "此类数据保留"
            if target.category.cleanable && isKept(target.path, home: home) { blocked = "路径含会话、文件或配置数据" }
            func allocated(_ path: String, _ status: stat) -> Double {
                entries += 1
                if status.st_mode & S_IFMT == S_IFREG && status.st_nlink > 1 {
                    guard links.insert("\(status.st_dev):\(status.st_ino)").inserted else { return 0 }
                }
                return Double(status.st_blocks) * 512
            }
            var bytes = complete ? allocated(target.path, info) : 0
            var children: [[String: String]] = []
            if info.st_mode & S_IFMT == S_IFDIR && complete {
                let walker = FileManager.default.enumerator(at: URL(fileURLWithPath: target.path), includingPropertiesForKeys: nil,
                                                             options: [], errorHandler: { _, _ in complete = false; return true })
                if let walker = walker {
                    while !exhausted {
                        let next = autoreleasepool { walker.nextObject() as? URL }
                        guard let next = next else { break }
                        if targetPaths.contains(next.path) {
                            if target.category.cleanable { blocked = "内部包含单独统计的数据，请在原应用中管理" }
                            walker.skipDescendants()
                            continue
                        }
                        var child = stat()
                        guard lstat(next.path, &child) == 0 else { complete = false; continue }
                        if children.count < 32 && next.deletingLastPathComponent().path == target.path {
                            children.append(["name": next.lastPathComponent, "type": child.st_mode & S_IFMT == S_IFDIR ? "directory" : "file"])
                        }
                        if child.st_mode & S_IFMT == S_IFLNK { walker.skipDescendants() }
                        if target.category.cleanable && protectedChild(next.lastPathComponent) {
                            blocked = "内部包含会话、文件、数据库或设置数据，请在原应用中管理"
                        }
                        bytes += allocated(next.path, child)
                    }
                    if exhausted { complete = false }
                } else { complete = false }
            }
            if !complete { blocked = "未完整读取，大小为已读下限，请重新检测或检查读取权限" }
            return AIStorageItem(path: target.path, bytes: bytes, complete: complete, note: target.note,
                                 identity: identity, blockedReason: blocked, children: children)
        }
    }

    static func protectedChild(_ name: String) -> Bool {
        let lower = name.lowercased()
        return keepNames.contains(lower) || lower.hasSuffix(".sqlite") || lower.contains(".sqlite-")
            || lower.hasSuffix(".sqlite3") || lower.hasSuffix(".db") || lower.hasSuffix(".vscdb") || lower.hasSuffix(".jsonl")
    }

    /// 每次按当前目录现场统计。根目录、父子目录和跨入口的硬链接只计一次。
    static func detect(_ base: Environment) -> [AIToolReport] {
        var env = base
        for tool in env.managedTools where !tool.bundleID.isEmpty && !tool.appPath.isEmpty { env.apps[tool.bundleID] = tool.appPath }
        env.processes = base.processes ?? readableProcessExecutablePaths()
        let processPaths = (env.processes ?? []).map { $0.lowercased() }
        let definitions = tools(env)
        if env.scanControl?.isCancelled == true { return [] }
        var claimed = Set<String>()
        let plans = definitions.map { tool -> (Tool, [Target]) in
            var paths = tool.roots.flatMap { targets($0, environment: env) }
            if !tool.id.contains("/"), !["codex", "claude-code"].contains(tool.id),
               let app = tool.bundleIDs.compactMap({ env.apps[$0] }).first {
                paths.append(Target(path: app, category: .runtime, note: "已安装的桌面应用"))
            }
            return (tool, paths.filter { claimed.insert($0.path).inserted })
        }
        let measurement = Measurement(env, paths: claimed)
        // 保留数据优先计入共享硬链接，避免把仍由运行组件持有的文件算成可释放空间。
        let orderedTargets = plans.flatMap { $0.1 }.sorted {
            if $0.category.cleanable != $1.category.cleanable { return !$0.category.cleanable }
            return $0.path < $1.path
        }
        var measured: [String: AIStorageItem] = [:]
        for target in orderedTargets { measured[target.path] = measurement.item(target) }
        var reports: [AIToolReport] = []
        for (tool, paths) in plans {
            var groups: [AICacheGroup] = []
            for target in paths {
                guard let item = measured[target.path] else { continue }
                let key = tool.id + "/" + target.category.rawValue + (!target.needsQuit && target.category.cleanable ? "/versions" : "")
                if let index = groups.firstIndex(where: { $0.key == key }) { groups[index].items.append(item) }
                else { groups.append(AICacheGroup(key: key, category: target.category, needsQuit: target.needsQuit, items: [item])) }
            }
            guard !groups.isEmpty else { continue }
            groups.sort { AIStorageCategory.allCases.firstIndex(of: $0.category)! < AIStorageCategory.allCases.firstIndex(of: $1.category)! }
            reports.append(AIToolReport(id: tool.id, name: tool.name, note: tool.note,
                                        appPath: tool.bundleIDs.compactMap { env.apps[$0] }.first,
                                        running: tool.bundleIDs.contains(where: env.runningBundles.contains) || processPaths.contains(where: tool.processMatches),
                                        groups: groups))
        }
        return reports
    }

    struct CleanResult {
        var moved: [(original: String, trashed: String, bytes: Double)] = []
        var skipped: [(path: String, reason: String)] = []
    }

    /// 只移动用户确认过、身份未变化、重新检测仍允许清理的项目。
    static func clean(keys: Set<String>, environment: Environment, approvedItems: [AIStorageItem],
                      protection: (String) -> String? = { FileActions.protectedReason($0) },
                      move: (String) throws -> String = CleanupHistory.moveToTrash) -> CleanResult {
        var result = CleanResult()
        let fresh = detect(environment)
        let definitions = tools(environment)
        var approvedPaths = Set<String>()
        for approved in approvedItems where approvedPaths.insert(approved.path).inserted {
            let found = fresh.lazy.flatMap { report in report.groups.map { (report, $0) } }.first { report, group in
                keys.contains(group.key) && group.cleanableItems.contains { $0.path == approved.path }
            }
            guard let (report, group) = found,
                  let current = group.cleanableItems.first(where: { $0.path == approved.path }), approved.cleanable else {
                result.skipped.append((approved.path, "已变化、未完整读取或属于保留数据，请重新检测")); continue
            }
            let processes = (environment.processes ?? readableProcessExecutablePaths()).map { $0.lowercased() }
            let running = report.running || definitions.first(where: { $0.id == report.id }).map { tool in processes.contains(where: tool.processMatches) } == true
            if group.needsQuit && running {
                result.skipped.append((approved.path, "\(report.name) 正在运行，请先退出")); continue
            }
            let inUse = processes.contains { $0 == current.path.lowercased() || $0.hasPrefix(current.path.lowercased() + "/") }
            if inUse || (!group.needsQuit && !oldClaudeVersions(environment).contains(current.path)) {
                result.skipped.append((approved.path, "版本正在使用或版本状态已变化，请重新检测")); continue
            }
            var status = stat()
            if current.identity != approved.identity || current.bytes != approved.bytes || !safePath(current.path)
                || lstat(current.path, &status) != 0 || AIStorageIdentity(status) != current.identity {
                result.skipped.append((approved.path, "确认后文件已变化，请重新检测")); continue
            }
            if let reason = protection(current.path) { result.skipped.append((current.path, reason)); continue }
            do {
                let trashed = try move(current.path)
                result.moved.append((current.path, trashed, current.bytes))
            } catch { result.skipped.append((current.path, error.localizedDescription)) }
        }
        return result
    }
}
