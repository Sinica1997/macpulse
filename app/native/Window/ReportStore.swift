// 扫描数据模型：读取 Python 端生成的 report-data.json。
// 只在主窗口打开期间存在；窗口关闭后随窗口一起释放。

import Foundation

struct ReportNode {
    let path: String
    let kb: Double
    let isFile: Bool
    /// 各对比时段的变化（KB），顺序与 ReportData.periodKeys 一致；nil 表示该时段没有可比数据。
    let deltas: [Double?]
    var bytes: Double { kb * 1024 }
    var name: String { (path as NSString).lastPathComponent }
    var parent: String { (path as NSString).deletingLastPathComponent }
}

struct ReportPeriod {
    let key: String
    let label: String
    let baseTs: Double
    let span: Double
}

struct ReportCulprit { let path: String; let kb: Double; let delta: Double }
struct ReportHint {
    let path: String
    let kb: Double
    let title: String
    let advice: String
    let category: String
    var appName = ""
    var appPath = ""
    var bundleID = ""
    var isFile = false
}

struct ReportLatest {
    var ts = 0.0, total = 0.0, free = 0.0, seconds = 0.0, fullTs = 0.0
    var denied: [String] = []
    var timeMachineSnapshots: Int?
    var volumes: [String: Double]?
    var kind = "full"
}

final class ReportData {
    let generated: Double
    let home: String
    let roots: [String]
    let latest: ReportLatest
    let scanCount: Int
    let firstTs: Double
    let periodKeys: [String]
    let periods: [String: ReportPeriod]
    let culprits: [String: [ReportCulprit]]
    let nodes: [ReportNode]
    let modified: [String: Double]
    let homeFolders: [String]
    let snapshotTimes: [Double]
    /// 各路径在历次扫描中的大小（KB），与 snapshotTimes 对齐；nil 表示那次扫描没有这个路径的记录。
    let history: [String: [Double?]]
    let disk: [(ts: Double, total: Double, free: Double)]
    let hints: [ReportHint]
    let protectedOwn: [String]
    let installed: Bool
    let ai: [String: Any]
    let openDeleted: [String: Any]?
    let hintRules: Int
    let volumeName: String
    let limited: Bool
    /// 生成报告时的设置快照（min_growth_mb、cleanup_min_mb 等）；实时设置以 AppCore.shared.config 为准。
    let config: [String: Any]

    /// 层级的顶层：扫描根目录的父节点。
    static let rootKey = ""

    private(set) lazy var index: [String: Int] = {
        var out: [String: Int] = [:]
        out.reserveCapacity(nodes.count)
        for (i, node) in nodes.enumerated() where out[node.path] == nil { out[node.path] = i }
        return out
    }()
    private lazy var rootSet = Set(roots)

    /// 层级中的父节点：最近的、本身也在记录里的上级目录；扫描根目录的父节点是 rootKey。
    /// （记录只保留达到大小阈值的目录，所以父节点不一定是直接上级。）
    func parent(of path: String) -> String {
        if rootSet.contains(path) { return ReportData.rootKey }
        var current = path
        while true {
            let next = (current as NSString).deletingLastPathComponent
            if next == current || next.isEmpty { return ReportData.rootKey }
            current = next
            if index[current] != nil { return current }
            if current == "/" { return ReportData.rootKey }
        }
    }

    /// 父节点 → 子项（与 nodes 的顺序一致）。键是 parent(of:) 的结果。
    private(set) lazy var children: [String: [Int]] = {
        var out: [String: [Int]] = [:]
        for (i, node) in nodes.enumerated() { out[parent(of: node.path), default: []].append(i) }
        return out
    }()

