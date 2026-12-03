// 应用图标与进程归属：进程列表、异常事件和应用清理共用。

import AppKit

/// 按应用路径缓存缩小后的图标。只保存小尺寸位图，上限 256 个。
final class AppIconCache {
    static let shared = AppIconCache()
    private final class CachedIcon {
        let image: NSImage?
        let expiresAt: Date?
        init(_ image: NSImage?, expiresAt: Date? = nil) {
            self.image = image
            self.expiresAt = expiresAt
        }
    }
    private let icons = NSCache<NSString, CachedIcon>()
    private let queue = DispatchQueue(label: "macpulse.app-icons", qos: .utility)
    private let lock = NSLock()
    private var pending: [String: [(NSImage) -> Void]] = [:]
    private var generation = 0
    private let fallback = NSImage.symbol("app.dashed", size: 14)
    private let imageRequests = NSMapTable<NSImageView, NSString>.weakToStrongObjects()

    init() {
        icons.countLimit = 256
        icons.totalCostLimit = 4 * 1024 * 1024
    }

    /// 缓存未命中时立即返回占位图，文件读取与解码在后台完成。
    /// completion 只在未命中时调用，并始终在主线程执行。
    func icon(forApp path: String?, size: CGFloat = 18, completion: ((NSImage) -> Void)? = nil) -> NSImage {
        guard let path, path.hasPrefix("/") else { return fallback }
        let key = "\(Int(size)):\(path)"
        if let cached = icons.object(forKey: key as NSString), cached.expiresAt.map({ $0 > Date() }) ?? true {
            return cached.image ?? fallback
        }
        lock.lock()
        if let cached = icons.object(forKey: key as NSString), cached.expiresAt.map({ $0 > Date() }) ?? true {
            lock.unlock()
            return cached.image ?? fallback
        }
        if pending[key] != nil {
            if let completion { pending[key]?.append(completion) }
            lock.unlock()
            return fallback
        }
        pending[key] = completion.map { [$0] } ?? []
        let requestedGeneration = generation
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            let image = autoreleasepool { self.loadIcon(forApp: path, size: size) }
            self.lock.lock()
            guard self.generation == requestedGeneration else { self.lock.unlock(); return }
            let callbacks = self.pending.removeValue(forKey: key) ?? []
            let cached = CachedIcon(image, expiresAt: image == nil ? Date().addingTimeInterval(60) : nil)
            self.icons.setObject(cached, forKey: key as NSString, cost: image == nil ? 0 : Int(size * size * 16))
            self.lock.unlock()
            DispatchQueue.main.async {
                self.lock.lock()
                let current = self.generation == requestedGeneration
                self.lock.unlock()
                guard current else { return }
                callbacks.forEach { $0(image ?? self.fallback) }
            }
        }
        return fallback
    }

    func removeAll() {
        lock.lock()
        generation += 1
        pending.removeAll()
        icons.removeAllObjects()
        lock.unlock()
    }

    /// 记录视图当前请求，防止复用的单元格被旧图标回调覆盖。
    func load(into imageView: NSImageView, forApp path: String?, size: CGFloat = 18) {
        let key = "\(Int(size)):\(path ?? "")" as NSString
        imageRequests.setObject(key, forKey: imageView)
        imageView.image = icon(forApp: path, size: size) { [weak self, weak imageView] image in
            guard let self, let imageView, self.imageRequests.object(forKey: imageView) == key else { return }
            imageView.image = image
        }
    }

    func imageView(forApp path: String?, size: CGFloat = 18) -> NSImageView {
        let view = NSImageView()
        load(into: view, forApp: path, size: size)
        return view
    }

    private func loadIcon(forApp path: String, size: CGFloat) -> NSImage? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let source = resourceIcon(forApp: path) ?? NSWorkspace.shared.icon(forFile: path)
        let pixels = max(1, Int(size * 2))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        source.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: NSSize(width: size, height: size))
        image.addRepresentation(rep)
        return image
    }

    /// 优先读取应用声明的图标文件，避免 IconServices 尚未登记应用时返回空白图标。
    private func resourceIcon(forApp path: String) -> NSImage? {
        let contents = URL(fileURLWithPath: path).appendingPathComponent("Contents")
        guard let info = NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist")),
              let name = info["CFBundleIconFile"] as? String, !name.isEmpty else { return nil }
        let file = (name as NSString).pathExtension.isEmpty ? name + ".icns" : name
        return NSImage(contentsOf: contents.appendingPathComponent("Resources").appendingPathComponent(file))
    }
}

