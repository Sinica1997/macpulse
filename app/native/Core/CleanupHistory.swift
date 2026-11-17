// 清理历史：MacPulse 每次把项目移到废纸篓都记成一批（原位置 → 废纸篓里的位置），之后可以整批放回原处。
// 只记录移到废纸篓的操作；永久删除无法恢复，不记录。记录保存在数据目录的 cleanup-history.json，只存路径和大小。
// 所有方法在主线程调用；恢复时的文件移动在后台队列进行。

import Foundation

struct CleanupBatch: Codable {
    struct Item: Codable {
        /// 原来的位置。
        let original: String
        /// 移到废纸篓后的位置（同名时系统会改名，所以要记下实际位置）。
        let trashed: String
        let bytes: Double
        /// 已经通过清理历史放回原处。
        var restored: Bool?
    }

    let id: String
    let time: Double
    /// 从哪里清理的：缓存清理、AI 工具缓存、应用卸载、大文件……
    let source: String
    /// 一句话说明，例如应用名或项目名。
    let title: String
    var items: [Item]

    var bytes: Double { items.reduce(0) { $0 + $1.bytes } }
}

/// 一批里每一项现在的状态。
enum CleanupItemState: Equatable {
    case restorable
    case restored
    /// 已不在废纸篓里（废纸篓被清空，或被手动移走）。
    case gone
    /// 原位置已经有同名的项目，放回去会覆盖它。
    case occupied

    var text: String {
        switch self {
        case .restorable: return "可恢复"
        case .restored: return "已恢复"
        case .gone: return "已不在废纸篓中"
        case .occupied: return "原位置已有同名项目"
        }
    }
}

struct CleanupRestoreResult {
    var restored: [String] = []
    var skipped: [(path: String, reason: String)] = []
}

final class CleanupHistory {
    static let shared = CleanupHistory(url: dataDir.appendingPathComponent("cleanup-history.json"))
    /// 最多保留的批次数；更早的自动丢弃（只是记录，不影响废纸篓里的文件）。
    static let limit = 200

    let url: URL
    let changed = Observers<Void>()
    private var loaded: [CleanupBatch]?
    private(set) var restoring = false

    init(url: URL) { self.url = url }

    /// 移到废纸篓，返回在废纸篓里的实际位置（同名时系统会改名）。
    static func moveToTrash(_ path: String) throws -> String {
        var resulting: NSURL?
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &resulting)
        return resulting?.path ?? path
    }

    /// 全部批次，最新的在前。
    var batches: [CleanupBatch] {
        if loaded == nil {
            loaded = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([CleanupBatch].self, from: $0) } ?? []
        }
        return loaded ?? []
    }

    /// 记下一批刚移到废纸篓的项目。`items` 为空时什么也不做。
    func record(source: String, title: String, items: [(original: String, trashed: String, bytes: Double)]) {
        guard !items.isEmpty else { return }
        var all = batches
        all.insert(CleanupBatch(id: UUID().uuidString, time: Date().timeIntervalSince1970, source: source, title: title,
                                items: items.map { CleanupBatch.Item(original: $0.original, trashed: $0.trashed, bytes: $0.bytes, restored: nil) }),
                   at: 0)
        if all.count > CleanupHistory.limit { all.removeLast(all.count - CleanupHistory.limit) }
        save(all)
    }

    /// 只清除记录，不动废纸篓里的文件。
    func clear() { save([]) }

    /// 一项现在能不能放回去。会读文件系统，项目很多时在后台调用。
    static func state(of item: CleanupBatch.Item) -> CleanupItemState {
        if item.restored == true { return .restored }
        guard exists(item.trashed) else { return .gone }
        return exists(item.original) ? .occupied : .restorable
    }

    /// 不跟随符号链接判断路径是否存在（失效的符号链接也算存在，不能被覆盖）。
    private static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    /// 把一批里还能放回去的项目移回原位置。已清空废纸篓、或原位置已有同名项目的跳过。
    func restore(_ id: String, completion: @escaping (CleanupRestoreResult) -> Void) {
        guard !restoring, let batch = batches.first(where: { $0.id == id }) else { completion(CleanupRestoreResult()); return }
        restoring = true
        changed.notify(())
        DispatchQueue.global(qos: .userInitiated).async {
            var result = CleanupRestoreResult()
            // 外层目录先放回：里面的项目如果也单独记过，会随目录一起回来，之后按“原位置已存在”跳过
            for item in batch.items.sorted(by: { $0.original.count < $1.original.count }) {
                let state = CleanupHistory.state(of: item)
                guard state == .restorable else {
                    if state != .restored { result.skipped.append((item.original, state.text)) }
                    continue
                }
                do {
                    let parent = (item.original as NSString).deletingLastPathComponent
                    try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
                    try FileManager.default.moveItem(atPath: item.trashed, toPath: item.original)
                    result.restored.append(item.original)
                } catch {
                    result.skipped.append((item.original, error.localizedDescription))
                }
            }
            DispatchQueue.main.async {
                self.restoring = false
                let done = Set(result.restored)
                var all = self.batches
                if let index = all.firstIndex(where: { $0.id == id }) {
                    for i in all[index].items.indices where done.contains(all[index].items[i].original) { all[index].items[i].restored = true }
                    self.save(all)
                } else {
                    self.changed.notify(())
                }
                for path in result.restored { DeletedRegistry.shared.unmark(path) }
                completion(result)
            }
        }
    }

    private func save(_ all: [CleanupBatch]) {
        loaded = all
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(all)
            try data.write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            NSLog("MacPulse: 无法保存清理历史：\(error.localizedDescription)")
        }
        changed.notify(())
    }
}
