// AI 工具的本地存储归属。只读取目录结构和公开的安装元数据。
import Foundation

enum AIStorageCategory: String, CaseIterable {
    case history, files, cache, updates, logs, models, runtime, settings, other

    var title: String {
        switch self {
        case .history: return "对话历史与会话"
        case .files: return "附件与工作文件"
        case .cache: return "可重建缓存"
        case .updates: return "更新包与闲置旧版本"
        case .logs: return "日志与诊断"
        case .models: return "模型与推理数据"
        case .runtime: return "程序与运行组件"
        case .settings: return "设置与登录数据"
        case .other: return "其他待确认数据"
        }
    }

    var cleanable: Bool { self == .cache || self == .updates }

    var note: String {
        switch self {
        case .history: return "会话记录、历史索引或应用本地数据库，保留。"
        case .files: return "附件、粘贴内容、工作副本或生成文件，保留。"
        case .cache: return "明确识别的可重建缓存，退出相关工具后可移到废纸篓。"
        case .updates: return "下载的组件、安装包或已确认闲置的旧程序，清理后可能需要重新下载。"
        case .logs: return "运行日志、遥测队列或诊断数据，供排查问题，保留。"
        case .models: return "模型权重、推理资源或索引，核对用途后通过原应用管理。"
        case .runtime: return "已安装程序、插件、模型或运行依赖，保留。"
        case .settings: return "偏好设置、认证状态、连接器或密钥相关数据，保留。"
        case .other: return "当前版本无法确认用途，保留。"
        }
    }
}

extension AIToolCaches {
    enum Layout {
        case codex, claude, electron, versions, managed
        case fixed(AIStorageCategory, String)
    }

    struct Root {
        let path: String
        let layout: Layout
    }

    struct Target {
        let path: String
        let category: AIStorageCategory
        let note: String
        var needsQuit = true
    }

    struct Tool {
        let id: String
        let name: String
        let note: String
        let bundleIDs: [String]
        let roots: [Root]
        let processMatches: (String) -> Bool
    }

    static let electronCacheNames: Set<String> = [
        "Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache", "GraphiteDawnCache",
        "GPUPersistentCache", "ShaderCache", "GrShaderCache", "CacheStorage", "ScriptCache",
    ]
    static let downloadNames: Set<String> = ["component_crx_cache", "extensions_crx_cache"]
    static let keepNames: Set<String> = Set([
        "projects", "history", "history.jsonl", "file-history", "todos", "plans", "tasks", "jobs", "sessions",
        "archived_sessions", "session-env", "memory", "memories", "indexeddb", "local storage", "session storage",
        "webstorage", "databases", "blob_storage", "cookies", "partitions", "connectors", "skills", "rules", "plugins",
        "logs", "auth.json", "config.toml", "settings.json", "paste-cache", "computer-use", "codex-runtimes",
        "artifact-sessions", "attachments", "worktrees", "artifacts",
    ])

    static func isKept(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        let relative = path.hasPrefix(home + "/") ? String(path.dropFirst(home.count + 1)) : path
        return relative.split(separator: "/").contains { keepNames.contains($0.lowercased()) }
    }

    static func childNames(_ path: String) -> [String] {
        guard safePath(path) else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
    }

