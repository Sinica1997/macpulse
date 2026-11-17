// 缓存清理 ·「AI 工具缓存」：排在「应用」分类下面。检测结果来自 AIToolCaches，只在页面显示时于后台检测。

import AppKit

/// 带回调的复选框。
private final class CacheCheckbox: NSButton {
    private var handler: ((Bool) -> Void)?

    convenience init(_ title: String, on: Bool, handler: @escaping (Bool) -> Void) {
        self.init(checkboxWithTitle: title, target: nil, action: nil)
        self.handler = handler
        state = on ? .on : .off
        target = self
        action = #selector(toggled)
        font = Theme.font(12.5, .medium)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
    }

    @objc private func toggled() { handler?(state == .on) }
}

final class AIToolCacheSection: NSView {
    static let title = "AI 工具缓存"
    private static let excludedKey = "MacPulseAICacheExcluded"
    private static let note = "只清理可以重新生成的缓存、崩溃报告和没有在用的旧版本。聊天记录、会话、历史、项目、设置、登录信息、插件、日志与运行时一律保留。"
        + "工具正在运行时，相关项目要先退出才能清理。清理的项目移到废纸篓，可在「清理历史」中放回原处。"

    private weak var page: CleanupPage?
    private let header = CleanupDisclosureHeader(AIToolCacheSection.title)
    private let content = VStack(spacing: 8)
    private let summary = Label("", size: 12, color: Theme.muted, digits: true)
    private let list = VStack(spacing: 8)
    /// 用户展开或收起了这个分类。
    var onToggle: ((Bool) -> Void)?
    private var cleanButton: ActionButton!
    private var reports: [AIToolReport]?
    private var detecting = false
    private var cleaning = false
    private var detectedAt = 0.0
    /// 用户取消勾选的类别（记住选择）；其余可清理的类别默认勾选。
    private var excluded = Set(UserDefaults.standard.stringArray(forKey: AIToolCacheSection.excludedKey) ?? [])

    init(page: CleanupPage) {
        self.page = page
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        cleanButton = ActionButton("清理所选…", symbol: "trash", style: .destructive) { [weak self] in self?.confirmClean() }
        let actions = HStack(spacing: 8)
        actions.add(summary).addSpacer()
        actions.add(ActionButton("重新检测", style: .link) { [weak self] in self?.refresh(force: true) }).add(cleanButton)
        let explanation = Label(AIToolCacheSection.note, size: 12, color: Theme.ink2, lines: 0)
        content.add(explanation).add(actions).add(list)
        let stack = VStack(spacing: 8)
        stack.add(header).add(content, spacingAfter: 4)
        addSubview(stack)
        stack.pin(to: self)
        header.onToggle = { [weak self] in
            guard let self = self else { return }
            self.setExpanded(!self.header.isExpanded)
            self.onToggle?(self.header.isExpanded)
        }
        setExpanded(false)
    }

