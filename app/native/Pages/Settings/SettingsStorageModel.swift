// 「存储与缓存」的数据：把后端 `app storage-get` 的结果整理成分组、合计与各条目的显示内容。
// 只依赖 Foundation（以及 Core/Environment.swift 的 formatBytes / displayPath），可以单独测试。

import Foundation

/// 界面文字集中在这里；清理确认框的文字在 SettingsStorageRules.swift。
enum StorageSettingsText {
    // 统计
    static let counting = "正在统计 MacPulse 的文件…"
    static let recounting = "正在重新统计…"
    static let loadFailed = "无法读取存储信息"
    static let retryLater = "请稍后重试"
    static let retry = "重试"

    // 占用概览
    static let overview = "MacPulse 占用"
    static let refresh = "刷新"
    static let atLeast = "至少 "
    static let distribution = "存储占用分布"
    static let noteHasFiles = "点按分类查看详情。占用为估算值。"
    static let noteEmpty = "暂无本地文件。使用后会在这里显示占用。"
    static func expand(_ label: String) -> String { "展开" + label }

    // 清理的进度与结果
    static let waiting = "等待确认并执行清理…"
    static let cancelled = "已取消清理。"
    static let cleaned = "已完成清理。"
    static let failedFallback = "请重试"
    static func failed(_ reason: String) -> String { "清理未完成：\(reason)。已重新统计当前文件。" }

    // 扫描与增长历史
    static let scanHistory = "扫描与增长历史"
    static let scanHistoryTip = "目录增长排行和空间变化使用扫描快照。达到上限时自动清理较早扫描，保留最新扫描与增量索引。最低保留数据可能超过上限，可查询的增长时段随保留记录调整。"
    static let scanLimitDetail = "自动清理较早扫描，正在扫描时于完成后应用"
    static let scanRecords = "扫描记录"
    static let scanRecordsDetail = "查看扫描时间、方式、耗时和覆盖情况"
    static let scanHistoryButton = "查看扫描历史"
    static func scanUsage(bytes: Double) -> String { "当前占用 \(formatBytes(bytes)) · 包含数据库及写入日志" }

    // 性能日志
    static let performance = "性能日志"
    static let performanceTip = "应用与整机性能趋势、异常事件及 MacPulse 自身占用最多保留 7 天；达到容量上限会提前删除较旧记录。睡眠与退出期间保留空白。"
    static let retention = "保留时间"
    static let retentionDetail = "到期自动清理，最多保留 7 天"
    static func retentionOption(_ days: Double) -> String { "\(formatSettingNumber(days)) 天" }
    static func retentionCustomOption(_ days: Double) -> String { "\(formatSettingNumber(days)) 天（当前）" }
    static let limit = "历史存储上限"
    static let limitDetail = "超过上限可提前清理较旧记录"
    static let gigabytes = "GB"
    /// 性能历史数据库的实际占用（原生内核提供；旧界面没有这一行）。
    static func performanceUsage(bytes: Double, earliest: String?) -> String {
        "当前占用 \(formatBytes(bytes))" + (earliest.map { " · 最早记录 \($0)" } ?? "")
    }

    // 批量清理
    static let maintenance = "批量清理"
    static let maintenanceFoot = "保留 0 天会清除全部历史，无法撤销；也可填写需要保留的最近天数。执行前会再次确认。"
    static let clearCaches = "清空所有缓存"
    static let clearCachesDetail = "清理 MacPulse 的界面缓存、运行日志、编译缓存及临时残留，保留扫描、AI 和性能历史。"
    static let clearCachesButton = "清空所有缓存…"
    static let clearHistory = "清除所有历史数据"
    static let clearHistoryDetail = "包括扫描与空间趋势、应用与整机性能、异常事件、MacPulse 资源历史、AI 分析及调用记录。设置和清理规则保留。"
    static let keepRecent = "保留最近"
    static let keepDaysUnit = "天"
    static let keepDaysLabel = "清除历史时保留最近天数"
    static let clearHistoryButton = "清除历史数据…"
    static let keepDaysInvalid = "请输入 0 到 365 的整数天数。"

