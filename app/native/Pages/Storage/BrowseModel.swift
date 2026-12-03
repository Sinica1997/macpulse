// 存储感知的数据模型：把扫描记录还原成与 Finder 一致的层级，并与现场读取的目录内容合并。
// 这里只有纯函数（不涉及界面），算法与旧网页界面的 renderTree 保持一致，可以单独测试。

import Foundation

/// 扫描路径与 Finder 中路径的对应关系。
/// 扫描时 /System 的可写部分记在 /System/Volumes/Data/System（Finder 把它与只读系统卷合并显示为 /System）；
/// /usr/local 单独扫描，Finder 里它在 /usr 下面。这两个文件夹用“虚拟节点”还原成 Finder 的层级。
enum FinderLayout {
    static let systemData = "/System/Volumes/Data/System"
    /// 磁盘根目录下的文件夹（与 Finder 相同的顺序）。
    static let top = ["/Applications", "/Library", "/System", "/Users", "/opt", "/private", "/usr"]
    /// Finder 默认隐藏的顶层文件夹。
    static let hiddenTop: Set<String> = ["/opt", "/private", "/usr"]

    /// 虚拟节点：/System、/usr。
    static func isVirtual(_ path: String) -> Bool { path == "/System" || path == "/usr" }

    /// 虚拟节点在扫描记录里对应的位置；/usr 没有对应的记录。
    static func scanPath(ofVirtual path: String) -> String? { path == "/System" ? systemData : nil }

    /// 与 Finder 一致的中文名称。
    static func localNames(home: String) -> [String: String] {
        ["/Applications": "应用程序", "/Library": "资源库", "/System": "系统", "/Users": "用户", "/Users/Shared": "共享",
         home + "/Desktop": "桌面", home + "/Documents": "文稿", home + "/Downloads": "下载", home + "/Movies": "影片",
         home + "/Music": "音乐", home + "/Pictures": "图片", home + "/Public": "公共", home + "/Library": "资源库",
         home + "/Applications": "应用程序"]
    }

    /// 扫描路径 → Finder 中的路径。
    static func finderPath(_ real: String) -> String {
        if real == systemData { return "/System" }
        if real.hasPrefix(systemData + "/") { return "/System" + real.dropFirst(systemData.count) }
        return real
    }

    /// Finder 中的路径 → 扫描路径。/System/Volumes 下面是各个卷的挂载点，本来就是真实位置，不需要换算。
    static func realPath(_ finder: String) -> String {
        guard finder.hasPrefix("/System/"), finder != "/System/Volumes", !finder.hasPrefix("/System/Volumes/") else { return finder }
        return systemData + finder.dropFirst("/System".count)
    }

    static func displayName(_ real: String, home: String) -> String {
        let finder = finderPath(real)
        return localNames(home: home)[finder] ?? SpaceText.baseName(finder)
    }

    private static func directory(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
        return String(path[..<slash])
    }

    /// 某个路径在存储感知里所属的文件夹（磁盘根目录是 ReportData.rootKey）。
    static func parent(of real: String) -> String {
        let finder = finderPath(real)
        if top.contains(finder) { return ReportData.rootKey }
        let parent = directory(of: finder)
        if parent == "/" { return ReportData.rootKey }
        return isVirtual(parent) ? parent : realPath(parent)
    }

    struct Crumb: Equatable {
        let label: String
        /// 点击后打开的位置。
        let path: String
    }

    /// 路径栏：从磁盘开始，按 Finder 的层级逐级列出，不跳过任何一层。
    static func crumbs(for path: String, volumeName: String, home: String) -> [Crumb] {
        var out = [Crumb(label: volumeName.isEmpty ? "Macintosh HD" : volumeName, path: ReportData.rootKey)]
        guard path != ReportData.rootKey else { return out }
        let names = localNames(home: home)
        var current = ""
        for segment in finderPath(path).split(separator: "/") {
            current += "/" + segment
            out.append(Crumb(label: names[current] ?? String(segment), path: isVirtual(current) ? current : realPath(current)))
        }
        return out
    }
}

