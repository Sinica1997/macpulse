// 缓存清理页的纯逻辑：清理项的分组与合计、“已删除但仍占用”的数据、AI 规则建议的解析与界面文字。
// 不依赖界面，可以单独测试。

import Foundation

/// 一个分类及其中的清理项。
struct CleanupGroup {
    let key: String
    let category: String
    let title: String
    let appPath: String?
    var hints: [ReportHint]
    var applications: [CleanupGroup] = []
}

enum CleanupModel {
    /// 分类的先后，与「设置 → 清理规则」里的分组一致（macpulse.py 的 RULE_CATEGORIES）。
    static let categoryOrder = ["系统与个人", "应用", "系统缓存与日志", "安装包与归档", "开发工具", "包管理器", "Xcode", "容器与虚拟机", "其他"]
    static let fallbackCategory = "其他"

    static func category(of hint: ReportHint) -> String { hint.category.isEmpty ? fallbackCategory : hint.category }

    /// 兼容旧快照中被分到「应用」的开发工具，规则更新后也保持同一应用集中展示。
    static func applicationCategory(_ hint: ReportHint) -> String {
        let identifier = hint.bundleID.lowercased()
        let name = hint.appName.lowercased()
        if identifier == "com.apple.dt.xcode" || name == "xcode" { return "Xcode" }
        if ["com.docker.", "com.parallels.", "com.vmware.", "com.utmapp."].contains(where: identifier.hasPrefix) { return "容器与虚拟机" }
        let identifiers = ["com.microsoft.vscode", "com.visualstudio.code", "com.vscodium", "com.todesktop.230313mzl4w4u92",
                           "com.exafunction.windsurf", "dev.zed.", "com.jetbrains.", "com.sublimetext.", "com.panic.nova"]
        let names = ["code", "visual studio code", "visual studio code - insiders", "vs code", "vs code insiders",
                     "cursor", "vscodium", "windsurf", "zed", "sublime text", "nova"]
        if identifiers.contains(where: identifier.hasPrefix) || names.contains(name) { return "开发工具" }
        return "应用"
    }

    /// 按分类分组，组内保持传入的顺序；没有项目的分类不出现。列表之外的分类排在「其他」之前。
    static func groups(_ hints: [ReportHint]) -> [CleanupGroup] {
        var members: [String: CleanupGroup] = [:]
        for hint in hints {
            let application = !hint.appName.isEmpty
            let category = application ? applicationCategory(hint) : category(of: hint)
            let identity = !hint.bundleID.isEmpty ? hint.bundleID.lowercased() : hint.appPath.isEmpty ? hint.appName : hint.appPath
            let key = application ? "app:" + identity : "category:" + category
            if members[key] == nil {
                members[key] = CleanupGroup(key: key, category: category, title: application ? hint.appName : category,
                                            appPath: application && !hint.appPath.isEmpty ? hint.appPath : nil, hints: [])
            }
            members[key]?.hints.append(hint)
        }
        return members.values.sorted { a, b in
            let first = a.category == fallbackCategory ? categoryOrder.count : categoryOrder.firstIndex(of: a.category) ?? categoryOrder.count - 1
            let second = b.category == fallbackCategory ? categoryOrder.count : categoryOrder.firstIndex(of: b.category) ?? categoryOrder.count - 1
            if first != second { return first < second }
            let firstBytes = remaining(a.hints).bytes
            let secondBytes = remaining(b.hints).bytes
            if firstBytes != secondBytes { return firstBytes > secondBytes }
            return a.key < b.key
        }
    }

    /// 页面先展示分类，应用作为分类内的第二层条目，合计仍按完整路径去重。
    static func categories(_ hints: [ReportHint]) -> [CleanupGroup] {
        var result: [CleanupGroup] = []
        for group in groups(hints) {
            if let index = result.firstIndex(where: { $0.category == group.category }) {
                result[index].hints += group.hints
                if group.key.hasPrefix("app:") { result[index].applications.append(group) }
            } else {
                result.append(CleanupGroup(key: "category:" + group.category, category: group.category,
                                           title: group.category, appPath: nil, hints: group.hints,
                                           applications: group.key.hasPrefix("app:") ? [group] : []))
            }
        }
        return result
    }

    /// 组内排序：按名称或大小；相同时按路径，保证顺序稳定。
    static func sorted(_ hints: [ReportHint], by key: String, ascending: Bool) -> [ReportHint] {
        hints.sorted { a, b in
            if key == "name" {
                let order = a.title.localizedStandardCompare(b.title)
                if order != .orderedSame { return (order == .orderedAscending) == ascending }
            } else if a.kb != b.kb {
                return (a.kb < b.kb) == ascending
            }
            return a.path < b.path
        }
    }

    private static func isInside(_ path: String, _ parent: String) -> Bool {
        parent == "/" ? path != "/" : path.hasPrefix(parent + "/")
    }

    private static func hasAncestor(_ path: String, in sizes: [String: Double]) -> Bool {
        var current = path
        while true {
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty { return false }
            if sizes[parent] != nil { return true }
            current = parent
        }
    }

