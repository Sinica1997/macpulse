// 应用卸载页的数据与状态：已安装应用清单、扫描结果、选择与合计、AI 建议的分页进度。
// 只依赖 Foundation。每个方法对应旧网页界面里的一段逻辑（appCleaner / cleanerStates），
// 后端调用与界面更新由 ApplicationsPage 负责，所以这里可以脱离界面单独测试。

import Foundation

/// 与旧界面一致的“真值”判断：缺失、null、false、0 和空字符串视为假。
private func isTruthy(_ value: Any?) -> Bool {
    guard let value = value, !(value is NSNull) else { return false }
    if let number = value as? NSNumber { return number.doubleValue != 0 }      // 布尔值也是 NSNumber
    if let string = value as? String { return !string.isEmpty }
    return true
}

/// 只有明确的布尔值 true 才算数：数据异常时宁可不让选。
private func isStrictlyTrue(_ value: Any?) -> Bool {
    guard let number = value as? NSNumber else { return false }
    return CFGetTypeID(number) == CFBooleanGetTypeID() && number.boolValue
}

private func jsonText(_ value: Any?) -> String { value as? String ?? "" }

/// 非空的文字，否则用默认说明。
private func jsonText(_ value: Any?, or fallback: String) -> String {
    let string = jsonText(value)
    return string.isEmpty ? fallback : string
}

/// 已安装的应用（apps-list 的一项）。
struct InstalledApplication {
    let path: String
    let name: String
    let bundleID: String
    let version: String
    /// 系统应用或受保护的应用：可以查看关联文件，但都不能勾选。
    let isProtected: Bool
    /// 清单附带的大小；后端目前不提供，扫描过的应用改用扫描结果里的大小。
    let bytes: Double?

    init?(_ json: [String: Any]) {
        let path = jsonText(json["path"])
        guard !path.isEmpty else { return nil }
        self.path = path
        name = jsonText(json["name"])
        bundleID = jsonText(json["bundle_id"])
        version = jsonText(json["version"])
        isProtected = isTruthy(json["protected"])
        let size = (json["bytes"] as? NSNumber)?.doubleValue
        bytes = size.flatMap { $0.isFinite ? $0 : nil }
    }

    var isSystem: Bool { path.hasPrefix("/System/") }
    var title: String { name.isEmpty ? path : name }
    var subtitle: String { !version.isEmpty ? "版本 " + version : !bundleID.isEmpty ? bundleID : "应用程序" }
}

/// 扫描结果里的一项：应用本体或一个关联文件 / 目录。
struct AppCleanerItem {
    let id: String
    let path: String
    let name: String
    /// 分类（应用、缓存、偏好设置…）。
    let kind: String
    let bytes: Double
    /// 目录太大没有统计完：大小只是下限。
    let sizePartial: Bool
    let confidence: String
    let evidence: [String]
    let isShared: Bool
    let isProtected: Bool
    let canSelect: Bool
    let defaultSelected: Bool
    /// 是不是目录（取自扫描时记录的文件身份）；路径已经读不到时为 nil。
    let isDirectory: Bool?

    init?(_ json: [String: Any]) {
        let id = jsonText(json["id"]), path = jsonText(json["path"])
        guard !id.isEmpty, !path.isEmpty else { return nil }
        self.id = id
        self.path = path
        name = jsonText(json["name"])
        kind = jsonText(json["kind"], or: "关联文件")
        bytes = (json["bytes"] as? NSNumber)?.doubleValue ?? 0
        sizePartial = isTruthy(json["size_partial"])
        confidence = jsonText(json["confidence"])
        evidence = (json["evidence"] as? [Any] ?? []).map { "\($0)" }
        isShared = isTruthy(json["shared"])
        isProtected = isTruthy(json["protected"])
        canSelect = isStrictlyTrue(json["can_select"])
        defaultSelected = isStrictlyTrue(json["default_selected"])
        let mode = ((json["identity"] as? [String: Any])?["mode"] as? NSNumber)?.uint32Value
        isDirectory = mode.map { $0 & 0o170000 == 0o040000 }       // S_IFMT / S_IFDIR
    }