    static func tools(_ env: Environment) -> [Tool] {
        let support = env.home + "/Library/Application Support/"
        let caches = env.home + "/Library/Caches/"
        func fixed(_ path: String, _ category: AIStorageCategory, _ note: String) -> Root {
            Root(path: path, layout: .fixed(category, note))
        }
        func desktop(_ id: String, _ name: String, _ bundles: [String], _ data: [String]) -> Tool {
            var roots = data.map { Root(path: support + $0, layout: .electron) }
            if id == "codex-desktop" { roots.append(fixed(caches + "Codex", .cache, "Codex 专用缓存")) }
            for bundle in bundles {
                roots += [fixed(caches + bundle, .cache, "应用专用网络与界面缓存"),
                          fixed(caches + bundle + ".ShipIt", .updates, "自动更新器下载的安装包与解压残留"),
                          fixed(env.home + "/Library/HTTPStorages/" + bundle, .settings, "网络持久数据，可能包含认证状态"),
                          fixed(env.home + "/Library/HTTPStorages/" + bundle + ".binarycookies", .settings, "登录 Cookie"),
                          fixed(env.home + "/Library/Logs/" + bundle, .logs, "应用运行日志"),
                          fixed(env.home + "/Library/Preferences/" + bundle + ".plist", .settings, "应用偏好设置")]
                let container = env.home + "/Library/Containers/" + bundle + "/Data/Library/"
                roots += [Root(path: container + "Application Support/" + bundle, layout: .electron),
                          fixed(container + "Caches", .cache, "该应用沙盒内的缓存"),
                          fixed(container + "Preferences", .settings, "该应用沙盒内的偏好设置"),
                          fixed(env.home + "/Library/Containers/" + bundle + "/Data/Documents", .files, "沙盒内的本地文档与文件"),
                          fixed(env.home + "/Library/Containers/" + bundle, .other, "应用沙盒的其他数据，已单列部分从此处扣除")]
            }
            // 应用组整体可能混合会话、附件与设置，只有归属明确的应用组才纳入。
            for name in childNames(env.home + "/Library/Group Containers") {
                if bundles.contains(where: { name == "group." + $0 || name.hasSuffix("." + $0) }) {
                    roots.append(Root(path: env.home + "/Library/Group Containers/" + name, layout: .electron))
                }
            }
            return Tool(id: id, name: name, note: "桌面应用的本地数据，云端对话与云端文件不计入本机占用。",
                        bundleIDs: bundles, roots: roots, processMatches: { path in
                bundles.contains { bundle in
                    if bundle == "com.openai.chat" { return path.contains("/chatgpt.app/") }
                    if bundle == "com.openai.codex" { return path.contains("/codex.app/") }
                    return path.contains("/claude.app/")
                }
            })
        }
        var result = [desktop("chatgpt", "ChatGPT · 桌面版", ["com.openai.chat"], ["com.openai.chat"]),
                      desktop("codex-desktop", "Codex · 桌面版", ["com.openai.codex"], ["Codex"]),
                      desktop("claude", "Claude · 桌面版", ["com.anthropic.claudefordesktop"], ["Claude"])]
        let codexHomes = Set([env.home + "/.codex", env.codexHome].compactMap { $0 }).sorted()
        let claudeHomes = Set([env.home + "/.claude", env.claudeHome].compactMap { $0 }).sorted()
        result += [
            Tool(id: "codex", name: "Codex · CLI 与共享数据",
                 note: "桌面版、VS Code 插件与 CLI 可能共用此处的会话、附件和工作副本，按存储位置统计一次。",
                 bundleIDs: ["com.openai.codex"], roots: codexHomes.map { Root(path: $0, layout: .codex) }
                    + cliInstallations(env, package: "@openai/codex", executable: "codex"), processMatches: codexProcess),
            Tool(id: "claude-code", name: "Claude Code · CLI 与共享数据",
                 note: "CLI、桌面 Code 功能与 VS Code 插件可能共用此处的会话与文件历史。",
                 bundleIDs: ["com.anthropic.claudefordesktop"],
                 roots: claudeHomes.map { Root(path: $0, layout: .claude) } + [Root(path: env.home + "/.local/share/claude/versions", layout: .versions),
                         fixed(env.home + "/.local/share/claude/ClaudeCode.app", .runtime, "CLI 程序的应用包装，硬链接按实际占用去重"),
                         fixed(env.home + "/.local/state/claude", .runtime, "版本锁与运行状态"),
                         fixed(env.home + "/.claude.json", .settings, "Claude Code 全局配置"),
                         fixed(caches + "claude-cli-nodejs", .logs, "旧版 MCP 服务器日志")]
                    + cliInstallations(env, package: "@anthropic-ai/claude-code", executable: "claude"), processMatches: claudeProcess),
        ]
        result += editorTools(env)
        result.append(Tool(id: "workbuddy", name: "WorkBuddy", note: "本地应用数据。", bundleIDs: ["com.tencent.workbuddy.mac"],
                           roots: [Root(path: env.home + "/.workbuddy", layout: .electron),
                                   Root(path: support + "WorkBuddy", layout: .electron),
                                   fixed(caches + "com.tencent.workbuddy.mac", .cache, "应用专用缓存"),
                                   fixed(caches + "com.tencent.workbuddy.mac.ShipIt", .updates, "自动更新残留")],
                           processMatches: { $0.contains("/workbuddy.app/") }))
        for managed in env.managedTools {
            let roots = managed.roots.map { Root(path: $0, layout: .managed) }
            if let index = result.firstIndex(where: { $0.id == managed.id }) {
                let current = result[index]
                let knownPaths = Set(current.roots.map(\.path))
                result[index] = Tool(id: current.id, name: current.name, note: current.note,
                                     bundleIDs: current.bundleIDs, roots: current.roots + roots.filter { !knownPaths.contains($0.path) },
                                     processMatches: current.processMatches)
            } else {
                result.append(Tool(id: managed.id, name: managed.name, note: managed.note,
                                   bundleIDs: managed.bundleID.isEmpty ? [] : [managed.bundleID], roots: roots,
                                   processMatches: { path in !managed.appPath.isEmpty && path.hasPrefix(managed.appPath.lowercased() + "/") }))
            }
        }
        return result
    }

