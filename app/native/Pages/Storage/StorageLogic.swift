// 增长排行与大文件的取数、排序，以及几个页面共用的计算（文字格式、热力条、矩形树图）和偏好读写。
// 都不涉及界面，算法与旧网页界面保持一致，可以单独测试。

import Foundation

enum SpaceText {
    /// 数字的最短写法：50 → "50"，12.5 → "12.5"。
    static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }

    /// 路径的最后一段；取不到时返回路径本身。
    static func baseName(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        let name = String(path[path.index(after: slash)...])
        return name.isEmpty ? path : name
    }

    /// 阈值的写法：不小于 1000 MB 时换成 GB。
    static func threshold(megabytes: Double) -> String {
        megabytes >= 1000 ? number(megabytes / 1000) + " GB" : number(megabytes) + " MB"
    }

    /// 整数加千位分隔符：1234567 → "1,234,567"。
    static func grouped(_ value: Double) -> String {
        let digits = String(format: "%.0f", abs(value))
        var out = ""
        for (index, digit) in digits.enumerated() {
            if index > 0 && (digits.count - index) % 3 == 0 { out.append(",") }
            out.append(digit)
        }
        return (value < 0 ? "-" : "") + out
    }

    /// 保留 0 或 1 位小数，结果与旧界面（JS 的 toFixed）一致：恰好落在两个结果正中间时取较大的一个，
    /// 而 printf 会取偶数（例如 62.5 → 63 而不是 62，0.25 → 0.3 而不是 0.2）。
    static func fixed(_ value: Double, digits: Int) -> String {
        // 恰好在正中间 ⇔ 乘以 2（一位小数时乘以 4）后是奇数；乘 2 的幂不会引入误差
        let scaled = value * (digits == 0 ? 2 : 4)
        let tie = value > 0 && scaled == scaled.rounded() && scaled.truncatingRemainder(dividingBy: 2) == 1
        return String(format: "%.\(digits)f", tie ? value.nextUp : value)
    }

    /// 增长率的文字：+12.3% / +45% / +1,234%；之前不存在的写“新出现”。
    static func rate(_ rate: Double) -> String {
        if rate == .infinity { return "新出现" }
        let percent = abs(rate) * 100
        let text = percent >= 100 ? grouped(percent.rounded()) : percent >= 10 ? fixed(percent, digits: 0) : fixed(percent, digits: 1)
        return (rate < 0 ? "−" : "+") + text + "%"
    }

    /// 占比，保留一位小数；总量为 0 或数值未知时为空。
    static func share(_ part: Double?, of total: Double) -> String {
        guard let part = part, total > 0 else { return "" }
        return fixed(part / total * 100, digits: 1) + "%"
    }
}

/// 修改时间的写法：今天只写时刻，今年写月日，更早的写年月日。
/// 列表里逐行调用，所以格式器只建一次；由页面持有，随页面一起释放（不做成全局的）。
final class SpaceDates {
    private let clock = DateFormatter(), day = DateFormatter(), year = DateFormatter()

    init() {
        clock.dateFormat = "今天 HH:mm"
        day.dateFormat = "M月d日 HH:mm"
        year.dateFormat = "yyyy年M月d日"
    }

    func text(_ time: Double, now: Date = Date()) -> String {
        let date = Date(timeIntervalSince1970: time)
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return clock.string(from: date) }
        return (calendar.component(.year, from: date) == calendar.component(.year, from: now) ? day : year).string(from: date)
    }
}

enum SpaceSort {
    static func compare(_ a: Double, _ b: Double) -> ComparisonResult {
        a == b ? .orderedSame : a > b ? .orderedDescending : .orderedAscending
    }

    private static let chinese = Locale(identifier: "zh_CN")

    /// 文字的先后：中文按拼音（对应旧界面的 localeCompare('zh-CN')）。
    static func compare(_ a: String, _ b: String) -> ComparisonResult {
        a.compare(b, options: [], range: nil, locale: chinese)
    }

    /// 稳定排序：先比较 `key`，相同再比较 `tie`；降序时两者一起反向（与旧界面的 sortRows 一致）。
    static func sorted<T>(_ list: [T], ascending: Bool, by key: (T, T) -> ComparisonResult,
                          tie: ((T, T) -> ComparisonResult)? = nil) -> [T] {
        list.enumerated().sorted { a, b in
            var order = key(a.element, b.element)
            if order == .orderedSame, let tie = tie { order = tie(a.element, b.element) }
            if order == .orderedSame { return a.offset < b.offset }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }.map(\.element)
    }
}