/// 存储感知列表里的一项。
struct BrowseItem {
    let path: String
    var name: String
    /// 当前占用（字节）；nil 表示还在计算。
    var bytes: Double?
    var isFile: Bool
    /// 替身 / 符号链接。
    var isLink = false
    /// 只读取到一部分：大小只是下限。
    var partial = false
    /// 所选时段内的变化（KB）；没有可比的记录时为 nil。
    var delta: Double?
    var modified: Double?
    /// 不在扫描记录里，只有现场读取的结果（无法比较变化）。
    var live = false
    /// 虚拟节点（/System、/usr）。
    var virtual = false
    /// Finder 默认隐藏这个文件夹。
    var hidden = false
}

/// 现场读取到的目录内容。
struct BrowseLive {
    var entries: [DirectoryEntry]
    var error: String?
    var ownBytes: Double
    var permissionDenied = false
}

/// 不对应 Finder 中某个文件夹的空间，列在列表末尾。
struct BrowseRest: Equatable {
    let label: String
    let bytes: Double?
    var tip: String? = nil
    /// 点击后跳到“缓存清理”的哪个分栏。
    var cleanupTab: String? = nil
}

/// 面积图里的一块。
struct BrowseTile {
    enum Kind { case item, other, free }
    var name: String
    var bytes: Double
    var kind = Kind.item
    var path: String? = nil
    var isFile = false
    var isLink = false
}

struct BrowseState {
    var isRoot = false
    var isVirtual = false
    /// 当前文件夹在扫描记录里的节点（虚拟节点对应扫描里的另一个位置）。
    var node: ReportNode?
    /// 列表显示的项目：已排序，最多 BrowseModel.liveLimit 项。
    var items: [BrowseItem] = []
    /// 全部项目（面积图与趋势使用）。
    var allItems: [BrowseItem] = []
    /// 因为数量太多没有显示的项目数。
    var hiddenCount = 0
    /// 当前文件夹的占用（字节）。
    var total = 0.0
    /// 正在读取目录内容。
    var loading = false
    var error: String?
    /// 还有子文件夹的大小没算完。
    var pending = false
    /// 有内容没有读取权限：合计只是下限。
    var partial = false
    var permissionDenied = false
    /// 已经知道大小的项目数。
    var measured = 0

    /// 当前占用的说法（面积图标题旁）。
    var amountText: String {
        if error != nil { return "当前占用不可用" }
        if loading { return "正在读取…" }
        if pending { return "正在计算 \(measured)/\(allItems.count) 项" }
        return (partial ? "可读取占用 ≥ " : "占用 ") + formatBytes(total)
    }

    /// 趋势区标题里的占用。
    var locationText: String {
        if error != nil { return "当前占用不可用" }
        if loading || pending { return "正在计算…" }
        return (partial ? "≥ " : "") + formatBytes(total)
    }

    var mapNote: String {
        if error != nil { return "无法读取此文件夹的当前占用。" }
        if loading || pending { return "正在逐项计算实际占用，完成的项目会陆续显示。" }
        if partial { return "部分内容未能读取，当前仅展示已读取的实际占用。" }
        return "点击文件夹查看空间去向；下方列表提供完整明细。"
    }
}

enum BrowseModel {
    /// 列表最多显示的项目数。
    static let liveLimit = 300
    /// 面积图最多单独画出的项目数，其余合并为“其他”。
    static let tileLimit = 27
    static let sorts = ["size", "delta", "modified", "name"]

    /// 单个文件显示精确变化，包括不足 1 MB 的增减。
    static func changeText(bytes: Double?, isFile: Bool) -> String {
        guard let bytes, bytes.isFinite else { return "—" }
        if bytes == 0 { return isFile ? "0 B" : "—" }
        if !isFile && abs(bytes) < 1e6 { return "—" }
        return (bytes > 0 ? "▲ " : "▼ ") + formatBytesSigned(bytes)
    }

