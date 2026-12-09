// Fixture trees only. Cleanup moves into a temporary folder instead of the user's Trash.
import AppKit

@main
struct AIToolStorageTests {
    static func check(_ condition: Bool, _ message: String) {
        if !condition { fatalError(message) }
    }

    static func main() throws {
        try AIRuleProgressTests.run()
        try AIToolsManagementTests.run()
        let manager = FileManager.default
        let physical = realpath(manager.temporaryDirectory.path, nil)!
        let root = URL(fileURLWithPath: String(cString: physical)).appendingPathComponent("macpulse-ai-storage-" + UUID().uuidString)
        free(physical)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let home = root.appendingPathComponent("home").path
        func write(_ relative: String) throws {
            let path = home + "/" + relative
            try manager.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(repeating: 65, count: 16_384).write(to: URL(fileURLWithPath: path))
        }
        for path in [
            ".codex/sessions/session.jsonl", ".codex/archived_sessions/old.jsonl", ".codex/state_5.sqlite",
            ".codex/attachments/image.png", ".codex/worktrees/project/main.swift", ".codex/plugins/cache/plugin.js",
            ".codex/.tmp/temporary", ".codex/shell_snapshots/snapshot.sh", ".codex/logs_2.sqlite", ".codex/memories_1.sqlite",
            ".claude/projects/project/session.jsonl", ".claude/file-history/backup", ".claude/paste-cache/paste.txt",
            ".claude/settings.json", ".claude/cache/version-info", ".claude/telemetry/event.json",
            "Library/Caches/claude-cli-nodejs/mcp.log",
            "Library/Application Support/Codex/Default/Cache/cache.bin",
            "Library/Application Support/Codex/Default/IndexedDB/conversations.db",
            "Library/Application Support/Codex/Default/Service Worker/CacheStorage/cached-response",
            "Library/Application Support/Codex/Default/Partitions/account/Cache/partition-cache",
            "Library/Application Support/Codex/Default/Partitions/account/Local Storage/account.db",
            "Library/Application Support/Codex/component_crx_cache/package.crx",
            "Library/Application Support/Codex/storage-cache/unknown.data",
            "Library/Application Support/Claude/Cache/sessions/important.jsonl",
            "Library/Caches/com.anthropic.claudefordesktop.ShipIt/update.zip",
            "Library/Application Support/com.openai.chat/conversations-v3/conversation.json",
            "Library/Containers/com.openai.chat/Data/Documents/report.pdf",
            "Library/Containers/com.openai.chat/Data/Library/Caches/cache.bin",
            "Library/Application Support/Code/User/globalStorage/openai.chatgpt/queue.json",
            "Library/Application Support/Code/User/globalStorage/state.vscdb",
            "Library/Application Support/Code/User/workspaceStorage/workspace/state.vscdb",
            "Library/Application Support/Code/User/workspaceStorage/workspace/anthropic.claude-code/session.json",
            "Library/Application Support/Code/User/profiles/profile/globalStorage/anthropic.claude-code/session.json",
            "Library/Application Support/Code/CachedExtensionVSIXs/anthropic.claude-code-2.1.0",
            "Library/Application Support/Code/CachedExtensionVSIXs/unrelated.extension-1.0.0",
            ".vscode/extensions/openai.chatgpt-1.0.0/package.json", ".vscode/extensions/openai.chatgpt-2.0.0/package.json",
            ".vscode/extensions/anthropic.claude-code-2.1.0/package.json",
            ".vscode/extensions/openai.chatgpt-1.0.0-linux-x64/package.json",
            ".nvm/versions/node/v24.0.0/lib/node_modules/@openai/codex/bin/codex.js",
            ".local/share/claude/versions/2.1.0", ".local/share/claude/versions/2.2.0",
            ".local/share/claude/versions/2.3.0", ".local/share/claude/versions/2.4.0",
            ".local/share/claude/versions/2.5.0", ".local/share/claude/versions/unrecognized",
            ".local/state/claude/locks/2.3.0#123.lock",
        ] { try write(path) }
        try manager.createDirectory(atPath: home + "/.local/bin", withIntermediateDirectories: true)
        try manager.createSymbolicLink(atPath: home + "/.local/bin/claude", withDestinationPath: home + "/.local/share/claude/versions/2.2.0")
        var env = AIToolCaches.Environment()
        env.home = home
        env.globalPrefixes = []
        env.processes = [home + "/.local/share/claude/versions/2.4.0"]
        let reports = AIToolCaches.detect(env)
        let groups = reports.flatMap(\.groups)
        func group(_ relative: String) -> AICacheGroup {
            guard let found = groups.first(where: { group in group.items.contains { $0.path == home + "/" + relative } }) else {
                fatalError("Missing classified path: " + relative + "\n" + groups.flatMap(\.items).map(\.path).joined(separator: "\n"))
            }
            return found
        }
        func item(_ relative: String) -> AIStorageItem {
            groups.flatMap(\.items).first { $0.path == home + "/" + relative }!
        }
        check(group(".codex/sessions").category == .history, "Codex sessions must be protected history")
        check(group(".codex/attachments").category == .files && group(".codex/worktrees").category == .files, "Attachments and working trees must be shown as user files")
        check(group(".codex/plugins").category == .runtime, "Plugin caches inside an installed runtime must be retained")
        check(group(".codex/logs_2.sqlite").category == .logs && group(".codex/memories_1.sqlite").category == .history, "SQLite roles must preserve logs and memories")
        check(group(".claude/file-history").category == .history && group(".claude/paste-cache").category == .files, "File backups and pasted content must be protected")
        check(group("Library/Caches/claude-cli-nodejs").category == .logs, "Legacy MCP logs must agree with the retention explanation")
        check(group("Library/Application Support/com.openai.chat/conversations-v3").category == .history, "Native desktop conversations must be recognized")
        check(group("Library/Application Support/Codex/Default/Service Worker/CacheStorage").category == .cache, "Nested browser caches must be inspected")
        check(group("Library/Application Support/Codex/Default/Partitions/account/Cache").category == .cache, "Partition caches must be classified independently")
        check(group("Library/Application Support/Codex/Default/Partitions/account/Local Storage").category == .history, "Partition persistence must remain protected")
        check(!item("Library/Application Support/Claude/Cache").cleanable, "Protected descendants must block cleanup of an otherwise cache-like parent")
        check(group("Library/Application Support/Codex/storage-cache").category == .other, "Unverified cache-like names must remain protected")
        check(group(".vscode/extensions/anthropic.claude-code-2.1.0").category == .runtime, "Installed extension versions must remain distinct from downloaded packages")
        check(!groups.flatMap(\.items).contains { $0.path.contains("/CachedExtensionVSIXs/") }, "Editor downloads belong to Code in cache cleanup")
        check(!groups.flatMap(\.items).contains { $0.path.hasSuffix("openai.chatgpt-1.0.0") }, "Old editor versions belong to Code in cache cleanup")
        check(group(".vscode/extensions/openai.chatgpt-2.0.0").category == .runtime, "The current AI extension must remain visible")
        check(group(".vscode/extensions/openai.chatgpt-1.0.0-linux-x64").category == .runtime, "A separate platform version must remain visible")
        let savedDownload = AIToolCaches.Root(path: home + "/Library/Application Support/Code/CachedExtensionVSIXs", layout: .managed)
        check(AIToolCaches.targets(savedDownload, environment: env).isEmpty, "Previously discovered editor caches must also leave AI tools")
        let savedOldExtension = AIToolCaches.Root(path: home + "/.vscode/extensions/openai.chatgpt-1.0.0", layout: .managed)
        check(AIToolCaches.targets(savedOldExtension, environment: env).isEmpty, "Previously discovered old extensions must also leave AI tools")
        check(!groups.flatMap(\.items).contains { $0.path.hasSuffix("unrelated.extension-1.0.0") }, "Other extensions' downloads must be excluded")
        check(group(".nvm/versions/node/v24.0.0/lib/node_modules/@openai/codex").category == .runtime, "Version-managed npm CLIs must be detected")
        check(group("Library/Application Support/Code/User/profiles/profile/globalStorage/anthropic.claude-code").category == .history, "Editor profiles must be inspected")
        check(group(".local/share/claude/versions/2.1.0").category == .updates, "An unused old CLI version should be reclaimable")
        for version in ["2.2.0", "2.3.0", "2.4.0", "2.5.0", "unrecognized"] {
            check(group(".local/share/claude/versions/" + version).category == .runtime, "Current, locked, running, newest and unknown versions must be retained")
        }
        let paths = groups.flatMap(\.items).map(\.path)
        check(Set(paths).count == paths.count, "Shared storage paths must appear exactly once")
        let shared = item("Library/Application Support/Code/User/workspaceStorage")
        let dedicated = item("Library/Application Support/Code/User/workspaceStorage/workspace/anthropic.claude-code")
        var sharedStatus = stat(), stateStatus = stat(), workspaceStatus = stat()
        lstat(shared.path, &sharedStatus)
        lstat(shared.path + "/workspace", &workspaceStatus)
        lstat(shared.path + "/workspace/state.vscdb", &stateStatus)
        let expectedShared = Double(sharedStatus.st_blocks + stateStatus.st_blocks + workspaceStatus.st_blocks) * 512
        check(shared.bytes == expectedShared && dedicated.bytes > 0, "Dedicated plugin data must be subtracted from the shared workspace total")

        // Cross-tool hard links and symbolic-link ancestors must not inflate totals or expose external targets.
        try manager.linkItem(atPath: home + "/.codex/.tmp/temporary", toPath: home + "/.claude/cache/hardlink")
        let linked = AIToolCaches.detect(env).flatMap(\.groups).flatMap(\.items)
        let cachePaths: Set<String> = [home + "/.claude/cache", home + "/.codex/.tmp"]
        let cacheBytes = linked.filter { cachePaths.contains($0.path) }.reduce(0) { $0 + $1.bytes }
        check(cacheBytes == item(".claude/cache").bytes + item(".codex/.tmp").bytes, "Cross-tool hard links must only be counted once")
        try write("external/secret")
        try manager.createSymbolicLink(atPath: home + "/.codex/shell_snapshots/external", withDestinationPath: home + "/external")
        let symlinks = AIToolCaches.detect(env).flatMap(\.groups).flatMap(\.items)
        check(symlinks.first { $0.path == home + "/.codex/shell_snapshots" }!.bytes < 32_768, "Directory symlinks must not be traversed")
        try manager.createSymbolicLink(atPath: home + "/linked", withDestinationPath: home + "/external")
        check(!AIToolCaches.safePath(home + "/linked/secret"), "Symbolic-link ancestors must block cleanup")

        var limited = env
        limited.maxEntries = 1
        let incomplete = AIToolCaches.detect(limited)
        check(incomplete.contains { !$0.complete }, "A bounded scan must report incomplete measurements")
        check(incomplete.flatMap(\.groups).flatMap(\.cleanableItems).isEmpty, "Incomplete cache measurements must not allow cleanup")

        // Exercise the normal cleanup entry point, using a temporary destination.
        let cleanReports = AIToolCaches.detect(env)
        let cacheGroup = cleanReports.first { $0.id == "codex" }!.groups.first { $0.category == .cache }!
        let approved = cacheGroup.cleanableItems
        try write(".codex/shell_snapshots/created-after-confirmation")
        var moved: [String] = []
        let changed = AIToolCaches.clean(keys: [cacheGroup.key], environment: env, approvedItems: approved, move: { path in
            moved.append(path)
            return root.path + "/trash-placeholder"
        })
        check(changed.skipped.contains { $0.path == home + "/.codex/shell_snapshots" }, "Changed paths must be skipped after confirmation")
        check(!moved.contains(home + "/.codex/shell_snapshots"), "Changed content must never reach the move operation")
        var running = env
        running.processes = ["/Applications/Codex.app/Contents/MacOS/Codex"]
        moved.removeAll()
        let denied = AIToolCaches.clean(keys: [cacheGroup.key], environment: running, approvedItems: approved, move: { path in
            moved.append(path)
            return path
        })
        check(moved.isEmpty && !denied.skipped.isEmpty, "Running desktop and CLI processes must block shared cache cleanup")
        let historyGroup = cleanReports.first { $0.id == "codex" }!.groups.first { $0.category == .history }!
        let deniedHistory = AIToolCaches.clean(keys: [historyGroup.key], environment: env, approvedItems: historyGroup.items, move: { path in
            fatalError("Protected history reached the move operation: " + path)
        })
        check(deniedHistory.moved.isEmpty, "A caller cannot clean protected categories by supplying their keys")
        let oldVersionGroup = cleanReports.first { $0.id == "claude-code" }!.groups.first { $0.category == .updates }!
        try write(".local/state/claude/locks/2.1.0.lock")
        let locked = AIToolCaches.clean(keys: [oldVersionGroup.key], environment: env, approvedItems: oldVersionGroup.cleanableItems, move: { _ in
            fatalError("A newly locked version must never reach the move operation")
        })
        check(locked.moved.isEmpty && !locked.skipped.isEmpty, "Version locks must be revalidated after confirmation")

        let protectedLink = home + "/.codex/shell_snapshots"
        try manager.moveItem(atPath: protectedLink, toPath: home + "/snapshot-backup")
        try manager.createSymbolicLink(atPath: protectedLink, withDestinationPath: home + "/external")
        let swapped = AIToolCaches.clean(keys: [cacheGroup.key], environment: env, approvedItems: approved, move: { path in
            check(path != protectedLink, "A swapped symbolic link must never reach the move operation")
            return path
        })
        check(swapped.skipped.contains { $0.path == protectedLink }, "A symbolic link substituted after inspection must be skipped")
        try manager.removeItem(atPath: protectedLink)
        try manager.moveItem(atPath: home + "/snapshot-backup", toPath: protectedLink)
        let freshGroup = AIToolCaches.detect(env).first { $0.id == "codex" }!.groups.first { $0.category == .cache }!
        let trash = root.appendingPathComponent("fixture-trash")
        try manager.createDirectory(at: trash, withIntermediateDirectories: true)
        let result = AIToolCaches.clean(keys: [freshGroup.key], environment: env, approvedItems: freshGroup.cleanableItems,
                                       protection: { path in
            check(path.hasPrefix(home + "/"), "Fixture cleanup must remain inside its temporary home")
            return nil
        }) { path in
            let destination = trash.appendingPathComponent(UUID().uuidString).path
            try manager.moveItem(atPath: path, toPath: destination)
            return destination
        }
        check(result.moved.count == freshGroup.cleanableItems.count && result.skipped.isEmpty, "Approved idle caches should move successfully")
        check(manager.fileExists(atPath: home + "/.codex/sessions/session.jsonl") && manager.fileExists(atPath: home + "/external/secret"), "History and symbolic-link targets must survive cleanup")
        print("AI tool storage classification, accounting and cleanup tests passed")
    }
}