// MARK: - 增长排行

struct GrowthItem {
    let path: String
    /// 现在的大小（KB）；已删除的为 0。
    let kb: Double
    /// 所选时段内的大小变化（KB）：正数是增加，负数是减少。
    let delta: Double
    /// 变化率；对比时不存在（或几乎为 0）的是无穷大，显示为“新出现”；已删除的是 −100%。
    let rate: Double
    let isFile: Bool
}

enum GrowthRanking {
    static let types = ["all", "dir", "file"]
    /// 排序方式（点表头）：abs 变化量（从大到小时增长最多在前，反过来减少最多在前），pct 变化率，size 现在大小，name 名称。
    static let sorts = ["abs", "pct", "size", "name"]
    /// “显示”的档位；0 表示全部。
    static let tops = [10, 20, 50, 100, 0]

    /// 变化率 = 变化量 / 对比时的大小；对比时不足 1 MB 的记为“新出现”。减少的为负数，已删除的是 −100%。
    static func rate(kb: Double, delta: Double) -> Double {
        let base = kb - delta
        return base * 1024 < 1e6 ? .infinity : delta / base
    }

    /// “变化”过滤的选项（MB，按变化量的绝对值）：0 表示只按设置里的阈值，其余是比阈值更高的档位。
    static func minimumOptions(thresholdMB: Double) -> [(value: Double, title: String)] {
        let all: [(value: Double, title: String)] = [
            (0, "全部（≥ \(SpaceText.number(thresholdMB)) MB）"), (100, "≥ 100 MB"), (200, "≥ 200 MB"), (500, "≥ 500 MB"),
            (1000, "≥ 1 GB"), (5000, "≥ 5 GB"),
        ]
        return all.filter { $0.value == 0 || $0.value > thresholdMB }
    }

    /// 符合条件的项目，已排序。增加和减少都算：变化量的绝对值不小于阈值即列出。
    ///   · 文件：所有变化超过阈值的单个文件（可能位于某个变化的目录之内）；
    ///   · 全部 / 文件夹：后台自动下钻得到的变化来源（`culprits`，增加和减少都有），彼此不重叠。
    /// `minimumMB` 是页面上额外选择的过滤值，`thresholdMB` 是设置里的阈值。
    static func items(type: String, minimumMB: Double, thresholdMB: Double, sort: String, ascending: Bool,
                      culprits: [ReportCulprit]?, nodes: [ReportNode], delta: (ReportNode) -> Double?,
                      isFile: (String) -> Bool) -> [GrowthItem] {
        selection(type: type, minimumMB: minimumMB, thresholdMB: thresholdMB, sort: sort, ascending: ascending,
                  culprits: culprits, nodes: nodes, delta: delta, isFile: isFile, limit: 0).items
    }

    private static func visit(type: String, minimumMB: Double, thresholdMB: Double,
                              culprits: [ReportCulprit]?, nodes: [ReportNode], delta: (ReportNode) -> Double?,
                              isFile: (String) -> Bool, include: (GrowthItem) -> Void) {
        func emit(_ path: String, _ kb: Double, _ change: Double, _ file: Bool) {
            if minimumMB > 0, abs(change) * 1024 < minimumMB * 1e6 { return }
            include(GrowthItem(path: path, kb: kb, delta: change, rate: rate(kb: kb, delta: change), isFile: file))
        }
        if type == "file" {
            let minimumKB = thresholdMB * 1e6 / 1024
            for node in nodes where node.isFile {
                if let change = delta(node), abs(change) >= minimumKB { emit(node.path, node.kb, change, true) }
            }
        } else {
            for culprit in culprits ?? [] {
                let file = isFile(culprit.path)
                if type == "dir" && file { continue }
                emit(culprit.path, culprit.kb, culprit.delta, file)
            }
        }
    }