    static func codexProcess(_ path: String) -> Bool {
        path.contains("/codex.app/") || path.contains("/openai.chatgpt-") || (path as NSString).lastPathComponent == "codex"
    }

    static func claudeProcess(_ path: String) -> Bool {
        path.contains("/claude.app/") || path.contains("/claudecode.app/") || path.contains("/anthropic.claude-code-")
            || path.contains("/.local/share/claude/versions/") || (path as NSString).lastPathComponent == "claude"
    }

    /// 常见 npm 全局安装与 Node 版本管理器。共享 npm 下载缓存无法归属到单个工具。
    static func cliInstallations(_ env: Environment, package: String, executable: String) -> [Root] {
        var prefixes = env.globalPrefixes + [env.home + "/.npm-global", env.home + "/.local"]
        let nvm = env.home + "/.nvm/versions/node"
        prefixes += childNames(nvm).map { nvm + "/" + $0 }
        let fnm = env.home + "/.local/share/fnm/node-versions"
        prefixes += childNames(fnm).map { fnm + "/" + $0 + "/installation" }
        var roots = prefixes.map {
            Root(path: $0 + "/lib/node_modules/" + package, layout: .fixed(.runtime, "npm 全局安装的 CLI 程序与依赖"))
        }
        for prefix in env.globalPrefixes {
            for directory in ["Cellar", "Caskroom"] {
                let path = prefix + "/" + directory + "/" + executable
                roots.append(Root(path: path, layout: .fixed(.runtime, "Homebrew 管理的 CLI 程序，版本由 Homebrew 管理")))
            }
        }
        return roots
    }