    private static func scanned(_ node: ReportNode, _ data: ReportData, _ delta: (ReportNode) -> Double?) -> BrowseItem {
        BrowseItem(path: node.path, name: FinderLayout.displayName(node.path, home: data.home), bytes: node.bytes, isFile: node.isFile,
                   delta: delta(node), modified: modified(node.path, data))
    }

    private static func modified(_ path: String, _ data: ReportData) -> Double? {
        data.modified[path].flatMap { $0 > 0 ? $0 : nil }
    }

    /// 扫描记录里的子项（有历史，可以显示变化）。
    static func scannedItems(path: String, data: ReportData, delta: (ReportNode) -> Double?) -> [BrowseItem] {
        if path == ReportData.rootKey {
            // 磁盘根目录：与 Finder 相同的顶层文件夹；/System 含只读系统卷，/usr 只扫描了 /usr/local
            var items: [BrowseItem] = []
            let systemVolume = data.latest.volumes?["System"] ?? 0
            for top in FinderLayout.top {
                if top == "/System" {
                    let node = data.node(FinderLayout.systemData)
                    guard node != nil || systemVolume > 0 else { continue }
                    items.append(BrowseItem(path: top, name: "系统", bytes: (node?.bytes ?? 0) + systemVolume, isFile: false,
                                            delta: node.flatMap(delta), modified: node.flatMap { modified($0.path, data) }, virtual: true))
                } else if top == "/usr" {
                    guard let node = data.node("/usr/local") else { continue }
                    items.append(BrowseItem(path: top, name: "usr", bytes: node.bytes, isFile: false, delta: delta(node),
                                            modified: modified(node.path, data), virtual: true, hidden: true))
                } else if let node = data.node(top) {
                    var item = scanned(node, data, delta)
                    item.hidden = FinderLayout.hiddenTop.contains(top)
                    items.append(item)
                }
            }
            // 设置里额外添加的扫描位置：在顶层文件夹里的随所在文件夹显示，其余的单独列出
            for root in data.roots where !FinderLayout.top.contains(root) && root != FinderLayout.systemData && root != "/usr/local"
                && !FinderLayout.top.contains(where: { root.hasPrefix($0 + "/") }) {
                if let node = data.node(root) { items.append(scanned(node, data, delta)) }
            }
            return items
        }
        if path == "/usr" { return data.node("/usr/local").map { [scanned($0, data, delta)] } ?? [] }
        let key = FinderLayout.isVirtual(path) ? FinderLayout.scanPath(ofVirtual: path) ?? path : path
        return data.childNodes(of: key).map { scanned($0, data, delta) }
    }

    /// 目录读取成功后，成员以现场结果为准：已删除或移走的旧记录不再显示；
    /// 仍然存在的项目保留历史变化，大小与类型用现场读到的值。
    static func merge(_ scanned: [BrowseItem], live entries: [DirectoryEntry], path: String, home: String) -> [BrowseItem] {
        var known: [String: BrowseItem] = [:]
        for item in scanned { known[item.path] = item }
        let base = path.hasSuffix("/") ? String(path.dropLast()) : path
        return entries.map { entry in
            let full = base + "/" + entry.name
            let size = entry.size.flatMap { $0.isFinite ? $0 : nil }
            if var item = known[full] {
                item.modified = entry.modified
                item.isFile = !entry.isDirectory
                item.isLink = entry.isLink
                item.bytes = size
                item.partial = entry.partial
                return item
            }
            return BrowseItem(path: full, name: FinderLayout.displayName(full, home: home), bytes: size, isFile: !entry.isDirectory,
                              isLink: entry.isLink, partial: entry.partial, delta: nil, modified: entry.modified, live: true)
        }
    }