    static func selection(type: String, minimumMB: Double, thresholdMB: Double, sort: String, ascending: Bool,
                          culprits: [ReportCulprit]?, nodes: [ReportNode], delta: (ReportNode) -> Double?,
                          isFile: (String) -> Bool, limit: Int) -> (items: [GrowthItem], count: Int) {
        let key: (GrowthItem, GrowthItem) -> ComparisonResult
        switch sort {
        case "name": key = { SpaceSort.compare(sortName($0.path), sortName($1.path)) }
        case "pct": key = { SpaceSort.compare($0.rate, $1.rate) }
        case "size": key = { SpaceSort.compare($0.kb, $1.kb) }
        default: key = { SpaceSort.compare($0.delta, $1.delta) }
        }
        var ranked = RankedSelection<GrowthItem>(limit: limit) { a, b in
            var order = key(a, b)
            if order == .orderedSame { order = SpaceSort.compare(a.delta, b.delta) }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
        visit(type: type, minimumMB: minimumMB, thresholdMB: thresholdMB, culprits: culprits,
              nodes: nodes, delta: delta, isFile: isFile) { ranked.include($0) }
        return (ranked.items, ranked.totalCount)
    }

    /// 按名称排序时使用的名字：显示路径的最后一段，不分大小写。
    static func sortName(_ path: String) -> String { SpaceText.baseName(displayPath(path)).lowercased() }

    /// 侧栏“增长排行”旁的角标：按页面当前的类型与门槛，增长（不含减少）的项目现在占用的合计（嵌套的只计最外层）。
    /// 没有可比较的时段、或没有符合条件的项目时返回 nil。
    static func badgeBytes(data: ReportData, periods: PeriodSelection, config: [String: Any], defaults: UserDefaults = .standard) -> Double? {
        guard periods.period(in: data) != nil else { return nil }
        let savedType = SpacePreferences.string("MacPulseGrowthType", legacy: "mp-gtype", fallback: "all", defaults: defaults)
        let type = types.contains(savedType) ? savedType : "all"
        let threshold = SpacePreferences.number("min_growth_mb", live: config, snapshot: data.config, fallback: 50)
        let saved = max(0, Double(SpacePreferences.string("MacPulseGrowthMinimum", legacy: "mp-gmin", fallback: "0", defaults: defaults)) ?? 0)
        let minimum = minimumOptions(thresholdMB: threshold).contains { $0.value == saved } ? saved : 0
        var sizes: [String: Double] = [:]
        visit(type: type, minimumMB: minimum, thresholdMB: threshold, culprits: periods.culprits(in: data),
              nodes: data.nodes, delta: { periods.delta($0, in: data) }, isFile: { data.node($0)?.isFile ?? false }) {
            if $0.delta > 0 { sizes[$0.path] = $0.kb }
        }
        return sizes.isEmpty ? nil : ReportData.totalBytes(sizes)
    }
}

// MARK: - 大文件

enum LargeFiles {
    static let sorts = ["name", "type", "size", "modified", "delta", "ai"]
    /// “显示”的档位；0 表示全部。
    static let tops = [20, 40, 100, 200, 0]

    private static let kinds: [String: String] = [
        "dmg": "磁盘映像", "iso": "磁盘映像", "pkg": "安装包", "zip": "压缩包", "gz": "压缩包", "xz": "压缩包",
        "mp4": "视频", "mov": "视频", "mkv": "视频", "gguf": "模型文件", "safetensors": "模型文件",
        "vmdk": "虚拟机磁盘", "qcow2": "虚拟机磁盘",
    ]

    /// 按扩展名给出的类型说明。
    static func kind(of path: String) -> String {
        let name = SpaceText.baseName(path)
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "文件" }
        let ext = name[name.index(after: dot)...].lowercased()
        if ext.isEmpty { return "文件" }
        return kinds[ext] ?? ext.uppercased() + " 文件"
    }

    /// 扫描范围内不小于 `minimumBytes` 的单个文件，已排序。
    static func files(nodes: [ReportNode], minimumBytes: Double, sort: String, ascending: Bool,
                      modified: [String: Double] = [:], advice: (ReportNode) -> String? = { _ in nil },
                      delta: (ReportNode) -> Double? = { _ in nil }) -> [ReportNode] {
        let files = nodes.filter { $0.isFile && $0.bytes >= minimumBytes }
        if ["delta", "modified", "ai"].contains(sort) {
            let ranks: [String: Double] = ["safe": 0, "caution": 1, "keep": 2]
            func value(_ node: ReportNode) -> Double? {
                switch sort {
                case "modified": return modified[node.path].flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
                case "ai": return advice(node).flatMap { ranks[$0] }
                default: return delta(node).flatMap { $0.isFinite ? $0 : nil }
                }
            }
            return files.sorted { a, b in
                let left = value(a), right = value(b)
                if let left = left, let right = right, left != right { return ascending ? left < right : left > right }
                if (left == nil) != (right == nil) { return left != nil }
                return a.kb == b.kb ? a.path < b.path : a.kb > b.kb
            }
        }
        let key: (ReportNode, ReportNode) -> ComparisonResult
        switch sort {
        case "name": key = { SpaceSort.compare(SpaceText.baseName($0.path).lowercased(), SpaceText.baseName($1.path).lowercased()) }
        case "type": key = { SpaceSort.compare(kind(of: $0.path), kind(of: $1.path)) }
        default: key = { SpaceSort.compare($0.kb, $1.kb) }
        }
        return SpaceSort.sorted(files, ascending: ascending, by: key, tie: { SpaceSort.compare($0.kb, $1.kb) })
    }
}

