import AppKit

enum TrashActions {
    static let store = TrashStore(root: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".Trash"))
    private(set) static var busy = false
    static let changed = Observers<Void>()

    static func contains(_ path: String) -> Bool { store.components(for: path) != nil }

    static func request(_ path: String = store.root.path, in window: NSWindow?, completion: ((String?) -> Void)? = nil) {
        guard !busy, let parts = store.components(for: path) else { completion?(nil); return }
        let empty = parts.isEmpty
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = empty ? "清空废纸篓？" : "永久删除「\((path as NSString).lastPathComponent)」？"
        alert.informativeText = empty ? "将永久删除当前用户废纸篓中的所有项目，无法撤销。废纸篓本身会保留。"
            : "此项目已在废纸篓中。永久删除后无法恢复。\n" + displayPath(path)
        alert.addButton(withTitle: "取消").keyEquivalent = "\r"
        let confirm = alert.addButton(withTitle: empty ? "清空废纸篓" : "永久删除")
        confirm.hasDestructiveAction = true
        confirm.keyEquivalent = ""
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertSecondButtonReturn, !busy else { completion?(nil); return }
            busy = true
            changed.notify(())
            ToastView.show(empty ? "正在后台清空废纸篓…" : "正在后台删除…", in: window?.contentView, seconds: 3)
            DispatchQueue.global(qos: .utility).async {
                let result = store.remove(path)
                DispatchQueue.main.async {
                    busy = false
                    TrashUsage.invalidate()
                    for removed in result.removed { DeletedRegistry.shared.mark(removed, mode: "deleted") }
                    if empty && result.complete { DeletedRegistry.shared.mark(store.root.path, mode: "emptied") }
                    changed.notify(())
                    if !result.complete {
                        let message = result.failures.prefix(3).joined(separator: "\n")
                        FileActions.alert("未能全部清理", "已删除 \(result.removed.count) 项。\n" + (message.isEmpty ? "废纸篓中还有新加入或尚未删除的项目。" : message), in: window)
                    } else {
                        ToastView.show(empty ? "废纸篓已清空" : "已永久删除", in: window?.contentView, seconds: 3)
                    }
                    completion?(result.complete ? (empty ? "emptied" : "deleted") : nil)
                }
            }
        }
        if let window, window.isVisible { alert.beginSheetModal(for: window, completionHandler: handle) }
        else { handle(alert.runModal()) }
    }
}

/// 废纸篓的占用：只在菜单栏面板弹出时于后台计算，30 秒内复用上次的结果；清空或移入项目后重新计算。
enum TrashUsage {
    /// 字节数；还没算过时为 nil。
    private(set) static var bytes: Double?
    /// 没有权限读取废纸篓（需要“完全磁盘访问权限”）。
    private(set) static var denied = false
    private static var measuredAt = 0.0
    private static var measuring = false
    private static var pending = false
    static let changed = Observers<Void>()

    /// 需要时重新计算。`maxAge` 秒内算过的直接复用。
    static func refresh(maxAge: Double = 30) {
        guard !(Date().timeIntervalSince1970 - measuredAt < maxAge && bytes != nil) else { return }
        guard !measuring else { pending = true; return }
        measuring = true
        let root = TrashActions.store.root
        DispatchQueue.global(qos: .utility).async {
            let readable = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) != nil
            let size = readable ? DirectoryListing.directorySize(root).0 : 0
            DispatchQueue.main.async {
                measuring = false
                denied = !readable
                bytes = readable ? size : nil
                measuredAt = Date().timeIntervalSince1970
                changed.notify(())
                if pending { pending = false; refresh(maxAge: 0) }
            }
        }
    }

    /// 废纸篓有变化（清空、移入、放回）：下次需要时重新计算。
    static func invalidate() { measuredAt = 0 }
}