    /// 排序：按大小、按增长、按修改时间（相同再按大小），或按名称。
    static func sorted(_ items: [BrowseItem], by key: String, ascending: Bool) -> [BrowseItem] {
        let size: (BrowseItem, BrowseItem) -> ComparisonResult = { SpaceSort.compare($0.bytes ?? -1, $1.bytes ?? -1) }
        switch key {
        case "modified":
            return SpaceSort.sorted(items, ascending: ascending, by: { SpaceSort.compare($0.modified ?? 0, $1.modified ?? 0) }, tie: size)
        case "delta":
            return SpaceSort.sorted(items, ascending: ascending, by: { SpaceSort.compare($0.delta ?? -.infinity, $1.delta ?? -.infinity) }, tie: size)
        case "name":
            return SpaceSort.sorted(items, ascending: ascending, by: { SpaceSort.compare($0.name.lowercased(), $1.name.lowercased()) }, tie: size)
        default:
            return SpaceSort.sorted(items, ascending: ascending, by: size)
        }
    }

    /// 当前文件夹的内容与占用。
    ///   · `disk`：磁盘总容量与可用空间（根目录的占用由它得出）；
    ///   · `live`：现场读取的结果，nil 表示还没有读到；根目录和虚拟节点不需要现场读取；
    ///   · `delta`：某个节点在所选时段内的变化（KB）。
    static func state(path: String, data: ReportData?, disk: (total: Double, free: Double), live: BrowseLive?,
                      sort: String, ascending: Bool, delta: (ReportNode) -> Double?) -> BrowseState {
        var state = BrowseState()
        state.isRoot = path == ReportData.rootKey
        state.isVirtual = FinderLayout.isVirtual(path)
        let systemVolume = data?.latest.volumes?["System"] ?? 0
        if !state.isRoot, let data = data {
            state.node = state.isVirtual ? FinderLayout.scanPath(ofVirtual: path).flatMap { data.node($0) } : data.node(path)
        }
        var items = data.map { scannedItems(path: path, data: $0, delta: delta) } ?? []
        state.loading = !state.isRoot && !state.isVirtual && live == nil
        let success = live != nil && live?.error == nil
        if let live = live, success {
            items = merge(items, live: live.entries, path: path, home: data?.home ?? NSHomeDirectory())
        } else if state.loading || live?.error != nil {
            // 读取中或读取失败：旧扫描的大小不当作当前占用
            for index in items.indices { items[index].bytes = nil }
        }
        items = sorted(items, by: sort, ascending: ascending)
        state.allItems = items
        state.hiddenCount = max(0, items.count - liveLimit)
        state.items = state.hiddenCount > 0 ? Array(items.prefix(liveLimit)) : items
        state.error = live?.error
        state.pending = success && items.contains { $0.bytes == nil && !$0.partial }
        state.partial = success && items.contains { $0.partial }
        state.permissionDenied = live?.permissionDenied == true || live?.entries.contains { $0.permissionDenied } == true
        state.measured = items.reduce(0) { $0 + ($1.bytes == nil ? 0 : 1) }
        if state.isRoot {
            state.total = disk.total - disk.free
        } else if path == "/System" {
            state.total = (state.node?.bytes ?? 0) + systemVolume
        } else if path == "/usr" {
            state.total = state.items.reduce(0) { $0 + ($1.bytes ?? 0) }
        } else if state.loading || live?.error != nil {
            state.total = 0
        } else if let live = live {
            state.total = items.reduce(live.ownBytes.isFinite ? live.ownBytes : 0) { $0 + max(0, $1.bytes ?? -1) }
        } else {
            state.total = state.node?.bytes ?? 0
        }
        return state
    }