// MARK: - 热力条

enum HeatScale {
    /// 一组变化量里绝对值最大的一个（忽略未知和无穷大）。
    static func maxAbs(_ values: [Double?]) -> Double {
        values.reduce(0) { best, value in
            guard let value = value, value.isFinite else { return best }
            return max(best, abs(value))
        }
    }

    /// 热力条的长度（0–1）= |变化| ÷ 本页最大变化；不需要画条时返回 nil。
    /// “新出现”画满格；变化不足 1 MB 的不画（按比率比较时不受此限）。
    static func fraction(_ value: Double?, max: Double, isNew: Bool = false) -> Double? {
        guard let value = value, max > 0 else { return nil }
        if !isNew && abs(value) < 1e6 && max > 1e3 { return nil }
        return isNew ? 1 : min(1, abs(value) / max)
    }
}

// MARK: - 矩形树图

enum Treemap {
    /// 按大小递归二分矩形，面积始终与数值成正比。
    /// 返回值按数值从大到小排列，`index` 是原数组里的位置；数值不为正的项不参与。
    static func layout(_ values: [Double], width: Double, height: Double) -> [(index: Int, rect: CGRect)] {
        let positive = values.enumerated().filter { $0.element.isFinite && $0.element > 0 }
            .sorted { a, b in a.element == b.element ? a.offset < b.offset : a.element > b.element }
        var result: [(index: Int, rect: CGRect)] = []
        func split(_ list: ArraySlice<(offset: Int, element: Double)>, _ x: Double, _ y: Double, _ w: Double, _ h: Double) {
            guard let first = list.first else { return }
            if list.count == 1 {
                result.append((first.offset, CGRect(x: x, y: y, width: w, height: h)))
                return
            }
            let total = list.reduce(0) { $0 + $1.element }
            // 找到最接近一半的切分点
            var sum = 0.0, cut = list.startIndex + 1, best = Double.infinity, portion = 0.0
            for i in (list.startIndex + 1)..<list.endIndex {
                sum += list[i - 1].element
                let distance = abs(total / 2 - sum)
                if distance < best {
                    best = distance
                    cut = i
                    portion = sum / total
                }
            }
            if w >= h {
                split(list[list.startIndex..<cut], x, y, w * portion, h)
                split(list[cut..<list.endIndex], x + w * portion, y, w * (1 - portion), h)
            } else {
                split(list[list.startIndex..<cut], x, y, w, h * portion)
                split(list[cut..<list.endIndex], x, y + h * portion, w, h * (1 - portion))
            }
        }
        split(positive[...], 0, 0, width, height)
        return result
    }
}

// MARK: - 页面偏好

enum SpacePreferences {
    /// 读取一项界面偏好；没有保存过时沿用旧网页界面保存的同一项（MacPulseWebPreferences 里的 mp-…）。
    static func string(_ key: String, legacy: String, fallback: String, defaults: UserDefaults = .standard) -> String {
        if let value = defaults.string(forKey: key) { return value }
        return (defaults.dictionary(forKey: "MacPulseWebPreferences") as? [String: String])?[legacy] ?? fallback
    }

    static func set(_ value: String, for key: String, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: key)
    }

    /// 设置里的数值（实时设置优先，其次是生成扫描数据时的设置快照）。
    static func number(_ key: String, live: [String: Any], snapshot: [String: Any]?, fallback: Double) -> Double {
        for source in [live, snapshot ?? [:]] {
            if let value = source[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite, value.doubleValue > 0 {
                return value.doubleValue
            }
        }
        return fallback
    }
}
