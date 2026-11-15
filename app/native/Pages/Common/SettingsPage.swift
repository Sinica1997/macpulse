// 设置页的外壳：顶部分栏 + 当前分栏的内容。
// 各分栏是 SettingsTab 的子类，按类名创建（见 tabs），首次显示时才构建内容。

import AppKit

/// 设置页的一个分栏。子类在 `build()` 里把 FormSection 等内容加入 `stack`。
class SettingsTab: NSObject {
    weak var page: SettingsPage?
    let stack = VStack(spacing: 18)
    private(set) var built = false

    required override init() { super.init() }

    /// 当前设置（config.json 的内容）。
    var config: [String: Any] { AppCore.shared.config }
    var report: ReportData? { page?.report?.data }
    var window: NSWindow? { page?.view.window }

    /// 构建内容；只调用一次。
    func build() {}
    /// 每次切换到本分栏、或页面重新可见时调用（读取最新状态）。
    func tabDidShow() {}
    func tabDidHide() {}
    /// 设置已被修改（包括其他界面或命令行的修改）。
    func configChanged() {}
    /// 扫描数据已重新载入。
    func reportDidChange() {}

    final func buildIfNeeded() {
        guard !built else { return }
        built = true
        build()
    }

    /// 清空并重新构建（内容随设置整体变化时使用）。
    func rebuild() {
        stack.removeAll()
        build()
    }

    func toast(_ text: String, seconds: TimeInterval = 1.8) { page?.toast(text, seconds: seconds) }

    /// 保存一项设置。取值由 Python 端统一校验；布尔值写成 on / off。
    /// `regenerate` 为 true 时同时更新扫描数据文件（影响增长排行、清理建议等的设置）。
    func save(_ key: String, _ value: Any, status: FormStatus? = nil, regenerate: Bool = false,
              completion: ((_ ok: Bool, _ config: [String: Any]) -> Void)? = nil) {
        let text: String
        if let flag = value as? Bool { text = flag ? "on" : "off" }
        else if let number = value as? Double { text = number == number.rounded() ? String(Int(number)) : String(number) }
        else { text = "\(value)" }
        let token = status?.begin()
        let args = ["config", "--json"] + (regenerate ? [] : ["--no-report"]) + ["\(key)=\(text)"]
        Backend.shared.call(args) { result in
            let ok = result["ok"] as? Bool == true
            if ok { AppCore.shared.reloadConfig() }
            if let token = token { status?.finish(token, ok: ok, message: result["error"] as? String ?? "") }
            completion?(ok, result["config"] as? [String: Any] ?? [:])
        }
    }
}

final class SettingsPage: PageViewController {
    /// 分栏：标识、标题、实现它的类名。
    static let tabs: [(key: String, title: String, className: String)] = [
        ("system", "系统设置", "SystemSettingsTab"), ("scan", "扫描", "ScanSettingsTab"), ("notifications", "通知", "NotificationSettingsTab"),
        ("alerts", "异常事件", "AlertSettingsTab"), ("rules", "清理规则", "RuleSettingsTab"), ("ai", "AI 模型", "AISettingsTab"),
        ("storage", "存储与缓存", "StorageSettingsTab"),
    ]

    private let scroll = PageScrollView()
    private let holder = VStack(spacing: 0)
    private var segmented: SegmentedTabs!
    private var instances: [String: SettingsTab] = [:]
    private(set) var current = ""
    private var subscription: Subscription?

    override func loadView() {
        super.loadView()
        view.addSubview(scroll)
        scroll.pin(to: view)
        let saved = UserDefaults.standard.string(forKey: "MacPulseSettingsTab") ?? "system"
        segmented = SegmentedTabs(SettingsPage.tabs.map { (key: $0.key, title: $0.title) }, selected: saved) { [weak self] key in self?.select(key) }
        let bar = HStack()
        bar.add(segmented).addSpacer()
        scroll.stack.add(PageHeader("设置"), spacingAfter: 12)
        scroll.stack.add(bar, spacingAfter: 16)
        scroll.stack.add(holder)
        subscription = core.configChanged.add { [weak self] _ in self?.instances.values.forEach { if $0.built { $0.configChanged() } } }
        select(SettingsPage.tabs.contains { $0.key == saved } ? saved : "system")
    }

    private func makeTab(_ key: String) -> SettingsTab {
        let name = SettingsPage.tabs.first { $0.key == key }?.className ?? ""
        let tab = (NSClassFromString("MacPulse." + name) as? SettingsTab.Type)?.init() ?? MissingSettingsTab()
        tab.page = self
        return tab
    }

    func select(_ key: String) {
        guard SettingsPage.tabs.contains(where: { $0.key == key }), key != current else { return }
        instances[current]?.tabDidHide()
        current = key
        segmented.selectedKey = key
        UserDefaults.standard.set(key, forKey: "MacPulseSettingsTab")
        let tab = instances[key] ?? makeTab(key)
        instances[key] = tab
        tab.buildIfNeeded()
        holder.removeAll()
        holder.add(tab.stack)
        scroll.scrollToTop()
        if isCurrent { tab.tabDidShow() }
    }

    override func route(_ target: String) { select(target) }

    override func pageDidShow() {
        super.pageDidShow()
        instances[current]?.tabDidShow()
    }

    override func pageDidHide() {
        super.pageDidHide()
        instances[current]?.tabDidHide()
    }

    override func reportDidChange() {
        for tab in instances.values where tab.built { tab.reportDidChange() }
    }
}

/// 分栏的实现缺席时（只编译一部分页面的开发构建）显示的占位内容。
final class MissingSettingsTab: SettingsTab {
    override func build() { stack.add(emptyState("此分栏正在迁移到原生界面。")) }
}
