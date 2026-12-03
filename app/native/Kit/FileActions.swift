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
