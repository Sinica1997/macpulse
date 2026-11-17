// 应用卸载：把所选项目移到废纸篓之前的校验、逐项检查与执行。不依赖界面，可以单独编译进测试程序。
//
// 这是安全关键代码，从旧的原生外壳（app/main.swift 的 requestApplicationTrash / validateApplicationTrash /
// checkApplicationTrashItem / confirmApplicationTrash / performApplicationTrash）移植：
// 逐项检查的判断逻辑、提示文字和检查顺序都没有改动，只是把对全局对象的访问换成了由调用方注入的依赖。
// 唯一的行为变化在移除的先后顺序（见 removalOrder）：同时选中一个目录和它里面的项目时不再必然失败一项。
// 页面只提供扫描快照的标识和所选项目的标识；路径一律由后端按快照重新给出，移除前在这里再逐项核对。

import Darwin
import Foundation

struct ApplicationTrash {
    /// MacPulse 自己的文件位置：既不能被清理，也不能包含在要清理的目录里。
    struct OwnLocations {
        var data: String
        var cache: String
        var logs: String
        /// 系统临时目录下的 MacPulse 目录。
        var temporary: String
        /// 脚本所在的项目目录。
        var project: String
        /// App 包本身。
        var bundle: String
    }

    /// 确认框上的文字。
    struct Confirmation {
        var title: String
        var message: String
        /// 每行一个路径，供用户逐项核对。
        var paths: String
    }

    var home: String
    var own: OwnLocations
    /// 提示文字里的路径写法（主目录写成 ~）。
    var displayPath: (String) -> String
    var formatBytes: (Double) -> String
    /// 运行只读的校验器（`app apps-validate`，参数从标准输入传入），返回退出码和标准输出；无法启动时返回 nil。
    var runValidator: (_ input: Data) -> (status: Int32, output: Data)?
    /// 此刻运行中的应用与进程的路径。移除每一项之前都会重新读取，调用方负责在合适的线程上取值。
    var runningPaths: () -> [String]
    /// 移到废纸篓，返回在废纸篓里的实际位置（记入清理历史，之后可以放回原处）。
    var moveToTrash: (_ path: String) throws -> String = { path in try CleanupHistory.moveToTrash(path) }

    /// 有扫描或其他维护正在进行时的答复。
    static let busyMessage = "正在扫描或执行维护，请稍后重试。"
    /// 请求里没有可用的快照或项目标识时的答复。
    static let selectionMessage = "请选择扫描结果中的具体文件。"