    /// 仍然存在的项目数与合计占用（字节）。
    /// 口径与扫描数据的合计相同：父目录已包含子项时只计父目录、同一路径只计一次。
    /// `deleted` 是扫描之后已删除的清理项（可以属于别的分类）：它们不再计入；
    /// 如果位于某个仍在的项目里面，还要从那个项目里扣掉，因为扫描时的大小包含了它。
    static func remaining(_ hints: [ReportHint], deleted: [ReportHint] = []) -> (count: Int, bytes: Double) {
        var removed: [String: Double] = [:]
        for hint in deleted { removed[hint.path] = hint.kb }
        var sizes: [String: Double] = [:]
        for hint in hints where removed[hint.path] == nil { sizes[hint.path] = hint.kb }
        // 父目录和子项都删了的，只扣父目录
        let outermost = removed.filter { !hasAncestor($0.key, in: removed) }
        var total = 0.0
        for (path, kb) in sizes where !hasAncestor(path, in: sizes) {
            let gone = outermost.reduce(0.0) { $0 + (isInside($1.key, path) ? $1.value : 0) }
            total += max(0, kb - gone) * 1024
        }
        return (sizes.count, total)
    }

    // MARK: 文字

    /// 100 → "100"，62.5 → "62.5"。
    static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }

    /// 清理项的显示门槛（MB）。列表是按生成数据时的设置筛出来的，所以先看数据里的快照。
    static func minimumMB(_ configs: [String: Any]...) -> Double {
        for config in configs {
            if let value = (config["cleanup_min_mb"] as? NSNumber)?.doubleValue, value > 0 { return value }
        }
        return 10
    }

    /// 卡片标题下的一行：“9 项 · 约 18.5 GB · 不小于 10 MB”。
    static func caption(count: Int, bytes: Double, minimumMB: Double) -> String {
        (["\(count) 项"] + (count > 0 ? ["约 " + formatBytes(bytes)] : []) + ["不小于 \(number(minimumMB)) MB"]).joined(separator: " · ")
    }

    static func emptyText(minimumMB: Double) -> String { "当前扫描未识别到不小于 \(number(minimumMB)) MB 的缓存或日志，可重新扫描或生成个人规则。" }

    /// 区分 AI 生成个人规则与之后的本地匹配，并说明汇总口径。
    static func tip(rules: Int) -> String {
        "从最近一次扫描中检测应用缓存、系统缓存与日志，按应用名称和图标分组。个人规则也会归入对应应用。\n"
            + "可由 AI 结合目录用途、占用与近期增长生成个人规则，预览后勾选保存，供后续扫描使用。\n"
            + "当前启用 \(rules) 条规则，包含内置参考规则与已保存的个人规则，可在「设置 → 清理规则」中管理。具体项目能否删除，请查看「AI 建议」。\n"
            + "各分类的小计各自去重；位于其他分类目录里面的项目会同时计入两个分类，所以小计之和可能大于总计，总计已去重。"
    }
}

// MARK: - 已删除但仍占用

/// 占用着已删除文件的一个程序。
struct OpenDeletedApp {
    let name: String
    /// 系统组件：用户无法自行退出。
    let system: Bool
    let size: Double
    let files: Int
    /// 其中与其他程序共同占用的部分。
    let shared: Double

    /// 怎样释放这部分空间。
    var release: String {
        if system { return "重启或注销后释放" }
        return shared >= size * 0.6 ? "多个程序共用，重启电脑后释放" : "重新打开 \(name)"
    }
}

/// 已删除但仍被程序打开的文件（后端 open_deleted_files() 的结果）。
struct OpenDeleted {
    let ts: Double
    let total: Double
    let count: Int
    let apps: [OpenDeletedApp]

    init?(_ json: [String: Any]?) {
        guard let json = json else { return nil }
        func double(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? 0 }
        ts = double(json["ts"])
        total = double(json["total"])
        count = Int(double(json["count"]))
        apps = (json["apps"] as? [[String: Any]] ?? []).map {
            OpenDeletedApp(name: $0["name"] as? String ?? "?", system: $0["system"] as? Bool ?? false, size: double($0["size"]),
                           files: Int(double($0["files"])), shared: double($0["shared"]))
        }
    }

    /// 不足 1 MB 时视为没有这类文件。
    var isNegligible: Bool { total < 1e6 }
    /// 列表只列出占用不小于 1 MB 的前 12 个程序。
    var listed: [OpenDeletedApp] { Array(apps.filter { $0.size >= 1e6 }.prefix(12)) }
    var caption: String { "\(count) 个文件 · 约 \(formatBytes(total)) · 统计于 \(formatDateTime(ts))" }

    static let tip = "文件已删除，但仍被程序打开，Finder 与扫描均不可见，程序退出后释放；属于概览中的「未统计」。\n"
        + "仅统计当前用户的程序。同一文件可能被多个程序打开，各行之和可能大于总计，总计已去重。"

    /// 两份结果里较新的一份（“重新统计”的结果与扫描数据里的结果）。
    static func newer(_ a: OpenDeleted?, _ b: OpenDeleted?) -> OpenDeleted? {
        guard let a = a else { return b }
        guard let b = b else { return a }
        return b.ts > a.ts ? b : a
    }
}

