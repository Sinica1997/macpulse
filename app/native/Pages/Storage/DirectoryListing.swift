// 现场读取文件夹内容：先列出直接子项，再逐个计算子文件夹的实际占用。
// 不依赖界面（只用 Foundation），可以单独编译和测试。读取在后台队列进行，可以随时暂停或取消。

import Darwin
import Foundation

/// 文件夹里的一项。
struct DirectoryEntry {
    let name: String
    let isDirectory: Bool
    /// 替身 / 符号链接：不跟随目标，也不计入目标的大小。
    let isLink: Bool
    let modified: Double?
    /// 实际占用的字节数；子文件夹在算完之前为 nil。
    var size: Double?
    /// 只读取到一部分（没有权限）：大小只是下限。
    var partial: Bool
    var permissionDenied = false
}

final class DirectoryListing {
    struct Failure {
        let message: String
        let permissionDenied: Bool

        init(_ error: Error) {
            message = DirectoryListing.describe(error)
            permissionDenied = DirectoryListing.isPermissionError(error)
        }
    }

    struct Contents {
        var entries: [DirectoryEntry]
        /// 文件夹自身占用的字节数（目录项）。
        var ownBytes: Double
        /// 还需要计算大小的子文件夹。
        var pending: [URL]
    }

    /// 一个子文件夹的计算结果；`complete` 为 false 表示有内容没能读取。
    struct Size {
        let name: String
        let bytes: Double
        let complete: Bool
        var permissionDenied = false
    }

    // MARK: 读取（同步，可单独测试）

