import AppKit

enum TrashActions {
    static let store = TrashStore(root: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".Trash"))
    private(set) static var busy = false
    static let changed = Observers<Void>()

    static func beginBatchOperation() -> Bool {
        guard !busy else { return false }
        busy = true
        changed.notify(())
        return true
    }

    static func endBatchOperation() {
        busy = false
        TrashUsage.invalidate()
        changed.notify(())
    }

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
                    if !result.needsAdmin.isEmpty {
                        requestAdministrator(result, empty: empty, in: window, completion: completion)
                        return
                    }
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

    /// 普通权限删不掉的项目（root 拥有的文件夹等）。废纸篓受 macOS 隐私保护，管理员授权的命令也进不去
    /// （实测 rm 报 Operation not permitted），只有访达能删：清空时交给访达（它会请你输入密码），
    /// 也可以在访达中打开废纸篓手动处理。
    static func requestAdministrator(_ first: TrashResult, empty: Bool, in window: NSWindow?, completion: ((String?) -> Void)?) {
        let names = first.needsAdmin.map { ($0 as NSString).lastPathComponent }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "有 \(names.count) 个项目需要由访达删除"
        alert.informativeText = (first.removed.isEmpty ? "" : "已删除 \(first.removed.count) 项。") + "以下项目属于系统管理员（root），"
            + "通常是 Homebrew 等工具以管理员身份清理时留下的：\n"
            + names.prefix(5).joined(separator: "\n") + (names.count > 5 ? "\n等 \(names.count) 项" : "")
            + "\n\n废纸篓受 macOS 隐私保护，其他程序即使取得管理员权限也无法删除这些项目，只能由访达处理。"
            + (empty ? "选择“用访达清空废纸篓”后，访达会请你输入密码；第一次使用时系统会询问是否允许 MacPulse 控制访达。"
                     : "选择“在访达中显示”后，在访达里右键该项目，选“立即删除”。")
        if empty { alert.addButton(withTitle: "用访达清空废纸篓") }
        alert.addButton(withTitle: empty ? "在访达中打开废纸篓" : "在访达中显示")
        alert.addButton(withTitle: "取消")
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            let finderEmpty = empty && response == .alertFirstButtonReturn
            let reveal = empty ? response == .alertSecondButtonReturn : response == .alertFirstButtonReturn
            if reveal {
                if empty { NSWorkspace.shared.open(store.root) }
                else { NSWorkspace.shared.activateFileViewerSelecting(first.needsAdmin.map { URL(fileURLWithPath: $0) }) }
                completion?(nil)
                return
            }
            guard finderEmpty, !busy else { completion?(nil); return }
            busy = true
            changed.notify(())
            DispatchQueue.global(qos: .utility).async {
                let error = emptyWithFinder()
                let leftover = (try? FileManager.default.contentsOfDirectory(atPath: store.root.path))?.filter { $0 != ".DS_Store" }.count ?? 0
                DispatchQueue.main.async {
                    busy = false
                    TrashUsage.invalidate()
                    let complete = error == nil && leftover == 0
                    if complete {
                        for path in first.needsAdmin { DeletedRegistry.shared.mark(path, mode: "deleted") }
                        DeletedRegistry.shared.mark(store.root.path, mode: "emptied")
                    }
                    changed.notify(())
                    if error == "cancelled" {
                        ToastView.show("已取消，废纸篓中还有 \(leftover) 项", in: window?.contentView, seconds: 3)
                    } else if let error {
                        FileActions.alert("访达未能清空废纸篓", error, in: window)
                    } else if !complete {
                        FileActions.alert("未能全部清理", "废纸篓中还有 \(leftover) 项。可以在访达中打开废纸篓，点“清空”。", in: window)
                    } else {
                        ToastView.show("废纸篓已清空", in: window?.contentView, seconds: 3)
                    }
                    completion?(complete ? "emptied" : nil)
                }
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        if let window, window.isVisible { alert.beginSheetModal(for: window, completionHandler: handle) }
        else { handle(alert.runModal()) }
    }

    /// 让访达清空废纸篓（遇到需要授权的项目时访达自己请求密码）。返回 nil 表示成功，"cancelled" 表示取消，其他为说明。
    /// 在后台线程调用：osascript 会等到访达清空结束。
    private static func emptyWithFinder() -> String? {
        let task = Process(), errors = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", "with timeout of 1800 seconds", "-e", "tell application \"Finder\" to empty trash", "-e", "end timeout"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = errors
        do { try task.run() } catch { return error.localizedDescription }
        let output = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        task.waitUntilExit()
        if task.terminationStatus == 0 { return nil }
        if output.contains("-128") { return "cancelled" }
        if output.contains("-1743") || output.contains("-1744") {
            return "MacPulse 没有控制访达的权限。请在「系统设置 › 隐私与安全性 › 自动化」中允许 MacPulse 控制“访达”，或者在访达中打开废纸篓，点“清空”。"
        }
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "访达没有完成清空。可以在访达中打开废纸篓，点“清空”。" : text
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

    /// 需要时重新计算。`maxAge` 秒内算过的直接复用；读不到（没有权限）时也按这个间隔重试。
    /// 之前只有算出结果才复用，读不到时每次调用都会重算，而面板在计算完成后又会调用一次 refresh，
    /// 于是形成一个不停的“枚举废纸篓”循环，面板打开期间持续占满一个 CPU 核心。
    static func refresh(maxAge: Double = 30) {
        guard Date().timeIntervalSince1970 - measuredAt >= maxAge else { return }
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