    private func cleanerError(_ message: String) -> NSError {
        NSError(domain: "MacPulse.ApplicationCleaner", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    // MARK: 请求

    /// 校验器的输入：只保留快照标识和所选项目的标识，其他字段一概不带。
    /// 标识为空、重复或超过 2000 项时返回 nil（答复 `selectionMessage`）。
    static func request(scanID: String, selectedIDs: [String]) -> Data? {
        guard !scanID.isEmpty, !selectedIDs.isEmpty,
              selectedIDs.count <= 2000, selectedIDs.count == Set(selectedIDs).count,
              let encoded = try? JSONSerialization.data(withJSONObject: ["scan_id": scanID, "selected_ids": selectedIDs]),
              encoded.count <= 256_000 else { return nil }
        return encoded
    }

    // MARK: 校验

    /// 只运行只读的校验器。在后台队列调用，不要在主线程上等待。
    func validate(input: Data) throws -> [String: Any] {
        guard let (status, output) = runValidator(input) else { throw cleanerError("无法启动应用清理校验，请检查 Python 设置。") }
        guard let result = try? JSONSerialization.jsonObject(with: output) as? [String: Any] else {
            throw cleanerError("无法读取应用清理校验结果，请重新扫描。")
        }
        guard status == 0, result["ok"] as? Bool == true,
              let items = result["items"] as? [[String: Any]], !items.isEmpty, items.count <= 2000 else {
            throw cleanerError(result["error"] as? String ?? "没有可清理项目，请重新扫描并选择。")
        }
        return result
    }

    /// 一个项目的身份：标识、路径和文件系统身份。确认前后两次校验的清单必须逐项相同。
    func identity(_ item: [String: Any]) throws -> String {
        guard let id = item["id"] as? String, let path = item["path"] as? String,
              let identity = item["identity"] as? [String: Any],
              let dev = identity["dev"] as? NSNumber, let ino = identity["ino"] as? NSNumber,
              let mode = identity["mode"] as? NSNumber, let modified = identity["mtime_ns"] as? NSNumber else {
            throw cleanerError("清理快照缺少文件身份，请重新扫描。")
        }
        return "\(id)\n\(path)\n\(dev.stringValue):\(ino.stringValue):\(mode.stringValue):\(modified.stringValue)"
    }

    /// 不允许删除的位置（旧版 protectedReason 的规则；这里是最终把关，不依赖页面）。
    func protectedReason(_ path: String) -> String? {
        let p = (path as NSString).standardizingPath
        var exact: Set<String> = ["/", home, "/Users", "/Applications", "/Library", "/System", "/private", "/opt", "/usr",
                                  "/usr/local", "/Users/Shared", "/opt/homebrew"]
        for sub in ["/Library", "/Library/Containers", "/Library/Group Containers", "/Library/Application Support",
                    "/Library/Caches", "/Library/Preferences", "/Documents", "/Desktop", "/Downloads", "/Pictures",
                    "/Movies", "/Music", "/Applications", "/.Trash"] {
            exact.insert(home + sub)
        }
        if exact.contains(p) { return "基础目录，不可删除。可删除其中的具体子项。" }
        for prefix in ["/System/", "/private/", "/usr/", "/bin/", "/sbin/"] where p.hasPrefix(prefix) && !p.hasPrefix("/usr/local/") {
            return "由 macOS 管理的系统目录，不可手动删除。"
        }
        if p.hasPrefix("/opt/homebrew/") { return "由 Homebrew 管理，请使用 brew cleanup 或 brew uninstall。" }
        if p.contains(".app/") { return "应用内部文件。如需卸载，请删除整个应用。" }
        if p.hasPrefix(home + "/.Trash/") { return "已在废纸篓中，清倒废纸篓即可释放。" }
        let mine = [own.data, own.cache, own.logs, own.temporary, own.project, own.bundle]
        if mine.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) { return "MacPulse 自身的文件。" }
        return nil
    }

    /// 不跟随符号链接，检查目标和它的每一级上级目录。
    /// 扫描器做过同样的检查；移到废纸篓之前在原生端再做一遍。
    func checkItem(_ item: [String: Any], runningPaths: [String]) throws {
        guard let path = item["path"] as? String, path.hasPrefix("/"),
              path == (path as NSString).standardizingPath,
              let identity = item["identity"] as? [String: Any],
              let dev = identity["dev"] as? NSNumber, let ino = identity["ino"] as? NSNumber,
              let mode = identity["mode"] as? NSNumber, let modified = identity["mtime_ns"] as? NSNumber else {
            throw cleanerError("清理文件身份无效，请重新扫描。")
        }
        if let reason = protectedReason(path) { throw cleanerError(reason + "\n" + displayPath(path)) }
        let mine = [own.data, own.cache, own.logs, own.bundle, own.project]
        if mine.contains(where: { $0 == path || $0.hasPrefix(path + "/") }) {
            throw cleanerError("此项目包含 MacPulse 自身文件，不能清理。")
        }
        if runningPaths.contains(where: { $0 == path || $0.hasPrefix(path + "/") || path.hasPrefix($0 + "/") }) {
            throw cleanerError("应用仍在运行，请先退出后重新操作：" + displayPath(path))
        }
        var cursor = path
        while true {
            var info = stat()
            guard lstat(cursor, &info) == 0 else { throw cleanerError("文件已变化或无法访问，请重新扫描：" + displayPath(cursor)) }
            guard (info.st_mode & S_IFMT) != S_IFLNK else { throw cleanerError("路径包含符号链接，请重新扫描：" + displayPath(cursor)) }
            if cursor == path {
                let mtime = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
                guard Int64(info.st_dev) == dev.int64Value, UInt64(info.st_ino) == ino.uint64Value,
                      UInt64(info.st_mode) == mode.uint64Value, mtime == modified.int64Value else {
                    throw cleanerError("扫描后文件已变化，请重新扫描：" + displayPath(path))
                }
            }
            if cursor == "/" { break }
            cursor = (cursor as NSString).deletingLastPathComponent
        }
    }

    /// 应用还在运行（包括没有窗口的后台辅助进程）时，连它的关联文件也不清理。
    func checkOwner(_ plan: [String: Any], runningPaths: [String]) throws {
        if let app = plan["app"] as? [String: Any], let path = app["path"] as? String,
           !path.isEmpty, path.hasPrefix("/"),
           runningPaths.contains(where: { $0 == path || $0.hasPrefix(path + "/") }) {
            throw cleanerError("应用仍在运行，请先退出后再清理其关联文件：" + displayPath(path))
        }
    }

    // MARK: 确认

    /// 弹出确认框之前的检查：应用没有在运行，每一项都通过逐项检查。返回要请用户确认的项目。
    func itemsForConfirmation(_ plan: [String: Any]) throws -> [[String: Any]] {
        guard let items = plan["items"] as? [[String: Any]] else { throw cleanerError("无效的清理快照。") }
        let running = runningPaths()
        try checkOwner(plan, runningPaths: running)
        for item in items { try checkItem(item, runningPaths: running) }
        return items
    }

    func confirmation(plan: [String: Any], items: [[String: Any]]) -> Confirmation {
        let bytes = (plan["total_bytes"] as? NSNumber)?.doubleValue ?? 0
        let partialSize = items.contains { $0["size_partial"] as? Bool == true }
        let sizeDescription = partialSize ? "至少 \(formatBytes(bytes))（部分目录大小未统计完）" : "约 \(formatBytes(bytes))"
        return Confirmation(
            title: "将所选 \(items.count) 项移到废纸篓？",
            message: "所选项目\(sizeDescription)。应用数据和偏好设置也可能包含在内。\n移到废纸篓后可以恢复；清倒废纸篓后才会释放空间。",
            paths: items.compactMap { $0["path"] as? String }.map { displayPath($0) }.joined(separator: "\n"))
    }

    // MARK: 执行

    /// 用户确认之后执行：重新校验，核对清单与确认时逐项相同，再逐项复查并移到废纸篓。
    /// 在后台队列调用。返回 ok / removed / errors / message；整体失败时带 error。
    func perform(input: Data, approvedItems: [[String: Any]]) -> [String: Any] {
        do {
            let fresh = try validate(input: input)
            guard let items = fresh["items"] as? [[String: Any]],
                  try items.map(identity).sorted() == approvedItems.map(identity).sorted() else {
                throw cleanerError("确认期间文件清单已变化，请重新扫描。")
            }
            // 移除之前即时读取运行中的应用：确认期间才启动的应用也能发现。
            var running = runningPaths()
            try checkOwner(fresh, runningPaths: running)
            for item in items { try checkItem(item, runningPaths: running) }
            var removed: [String] = [], errors: [[String: String]] = [], moved: [[String: Any]] = []
            var trashed = Set<String>()
            // 先移除关联文件，最后才是应用本体；只要有一项失败就保留应用，并报告部分成功。
            for step in ApplicationTrash.removalOrder(items) {
                let path = step.path
                if trashed.contains(path) || ApplicationTrash.ancestors(of: path).contains(where: trashed.contains) {
                    // 它所在的目录刚才已经整个移到废纸篓（移走前这一项也通过了上面的逐项检查），它随目录一起移走了
                    removed.append(path)
                    continue
                }
                if step.holdsApplication && !errors.isEmpty {
                    errors.append(["path": path, "error": "部分关联文件未能移除，已保留应用。"])
                    continue
                }
                do {
                    running = runningPaths()
                    try checkOwner(fresh, runningPaths: running)
                    try checkItem(step.item, runningPaths: running)
                    let location = try moveToTrash(path)
                    moved.append(["path": path, "trashed": location, "bytes": (step.item["bytes"] as? NSNumber)?.doubleValue ?? 0])
                    removed.append(path)
                    trashed.insert(path)
                } catch { errors.append(["path": path, "error": error.localizedDescription]) }
            }
            return ["ok": errors.isEmpty, "removed": removed, "errors": errors, "trashed": moved,
                    "message": errors.isEmpty ? "所选项目已移到废纸篓。" : "部分项目未能移到废纸篓，请检查错误后重试。"]
        } catch {
            return ["ok": false, "error": error.localizedDescription, "removed": [], "errors": []]
        }
    }

    /// 一个路径的各级上级目录，由近及远（不含根目录）。
    static func ancestors(of path: String) -> [String] {
        var out: [String] = [], current = path
        while true {
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty || parent == "/" { return out }
            out.append(parent)
            current = parent
        }
    }

    /// 移除的先后顺序。除了下面两条规则，保持校验器给出的顺序：
    ///   1. 关联文件在前，应用本体在最后——只要前面有一项失败，应用就保留。
    ///      所选项目里包含应用本体的目录等同于应用本体（`holdsApplication`），移走它就等于移走应用。
    ///   2. 同时选中了一个目录和它里面的项目时，目录排在里面的项目之前：目录移走后，里面的项目随它一起进了废纸篓，
    ///      不必（也不能）再单独移动。不这样排的话，无论谁先谁后，后一项都会因为“文件已变化”而失败，应用也跟着被保留。
    static func removalOrder(_ items: [[String: Any]]) -> [(path: String, item: [String: Any], holdsApplication: Bool)] {
        let paths = items.map { $0["path"] as? String ?? "" }
        var indices: [String: [Int]] = [:]
        for (index, path) in paths.enumerated() { indices[path, default: []].append(index) }
        var holders = Set(paths.filter { $0.hasSuffix(".app") })
        for app in holders { for parent in ancestors(of: app) where indices[parent] != nil { holders.insert(parent) } }
        // 排到最后一组的：应用本体、包含它的目录，以及这些目录里的其他所选项目（它们得排在目录之后）
        func isLast(_ path: String) -> Bool { holders.contains(path) || ancestors(of: path).contains(where: holders.contains) }
        var ordered: [(path: String, item: [String: Any], holdsApplication: Bool)] = []
        var placed = Set<Int>()
        func place(_ index: Int) {
            guard placed.insert(index).inserted else { return }
            // 上级目录先放，最外层在最前
            for parent in ancestors(of: paths[index]).reversed() { for other in indices[parent] ?? [] { place(other) } }
            ordered.append((paths[index], items[index], holders.contains(paths[index])))
        }
        for last in [false, true] { for index in items.indices where isLast(paths[index]) == last { place(index) } }
        return ordered
    }
}