    // 分组与条目
    static let noFiles = "暂无文件"
    static let reveal = "在 Finder 中显示"
    static func revealLabel(_ name: String) -> String { "在 Finder 中显示“\(name)”" }
    static let openSettings = "前往设置"
    static let locations = "存储位置"
    static let startupDisk = "启动磁盘"
    static let unreadable = "部分信息无法读取，请稍后刷新。"
    static func scans(_ count: Int) -> String { "已保存 \(count) 次扫描" }
    static func records(_ count: Int) -> String { "\(count) 条" }
    static func actionButton(_ action: String) -> String { action + "…" }
    static let expanded = "已展开", collapsed = "已收起"

    /// 条目的显示名称（后端给的名称偏技术化，旧界面换成了这些）。
    static let itemLabels: [String: String] = [
        "database": "扫描历史", "runtime": "运行配置", "agents": "自动扫描任务",
        "application": "MacPulse 与监控组件", "source": "应用支持文件", "other": "其他文件",
    ]
}

/// MacPulse 自己的一类文件（报告缓存、运行日志、扫描历史……）。字段含义见 macpulse_storage.py 的 inventory()。
struct SettingsStorageItem {
    let id: String
    let label: String
    let group: String
    let detail: String
    /// 清理按钮的名称；nil 表示这一项不提供清理。
    let action: String?
    /// “前往设置”要打开的分栏。
    let tab: String?
    let bytes: Double
    /// 计入合计的字节数：同一个文件被多个条目包含时只算一次。
    let accountedBytes: Double
    /// 记录数（扫描次数、AI 分析条数）；没有这个概念的条目为 nil。
    let records: Int?
    let partial: Bool
    let present: Bool
    /// 后端认为现在可以清理（有内容、数据库可读等）。
    let canClear: Bool
    let databaseError: Bool
    let readErrors: Bool
    let existingPaths: [String]
    let locations: [SettingsStorageFile]

    init?(_ json: [String: Any]) {
        guard let id = json["id"] as? String, let group = json["group"] as? String else { return nil }
        func number(_ key: String) -> Double? {
            guard let value = json[key] as? NSNumber, value.doubleValue.isFinite else { return nil }
            return value.doubleValue
        }
        func text(_ key: String) -> String? {
            guard let value = json[key] as? String, !value.isEmpty else { return nil }
            return value
        }
        self.id = id
        self.group = group
        label = text("label") ?? id
        detail = text("detail") ?? ""
        action = text("action")
        tab = text("tab")
        bytes = number("bytes") ?? 0
        accountedBytes = number("accounted_bytes") ?? bytes
        records = number("records").map { Int(max(0, min(1e12, $0))) }
        partial = json["partial"] as? Bool == true
        present = json["present"] as? Bool == true
        canClear = json["can_clear"] as? Bool == true
        databaseError = text("db_error") != nil
        readErrors = !((json["errors"] as? [Any]) ?? []).isEmpty
        existingPaths = json["existing_paths"] as? [String] ?? []
        locations = (json["locations"] as? [[String: Any]] ?? []).compactMap(SettingsStorageFile.init)
    }

    var displayLabel: String { StorageSettingsText.itemLabels[id] ?? label }

    /// 右侧的大小；AI 分析记录与扫描历史共用一个数据库，所以只显示条数。
    var sizeText: String {
        id == "ai-cache" ? StorageSettingsText.records(records ?? 0) : (partial ? StorageSettingsText.atLeast : "") + formatBytes(bytes)
    }

    /// 清理按钮是否可用：后端认为可以清理，并且原生端能执行这一类清理。
    var clearable: Bool { canClear && SettingsStorageRules.unavailableReason(for: id) == nil }

    /// 是否列出：没有文件、没有记录、也不能清理的条目不显示。
    var listed: Bool { present || bytes != 0 || (records ?? 0) != 0 || clearable || databaseError }

    /// 展开后在说明下面补充的几行。
    var notes: [String] {
        var lines: [String] = []
        if id == "database" { lines.append(StorageSettingsText.scans(records ?? 0)) }
        if databaseError || readErrors { lines.append(StorageSettingsText.unreadable) }
        if action != nil, let reason = SettingsStorageRules.unavailableReason(for: id) { lines.append(reason) }
        return lines
    }
}