    /// 可以勾选：后端允许，并且既不是受保护项目也不是共享项目。
    var isSelectable: Bool { canSelect && !isProtected && !isShared }
    var title: String { name.isEmpty ? path : name }
    /// 不能勾选的原因（列表里的标记）；可以勾选时为空。
    var label: String { isShared ? "共享项目 · 保留" : isProtected ? "受保护" : !isSelectable ? "仅供查看" : "" }
    var confidenceText: String { ["high": "高", "medium": "中", "low": "低"][confidence] ?? (confidence.isEmpty ? "未知" : confidence) }

    func sizeText(_ format: (Double) -> String) -> String { (sizePartial ? "至少 " : "") + format(bytes) }
}

/// AI 对一个项目的建议。
struct AppCleanerSuggestion {
    let id: String
    /// safe / caution / keep；其他取值按 caution 显示。
    let verdict: String
    let reason: String
    let impact: String

    private static let labels = ["safe": "可清理", "caution": "需核实", "keep": "建议保留"]

    init?(_ json: [String: Any]) {
        let id = jsonText(json["id"])
        guard !id.isEmpty else { return nil }
        self.id = id
        let raw = jsonText(json["verdict"])
        verdict = AppCleanerSuggestion.labels[raw] != nil ? raw : "caution"
        reason = jsonText(json["reason"])
        impact = jsonText(json["impact"])
    }

    var label: String { "AI：" + (AppCleanerSuggestion.labels[verdict] ?? "需核实") }
}

/// 一次扫描的结果（apps-scan 的回复）。
struct AppCleanerScan {
    let id: String
    let appPath: String
    let appName: String
    let appVersion: String
    let appBundleID: String
    var items: [AppCleanerItem]
    /// 已有项目移到废纸篓：列表与快照不再一致，重新扫描后才能再做 AI 分析。
    var changed = false
    let warnings: [String]
    let truncated: Bool
    let engineName: String
    let revision: String
    let sensitivity: String

    init(_ json: [String: Any]) {
        id = jsonText(json["scan_id"])
        let app = json["app"] as? [String: Any] ?? [:]
        appPath = jsonText(app["path"]); appName = jsonText(app["name"]); appVersion = jsonText(app["version"]); appBundleID = jsonText(app["bundle_id"])
        items = (json["items"] as? [[String: Any]] ?? []).compactMap(AppCleanerItem.init)
        warnings = (json["warnings"] as? [Any] ?? []).map { "\($0)" }
        truncated = isTruthy(json["truncated"])
        // 引擎信息新旧两种写法都要能读：对象（name / revision / sensitivity），或只有名字的字符串
        let engine = json["engine"] as? [String: Any]
        engineName = json["engine"] as? String ?? jsonText(engine?["name"])
        revision = jsonText(json["engine_revision"], or: jsonText(engine?["revision"]))
        sensitivity = jsonText(engine?["sensitivity"], or: jsonText(json["sensitivity"]))
    }
}

final class AppCleanerSession {
    enum Busy { case none, scan, ai, trash }
    enum Tristate { case off, on, mixed }

    struct AISummary {
        let summary: String
        let model: String
        let analyzed: Int
        let total: Int?
    }

    static let sensitivities: [(value: String, title: String)] = [("strict", "严格"), ("enhanced", "增强"), ("deep", "深度")]
    private static let sensitivityNotes = ["strict": "在明确的应用数据位置精确匹配完整 Bundle ID。", "enhanced": "另查找名称与应用完全一致的数据、缓存和日志目录，请手动核实。",
                                           "deep": "另查找 ~/.config 中名称完全一致的配置目录，请手动核实。"]
    /// 其他清理正在进行时，读取与 AI 请求的答复。
    static let cleaningMessage = "正在清理文件，请稍后重试。"

    /// 大小与路径的写法由界面提供（测试里可以换成简单的替身）。
    var formatBytes: (Double) -> String
    var displayPath: (String) -> String

    init(formatBytes: @escaping (Double) -> String, displayPath: @escaping (String) -> String) {
        self.formatBytes = formatBytes
        self.displayPath = displayPath
    }

    // 应用清单
    private(set) var apps: [InstalledApplication]?
    private(set) var loading = false
    private(set) var listError = ""
    private(set) var listWarnings: [String] = []
    /// 扫描过的应用本体的大小（清单本身不带大小）。
    private(set) var sizes: [String: (bytes: Double, partial: Bool)] = [:]
    var search = ""