/// 旧异常快照没有 app_path；只按已安装应用的明确别名找图标，不用可能已复用的 PID。
final class ProcessApplicationIndex {
    static let shared = ProcessApplicationIndex()
    private let roots: [URL]
    private let queue = DispatchQueue(label: "macpulse.application-index", qos: .utility)
    private var aliases: [String: Set<String>] = [:]
    private var applications: [URL] = []
    private var helperAliases: [String: Set<String>]?
    private var indexedAt = Date.distantPast
    /// 已安装应用很少变化；索引 10 分钟内复用。
    var refreshInterval: TimeInterval = 600

    init(roots: [URL] = [URL(fileURLWithPath: "/Applications"),
                         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
                         URL(fileURLWithPath: "/System/Applications"),
                         URL(fileURLWithPath: "/System/Library/CoreServices")]) {
        self.roots = roots
    }

    private func key(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    /// 只读 Info.plist，不创建 Bundle 对象（Foundation 会长期缓存它们）。
    private func names(of url: URL) -> [String] {
        var names = [url.deletingPathExtension().lastPathComponent]
        if let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) {
            for field in ["CFBundleDisplayName", "CFBundleName", "CFBundleExecutable"] {
                if let name = info[field] as? String { names.append(name) }
            }
        }
        var display = FileManager.default.displayName(atPath: url.path)
        if display.hasSuffix(".app") { display.removeLast(4) }
        names.append(display)
        return names.map(key).filter { !$0.isEmpty }
    }

    private func skipChildren(of url: URL, in entries: FileManager.DirectoryEnumerator) {
        let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        // Enumerator 不跟随符号链接；对它调用 skipDescendants 会跳过后续的真实目录。
        if info?.isDirectory == true && info?.isSymbolicLink != true { entries.skipDescendants() }
    }

    private func refresh(at now: Date) {
        guard now.timeIntervalSince(indexedAt) >= refreshInterval else { return }
        indexedAt = now
        aliases.removeAll(keepingCapacity: true)
        applications.removeAll(keepingCapacity: true)
        helperAliases = nil
        for root in roots {
            guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                                                               options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in entries where url.pathExtension.lowercased() == "app" {
                // 辅助进程归属外层应用，避免把包内 Helper 当作单独安装的 App。
                skipChildren(of: url, in: entries)
                applications.append(url)
                for name in names(of: url) { aliases[name, default: []].insert(url.path) }
            }
        }
    }

    private func helperPaths(for name: String) -> Set<String>? {
        if helperAliases == nil {
            var index: [String: Set<String>] = [:]
            for app in applications {
                for directory in ["Contents/Frameworks", "Contents/Helpers"] {
                    guard let entries = FileManager.default.enumerator(at: app.appendingPathComponent(directory),
                        includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
                    for case let url as URL in entries {
                        if url.pathExtension.lowercased() == "app" {
                            skipChildren(of: url, in: entries)
                            // 如 ChatGPT 包内的 Codex (Renderer)，别名仍指向外层应用。
                            for alias in names(of: url) { index[alias, default: []].insert(app.path) }
                        } else if ["Resources", "Libraries", "Headers", "Modules"].contains(url.lastPathComponent)
                            || ["lproj", "bundle", "xpc", "dSYM"].contains(url.pathExtension) {
                            // 不跳过 .framework：Chromium 系应用的辅助程序就放在框架的 Helpers 目录里
                            skipChildren(of: url, in: entries)
                        }
                    }
                }
            }
            helperAliases = index
        }
        return helperAliases?[name]
    }

    /// 旧事件的应用归属只在后台解析，回调由调用方核对视图是否仍可见。
    func resolveApplicationPath(for name: String, completion: @escaping (String?) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            let path = self.applicationPath(for: name)
            DispatchQueue.main.async { completion(path) }
        }
    }

    private func applicationPath(for name: String, at now: Date = Date()) -> String? {
        guard !name.isEmpty, name.count <= 256 else { return nil }
        refresh(at: now)
        let exact = key(name)
        if let matches = aliases[exact] { return matches.count == 1 ? matches.first : nil }
        if let matches = helperPaths(for: exact) { return matches.count == 1 ? matches.first : nil }
        var base = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Chromium/Electron 角色后缀，如 “Lark Helper (Renderer)” 和 “Codex (Renderer)”。
        while let role = base.range(of: #"\s+\([^()]*\)$"#, options: .regularExpression) {
            base.removeSubrange(role)
        }
        if let helper = base.range(of: #"\s+Helper$"#, options: [.regularExpression, .caseInsensitive]) {
            base.removeSubrange(helper)
        }
        guard let matches = aliases[key(base)], matches.count == 1 else { return nil }
        return matches.first
    }
}
