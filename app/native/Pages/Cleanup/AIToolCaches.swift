// 缓存清理 · AI 工具缓存：检测 ChatGPT / Codex、Claude、Claude Code、WorkBuddy，只清理可以重新生成的缓存。
// 类别参考：https://github.com/iliyami/MacSai；BSD-3-Clause 原文保留在仓库根目录 THIRD_PARTY_NOTICES.txt。
// 参考 MacSai 的 AI 工具缓存规则并做了改进：
//   · 只列出明确的缓存目录（白名单），从不整个清理工具的数据目录；路径里出现会话、历史、设置、登录等名字的一律跳过；
//   · 工具（包括后台的命令行进程）正在运行时，相关项目不能勾选，清理前还会再检查一次；
//   · Claude Code 的旧版本只清理没有在用的：当前链接的版本、被锁定的版本、正在运行的版本和最新版本都保留；
//   · 同一文件的硬链接只计一次（例如 ClaudeCode.app 与当前版本是同一个文件）；
//   · 移到废纸篓，并记入「清理历史」，可以整批放回原处。
// 聊天记录、会话、历史、项目、设置、登录信息、插件、日志、运行时与记忆一律不碰。

import AppKit

/// 一类可清理的项目（同一工具下的若干路径）。
struct AICacheGroup {
    /// 工具标识 + 类别，例如 "claude-code/versions"。
    let key: String
    let title: String
    let note: String
    /// 只有工具退出后才能清理。
    let needsQuit: Bool
    var items: [(path: String, bytes: Double)]
    var bytes: Double { items.reduce(0) { $0 + $1.bytes } }
}

struct AIToolReport {
    let id: String
    let name: String
    /// 已安装的应用（显示图标）。
    let appPath: String?
    /// 应用或它的命令行进程正在运行。
    let running: Bool
    var groups: [AICacheGroup]
    var bytes: Double { groups.reduce(0) { $0 + $1.bytes } }
}

enum AIToolCaches {
    /// 进程与应用的快照：在主线程读取运行中的应用，在后台读取进程路径。
    struct Environment {
        var home = NSHomeDirectory()
        var runningBundles: Set<String> = []
        /// 运行中进程的可执行文件路径（已解析符号链接）。
        var processes: [String] = []
        /// 已安装应用的位置（按 bundle id）。
        var apps: [String: String] = [:]
    }

    struct Group {
        let kind: String
        let title: String
        let note: String
        let needsQuit: Bool
        let paths: (Environment) -> [String]
    }

    struct Tool {
        let id: String
        let name: String
        let bundleIDs: [String]
        /// 存在任意一个就算检测到（相对主目录）。
        let markers: [String]
        /// 判断一个进程是否属于这个工具（参数是小写的可执行文件路径）。
        let isProcess: (String) -> Bool
        let groups: [Group]
    }

    // MARK: 规则

    /// Chromium / Electron 可以重新生成的缓存目录。IndexedDB、Local Storage、Session Storage、Cookies 等保存登录与对话，不在其中。
    static func electron(_ base: String) -> [String] {
        ["Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache", "GraphiteDawnCache", "GPUPersistentCache",
         "ShaderCache", "GrShaderCache", "Service Worker/CacheStorage", "Service Worker/ScriptCache", "component_crx_cache",
         "extensions_crx_cache"].map { base + "/" + $0 }
    }

    /// 崩溃报告（已上传或待上传）。
    static func crashes(_ base: String) -> [String] { ["Crashpad/completed", "Crashpad/pending", "Crashpad/new"].map { base + "/" + $0 } }

    static let support = "Library/Application Support"