    init?(json: [String: Any]) {
        guard let nodeRows = json["nodes"] as? [[Any]], let latestRaw = json["latest"] as? [String: Any] else { return nil }
        func double(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? 0 }
        generated = double(json["generated"])
        home = json["home"] as? String ?? NSHomeDirectory()
        roots = json["roots"] as? [String] ?? []
        var l = ReportLatest()
        l.ts = double(latestRaw["ts"]); l.total = double(latestRaw["total"]); l.free = double(latestRaw["free"])
        l.seconds = double(latestRaw["seconds"]); l.fullTs = double(latestRaw["full_ts"])
        l.kind = latestRaw["kind"] as? String ?? "full"
        l.denied = latestRaw["denied"] as? [String] ?? []
        l.timeMachineSnapshots = (latestRaw["tm"] as? NSNumber)?.intValue
        if let volumes = latestRaw["volumes"] as? [String: Any] { l.volumes = volumes.mapValues { double($0) } }
        latest = l
        scanCount = (json["scan_count"] as? NSNumber)?.intValue ?? 0
        firstTs = double(json["first_ts"])
        periodKeys = json["period_keys"] as? [String] ?? []
        var parsedPeriods: [String: ReportPeriod] = [:]
        for (key, value) in json["periods"] as? [String: Any] ?? [:] {
            guard let p = value as? [String: Any] else { continue }
            parsedPeriods[key] = ReportPeriod(key: key, label: p["label"] as? String ?? key, baseTs: double(p["base_ts"]), span: double(p["span"]))
        }
        periods = parsedPeriods
        var parsedCulprits: [String: [ReportCulprit]] = [:]
        for (key, value) in json["culprits"] as? [String: Any] ?? [:] {
            guard let rows = value as? [[Any]] else { continue }
            parsedCulprits[key] = rows.compactMap { row in
                guard row.count >= 3, let path = row[0] as? String else { return nil }
                return ReportCulprit(path: path, kb: double(row[1]), delta: double(row[2]))
            }
        }
        culprits = parsedCulprits
        nodes = nodeRows.compactMap { row in
            guard row.count >= 3, let path = row[0] as? String else { return nil }
            let deltas: [Double?] = row.dropFirst(3).map { ($0 as? NSNumber)?.doubleValue }
            return ReportNode(path: path, kb: double(row[1]), isFile: double(row[2]) != 0, deltas: deltas)
        }
        modified = (json["modified"] as? [String: Any] ?? [:]).mapValues { double($0) }
        homeFolders = json["home_folders"] as? [String] ?? []
        snapshotTimes = (json["snap_ts"] as? [Any] ?? []).map { double($0) }
        history = (json["history"] as? [String: Any] ?? [:]).compactMapValues { ($0 as? [Any])?.map { ($0 as? NSNumber)?.doubleValue } }
        disk = (json["disk"] as? [[Any]] ?? []).compactMap { $0.count >= 3 ? (double($0[0]), double($0[1]), double($0[2])) : nil }
        hints = (json["hints"] as? [[Any]] ?? []).compactMap { row in
            guard row.count >= 5, let path = row[0] as? String else { return nil }
            let owner = row.count > 5 ? row[5] as? [String: Any] ?? [:] : [:]
            return ReportHint(path: path, kb: double(row[1]), title: row[2] as? String ?? "", advice: row[3] as? String ?? "", category: row[4] as? String ?? "其他",
                              appName: owner["name"] as? String ?? "", appPath: owner["path"] as? String ?? "",
                              bundleID: owner["bundle_id"] as? String ?? "", isFile: row.count > 6 ? row[6] as? Bool ?? false : false)
        }
        protectedOwn = json["protected_own"] as? [String] ?? []
        installed = json["installed"] as? Bool ?? false
        ai = json["ai"] as? [String: Any] ?? [:]
        openDeleted = json["open_deleted"] as? [String: Any]
        hintRules = (json["hint_rules"] as? NSNumber)?.intValue ?? 0
        volumeName = json["volume_name"] as? String ?? "Macintosh HD"
        limited = json["limited"] as? Bool ?? false
        config = json["config"] as? [String: Any] ?? [:]
    }

    func node(_ path: String) -> ReportNode? { index[path].map { nodes[$0] } }

    func childNodes(of path: String) -> [ReportNode] { (children[path] ?? []).map { nodes[$0] } }

    /// 概览只需要最大的一项，不为它建立整棵树的 children 映射。
    private(set) lazy var largestHomeChild: ReportNode? = {
        var largest: ReportNode?
        let prefix = home.hasSuffix("/") ? home : home + "/"
        for node in nodes where node.path.hasPrefix(prefix) {
            if let largest, node.kb <= largest.kb { continue }
            if parent(of: node.path) == home { largest = node }
        }
        return largest
    }()

    func delta(_ node: ReportNode, period: String) -> Double? {
        guard let i = periodKeys.firstIndex(of: period), i < node.deltas.count else { return nil }
        return node.deltas[i]
    }

    /// 汇总当前占用；父目录已包含子项时只计父目录，路径重复时只计一次。
    static func totalBytes(_ items: [(path: String, kb: Double)]) -> Double {
        var sizes: [String: Double] = [:]
        for item in items { sizes[item.path] = item.kb }
        return totalBytes(sizes)
    }