    /// 列表末尾的补充行。
    static func rest(path: String, data: ReportData?, disk: (total: Double, free: Double)) -> [BrowseRest] {
        let systemVolume = data?.latest.volumes?["System"] ?? 0
        if path == ReportData.rootKey {
            guard let data = data else {
                return [BrowseRest(label: "系统、虚拟内存及无权限读取的目录", bytes: max(0, disk.total - disk.free))]
            }
            let unscanned = data.unscannedBytes
            guard let system = data.systemBytes else { return [BrowseRest(label: "系统、虚拟内存及无权限读取的目录", bytes: unscanned)] }
            let openDeleted = min(unscanned, (data.openDeleted?["total"] as? NSNumber)?.doubleValue ?? 0)
            var rows = [BrowseRest(label: "系统保留空间（虚拟内存、Preboot、恢复等）", bytes: max(0, system - systemVolume),
                                   tip: data.systemDetail.isEmpty ? nil : data.systemDetail)]
            if openDeleted >= 1e6 {
                rows.append(BrowseRest(label: "已删除但仍被占用的文件", bytes: openDeleted, tip: "在缓存清理中查看占用的程序", cleanupTab: "od"))
            }
            rows.append(BrowseRest(label: "未统计（仅管理员可读的数据、APFS 元数据）", bytes: unscanned - openDeleted))
            return rows
        }
        if path == "/System", systemVolume > 0 {
            return [BrowseRest(label: "只读系统卷（macOS 本身）", bytes: systemVolume, tip: "由 macOS 管理的只读系统卷")]
        }
        if path == "/usr" { return [BrowseRest(label: "其余内容位于只读系统卷", bytes: nil, tip: "已计入「系统」")] }
        return []
    }

    /// 面积图的各块：已知大小的项目（最多 tileLimit 个，其余合并），加上没有归到具体项目的部分；根目录另加可用空间。
    static func tiles(_ state: BrowseState, path: String, free: Double, gone: (String) -> Bool) -> [BrowseTile] {
        var ranked = RankedSelection<BrowseItem>(limit: tileLimit) { ($0.bytes ?? 0) > ($1.bytes ?? 0) }
        var sum = 0.0
        for item in state.allItems where (item.bytes ?? 0) > 0 && item.bytes?.isFinite == true && !gone(item.path) {
            sum += item.bytes ?? 0
            ranked.include(item)
        }
        let remainder = max(0, state.total - sum)
        let ordered = ranked.items
        var tiles = ordered.map {
            BrowseTile(name: $0.name, bytes: $0.bytes ?? 0, path: $0.path, isFile: $0.isFile, isLink: $0.isLink)
        }
        if ranked.totalCount > tileLimit {
            tiles.append(BrowseTile(name: "其他 \(ranked.totalCount - tileLimit) 项",
                                    bytes: max(0, sum - ordered.reduce(0) { $0 + ($1.bytes ?? 0) }), kind: .other))
        }
        if remainder > 0 {
            let name = state.isRoot ? "其他占用与未统计" : path == "/System" ? "只读系统卷及其他内容" : "其他文件与未统计"
            tiles.append(BrowseTile(name: name, bytes: remainder, kind: .other))
        }
        if state.isRoot && free > 0 { tiles.append(BrowseTile(name: "可用空间", bytes: free, kind: .free)) }
        return tiles
    }

    /// 从其他页面跳转过来时应该打开的文件夹，以及需要高亮的项目（对应旧界面的 goTo）：
    /// 文件夹直接打开；文件则打开它所在的文件夹并高亮这一项。
    /// `isDirectory`：扫描记录里没有这个路径时查看磁盘（nil 表示不存在）。
    static func destination(for target: String, data: ReportData?, isDirectory: (String) -> Bool?) -> (path: String, highlight: String?) {
        var target = target
        while target.count > 1 && target.hasSuffix("/") { target.removeLast() }
        if target.isEmpty || target == "/" { return (ReportData.rootKey, nil) }
        if target == FinderLayout.systemData { return ("/System", nil) }
        if FinderLayout.isVirtual(target) { return (target, nil) }
        if let node = data?.node(target) { return node.isFile ? (FinderLayout.parent(of: target), target) : (target, nil) }
        if isDirectory(target) == false { return (FinderLayout.parent(of: target), target) }
        return (target, nil)
    }
}