    static func editorTools(_ env: Environment) -> [Tool] {
        let editors = [("vscode", "VS Code", "Code", ".vscode/extensions", "com.microsoft.VSCode"),
                       ("vscode-insiders", "VS Code Insiders", "Code - Insiders", ".vscode-insiders/extensions", "com.microsoft.VSCodeInsiders")]
        var result: [Tool] = []
        for (editorID, editorName, supportName, extensionPath, bundleID) in editors {
            let base = env.home + "/Library/Application Support/" + supportName
            var users = [base + "/User"]
            users += childNames(base + "/User/profiles").map { base + "/User/profiles/" + $0 }
            let extensions = env.home + "/" + extensionPath
            var foundAI = false
            for (vendor, title, prefix) in [("openai.chatgpt", "Codex / GPT", "openai."), ("anthropic.claude-code", "Claude Code", "anthropic.claude-code-")] {
                var roots: [Root] = []
                let packages = currentEditorPackages(extensions, prefixes: vendor == "openai.chatgpt" ? [vendor, "openai.codex-audio"] : [vendor])
                roots += packages.map { Root(path: extensions + "/" + $0, layout: .fixed(.runtime, "已安装扩展或配套组件，版本启用状态由编辑器管理")) }
                for user in users {
                    roots.append(Root(path: user + "/globalStorage/" + vendor, layout: .fixed(.history, "插件专用持久状态，可能含会话索引、待发送消息和设置")))
                    for workspace in childNames(user + "/workspaceStorage") {
                        roots.append(Root(path: user + "/workspaceStorage/" + workspace + "/" + vendor,
                                          layout: .fixed(.history, "该插件的工作区持久数据")))
                    }
                }
                let exists = roots.contains { FileManager.default.fileExists(atPath: $0.path) }
                foundAI = foundAI || exists
                if exists {
                    result.append(Tool(id: editorID + "/" + vendor, name: editorName + " · " + title,
                                       note: "当前扩展与插件会话数据。旧扩展及安装缓存在缓存清理的开发工具中管理。",
                                       bundleIDs: [bundleID], roots: roots, processMatches: { path in
                        path.contains("/visual studio code.app/") || path.contains("/visual studio code - insiders.app/")
                            || path.contains("/" + prefix)
                    }))
                }
            }
            if foundAI {
                var shared: [Root] = []
                for user in users {
                    for name in ["state.vscdb", "state.vscdb.backup", "state.vscdb-wal", "state.vscdb-shm"] {
                        shared.append(Root(path: user + "/globalStorage/" + name,
                                           layout: .fixed(.history, "编辑器与多个扩展共用的数据库，无法独立分摊到 GPT 或 Claude")))
                    }
                    shared.append(Root(path: user + "/workspaceStorage", layout: .fixed(.history, "多个扩展共用的工作区状态，可能含对话，整体保留")))
                }
                result.append(Tool(id: editorID + "/shared", name: editorName + " · 共享数据库",
                                   note: "这里包含其他扩展的数据，单独显示，合计仅统计一次。", bundleIDs: [bundleID], roots: shared,
                                   processMatches: { $0.contains("/visual studio code") }))
            }
        }
        return result
    }