    // 当前应用的扫描
    private(set) var scan: AppCleanerScan?
    private(set) var selected: Set<String> = []
    private(set) var suggestions: [String: AppCleanerSuggestion] = [:]
    private(set) var busy = Busy.none
    private(set) var error = ""
    private(set) var status = ""
    var fileSearch = ""
    private(set) var category = "all"
    private(set) var expanded: Set<String> = []
    /// 匹配范围来自「设置 → 清理规则」（app_cleaner_sensitivity），默认深度。
    private(set) var sensitivity = "strict"
    private(set) var searchTextContent = false
    private(set) var appPath = ""
    private(set) var ai: AISummary?
    /// 下一批 AI 分析的起点；nil 表示全部分析完。
    private(set) var aiOffset: Int? = 0
    private(set) var aiStop = false

    // MARK: 应用清单

    /// 页面显示时是否需要读取清单：只在还没有清单、也没有出过错时自动读取一次。
    var needsInitialLoad: Bool { apps == nil && !loading && listError.isEmpty }

    /// 开始读取清单；正在读取、或已有清单且不是刷新时返回 false。
    func beginLoad(refresh: Bool) -> Bool {
        if loading || (!refresh && apps != nil) { return false }
        loading = true
        listError = ""
        return true
    }

    func finishLoad(_ result: [String: Any]) {
        loading = false
        guard result["ok"] as? Bool == true else {
            listError = jsonText(result["error"], or: "读取应用列表失败")
            return
        }
        apps = (result["apps"] as? [[String: Any]] ?? []).compactMap(InstalledApplication.init)
        listWarnings = (result["warnings"] as? [Any] ?? []).map { "\($0)" }
    }