    /// 收起时只留标题行（工具数与合计），检测照常进行。
    func setExpanded(_ on: Bool) {
        header.isExpanded = on
        content.isHidden = !on
        render()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: 检测

    /// 页面显示时调用：20 秒内检测过就不重复。
    func refresh(force: Bool = false) {
        guard !detecting, !cleaning, force || Date().timeIntervalSince1970 - detectedAt > 20 else { return }
        detecting = true
        render()
        let environment = AIToolCaches.mainThreadEnvironment()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = AIToolCaches.detect(environment)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.detecting = false
                self.detectedAt = Date().timeIntervalSince1970
                self.reports = found
                self.render()
            }
        }
    }

    // MARK: 显示

    private func selectable(_ group: AICacheGroup, in report: AIToolReport) -> Bool { !(group.needsQuit && report.running) && group.bytes > 0 }

    private var selected: [(report: AIToolReport, group: AICacheGroup)] {
        (reports ?? []).flatMap { report in
            report.groups.filter { selectable($0, in: report) && !excluded.contains($0.key) }.map { (report, $0) }
        }
    }

    private func render() {
        list.removeAll()
        guard let reports = reports else {
            summary.set("")
            header.set(detail: detecting ? "正在检测…" : "", total: "—")
            cleanButton.isEnabled = false
            if header.isExpanded { list.add(Label(detecting ? "正在检测…" : "", size: 12, color: Theme.muted), fill: false) }
            return
        }
        let cleanable = reports.reduce(0) { $0 + $1.groups.count }
        header.set(detail: reports.isEmpty ? "未检测到支持的工具" : "\(reports.count) 个工具 · \(cleanable) 项",
                   total: cleanable > 0 ? "约 " + formatBytes(reports.reduce(0) { $0 + $1.bytes }) : "—")
        let picked = selected
        let pickedBytes = picked.reduce(0) { $0 + $1.group.bytes }
        let total = reports.reduce(0) { $0 + $1.bytes }
        summary.set(reports.isEmpty ? "未检测到支持的 AI 工具"
                    : "检测到 \(reports.count) 个工具 · 共 \(formatBytes(total))" + (picked.isEmpty ? "" : " · 已选 \(formatBytes(pickedBytes))"))
        cleanButton.isEnabled = !picked.isEmpty && !cleaning && !detecting
        cleanButton.title = cleaning ? "正在清理…" : (picked.isEmpty ? "清理所选…" : "清理所选（\(formatBytes(pickedBytes))）…")
        // 收起时不创建工具卡片
        guard header.isExpanded else { return }
        for report in reports { list.add(toolCard(report)) }
        let missing = AIToolCaches.tools.filter { tool in !reports.contains { $0.id == tool.id } }.map(\.name)
        if !missing.isEmpty {
            list.add(Label("未检测到：" + missing.joined(separator: "、"), size: 11.5, color: Theme.muted), fill: false)
        }
    }

    private func toolCard(_ report: AIToolReport) -> NSView {
        let box = BoxView(fill: Theme.hover, radius: 9)
        let stack = VStack(spacing: 6, insets: NSEdgeInsets(top: 9, left: 12, bottom: 9, right: 12))
        let header = HStack(spacing: 8)
        let icon = NSImageView(image: report.appPath.map { NSWorkspace.shared.icon(forFile: $0) } ?? .symbol("terminal", size: 14))
        icon.contentTintColor = Theme.ink2
        icon.constrain(width: 18, height: 18)
        icon.imageScaling = .scaleProportionallyUpOrDown
        header.add(icon).add(Label(report.name, size: 13, weight: .semibold))
        if report.running && report.groups.contains(where: \.needsQuit) {
            header.add(Pill.status("运行中 · 退出后才能清理", Theme.warning))
        }
        header.addSpacer().add(Label(report.groups.isEmpty ? "—" : formatBytes(report.bytes), size: 12.5, weight: .semibold, digits: true))
        stack.add(header)
        if report.groups.isEmpty {
            stack.add(Label("没有可清理的缓存", size: 12, color: Theme.muted), fill: false)
        }
        for group in report.groups {
            let enabled = selectable(group, in: report)
            let checkbox = CacheCheckbox(group.title, on: enabled && !excluded.contains(group.key)) { [weak self] on in
                guard let self = self else { return }
                if on { self.excluded.remove(group.key) } else { self.excluded.insert(group.key) }
                UserDefaults.standard.set(Array(self.excluded).sorted(), forKey: AIToolCacheSection.excludedKey)
                self.render()
            }
            checkbox.isEnabled = enabled && !cleaning
            let note = Label(group.note + (group.items.count > 1 ? " · \(group.items.count) 处" : ""), size: 11.5, color: Theme.muted)
            note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let row = HStack(spacing: 8)
            row.add(checkbox).add(note).addSpacer().add(Label(formatBytes(group.bytes), size: 12, color: Theme.ink2, digits: true))
            // 悬停查看具体位置
            row.toolTip = group.items.prefix(30).map { displayPath($0.path) + "  " + formatBytes($0.bytes) }.joined(separator: "\n")
            stack.add(row)
        }
        box.addSubview(stack)
        stack.pin(to: box)
        return box
    }

    // MARK: 清理

    private func confirmClean() {
        let picked = selected
        guard !picked.isEmpty, !cleaning else { return }
        let bytes = picked.reduce(0) { $0 + $1.group.bytes }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "将所选 AI 工具缓存移到废纸篓？"
        alert.informativeText = picked.map { "\($0.report.name) · \($0.group.title)  \(formatBytes($0.group.bytes))" }.joined(separator: "\n")
            + "\n\n共约 \(formatBytes(bytes))。会话、历史、设置与登录信息不受影响；可在「清理历史」中放回原处，清倒废纸篓后才会释放空间。"
        alert.addButton(withTitle: "移到废纸篓")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.clean(Set(picked.map(\.group.key)), tools: Array(Set(picked.map(\.report.name))))
        }
        if let window = window, window.isVisible { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
    }

    private func clean(_ keys: Set<String>, tools: [String]) {
        cleaning = true
        render()
        let environment = AIToolCaches.mainThreadEnvironment()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = AIToolCaches.clean(keys: keys, environment: environment)
            DispatchQueue.main.async {
                CleanupHistory.shared.record(source: AIToolCacheSection.title, title: tools.sorted().joined(separator: "、"), items: result.moved)
                for item in result.moved { DeletedRegistry.shared.mark(item.original, mode: "trash") }
                guard let self = self else { return }
                self.cleaning = false
                let freed = result.moved.reduce(0) { $0 + $1.bytes }
                if result.skipped.isEmpty {
                    self.page?.toast("已将 \(result.moved.count) 处缓存（约 \(formatBytes(freed))）移到废纸篓", seconds: 4)
                } else {
                    let lines = result.skipped.prefix(6).map { displayPath($0.path) + "：" + $0.reason }
                    FileActions.alert("已移到废纸篓 \(result.moved.count) 处，跳过 \(result.skipped.count) 处",
                                      lines.joined(separator: "\n") + (result.skipped.count > 6 ? "\n…" : ""), in: self.window)
                }
                self.refresh(force: true)
            }
        }
    }
}