    static let tools: [Tool] = [
        Tool(id: "chatgpt", name: "ChatGPT / Codex", bundleIDs: ["com.openai.codex", "com.openai.chat"],
             markers: [".codex", support + "/Codex", support + "/com.openai.chat"],
             isProcess: { $0.contains("/chatgpt.app/") || $0.contains("/codex.app/") || ($0 as NSString).lastPathComponent == "codex" },
             groups: [
                Group(kind: "ui", title: "界面缓存", note: "网页渲染、图形与组件下载缓存，打开应用时自动重建", needsQuit: true) { _ in
                    electron(support + "/Codex") + electron(support + "/Codex/Default")
                        + ["Library/Caches/Codex", "Library/Caches/com.openai.codex", "Library/Caches/com.openai.chat"]
                },
                Group(kind: "crash", title: "崩溃报告", note: "已生成的崩溃报告", needsQuit: true) { _ in crashes(support + "/Codex") },
                Group(kind: "cli", title: "Codex 临时文件", note: "命令行的临时目录与终端环境快照；会话与历史在 sessions 中，不会清理",
                      needsQuit: true) { _ in [".codex/.tmp", ".codex/shell_snapshots"] },
             ]),
        Tool(id: "claude", name: "Claude", bundleIDs: ["com.anthropic.claudefordesktop"],
             markers: [support + "/Claude"],
             isProcess: { $0.contains("/claude.app/") },
             groups: [
                Group(kind: "ui", title: "界面缓存", note: "网页渲染与图形缓存、更新残留，打开应用时自动重建", needsQuit: true) { _ in
                    electron(support + "/Claude")
                        + ["Library/Caches/com.anthropic.claudefordesktop", "Library/Caches/com.anthropic.claudefordesktop.ShipIt"]
                },
                Group(kind: "crash", title: "崩溃报告", note: "已生成的崩溃报告", needsQuit: true) { _ in crashes(support + "/Claude") },
             ]),
        Tool(id: "claude-code", name: "Claude Code（命令行）", bundleIDs: [],
             markers: [".claude", ".local/share/claude"],
             isProcess: { path in
                 path.contains("/.local/share/claude/versions/") || path.contains("/claudecode.app/")
                     || ((path as NSString).lastPathComponent == "claude" && !path.contains("/claude.app/"))
             },
             groups: [
                Group(kind: "versions", title: "旧版本", note: "自动更新后留下的旧程序；正在使用、被锁定和最新的版本都会保留",
                      needsQuit: false) { env in oldClaudeVersions(env) },
                Group(kind: "cache", title: "缓存与遥测队列", note: "更新日志缓存与待发送的遥测；会话、历史、项目与设置不会清理",
                      needsQuit: true) { _ in [".claude/cache", ".claude/telemetry"] },
                Group(kind: "mcp", title: "MCP 日志（npm 安装的旧版）", note: "旧版命令行写下的 MCP 服务器日志", needsQuit: true) { _ in
                    ["Library/Caches/claude-cli-nodejs"]
                },
             ]),
        Tool(id: "workbuddy", name: "WorkBuddy", bundleIDs: ["com.tencent.workbuddy.mac"],
             markers: [".workbuddy", support + "/WorkBuddy"],
             isProcess: { $0.contains("/workbuddy.app/") },
             groups: [
                Group(kind: "ui", title: "界面缓存", note: "网页渲染与图形缓存、更新残留，打开应用时自动重建；对话、连接器与密钥不会清理",
                      needsQuit: true) { _ in
                    electron(".workbuddy/app") + electron(support + "/WorkBuddy")
                        + ["Library/Caches/com.tencent.workbuddy.mac", "Library/Caches/com.tencent.workbuddy.mac.ShipIt"]
                },
                Group(kind: "crash", title: "崩溃报告", note: "已生成的崩溃报告", needsQuit: true) { _ in
                    crashes(".workbuddy/app") + crashes(support + "/WorkBuddy")
                },
             ]),
    ]

    /// 保存会话、历史、设置、登录信息等的名字：路径里出现任何一个都不清理（防止规则写错时误删）。
    static let keepNames: Set<String> = [
        "projects", "history.jsonl", "file-history", "todos", "plans", "tasks", "jobs", "sessions", "archived_sessions",
        "session-env", "memory", "memories", "IndexedDB", "Local Storage", "Session Storage", "WebStorage", "databases",
        "blob_storage", "Cookies", "Partitions", "connectors", "skills", "rules", "plugins", "logs", "auth.json",
        "config.toml", "settings.json", "paste-cache", "computer-use", "codex-runtimes", "artifact-sessions",
    ]

    /// 只看主目录以下的部分（主目录本身的路径里出现这些名字不算）。
    static func isKept(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        let relative = path.hasPrefix(home + "/") ? String(path.dropFirst(home.count + 1)) : path
        return relative.split(separator: "/").contains { keepNames.contains(String($0)) }
    }

