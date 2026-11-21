// 仅清理指定废纸篓的内容，保留根目录。通过目录句柄操作，绝不跟随符号链接。
import Foundation
import Darwin

struct TrashResult {
    var removed: [String] = []
    var failures: [String] = []
    var remaining = 0
    /// 因权限不足没删掉的顶层项目（完整路径）：多半是 root 拥有的文件夹（例如 Homebrew 以管理员身份清理时留下的）。
    /// 废纸篓受隐私保护，只能交给访达删除。
    var needsAdmin: [String] = []
    var complete: Bool { failures.isEmpty && remaining == 0 }
}

struct TrashStore {
    let root: URL

    func components(for path: String) -> [String]? {
        let path = (path as NSString).standardizingPath
        let base = root.standardizedFileURL.path
        if path == base { return [] }
        guard path.hasPrefix(base + "/") else { return nil }
        return String(path.dropFirst(base.count + 1)).split(separator: "/").map(String.init)
    }

    func remove(_ path: String) -> TrashResult {
        var result = TrashResult()
        guard let parts = components(for: path) else {
            result.failures = ["此项目不在当前用户废纸篓内。"]
            return result
        }
        let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno != ENOENT { result.failures = ["无法读取废纸篓：" + errorText()] }
            return result
        }
        defer { Darwin.close(descriptor) }
        do {
            if parts.isEmpty {
                for name in try names(descriptor) {
                    do {
                        try removeEntry(name, from: descriptor)
                        result.removed.append(root.appendingPathComponent(name).path)
                    } catch {
                        result.failures.append(name + "：" + error.localizedDescription)
                        if Self.isPermission(error) { result.needsAdmin.append(root.appendingPathComponent(name).path) }
                    }
                }
                result.remaining = try names(descriptor).count
            } else {
                var parent = dup(descriptor)
                guard parent >= 0 else { throw failure() }
                defer { Darwin.close(parent) }
                for name in parts.dropLast() {
                    let next = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard next >= 0 else { throw failure() }
                    Darwin.close(parent)
                    parent = next
                }
                do {
                    try removeEntry(parts.last!, from: parent)
                    result.removed.append((path as NSString).standardizingPath)
                } catch {
                    if Self.isPermission(error) { result.needsAdmin.append((path as NSString).standardizingPath) }
                    throw error
                }
            }
        } catch { result.failures.append(error.localizedDescription) }
        return result
    }

    static func isPermission(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSPOSIXErrorDomain && (error.code == Int(EACCES) || error.code == Int(EPERM))
    }

    private func names(_ descriptor: Int32) throws -> [String] {
        // openat(".") 创建独立目录游标，避免重复读取时沿用 dup 共享的偏移量。
        let copy = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { throw failure() }
        guard let directory = fdopendir(copy) else { Darwin.close(copy); throw failure() }
        defer { closedir(directory) }
        var out: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw failure() }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { out.append(name) }
        }
        return out
    }

    private func removeEntry(_ name: String, from parent: Int32) throws {
        var info = stat()
        if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return }
            throw failure()
        }
        if info.st_mode & S_IFMT == S_IFDIR {
            let child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { throw failure() }
            defer { Darwin.close(child) }
            var firstError: Error?
            for entry in try names(child) {
                do { try removeEntry(entry, from: child) } catch { if firstError == nil { firstError = error } }
            }
            if let error = firstError { throw error }
            guard unlinkat(parent, name, AT_REMOVEDIR) == 0 else { throw failure() }
        } else {
            guard unlinkat(parent, name, 0) == 0 else { throw failure() }
        }
    }

    private func errorText() -> String { String(cString: strerror(errno)) }
    private func failure() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}
