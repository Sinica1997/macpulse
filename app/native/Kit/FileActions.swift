// 文件操作：在 Finder 中显示、复制路径、删除。
// 删除在这里做最终把关（保护规则 + 二次确认），不依赖调用它的页面。

import AppKit

/// 本次运行中删除过的项目。记录很小，主窗口关闭后仍保留；下一次扫描之后的记录自然失效。
final class DeletedRegistry {
    static let shared = DeletedRegistry()

    struct Entry {
        let path: String
        /// trash：已移到废纸篓；deleted：已永久删除；missing：删除前就已不存在。
        let mode: String
        let time: Double

        var label: String { ["trash": "已移到废纸篓", "deleted": "已永久删除", "missing": "已不存在", "emptied": "已清空"][mode] ?? "已删除" }
    }

    private var entries: [String: Entry] = [:]
    let changed = Observers<Entry>()

    func mark(_ path: String, mode: String) {
        let entry = Entry(path: path, mode: mode, time: Date().timeIntervalSince1970)
        entries[path] = entry
        TrashUsage.invalidate()
        changed.notify(entry)
    }

    /// 路径本身或它的某一级父目录在 `since`（通常是最近一次扫描的时间）之后被删除。
    func info(_ path: String, since: Double = 0) -> Entry? {
        guard !entries.isEmpty else { return nil }
        var current = path
        while !current.isEmpty && current != "/" {
            if let entry = entries[current], entry.time > since, entry.mode != "emptied" || current == path { return entry }
            current = (current as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// 项目已从清理历史放回原处：去掉它的删除标记，列表里重新显示为正常项目。
    func unmark(_ path: String) {
        TrashUsage.invalidate()
        guard let old = entries.removeValue(forKey: path) else { return }
        changed.notify(Entry(path: path, mode: "restored", time: max(old.time, Date().timeIntervalSince1970)))
    }

    func prune(before time: Double) {
        entries = entries.filter { $0.value.time > time }
    }
}

enum FileActions {
    struct BatchConfirmation {
        let message: String
        let detail: String
        let buttons: [String]
        let isDestructive: Bool
    }

    // 测试只接收确认内容，避免创建 NSAlert 时等待 CI 中不可用的系统图标服务。
    static var presentBatchConfirmation: (BatchConfirmation, NSWindow?, @escaping (NSApplication.ModalResponse) -> Void) -> Void = { content, window, finish in
        let alert = NSAlert()
        alert.alertStyle = content.isDestructive ? .critical : .warning
        alert.messageText = content.message
        alert.informativeText = content.detail
        content.buttons.forEach { alert.addButton(withTitle: $0) }
        if content.isDestructive {
            alert.buttons.first?.keyEquivalent = "\r"
            alert.buttons.last?.hasDestructiveAction = true
        } else {
            alert.buttons.last?.keyEquivalent = "\u{1b}"
        }
        if let window, window.isVisible { alert.beginSheetModal(for: window, completionHandler: finish) }
        else { finish(alert.runModal()) }
    }

    struct BatchItem {
        let path: String
        let bytes: Double
        let name: String
    }

    struct BatchResult {
        var moved: [String] = []
        var deleted: [String] = []
        var missing: [String] = []
        var failures: [(path: String, reason: String)] = []

        var completed: Set<String> { Set(moved + deleted + missing) }
    }

    static func openInFinder(_ path: String) {
        var directory: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue {
            NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
        } else {
            reveal(path)
        }
    }

    static func reveal(_ path: String) {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }

    static func copyPath(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    /// MacPulse 自己的文件位置（数据、缓存、日志、程序本身）。
    static var ownLocations: [String] {
        [dataDir.path, cacheDir.path, logDir.path, FileManager.default.temporaryDirectory.appendingPathComponent("MacPulse").path,
         projectDirectory, Bundle.main.bundlePath]
    }

    /// 不能删除的原因；可以删除时返回 nil。`roots` 是扫描根目录，`extraProtected` 是后端声明的自有路径。
    static func protectedReason(_ path: String, home: String = NSHomeDirectory(), roots: [String] = [],
                                extraProtected: [String] = [], own: [String]? = nil) -> String? {
        let p = (path as NSString).standardizingPath
        if TrashActions.contains(p) { return nil }
        // /var、/tmp、/etc 是指向 /private 下的符号链接，规范化时 /private 前缀会被去掉。
        // 系统目录的判断必须用实际位置，否则 /private/var/folders 这样的路径会被放行。
        var actual = p
        for alias in ["/var", "/tmp", "/etc"] where p == alias || p.hasPrefix(alias + "/") { actual = "/private" + p }
        var exact: Set<String> = ["/", home, "/Users", "/Applications", "/Library", "/System", "/private", "/opt", "/usr",
                                  "/usr/local", "/Users/Shared", "/opt/homebrew"]
        for sub in ["/Library", "/Library/Containers", "/Library/Group Containers", "/Library/Application Support",
                    "/Library/Caches", "/Library/Preferences", "/Documents", "/Desktop", "/Downloads", "/Pictures",
                    "/Movies", "/Music", "/Applications", "/.Trash"] {
            exact.insert(home + sub)
        }
        if exact.contains(p) || exact.contains(actual) || roots.contains(p) || roots.contains(actual) {
            return "基础目录，不可删除。可删除其中的具体子项。"
        }
        for prefix in ["/System/", "/private/", "/usr/", "/bin/", "/sbin/"] where actual.hasPrefix(prefix) && !actual.hasPrefix("/usr/local/") {
            return "由 macOS 管理的系统目录，不可手动删除，系统会自行清理。"
        }
        if p.hasPrefix("/opt/homebrew/") { return "由 Homebrew 管理，请使用 brew cleanup 或 brew uninstall。" }
        if p.contains(".app/") { return "应用内部文件。如需卸载，请删除整个应用。" }
        if p.hasPrefix(home + "/.Trash/") { return "已在废纸篓中，清倒废纸篓即可释放。" }
        let mine = (own ?? ownLocations) + extraProtected
        if mine.contains(where: { !$0.isEmpty && (p == $0 || p.hasPrefix($0 + "/")) }) { return "MacPulse 自身的文件。" }
        return nil
    }

    static func alert(_ title: String, _ message: String, in window: NSWindow?, style: NSAlert.Style = .warning) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        if let window = window, window.isVisible { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    /// 请求删除：先确认（默认移到废纸篓，永久删除需再确认一次）。完成后登记到 DeletedRegistry。
    static func requestDelete(path: String, bytes: Double, in window: NSWindow?, roots: [String] = [], extraProtected: [String] = [],
                              source: String = "文件删除", completion: ((_ mode: String?) -> Void)? = nil) {
        guard !path.isEmpty else { completion?(nil); return }
        if TrashActions.contains(path) {
            TrashActions.request(path, in: window, completion: completion)
            return
        }
        if let reason = protectedReason(path, roots: roots, extraProtected: extraProtected) {
            alert("不能删除这个项目", reason + "\n\n" + displayPath(path), in: window)
            completion?(nil)
            return
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            DeletedRegistry.shared.mark(path, mode: "missing")
            completion?("missing")
            return
        }
        let url = URL(fileURLWithPath: path)
        let kind = path.hasSuffix(".app") ? "应用" : (isDirectory.boolValue ? "文件夹" : "文件")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "删除\(kind)「\(url.lastPathComponent)」？"
        alert.informativeText = "\(displayPath(path))\n大小约 \(formatBytes(bytes))\n\n移到废纸篓后，可在「清理历史」中放回原处；清倒废纸篓后才会真正释放空间。"
        alert.addButton(withTitle: "移到废纸篓")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "永久删除…").hasDestructiveAction = true
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            switch response {
            case .alertFirstButtonReturn:
                do {
                    let trashed = try CleanupHistory.moveToTrash(path)
                    CleanupHistory.shared.record(source: source, title: url.lastPathComponent, items: [(path, trashed, bytes)])
                    DeletedRegistry.shared.mark(path, mode: "trash")
                    completion?("trash")
                } catch {
                    FileActions.alert("移到废纸篓失败", error.localizedDescription, in: window)
                    completion?(nil)
                }
            case .alertThirdButtonReturn:
                confirmPermanentDelete(url, bytes: bytes, in: window, completion: completion)
            default:
                completion?(nil)
            }
        }
        if let window = window, window.isVisible { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
    }

    /// 批量删除只确认一次。普通项目移到废纸篓，已经在废纸篓里的项目永久删除。
    static func requestDeleteBatch(_ requested: [BatchItem], in window: NSWindow?, roots: [String] = [], extraProtected: [String] = [],
                                   source: String = "文件删除", completion: @escaping (BatchResult) -> Void) {
        var seen = Set<String>()
        let normalized = requested.compactMap { item -> BatchItem? in
            guard !item.path.isEmpty else { return nil }
            let path = (item.path as NSString).standardizingPath
            guard seen.insert(path).inserted else { return nil }
            return BatchItem(path: path, bytes: item.bytes, name: item.name)
        }.sorted { $0.path.split(separator: "/").count < $1.path.split(separator: "/").count }

        // 同时选中目录和其子项时只处理外层目录，避免外层移走后对子项重复报错。
        var items: [BatchItem] = []
        for item in normalized where !items.contains(where: { item.path.hasPrefix($0.path + "/") }) { items.append(item) }
        guard !items.isEmpty else { completion(BatchResult()); return }

        var result = BatchResult()
        var existing: [BatchItem] = []
        for item in items {
            if let reason = protectedReason(item.path, roots: roots, extraProtected: extraProtected) {
                result.failures.append((item.path, reason))
            } else if !FileManager.default.fileExists(atPath: item.path) {
                result.missing.append(item.path)
                DeletedRegistry.shared.mark(item.path, mode: "missing")
            } else {
                existing.append(item)
            }
        }
        guard result.failures.isEmpty else {
            alert("不能删除所选项目", result.failures.prefix(6).map { displayPath($0.path) + "\n" + $0.reason }.joined(separator: "\n\n"), in: window)
            completion(result)
            return
        }
        guard !existing.isEmpty else { completion(result); return }

        let permanent = existing.filter { TrashActions.contains($0.path) }
        let recoverable = existing.filter { !TrashActions.contains($0.path) }
        let total = existing.reduce(0) { $0 + max(0, $1.bytes) }
        let list = existing.prefix(5).map { "• " + $0.name }.joined(separator: "\n")
            + (existing.count > 5 ? "\n等 \(existing.count) 项" : "")
        let content: BatchConfirmation
        let mixed = !recoverable.isEmpty && !permanent.isEmpty
        if permanent.isEmpty {
            content = BatchConfirmation(message: "将所选 \(existing.count) 个项目移到废纸篓？",
                detail: "共约 \(formatBytes(total))。移到废纸篓后可在「清理历史」中放回原处；清倒废纸篓后才会释放空间。\n\n" + list,
                buttons: ["移到废纸篓", "取消"], isDestructive: false)
        } else {
            let action = mixed
                ? "其中 \(recoverable.count) 项将移到废纸篓，\(permanent.count) 项已在废纸篓中并会永久删除。"
                : "这些项目已在废纸篓中，将被永久删除且无法恢复。"
            content = BatchConfirmation(message: mixed ? "删除所选 \(existing.count) 个项目？" : "永久删除所选 \(existing.count) 个项目？",
                detail: action + "\n共约 \(formatBytes(total))。\n\n" + list,
                buttons: ["取消", mixed ? "删除所选项目" : "永久删除"], isDestructive: true)
        }
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            let confirmed = permanent.isEmpty ? response == .alertFirstButtonReturn : response == .alertSecondButtonReturn
            guard confirmed else { completion(result); return }
            performDeleteBatch(recoverable: recoverable, permanent: permanent, initial: result,
                               in: window, source: source, completion: completion)
        }
        presentBatchConfirmation(content, window, handle)
    }

    private static func performDeleteBatch(recoverable: [BatchItem], permanent: [BatchItem], initial: BatchResult,
                                           in window: NSWindow?, source: String, completion: @escaping (BatchResult) -> Void) {
        guard permanent.isEmpty || TrashActions.beginBatchOperation() else {
            alert("暂时无法删除", "废纸篓正在执行另一项操作，请稍后重试。", in: window)
            completion(initial)
            return
        }
        ToastView.show("正在处理所选项目…", in: window?.contentView, seconds: 3)
        DispatchQueue.global(qos: .userInitiated).async {
            var result = initial
            var moved: [(original: String, trashed: String, bytes: Double)] = []
            for item in recoverable {
                do {
                    let destination = try CleanupHistory.moveToTrash(item.path)
                    moved.append((item.path, destination, item.bytes))
                    result.moved.append(item.path)
                } catch {
                    result.failures.append((item.path, error.localizedDescription))
                }
            }

            var trashResult = TrashResult()
            for item in permanent {
                let removed = TrashActions.store.remove(item.path)
                trashResult.removed += removed.removed
                trashResult.failures += removed.failures
                trashResult.needsAdmin += removed.needsAdmin
                trashResult.remaining += removed.remaining
                if removed.complete { result.deleted.append(item.path) }
                else if removed.needsAdmin.isEmpty {
                    result.failures.append((item.path, removed.failures.first ?? "未能完全删除"))
                }
            }

            DispatchQueue.main.async {
                if !permanent.isEmpty { TrashActions.endBatchOperation() }
                CleanupHistory.shared.record(source: source,
                                             title: recoverable.count == 1 ? recoverable[0].name : "\(recoverable.count) 个项目",
                                             items: moved)
                for path in result.moved { DeletedRegistry.shared.mark(path, mode: "trash") }
                for path in trashResult.removed { DeletedRegistry.shared.mark(path, mode: "deleted") }
                if permanent.contains(where: { $0.path == TrashActions.store.root.path }) && trashResult.complete {
                    DeletedRegistry.shared.mark(TrashActions.store.root.path, mode: "emptied")
                }

                func finish() {
                    if !result.failures.isEmpty {
                        let detail = result.failures.prefix(8).map { displayPath($0.path) + "\n" + $0.reason }.joined(separator: "\n\n")
                        alert("部分项目未能删除", detail, in: window)
                    }
                    completion(result)
                }
                if !trashResult.needsAdmin.isEmpty {
                    TrashActions.requestAdministrator(trashResult,
                        empty: permanent.contains(where: { $0.path == TrashActions.store.root.path }), in: window) { _ in finish() }
                } else {
                    finish()
                }
            }
        }
    }

    private static func confirmPermanentDelete(_ url: URL, bytes: Double, in window: NSWindow?, completion: ((String?) -> Void)?) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "永久删除「\(url.lastPathComponent)」？"
        alert.informativeText = "此操作无法撤销，不会经过废纸篓。\n\(displayPath(url.path))\n大小约 \(formatBytes(bytes))"
        alert.addButton(withTitle: "取消").keyEquivalent = "\r"       // 默认按钮是“取消”，防止误按回车
        let remove = alert.addButton(withTitle: "永久删除")
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertSecondButtonReturn else { completion?(nil); return }
            DispatchQueue.global(qos: .userInitiated).async {
                var failure: Error?
                do { try FileManager.default.removeItem(at: url) } catch { failure = error }
                DispatchQueue.main.async {
                    let gone = !FileManager.default.fileExists(atPath: url.path)
                    // 可能只删掉了一部分：已不存在时同样登记
                    if gone { DeletedRegistry.shared.mark(url.path, mode: "deleted") }
                    if let failure = failure { FileActions.alert("删除没有全部完成", failure.localizedDescription, in: window) }
                    completion?(gone ? "deleted" : nil)
                }
            }
        }
        if let window = window, window.isVisible { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
    }
}