    static func currentEditorPackages(_ directory: String, prefixes: [String]) -> [String] {
        let names = childNames(directory)
        let manifest = directory + "/extensions.json"
        let data = safePath(manifest) ? try? Data(contentsOf: URL(fileURLWithPath: manifest)) : nil
        let rows = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
        let registered = Set(rows.compactMap { row -> String? in
            if let relative = row["relativeLocation"] as? String { return (relative as NSString).lastPathComponent }
            let location = row["location"] as? [String: Any]
            guard let path = location?["path"] as? String ?? location?["fsPath"] as? String else { return nil }
            return (path as NSString).lastPathComponent
        })
        var result: [String] = []
        for prefix in prefixes {
            let packages = names.filter { $0.hasPrefix(prefix + "-") }
            let pattern = "^" + NSRegularExpression.escapedPattern(for: prefix) + #"-(\d+(?:\.\d+){1,3})(?:-((?:darwin|linux|win32|alpine|web)[a-z0-9_-]*))?$"#
            guard let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
                result += packages
                continue
            }
            var parsed: [String: (version: String, platform: String)] = [:]
            var newest: [String: String] = [:]
            for name in packages {
                guard let match = expression.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
                      let versionRange = Range(match.range(at: 1), in: name) else { continue }
                let version = String(name[versionRange])
                let platform = Range(match.range(at: 2), in: name).map { String(name[$0]).lowercased() } ?? ""
                parsed[name] = (version, platform)
                if newest[platform].map({ $0.compare(version, options: .numeric) == .orderedAscending }) ?? true {
                    newest[platform] = version
                }
            }
            result += packages.filter { name in
                guard !registered.contains(name), let item = parsed[name], let latest = newest[item.platform] else { return true }
                return item.version.compare(latest, options: .numeric) != .orderedAscending
            }
        }
        return result.sorted()
    }

    static func category(_ name: String, layout: Layout) -> (AIStorageCategory, String) {
        let lower = name.lowercased()
        switch layout {
        case .fixed(let category, let note): return (category, note)
        case .codex:
            if ["sessions", "archived_sessions", "history.jsonl", "session_index.jsonl", "sqlite"].contains(name)
                || lower.contains("state") || lower.hasPrefix("thread_history") || lower.hasPrefix("goals_") || lower.hasPrefix("queue_") {
                return (.history, "会话记录、历史索引或共享状态数据库")
            }
            if ["attachments", "worktrees", "artifacts", "artifact-sessions", "visualizations", "generated_images"].contains(name) {
                return (.files, "附件、生成结果或工作副本，可能包含用户文件与源码")
            }
            if [".tmp", "shell_snapshots"].contains(name) { return (.cache, "临时文件或终端环境快照，退出工具后可重建") }
            if lower.contains("log") { return (.logs, "运行日志或日志数据库") }
            if lower.contains("memor") { return (.history, "会话记忆与相关数据库") }
            if ["config.toml", "auth.json", "rules", "installation_id"].contains(name) { return (.settings, "配置、认证或规则") }
            if ["plugins", "skills", "codex-runtimes", "runtimes", "vendor_imports", "computer-use", "node_repl", "ipc", "bin", "models"].contains(name) {
                return (.runtime, "插件、技能或运行组件，可能被多个入口共用")
            }
        case .claude:
            if ["projects", "sessions", "history.jsonl", "file-history", "backups", "memory", "memories"].contains(name) {
                return (.history, "会话、文件修改历史、记忆或备份")
            }
            if ["paste-cache", "attachments", "todos", "plans", "tasks", "jobs"].contains(name) { return (.files, "粘贴内容、附件或任务工作文件") }
            if name == "cache" { return (.cache, "Claude Code 专用下载与更新信息缓存") }
            if lower.contains("log") || ["telemetry", "debug", "statsig"].contains(name) { return (.logs, "运行诊断、遥测或日志") }
            if lower.contains("config") || lower.contains("settings") || lower.contains("credential") { return (.settings, "配置与认证相关数据") }
            if ["plugins", "skills", "ide", "session-env", "shell-snapshots", "daemon", "local"].contains(name) { return (.runtime, "插件、会话环境或后台运行组件") }
        case .electron:
            if electronCacheNames.contains(name) { return (.cache, "Chromium / Electron 的网络、脚本或图形缓存") }
            if downloadNames.contains(name) { return (.updates, "Chromium 下载的组件或扩展安装包") }
            if ["IndexedDB", "Local Storage", "Session Storage", "WebStorage", "databases", "History", "Storage", "conversations", "chats", "messages", "threads"].contains(name)
                || lower.hasPrefix("conversations-") {
                return (.history, "应用持久存储，可能混合对话、索引与设置，整体保留")
            }
            if ["blob_storage", "attachments", "files", "artifacts", "artifact-sessions", "worktrees", "Downloads", "paste-cache"].contains(name) {
                return (.files, "附件、生成文件或本地文件数据")
            }
            if lower.contains("cookie") || lower.contains("preferences") || lower.contains("config") || lower.contains("login")
                || ["Local State", "connectors", "app_pairing_extensions"].contains(name) { return (.settings, "偏好设置、登录状态或连接器数据") }
            if lower.contains("log") || ["sentry", "Crashpad", "Crash Reports"].contains(name) { return (.logs, "应用日志、崩溃报告或诊断记录") }
            if ["codex-browser-app", "codex-runtimes", "claude-code", "plugins", "skills", "WasmTtsEngine", "WidevineCdm", "models"].contains(name)
                || name.contains("Model") { return (.runtime, "内置浏览器、模型、插件或运行组件") }
        case .managed:
            if ["models", "weights", "checkpoints", "embeddings"].contains(lower) { return (.models, "模型或推理数据，交由 AI 核对用途") }
            if ["cache", "caches", "gpucache", "code cache", "cachestorage", "scriptcache", "shadercache"].contains(lower) {
                return (.cache, "应用专用缓存，清理前会检查内部数据与运行状态")
            }
            return category(name, layout: .electron)
        case .versions: return (.runtime, "已安装的 CLI 版本")
        }
        return (.other, "用途尚未确认，保留原始数据")
    }
}