    static func totalBytes(_ sizes: [String: Double]) -> Double {
        var total = 0.0
        for (path, kb) in sizes {
            var parent = (path as NSString).deletingLastPathComponent
            var nested = false
            while parent != path {
                if sizes[parent] != nil { nested = true; break }
                if parent == "/" || parent.isEmpty { break }
                parent = (parent as NSString).deletingLastPathComponent
            }
            if !nested { total += kb * 1024 }
        }
        return total
    }

    private(set) lazy var hintsTotalBytes: Double = ReportData.totalBytes(hints.map { ($0.path, $0.kb) })

    /// 某个路径在各次扫描中的大小：[(时间, 字节)]。
    func sizeHistory(_ path: String, from start: Double = -.infinity) -> [(t: Double, value: Double)] {
        guard let values = history[path] else { return [] }
        var out: [(t: Double, value: Double)] = []
        for (t, value) in zip(snapshotTimes, values) {
            if let value = value, value.isFinite, t >= start { out.append((t, value * 1024)) }
        }
        return out
    }
}

final class ReportStore {
    private(set) var data: ReportData?
    private(set) var loading = false
    private(set) var error: String?
    let changed = Observers<Void>()
    private var loadedStamp: Date?
    private var refreshRequested = false
    /// 后端正在重新生成界面数据（期间不应开始清理：数据库正被读取）。
    private(set) var generating = false
    private let queue = DispatchQueue(label: "local.macpulse.report", qos: .userInitiated)

    private func stamp() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: reportDataURL.path))?[.modificationDate] as? Date
    }

    /// 后台任务最近一次更新扫描记录的时间。后台任务不重写界面数据（约 1 MB），只留下这个时间戳。
    private func recordsUpdated() -> Double? {
        guard let bytes = try? Data(contentsOf: cacheDir.appendingPathComponent("scan-stamp.json")),
              let json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return nil }
        return (json["updated"] as? NSNumber)?.doubleValue
    }

    /// 界面数据是否比扫描记录旧（需要向后端要一份新的）。
    private func isStale(_ data: ReportData) -> Bool {
        guard let updated = recordsUpdated() else { return false }
        return updated > data.generated + 1
    }

    func reloadIfChanged() {
        if let data = data, isStale(data) {
            load(force: true)
            return
        }
        guard let current = stamp(), current != loadedStamp else { return }
        load()
    }

    /// 读取数据文件；文件不存在或要求刷新时先让后端从已有历史重新生成（不需要重新遍历磁盘）。
    func load(force: Bool = false) {
        // 文件监视、窗口初始化和扫描完成可能同时请求同一份报告；只保留一次强制刷新。
        guard !loading else { refreshRequested = refreshRequested || force; return }
        if force || stamp() == nil {
            guard !generating else { return }
            generating = true
            loading = true
            Backend.shared.call(["app", "report-data"]) { [weak self] result in
                guard let self = self else { return }
                self.generating = false
                if result["ok"] as? Bool == true { self.read() }
                else {
                    self.loading = false
                    self.error = result["error"] as? String ?? "无法读取扫描数据"
                    self.changed.notify(())
                    self.finishPendingLoad()
                }
            }
            return
        }
        read()
    }

    private func read() {
        let current = stamp()
        loading = true
        queue.async { [weak self] in
            guard self != nil else { return }
            let parsed: ReportData? = autoreleasepool {
                guard let bytes = try? Data(contentsOf: reportDataURL, options: .mappedIfSafe),
                      let json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return nil }
                guard let data = ReportData(json: json) else { return nil }
                // 懒属性由读取队列初始化后再发布，首屏角标和概览不在主线程建索引。
                _ = data.index
                _ = data.largestHomeChild
                _ = data.hintsTotalBytes
                return data
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.loading = false
                if let parsed = parsed {
                    self.data = parsed
                    self.loadedStamp = current
                    self.error = nil
                } else if self.data == nil {
                    self.error = "扫描数据无法读取"
                }
                self.changed.notify(())
                // 先显示手头的数据；它比扫描记录旧时，再在后台生成一份新的
                if self.refreshRequested { self.finishPendingLoad() }
                else if let parsed = parsed {
                    if self.isStale(parsed) { self.load(force: true) }
                    else { self.reloadIfChanged() }
                }
            }
        }
    }

    private func finishPendingLoad() {
        guard refreshRequested else { return }
        refreshRequested = false
        load(force: true)
    }
}