    /// Claude Code 可以清理的旧版本：保留当前链接的、被锁定的、正在运行的和最新的版本。
    static func oldClaudeVersions(_ env: Environment) -> [String] {
        let directory = env.home + "/.local/share/claude/versions"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return [] }
        let versions = names.filter { !$0.hasPrefix(".") }.sorted { $0.compare($1, options: .numeric) == .orderedAscending }
        var keep = Set<String>()
        if let newest = versions.last { keep.insert(newest) }
        for link in [env.home + "/.local/bin/claude", env.home + "/.claude/local/claude"] {
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link) { keep.insert((target as NSString).lastPathComponent) }
        }
        // 锁文件形如 2.1.322.lock 或 2.1.322#3567.lock：正在使用或正在安装
        for lock in (try? FileManager.default.contentsOfDirectory(atPath: env.home + "/.local/state/claude/locks")) ?? [] where lock.hasSuffix(".lock") {
            keep.insert(String(lock.dropLast(5).split(separator: "#").first ?? ""))
        }
        for process in env.processes where process.hasPrefix(directory + "/") {
            keep.insert(String(process.dropFirst(directory.count + 1).split(separator: "/").first ?? ""))
        }
        return versions.filter { !keep.contains($0) }.map { directory + "/" + $0 }
    }

    // MARK: 检测

    /// 在主线程读取运行中的应用与已安装的应用。
    static func mainThreadEnvironment() -> Environment {
        var env = Environment()
        env.runningBundles = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        for tool in tools {
            for id in tool.bundleIDs where env.apps[id] == nil {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { env.apps[id] = url.path }
            }
        }
        return env
    }

    /// 检测各个工具并统计可清理的大小。会遍历缓存目录，在后台调用。
    static func detect(_ base: Environment) -> [AIToolReport] {
        var env = base
        env.processes = readableProcessExecutablePaths()
        let lowered = env.processes.map { $0.lowercased() }
        var reports: [AIToolReport] = []
        for tool in tools {
            let appPath = tool.bundleIDs.lazy.compactMap { env.apps[$0] }.first
            let running = tool.bundleIDs.contains(where: env.runningBundles.contains) || lowered.contains(where: tool.isProcess)
            var countedLinks = Set<String>()
            var groups: [AICacheGroup] = []
            var seen = Set<String>()
            for group in tool.groups {
                var items: [(path: String, bytes: Double)] = []
                for raw in group.paths(env) {
                    let path = raw.hasPrefix("/") ? raw : env.home + "/" + raw
                    guard seen.insert(path).inserted, !isKept(path, home: env.home) else { continue }
                    var info = stat()
                    // 不跟随符号链接：缓存目录被换成指向别处的链接时不清理
                    guard lstat(path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else { continue }
                    let bytes = info.st_mode & S_IFMT == S_IFDIR
                        ? DirectoryListing.directorySize(URL(fileURLWithPath: path), countedLinks: &countedLinks, cancelled: { false }).0
                        : fileBytes(path, info, &countedLinks)
                    if bytes > 0 { items.append((path, bytes)) }       // 空目录不必清理
                }
                if !items.isEmpty {
                    groups.append(AICacheGroup(key: tool.id + "/" + group.kind, title: group.title, note: group.note,
                                               needsQuit: group.needsQuit, items: items))
                }
            }
            let installed = appPath != nil || tool.markers.contains { FileManager.default.fileExists(atPath: env.home + "/" + $0) }
            guard installed || !groups.isEmpty else { continue }
            reports.append(AIToolReport(id: tool.id, name: tool.name, appPath: appPath, running: running, groups: groups))
        }
        return reports
    }

    private static func fileBytes(_ path: String, _ info: stat, _ countedLinks: inout Set<String>) -> Double {
        if info.st_nlink > 1 { guard countedLinks.insert("\(info.st_dev):\(info.st_ino)").inserted else { return 0 } }
        return Double(info.st_blocks) * 512
    }

    // MARK: 清理

    struct CleanResult {
        var moved: [(original: String, trashed: String, bytes: Double)] = []
        var skipped: [(path: String, reason: String)] = []
    }

    /// 把所选类别移到废纸篓。执行前重新检测：只移动此刻仍然存在、仍在白名单里、工具没有运行的项目。在后台调用。
    static func clean(keys: Set<String>, environment: Environment) -> CleanResult {
        var result = CleanResult()
        for report in detect(environment) {
            for group in report.groups where keys.contains(group.key) {
                if group.needsQuit && report.running {
                    result.skipped += group.items.map { ($0.path, "\(report.name) 正在运行，请先退出") }
                    continue
                }
                // 外层目录先移走；里面的项目随它一起进了废纸篓
                for item in group.items.sorted(by: { $0.path.count < $1.path.count }) {
                    if result.moved.contains(where: { item.path.hasPrefix($0.original + "/") }) { continue }
                    if let reason = FileActions.protectedReason(item.path) { result.skipped.append((item.path, reason)); continue }
                    do {
                        let trashed = try CleanupHistory.moveToTrash(item.path)
                        result.moved.append((item.path, trashed, item.bytes))
                    } catch {
                        result.skipped.append((item.path, error.localizedDescription))
                    }
                }
            }
        }
        return result
    }
}