// MARK: - AI 生成的清理规则

/// AI 建议新增的一条清理规则。
struct RuleSuggestion {
    let name: String
    let path: String
    let category: String
    let appName: String
    let appPath: String
    /// 推荐的清理方式。
    let note: String
    /// 为什么可以清理。
    let reason: String
    /// 这条规则在最近一次扫描里识别出的占用（KB）与文件夹数。
    let kb: Double
    let hits: Int
    let examples: [String]
    /// 后端给出的原始内容；应用时原样交回后端保存。
    let payload: [String: Any]

    init?(_ json: [String: Any]) {
        func text(_ key: String) -> String { (json[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !text("path").isEmpty, !text("name").isEmpty else { return nil }
        name = text("name"); path = text("path"); note = text("note"); reason = text("reason")
        category = text("category").isEmpty ? CleanupModel.fallbackCategory : text("category")
        appName = text("app_name")
        appPath = text("app_path")
        kb = (json["kb"] as? NSNumber)?.doubleValue ?? 0
        hits = (json["hits"] as? NSNumber)?.intValue ?? 0
        examples = json["examples"] as? [String] ?? []
        payload = json
    }

    /// 后端回复里的建议列表。
    static func list(_ result: [String: Any]) -> [RuleSuggestion] {
        (result["suggestions"] as? [[String: Any]] ?? []).compactMap(RuleSuggestion.init)
    }

    var matchText: String { "新增规则 · 识别 \(hits) 个文件夹" }
}

struct RuleSuggestionProgress {
    let total: Int
    let uploaded: Int
    let analyzed: Int
    let batch: Int
    let batches: Int
    let failed: Int

    init(_ data: [String: Any]) {
        total = max(0, (data["total"] as? NSNumber)?.intValue ?? (data["candidates"] as? NSNumber)?.intValue ?? 0)
        uploaded = min(total, max(0, (data["uploaded"] as? NSNumber)?.intValue ?? 0))
        analyzed = min(uploaded, max(0, (data["analyzed"] as? NSNumber)?.intValue ?? 0))
        batches = max(0, (data["batches"] as? NSNumber)?.intValue ?? 0)
        batch = min(batches, max(0, (data["batch"] as? NSNumber)?.intValue ?? 0))
        failed = min(total, max(0, (data["failed"] as? NSNumber)?.intValue ?? 0))
    }

    var text: String { "共 \(total) 个目录 · 已上传 \(uploaded) 个 · 已分析 \(analyzed) 个" }
    var batchText: String { uploaded > 0 ? "已提交完整目录资料，正在统一分析" : "正在压缩目录资料" }
}

/// AI 规则建议对话框里的文字。
enum RuleSuggestText {
    static let title = "AI 生成个人规则"
    static let buttonHelp = "结合最近一次扫描的目录、占用、近期增长与应用归属生成个人规则。同一应用的缓存归到应用图标下，名称只描述占用类型。预览匹配位置和清理方式后勾选保存。"
    static func subtitle(minimumMB: Double) -> String {
        "结合最近一次扫描，分析不小于 \(CleanupModel.number(minimumMB)) MB 的目录及其占用、近期增长，细化已有分类并发现新的可清理位置。"
    }
    static let setupTitle = "尚未配置 AI 模型"
    static let setupDetail = "请在「设置 → AI 模型」中添加兼容 OpenAI 格式的接口。"
    static let loading = "正在压缩并统一分析全部候选目录…"
    static let privacy = "将目录路径、大小、近期增长、已有规则，以及已安装应用的名称和标识发送至已配置的 AI 接口。文件内容保留在本机。"
    static let failed = "分析失败"
    static let emptyTitle = "没有可以新增的规则"
    static func emptyDetail(candidates: Int) -> String {
        candidates > 0 ? "已检查 \(candidates) 个目录，暂未发现适合新增的个人规则。" : "本次扫描中没有达到门槛且可新增规则的目录；可先重新扫描或调整显示门槛。"
    }
    static func summaryTitle(count: Int) -> String { "本次拟新增 \(count) 条清理规则" }
    static func summaryDetail(candidates: Int) -> String {
        "已检查 \(candidates) 个目录"
    }
    static let help = "逐条查看匹配路径、占用和清理方式，勾选要保留的规则后再应用。"
    static func selection(picked: Int, total: Int) -> String {
        picked > 0 ? "将新增 \(picked) 条规则，跳过 \(total - picked) 条。" : "请勾选要保留的规则。"
    }
    static func applyTitle(picked: Int) -> String { "保留并应用 \(picked) 条规则" }
    static let applying = "正在应用…"
    static func applyFailed(_ error: String?) -> String { "应用失败：" + ((error ?? "").isEmpty ? "请重试" : error!) }
    static let footnote = "应用规则不会自动删除文件。之后可在「设置 → 清理规则」中停用、修改或删除。"
    static func applied(added: Int, skipped: Int) -> String { "已新增 \(added) 条清理规则，跳过 \(skipped) 条；存储清理正在更新" }
}