/// 与类别占用在同一次后端遍历中取得；供性能监控和设置共用。
struct SettingsStorageFile {
    let path: String
    let bytes: Double
    let partial: Bool
    let isFile: Bool

    init?(_ json: [String: Any]) {
        guard let path = json["path"] as? String, !path.isEmpty,
              let bytes = json["bytes"] as? NSNumber, bytes.doubleValue.isFinite else { return nil }
        self.path = path
        self.bytes = max(0, bytes.doubleValue)
        partial = json["partial"] as? Bool == true
        isFile = json["is_file"] as? Bool == true
    }
}

/// 文件位置的简短写法：名称 + 上两级目录，完整路径放在悬停说明里。
struct SettingsStorageLocation {
    let path: String
    let name: String
    let parent: String
    /// 完整路径（主目录写成 ~）。
    let display: String

    init(_ path: String) {
        self.path = path
        display = displayPath(path)
        var parts = display.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        name = parts.popLast() ?? StorageSettingsText.startupDisk
        parent = parts.suffix(2).joined(separator: " › ")
    }
}

struct SettingsStorageGroup {
    let id: String
    let label: String
    /// SF Symbols 图标名。
    let symbol: String
    let detail: String
    let foot: String
    /// 属于本组的全部条目（合计按它们计算）。
    var items: [SettingsStorageItem] = []
    var bytes: Double = 0

    /// 展开后列出的条目。
    var listed: [SettingsStorageItem] { items.filter(\.listed) }

    static let definitions: [SettingsStorageGroup] = [
        SettingsStorageGroup(id: "cache", label: "缓存与日志", symbol: "trash", detail: "使用过程中生成的文件",
                             foot: "缓存会随使用重新生成；正在使用的临时文件会保留。"),
        SettingsStorageGroup(id: "data", label: "历史与设置", symbol: "clock", detail: "扫描记录和个人偏好",
                             foot: ""),
        SettingsStorageGroup(id: "program", label: "应用文件", symbol: "folder", detail: "维持 MacPulse 运行所需",
                             foot: "这些文件用于运行 MacPulse，不提供清理操作。"),
    ]
}

struct SettingsStorageInventory {
    let groups: [SettingsStorageGroup]
    let total: Double
    /// 统计没有走完（文件太多或超时）：合计前加“至少”。
    let partial: Bool

    /// `result` 是 `app storage-get` 的回复。不属于三个分组的条目、旧版遗留条目（legacy*）不计入也不显示。
    init(result: [String: Any]) {
        let items = (result["items"] as? [[String: Any]] ?? []).compactMap(SettingsStorageItem.init)
        groups = SettingsStorageGroup.definitions.map { definition in
            var group = definition
            group.items = items.filter { $0.group == group.id && !$0.id.hasPrefix("legacy") }
            group.bytes = group.items.reduce(0) { $0 + max(0, $1.accountedBytes) }
            return group
        }
        total = groups.reduce(0) { $0 + $1.bytes }
        partial = result["partial"] as? Bool == true
    }

    var totalText: String { (partial ? StorageSettingsText.atLeast : "") + formatBytes(total) }

    /// 占用分布条里各段的位置：宽度按占用分配，每段至少 `minimum`，段与段之间留 `gap`。
    static func barLayout(_ values: [Double], width: Double, gap: Double = 2, minimum: Double = 2) -> [(x: Double, width: Double)] {
        let count = values.count
        guard count > 0, width > 0 else { return [] }
        let available = max(0, width - gap * Double(count - 1))
        var widths = [Double](repeating: minimum, count: count)
        var pinned = Set<Int>()         // 按比例不足最小宽度、固定为最小宽度的段
        while pinned.count < count {
            let free = available - minimum * Double(pinned.count)
            let sum = values.indices.filter { !pinned.contains($0) }.reduce(0.0) { $0 + max(0, values[$1]) }
            var changed = false
            for index in values.indices where !pinned.contains(index) {
                let share = sum > 0 ? free * max(0, values[index]) / sum : 0
                if share < minimum { pinned.insert(index); changed = true } else { widths[index] = share }
            }
            if !changed { break }
        }
        var x = 0.0
        return widths.map { segment in
            defer { x += segment + gap }
            return (x: x, width: segment)
        }
    }
}