    /// 列出一个文件夹的直接子项。文件的大小立即可知；子文件夹留给 directorySize 计算。
    /// `countedLinks` 记录已经计入的硬链接（设备号:节点号），同一个文件只计一次。
    static func contents(of path: String, countedLinks: inout Set<String>, cancelled: () -> Bool = { false }) throws -> Contents {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .contentModificationDateKey]
        let keySet = Set(keys)
        var entries: [DirectoryEntry] = []
        var pending: [URL] = []
        var enumerationError: Error?
        guard let items = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys,
            options: [.skipsSubdirectoryDescendants], errorHandler: { _, error in enumerationError = error; return false }) else {
            throw CocoaError(.fileReadUnknown)
        }
        while let item = items.nextObject() as? URL {
            if entries.count % 400 == 0, cancelled() { throw CocoaError(.userCancelled) }
            autoreleasepool {
                let v = try? item.resourceValues(forKeys: keySet)
                var status = stat()
                let readable = lstat(item.path, &status) == 0
                let readError = readable ? 0 : errno
                let kind = status.st_mode & mode_t(S_IFMT)
                let isLink = readable ? kind == mode_t(S_IFLNK) : v?.isSymbolicLink ?? false
                let isDir = (readable ? kind == mode_t(S_IFDIR) : v?.isDirectory ?? false) && !isLink
                var entry = DirectoryEntry(name: item.lastPathComponent, isDirectory: isDir, isLink: isLink,
                                           modified: v?.contentModificationDate?.timeIntervalSince1970, size: nil, partial: false)
                if !isDir {
                    let allocated = v?.totalFileAllocatedSize ?? v?.fileAllocatedSize
                    if readable {
                        let linked = status.st_nlink > 1 && kind == mode_t(S_IFREG)
                        let duplicate = linked && !countedLinks.insert("\(status.st_dev):\(status.st_ino)").inserted
                        entry.size = duplicate ? 0 : Double(allocated ?? Int(status.st_blocks) * 512)
                    } else {
                        entry.partial = true
                        entry.permissionDenied = readError == EACCES || readError == EPERM
                    }
                } else {
                    pending.append(item)
                }
                entries.append(entry)
            }
        }
        if let enumerationError { throw enumerationError }
        let own = try? url.resourceValues(forKeys: keySet)
        var ownStatus = stat()
        let ownFallback = lstat(url.path, &ownStatus) == 0 ? Int(ownStatus.st_blocks) * 512 : 0
        let ownBytes = Double(own?.totalFileAllocatedSize ?? own?.fileAllocatedSize ?? ownFallback)
        return Contents(entries: entries, ownBytes: ownBytes, pending: pending)
    }

    /// 一个文件夹（含所有下级内容）实际占用的字节数，以及是否全部读到。
    static func directorySize(_ url: URL, cancelled: () -> Bool = { false }) -> (Double, Bool) {
        var countedLinks = Set<String>()
        return directorySize(url, countedLinks: &countedLinks, cancelled: cancelled)
    }

    static func directorySize(_ url: URL, countedLinks: inout Set<String>, cancelled: () -> Bool,
                              onError: @escaping (Error) -> Void = { _ in }) -> (Double, Bool) {
        guard !cancelled() else { return (0, false) }
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        let keySet = Set(keys)
        var complete = true
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [],
                                                          errorHandler: { _, error in
                                                              complete = false
                                                              onError(error)
                                                              return true
                                                          }) else { return (0, false) }
        var total = 0.0
        var count = 0
        func allocated(_ file: URL) -> Double {
            var status = stat()
            guard lstat(file.path, &status) == 0 else {
                let failure = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                complete = false
                onError(failure)
                return 0
            }
            // 同一目录内的硬链接只计入一次，不跟随符号链接的目标。
            if status.st_nlink > 1 && (status.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) {
                guard countedLinks.insert("\(status.st_dev):\(status.st_ino)").inserted else { return 0 }
            }
            if let values = try? file.resourceValues(forKeys: keySet),
               let bytes = values.totalFileAllocatedSize ?? values.fileAllocatedSize { return Double(bytes) }
            return Double(status.st_blocks) * 512
        }
        total += allocated(url)
        // enumerator 与 resourceValues 产生的 Objective-C 临时对象不能等整棵树结束才释放。
        while let bytes = autoreleasepool(invoking: { () -> Double? in
            guard let file = walker.nextObject() as? URL else { return nil }
            return allocated(file)
        }) {
            total += bytes
            count += 1
            // 每 400 个文件检查一次是否取消：被取消的结果永远不算完整
            if count % 400 == 0 && cancelled() { return (total, false) }
        }
        return (total, complete && !cancelled())
    }

    /// 读取失败的原因。
    static func isPermissionError(_ error: Error) -> Bool {
        let failure = error as NSError
        if failure.domain == NSPOSIXErrorDomain { return failure.code == Int(EACCES) || failure.code == Int(EPERM) }
        if failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoPermissionError { return true }
        return (failure.userInfo[NSUnderlyingErrorKey] as? Error).map(isPermissionError) ?? false
    }

    static func describe(_ error: Error) -> String {
        if isPermissionError(error) { return "没有读取权限" }
        let failure = error as NSError
        let underlying = failure.userInfo[NSUnderlyingErrorKey] as? NSError
        let posix = [failure, underlying].compactMap { $0 }.first { $0.domain == NSPOSIXErrorDomain }.map { Int32($0.code) }
        if posix == EACCES || posix == EPERM { return "没有读取权限" }
        if posix == ENOENT { return "文件夹不存在" }
        if posix == ENOTDIR { return "不是文件夹" }
        if failure.domain == NSCocoaErrorDomain {
            if failure.code == NSFileReadNoPermissionError { return "没有读取权限" }
            if failure.code == NSFileReadNoSuchFileError || failure.code == NSFileNoSuchFileError { return "文件夹不存在" }
        }
        return failure.localizedDescription
    }

    // MARK: 后台读取

    /// 读取进度的控制：后台线程在检查点等待（暂停）或退出（取消）。
    private final class Control {
        private let condition = NSCondition()
        private var generation = 0
        private var paused = false

        /// 开始新一轮读取，此前的读取随即失效。
        func begin() -> Int {
            condition.lock()
            defer { condition.unlock() }
            generation += 1
            paused = false
            condition.broadcast()
            return generation
        }

        func cancel() {
            condition.lock()
            generation += 1
            paused = false
            condition.broadcast()
            condition.unlock()
        }

        func setPaused(_ value: Bool) {
            condition.lock()
            paused = value
            condition.broadcast()
            condition.unlock()
        }

        func isCurrent(_ token: Int) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            return generation == token
        }

        /// 检查点：暂停期间在这里等待，不占用处理器；返回这一轮读取是否仍然有效。
        func proceed(_ token: Int) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            while paused && generation == token { condition.wait() }
            return generation == token
        }
    }

    private let control = Control()
    private let queue: DispatchQueue
    private let deliver: DispatchQueue
    /// 汇报子文件夹大小的最小间隔：结果合并成批送出，界面不必逐项刷新。
    var batchInterval: TimeInterval = 0.2
    // 以下状态只在回调队列（默认主线程）上读写
    private(set) var isRunning = false
    private(set) var isPaused = false

    /// `queue` 是执行读取的后台队列，`deliver` 是送出结果的队列。
    init(queue: DispatchQueue = .global(qos: .userInitiated), deliver: DispatchQueue = .main) {
        self.queue = queue
        self.deliver = deliver
    }

    deinit { control.cancel() }

    /// 读取一个文件夹；此前的读取随即取消。回调都在 `deliver` 队列上：
    /// `listed` 一次（目录内容或失败原因），`sized` 若干次（陆续算出的子文件夹大小），最后 `finished`。
    func start(_ path: String, listed: @escaping (_ contents: Contents?, _ error: Failure?) -> Void,
               sized: @escaping ([Size]) -> Void, finished: @escaping () -> Void) {
        let token = control.begin()
        isRunning = true
        isPaused = false
        let control = self.control, deliver = self.deliver, interval = batchInterval
        queue.async { [weak self] in
            DirectoryListing.run(path, token: token, control: control, deliver: deliver, interval: interval, listed: listed, sized: sized) {
                self?.isRunning = false
                finished()
            }
        }
    }

    /// 取消：后台最多再处理 400 个文件就停下，之后不会再有回调。
    func cancel() {
        control.cancel()
        isRunning = false
        isPaused = false
    }

    /// 暂停：后台线程停在下一个检查点等待，已经算出的结果保留；`resume` 后从原处继续。
    func pause() {
        guard isRunning, !isPaused else { return }
        isPaused = true
        control.setPaused(true)
    }

    func resume() {
        guard isPaused else { return }
        isPaused = false
        control.setPaused(false)
    }

    private static func run(_ path: String, token: Int, control: Control, deliver: DispatchQueue, interval: TimeInterval,
                            listed: @escaping (Contents?, Failure?) -> Void, sized: @escaping ([Size]) -> Void,
                            finished: @escaping () -> Void) {
        guard control.proceed(token) else { return }
        var countedLinks = Set<String>()
        let contents: Contents
        do {
            // 列目录产生的临时对象随即释放：后面计算子文件夹可能要很久，而这个后台任务要到全部算完才结束
            contents = try autoreleasepool {
                try DirectoryListing.contents(of: path, countedLinks: &countedLinks, cancelled: { !control.proceed(token) })
            }
        } catch {
            let failure = Failure(error)
            deliver.async {
                guard control.isCurrent(token) else { return }
                listed(nil, failure)
                finished()
            }
            return
        }
        guard control.isCurrent(token) else { return }
        deliver.async { if control.isCurrent(token) { listed(contents, nil) } }
        var batch: [Size] = []
        var lastFlush = DispatchTime.now().uptimeNanoseconds
        func flush(force: Bool) {
            guard !batch.isEmpty else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            guard force || Double(now - lastFlush) >= interval * 1e9 else { return }
            let ready = batch
            batch = []
            lastFlush = now
            deliver.async { if control.isCurrent(token) { sized(ready) } }
        }
        // 持续计算到完成；取消（切换目录、刷新）后旧任务停止，旧结果不会覆盖新数据。
        for directory in contents.pending {
            guard control.proceed(token) else { return }
            var permissionDenied = false
            let (bytes, complete) = directorySize(directory, countedLinks: &countedLinks, cancelled: {
                flush(force: false)       // 正在算一个很大的文件夹时，先把已经算完的送出去
                return !control.proceed(token)
            }, onError: { error in
                permissionDenied = permissionDenied || isPermissionError(error)
            })
            guard control.isCurrent(token) else { return }
            batch.append(Size(name: directory.lastPathComponent, bytes: bytes, complete: complete, permissionDenied: permissionDenied))
            flush(force: false)
        }
        flush(force: true)
        deliver.async { if control.isCurrent(token) { finished() } }
    }
}