    /// 按搜索词过滤后的清单，分成“我的应用”和“系统应用”两组（空的组不出现）。
    var appGroups: [(title: String, apps: [InstalledApplication])] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matches = (apps ?? []).filter { app in
            query.isEmpty || [app.name, app.bundleID, app.path].contains { $0.lowercased().contains(query) }
        }
        return [(false, "我的应用"), (true, "系统应用")].compactMap { system, title in
            let group = matches.filter { $0.isSystem == system }
            return group.isEmpty ? nil : (title, group)
        }
    }

    /// 清单为空时列表位置上的说明。
    var appListPlaceholder: String {
        loading ? "正在读取应用列表…" : apps == nil ? "点击刷新重试读取应用列表。" : "未找到匹配的应用。"
    }

    /// 应用行右侧的大小：扫描过的用扫描结果，否则用清单自带的（没有就留空）。
    func sizeText(for app: InstalledApplication) -> String {
        if let known = sizes[app.path] { return (known.partial ? "至少 " : "") + formatBytes(known.bytes) }
        return app.bytes.map(formatBytes) ?? ""
    }

    // MARK: 匹配范围

    private static func isSensitivity(_ value: String) -> Bool { sensitivities.contains { $0.value == value } }

    var sensitivityNote: String { AppCleanerSession.sensitivityNotes[sensitivity] ?? "" }
    var sensitivityTitle: String { AppCleanerSession.sensitivities.first { $0.value == sensitivity }?.title ?? "" }

    /// 从设置读取匹配范围；旧内容搜索设置仅为迁移兼容，始终关闭。
    func applySettings(_ config: [String: Any]) {
        setSensitivity(config["app_cleaner_sensitivity"] as? String ?? "strict")
        setSearchTextContent(config["app_cleaner_content_search"] as? Bool ?? false)
    }

    func setSensitivity(_ value: String) {
        sensitivity = AppCleanerSession.isSensitivity(value) ? value : "strict"
        searchTextContent = false
    }

    /// 接受旧调用，但不再读取内容索引。
    func setSearchTextContent(_ on: Bool) { searchTextContent = false }

    // MARK: 扫描

    /// 开始扫描：清空上一次的结果，返回发给后端的参数；正忙时返回 nil。
    func beginScan(_ app: InstalledApplication) -> [String: Any]? {
        guard busy == .none else { return nil }
        busy = .scan
        error = ""; status = ""
        scan = nil; ai = nil; aiOffset = 0; aiStop = false
        selected.removeAll(); suggestions.removeAll(); expanded.removeAll()
        category = "all"; fileSearch = ""
        appPath = app.path
        let level = AppCleanerSession.isSensitivity(sensitivity) ? sensitivity : "strict"
        return ["path": app.path, "sensitivity": level, "search_text_content": level == "deep" && searchTextContent]
    }

    func finishScan(_ result: [String: Any], app: InstalledApplication) {
        busy = .none
        guard result["ok"] as? Bool == true else {
            error = jsonText(result["error"], or: "扫描失败")
            return
        }
        let fresh = AppCleanerScan(result)
        scan = fresh
        if let bundle = fresh.items.first(where: { $0.path == app.path }) { sizes[app.path] = (bundle.bytes, bundle.sizePartial) }
        // 默认只勾选后端认为把握足够的项目；受保护、共享和仅供查看的项目永远不会被默认勾选
        for item in fresh.items where item.isSelectable && item.defaultSelected { selected.insert(item.id) }
    }

    /// 扫描被用户取消：回到还没有选择应用的状态。
    func cancelScan() {
        busy = .none
        appPath = ""
        status = "已取消扫描。"
    }

    // MARK: 选择与合计

    var items: [AppCleanerItem] { scan?.items ?? [] }

    var selectedItems: [AppCleanerItem] { items.filter { $0.isSelectable && selected.contains($0.id) } }

    func isSelected(_ item: AppCleanerItem) -> Bool { item.isSelectable && selected.contains(item.id) }

    func setSelected(_ item: AppCleanerItem, _ on: Bool) {
        guard busy == .none, item.isSelectable else { return }
        if on { selected.insert(item.id) } else { selected.remove(item.id) }
    }

    /// 当前分类与搜索词下显示的项目。过滤不改变选择。
    var visibleItems: [AppCleanerItem] {
        let query = fileSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return items.filter { item in
            (category == "all" || item.kind == category)
                && (query.isEmpty || [item.name, item.path, item.kind].contains { $0.lowercased().contains(query) })
        }
    }

    /// 结果里出现的分类（按出现顺序）。
    var kinds: [String] {
        var seen = Set<String>(), out: [String] = []
        for item in items where seen.insert(item.kind).inserted { out.append(item.kind) }
        return out
    }

    /// 选择分类；"all" 是“全部文件”。结果里没有的分类按“全部文件”处理。
    func setCategory(_ kind: String) { category = kinds.contains(kind) ? kind : "all" }

    /// “全选”勾选框：只针对当前显示的、可以勾选的项目。
    var selectAll: (state: Tristate, enabled: Bool) {
        let selectable = visibleItems.filter(\.isSelectable)
        let chosen = selectable.filter { selected.contains($0.id) }.count
        let state: Tristate = selectable.isEmpty || chosen == 0 ? .off : chosen == selectable.count ? .on : .mixed
        return (state, busy == .none && !selectable.isEmpty)
    }

    /// 点按“全选”：没有全部选中时全选，否则全部取消。
    func toggleSelectAll() {
        guard busy == .none else { return }
        let selectable = visibleItems.filter(\.isSelectable)
        guard !selectable.isEmpty else { return }
        let all = selectable.allSatisfy { selected.contains($0.id) }
        for item in selectable { if all { selected.remove(item.id) } else { selected.insert(item.id) } }
    }

    func setExpanded(_ item: AppCleanerItem, _ open: Bool) {
        if open { expanded.insert(item.id) } else { expanded.remove(item.id) }
    }

    /// 是否有别的项目是它的上级目录（列表可能同时列出父目录与子项）。
    private static func isNested(_ path: String, in paths: Set<String>) -> Bool {
        var current = path
        while true {
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty || parent == "/" { return false }
            if paths.contains(parent) { return true }
            current = parent
        }
    }

    /// 占用合计：父目录与子项同时出现时只算最外层，同一路径只算一次。
    static func selectionBytes(_ items: [AppCleanerItem]) -> Double {
        var sizes: [String: Double] = [:]
        for item in items { sizes[item.path] = item.bytes }
        let paths = Set(sizes.keys)
        return sizes.reduce(0) { $0 + (isNested($1.key, in: paths) ? 0 : $1.value) }
    }

    /// 合计是否只是下限：有没统计完的项目，而且它没有被一个统计完的上级目录覆盖。
    static func hasPartialSize(_ items: [AppCleanerItem]) -> Bool {
        let paths = Set(items.map(\.path))
        return items.contains { $0.sizePartial && !isNested($0.path, in: paths) }
    }

    func sizeText(_ items: [AppCleanerItem]) -> String {
        (AppCleanerSession.hasPartialSize(items) ? "至少 " : "") + formatBytes(AppCleanerSession.selectionBytes(items))
    }

    // MARK: 界面文字

    /// 结果概要：找到多少项、共多大；右侧说明排列方式或过滤后的数量。
    var overview: (found: String, shown: String) {
        let all = items, visible = visibleItems
        let found = "找到 \(all.count) 项，\(AppCleanerSession.hasPartialSize(all) ? "" : "约 ")\(sizeText(all))"
        return (found, visible.count == all.count ? "按关联证据排列" : "显示 \(visible.count) / \(all.count) 项")
    }

    /// 匹配规则的来源：引擎名、匹配范围和版本号的前 8 位；`tip` 是完整版本号。
    var engineLine: (text: String, tip: String)? {
        guard let scan = scan, !scan.engineName.isEmpty else { return nil }
        let level = AppCleanerSession.sensitivities.first { $0.value == scan.sensitivity }?.title ?? ""
        let text = [scan.engineName + " 规则", level, String(scan.revision.prefix(8))].filter { !$0.isEmpty }.joined(separator: " · ")
        return (text, [scan.engineName, scan.revision].filter { !$0.isEmpty }.joined(separator: " · "))
    }

    /// “扫描范围与隐私”里的说明。
    var notes: [String] {
        guard let scan = scan else { return [] }
        var out = ["共享文件和受保护项目仅供查看。请结合关联证据核实文件用途。",
                   "只检查明确位置的精确名称与程序包元数据，不搜索 Spotlight 或文档内容；共享容器和系统服务不列入候选。",
                   "AI 仅使用已配置的接口，发送应用信息、路径与文件名、大小、时间、子项元数据及匹配证据，不读取文档内容。"]
        if AppCleanerSession.hasPartialSize(scan.items) { out.append("部分项目的大小尚未统计完，标注「至少」的占用和合计仅为已统计到的下限。") }
        out += scan.warnings
        if scan.truncated { out.append("部分位置或项目尚未扫描完，当前列表不是完整结果。") }
        return out
    }

    /// AI 分析的进度与总体判断；还没有分析过时为 nil。
    var aiSummary: (title: String, summary: String, footer: String)? {
        guard let ai = ai else { return nil }
        return ("AI 建议 · 已分析 \(ai.analyzed) / \(ai.total ?? items.count) 项",
                ai.summary.isEmpty ? "请展开文件查看归属与删除影响。" : ai.summary,
                "\(ai.model) · 选择保持不变，请结合证据确认。")
    }

    /// 扫描结果为空时的说明：刚把所选项目都移走，或确实没有发现关联文件。
    var emptyResult: (title: String, text: String) {
        status.isEmpty ? ("未发现关联文件", "本次可访问的扫描范围内没有发现关联文件。") : ("所选项目已处理", "文件已移到废纸篓，可从废纸篓恢复。")
    }

    /// 选择栏上的文字。
    var selectionText: String {
        let chosen = selectedItems
        return "已选 \(chosen.count) 项 · \(sizeText(chosen))"
    }

    // MARK: AI 建议

    /// AI 按钮的文字，以及此刻能否点按。
    var aiButton: (title: String, enabled: Bool) {
        let title = scan?.changed == true ? "重新扫描后分析 AI"
            : busy == .ai ? (aiStop ? "正在停止…" : "停止 AI 分析")
            : aiOffset == nil ? "重新分析 AI 建议" : aiOffset! > 0 ? "继续 AI 深度建议" : "AI 深度建议"
        guard let scan = scan, !scan.items.isEmpty, !scan.changed else { return (title, false) }
        return (title, busy == .ai ? !aiStop : busy == .none)
    }

    /// 请求停止：等正在进行的这一批返回、保留它的结果之后停下。
    func stopAI() { if busy == .ai { aiStop = true } }

    /// 开始或继续 AI 分析；不满足条件时返回 false。上一轮已全部分析完时从头重新分析。
    func beginAI() -> Bool {
        guard let scan = scan, !scan.changed, busy == .none, !scan.items.isEmpty else { return false }
        if aiOffset == nil {
            aiOffset = 0
            ai = nil
            suggestions.removeAll()
        }
        busy = .ai
        aiStop = false
        error = ""; status = ""
        return true
    }

    /// 下一批请求的参数；已分析完或已请求停止时返回 nil。
    var nextAIRequest: [String: Any]? {
        guard busy == .ai, !aiStop, let scan = scan, let offset = aiOffset else { return nil }
        return ["scan_id": scan.id, "offset": offset, "limit": 20]
    }

    /// 记下一批结果。返回 false 表示出错（说明已写入 `error`），不应再继续。
    /// AI 的结果只用于显示，从不改变勾选。
    func applyAI(_ result: [String: Any]) -> Bool {
        guard busy == .ai, let scan = scan, let offset = aiOffset else { return false }
        guard result["ok"] as? Bool == true else {
            error = jsonText(result["error"], or: "AI 分析失败")
            return false
        }
        // 模型编造的、不在本次扫描里的标识一律忽略
        let known = Set(scan.items.map(\.id))
        for raw in result["suggestions"] as? [[String: Any]] ?? [] {
            if let suggestion = AppCleanerSuggestion(raw), known.contains(suggestion.id) { suggestions[suggestion.id] = suggestion }
        }
        var next: Int?
        if let value = result["next_offset"], !(value is NSNull) {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue == number.doubleValue.rounded(), number.doubleValue > Double(offset),
                  number.doubleValue <= Double(scan.items.count) else {
                error = "AI 分析分页无效，请重新扫描后重试。"
                return false
            }
            next = number.intValue
        }
        aiOffset = next
        ai = AISummary(summary: jsonText(result["summary"]), model: jsonText(result["model"]), analyzed: suggestions.count,
                       total: (result["total_count"] as? NSNumber)?.intValue)
        return true
    }

    /// 分析结束。`completed` 为 false 表示因出错而中断。
    func finishAI(completed: Bool) {
        if completed && aiStop && aiOffset != nil { status = "AI 分析已停止，保留 \(suggestions.count) 项建议，可继续分析。" }
        busy = .none
    }

    // MARK: 移到废纸篓

    /// 开始移到废纸篓：返回快照标识与所选项目的标识（不带路径）；正忙或没有选择时返回 nil。
    func beginTrash() -> (scanID: String, ids: [String])? {
        guard let scan = scan, busy == .none else { return nil }
        let chosen = selectedItems
        guard !chosen.isEmpty else { return nil }
        busy = .trash
        error = ""; status = ""
        return (scan.id, chosen.map(\.id))
    }

    func finishTrash(_ result: [String: Any]) {
        busy = .none
        if isTruthy(result["cancelled"]) {
            status = "已取消，文件保持原样。"
            return
        }
        let removed = Set(result["removed"] as? [String] ?? [])
        if !removed.isEmpty, var current = scan {
            // 父目录移走后，列表里它下面的子项也一并消失
            func wasRemoved(_ path: String) -> Bool { removed.contains { path == $0 || path.hasPrefix($0 + "/") } }
            for item in current.items where wasRemoved(item.path) {
                selected.remove(item.id)
                suggestions.removeValue(forKey: item.id)
            }
            current.items.removeAll { wasRemoved($0.path) }
            apps?.removeAll { wasRemoved($0.path) }
            current.changed = true
            scan = current
            setCategory(category)      // 当前分类的项目都移走后回到“全部文件”
            status = "已将 \(removed.count) 项移到废纸篓。清倒废纸篓后才会释放空间。"
        }
        let failures = (result["errors"] as? [[String: Any]] ?? []).map {
            "\(displayPath(jsonText($0["path"])))：\(jsonText($0["error"], or: "移到废纸篓失败"))"
        }
        if !failures.isEmpty || result["ok"] as? Bool != true {
            let lines = ([jsonText(result["error"])] + failures).filter { !$0.isEmpty }
            error = lines.isEmpty ? "移到废纸篓失败，请重新扫描后重试。" : lines.joined(separator: "\n")
        }
    }
}
