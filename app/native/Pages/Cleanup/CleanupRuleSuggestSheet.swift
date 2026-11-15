// AI 生成清理规则的对话框（附在主窗口上）：让 AI 从上一次扫描里找出尚未被规则覆盖、可以清理的位置，
// 列出候选规则；勾选要保留的，交给后端加入规则表。分析和保存都由按需启动的后端完成，这里只负责展示与选择。

import AppKit

/// 一条候选规则。整行可点，勾选表示保留。
final class CleanupSuggestionRow: BoxView {
    private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let onChange: (Bool) -> Void
    /// 保存期间不能再改选择。
    var isEnabled = true { didSet { checkbox.isEnabled = isEnabled } }
    var isOn: Bool {
        get { checkbox.state == .on }
        set { checkbox.state = newValue ? .on : .off }
    }

    init(_ item: RuleSuggestion, onChange: @escaping (Bool) -> Void) {
        self.onChange = onChange
        super.init(frame: .zero)
        stroke = Theme.border
        radius = 10
        checkbox.target = self
        checkbox.action = #selector(checkboxChanged)
        checkbox.setAccessibilityLabel("保留规则：" + item.name)
        checkbox.translatesAutoresizingMaskIntoConstraints = false
        checkbox.setContentHuggingPriority(.required, for: .horizontal)
        func line(_ text: String, mono: Bool = false) -> Label {
            let label = Label(text, size: mono ? 11.5 : 12.5, color: mono ? Theme.muted : Theme.ink2, lines: 0)
            if mono {
                label.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
                label.lineBreakMode = .byCharWrapping      // 路径里没有空格，按字符折行
            }
            return label
        }
        let top = HStack(spacing: 8)
        top.add(Label(item.name, size: 13, weight: .semibold)).add(Pill(item.category)).addSpacer(minimum: 8)
        top.add(Label(formatBytes(item.kb * 1024), size: 12.5, color: Theme.ink2, digits: true))
        let main = VStack(spacing: 3)
        main.add(top).add(line(item.matchText)).add(line(item.path, mono: true))
        for example in item.examples { main.add(line("匹配位置：" + displayPath(example), mono: true)) }
        if !item.reason.isEmpty { main.add(line(item.reason)) }
        if !item.note.isEmpty { main.add(line("清理方式：" + item.note)) }
        let row = HStack(spacing: 10, alignment: .top)
        row.add(checkbox).add(main)
        addSubview(row)
        row.pin(to: self, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 鼠标事件都由整行接收（点在文字上也算勾选）；键盘仍然可以直接操作复选框。
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { toggle() }
    }

    func toggle() {
        guard isEnabled else { return }
        isOn.toggle()
        onChange(isOn)
    }

    @objc private func checkboxChanged() { onChange(isOn) }
}

final class CleanupRuleSuggestSheet: NSObject {
    private static var current: CleanupRuleSuggestSheet?
    private static let width: CGFloat = 600

    enum Preview {
        /// 与真正打开时相同：未配置接口时提示去设置，否则开始分析。
        case start
        case setup, loading
        /// 后端的回复（成功或失败）。
        case result([String: Any])
    }

    /// 测试时替换：调用后端。
    static var backend: (_ args: [String], _ payload: [String: Any]?, _ completion: @escaping ([String: Any]) -> Void) -> Void = { args, payload, completion in
        Backend.shared.call(args, payload, completion: completion)
    }

    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: CleanupRuleSuggestSheet.width, height: 320), styleMask: [.titled],
                                backing: .buffered, defer: true)
    private let openAISettings: () -> Void
    private let onApplied: (String) -> Void
    private let body = VStack(spacing: 12)
    private let footer = HStack(spacing: 8)
    private let scroll = NSScrollView()
    private let document = FlippedView()
    private var scrollHeight: NSLayoutConstraint!
    private var token = 0

    // 候选规则与勾选
    private var suggestions: [RuleSuggestion] = []
    private var picked: Set<Int> = []
    private var saving = false
    private var rows: [CleanupSuggestionRow] = []
    private var lockable: [NSControl] = []
    private var applyButton: ActionButton?
    // 选择情况和保存失败的原因放在滚动区之外，候选规则再多也一直看得见
    private let selection = Label("", size: 12.5, color: Theme.ink2)
    private let failure = Label.selectable("", size: 12.5, color: Theme.critical)
    private var failureBox: BoxView!

    /// 打开对话框并开始分析。`onApplied` 在规则加入之后调用，参数是给用户的一句结果说明。
    static func present(in window: NSWindow?, openAISettings: @escaping () -> Void, onApplied: @escaping (String) -> Void) {
        guard let window = window else { return }
        current?.close()
        let sheet = CleanupRuleSuggestSheet(openAISettings: openAISettings, onApplied: onApplied)
        current = sheet
        window.beginSheet(sheet.panel) { _ in if current === sheet { current = nil } }
        sheet.start()
    }

    /// 仅构建内容视图（离屏截图与测试使用）。
    static func preview(_ state: Preview, openAISettings: @escaping () -> Void = {}, onApplied: @escaping (String) -> Void = { _ in }) -> NSView {
        let sheet = CleanupRuleSuggestSheet(openAISettings: openAISettings, onApplied: onApplied)
        current = sheet
        switch state {
        case .start: sheet.start()
        case .setup: sheet.renderSetup()
        case .loading: sheet.renderLoading()
        case .result(let result): sheet.render(result)
        }
        return sheet.panel.contentView!
    }

    private init(openAISettings: @escaping () -> Void, onApplied: @escaping (String) -> Void) {
        self.openAISettings = openAISettings
        self.onApplied = onApplied
        super.init()
        let icon = NSImageView(image: .symbol("sparkles", size: 14, weight: .semibold))
        icon.contentTintColor = Theme.accent
        let head = HStack(spacing: 7)
        head.add(icon).add(Label(RuleSuggestText.title, size: 15, weight: .semibold)).addSpacer()
        // 后端按当前设置的门槛挑选候选，所以这里读实时设置
        let subtitle = Label(RuleSuggestText.subtitle(minimumMB: CleanupModel.minimumMB(AppCore.shared.config)), size: 12, color: Theme.muted, lines: 0)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        document.addSubview(body)
        body.pin(to: document)
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
        ])
        scrollHeight = scroll.heightAnchor.constraint(equalToConstant: 120)
        scrollHeight.isActive = true
        failureBox = tinted(failure, Theme.critical)
        failureBox.isHidden = true
        let root = VStack(spacing: 10, insets: NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20))
        root.add(head).add(subtitle, spacingAfter: 12).add(scroll, spacingAfter: 12).add(failureBox, spacingAfter: 12).add(Divider()).add(footer)
        let content = NSView()
        content.addSubview(root)
        root.pin(to: content)
        content.widthAnchor.constraint(equalToConstant: CleanupRuleSuggestSheet.width).isActive = true
        panel.contentView = content
        panel.backgroundColor = Theme.page
    }

    private func close() {
        token += 1      // 还在进行的分析或保存，结果不再处理
        if let parent = panel.sheetParent { parent.endSheet(panel) } else { panel.orderOut(nil) }
    }

    private func start() {
        guard AIAdvisor.shared.configured else { renderSetup(); return }
        renderLoading()
        token += 1
        let current = token
        AIAdvisor.shared.beginRequest()         // 分析期间不允许清理 AI 缓存
        CleanupRuleSuggestSheet.backend(["ai", "suggest-rules"], nil) { [weak self] result in
            AIAdvisor.shared.endRequest()
            guard let self = self, current == self.token else { return }      // 已关闭或已重新发起
            self.render(result)
        }
    }

    // MARK: 版面

    private func setBody(_ views: [NSView]) {
        body.removeAll()
        body.add(views)
        failureBox.isHidden = true
        relayout()
    }

    /// 底部一行：左侧可放一句说明，按钮靠右。
    private func setFooter(_ views: [NSView], leading: NSView? = nil) {
        footer.removeAll()
        if let leading = leading { footer.add(leading) }
        footer.addSpacer()
        footer.add(views)
    }

    /// 内容区按内容伸缩，超过上限后在对话框内滚动。
    private func relayout() {
        guard let content = panel.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let wanted = min(440, max(72, document.frame.height))
        if abs(scrollHeight.constant - wanted) > 0.5 {
            scrollHeight.constant = wanted
            content.layoutSubtreeIfNeeded()
        }
        panel.setContentSize(NSSize(width: CleanupRuleSuggestSheet.width, height: content.fittingSize.height))
    }

    private func button(_ title: String, style: ActionButton.Style = .standard, _ action: @escaping () -> Void) -> ActionButton {
        ActionButton(title, style: style, handler: action)
    }

    /// 关闭对话框的按钮，同时响应 Esc。
    private func closeButton(_ title: String) -> ActionButton {
        let item = button(title) { [weak self] in self?.close() }
        item.keyEquivalent = "\u{1b}"
        return item
    }

    private func centered(_ views: [NSView]) -> NSView {
        let stack = VStack(spacing: 8, insets: NSEdgeInsets(top: 22, left: 0, bottom: 18, right: 0), alignment: .centerX)
        for view in views { stack.add(view, fill: false) }
        return stack
    }

    private func tinted(_ content: NSView, _ color: NSColor, alpha: CGFloat = 0.10) -> BoxView {
        let box = BoxView(fill: color.withAlphaComponent(alpha), radius: 9)
        box.addSubview(content)
        content.pin(to: box, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
        return box
    }

    // MARK: 各种状态

    private func renderSetup() {
        let icon = NSImageView(image: .symbol("gearshape", size: 22))
        icon.contentTintColor = Theme.muted
        setFooter([closeButton("关闭"), button("去设置", style: .primary) { [weak self] in
            self?.close()
            self?.openAISettings()
        }])
        setBody([centered([icon, Label(RuleSuggestText.setupTitle, size: 14, weight: .semibold),
                           Label(RuleSuggestText.setupDetail, size: 12.5, color: Theme.ink2, lines: 0)])])
    }

    private func renderLoading() {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.startAnimation(nil)
        setFooter([closeButton("取消")])
        setBody([centered([spinner, Label(RuleSuggestText.loading, size: 13), Label(RuleSuggestText.privacy, size: 12, color: Theme.muted)])])
    }

    private func render(_ result: [String: Any]) {
        guard result["ok"] as? Bool == true else {
            let message = Label.selectable(result["error"] as? String ?? RuleSuggestText.failed, size: 13, color: Theme.critical)
            setFooter([closeButton("关闭"), button("重试", style: .primary) { [weak self] in self?.start() }])
            setBody([tinted(message, Theme.critical)])
            return
        }
        let list = RuleSuggestion.list(result)
        let candidates = (result["candidates"] as? NSNumber)?.intValue ?? 0
        guard !list.isEmpty else {
            setFooter([closeButton("关闭")])
            setBody([centered([Label(RuleSuggestText.emptyTitle, size: 14, weight: .semibold),
                               Label(RuleSuggestText.emptyDetail(candidates: candidates), size: 12.5, color: Theme.ink2, lines: 0)])])
            return
        }
        renderList(list, candidates: candidates)
    }

    private func renderList(_ list: [RuleSuggestion], candidates: Int) {
        suggestions = list
        picked = []
        saving = false
        let summary = VStack(spacing: 4)
        summary.add(Label(RuleSuggestText.summaryTitle(count: list.count), size: 13, weight: .semibold), fill: false)
        summary.add(Label(RuleSuggestText.summaryDetail(candidates: candidates), size: 12.5, color: Theme.ink2, lines: 0))
        let all = button("全选") { [weak self] in self?.choose(true) }
        let none = button("取消全选") { [weak self] in self?.choose(false) }
        let chooser = HStack(spacing: 8)
        chooser.add(all).add(none).addSpacer()
        rows = list.enumerated().map { index, item in
            CleanupSuggestionRow(item) { [weak self] on in self?.setPicked(index, on) }
        }
        let listing = VStack(spacing: 8)
        listing.add(rows)
        let cancel = closeButton("全部放弃")
        let apply = button(RuleSuggestText.applyTitle(picked: 0), style: .primary) { [weak self] in self?.apply() }
        applyButton = apply
        lockable = [all, none, cancel]
        setFooter([cancel, apply], leading: selection)
        setBody([tinted(summary, Theme.ink, alpha: 0.05), Label(RuleSuggestText.help, size: 12.5, color: Theme.muted, lines: 0), chooser, listing,
                 Label(RuleSuggestText.footnote, size: 12, color: Theme.muted, lines: 0)])
        sync()
    }

    // MARK: 选择与应用

    private func setPicked(_ index: Int, _ on: Bool) {
        if on { picked.insert(index) } else { picked.remove(index) }
        sync()
    }

    private func choose(_ on: Bool) {
        guard !saving else { return }
        picked = on ? Set(suggestions.indices) : []
        for row in rows { row.isOn = on }
        sync()
    }

    private func sync() {
        applyButton?.title = saving ? RuleSuggestText.applying : RuleSuggestText.applyTitle(picked: picked.count)
        applyButton?.isEnabled = !saving && !picked.isEmpty
        selection.set(RuleSuggestText.selection(picked: picked.count, total: suggestions.count))
        for control in lockable { control.isEnabled = !saving }
        for row in rows { row.isEnabled = !saving }
    }

    private func showFailure(_ text: String?) {
        failure.set(text ?? "")
        failureBox.isHidden = text == nil
        relayout()
    }

    private func apply() {
        guard !saving, !picked.isEmpty else { return }
        let selected = suggestions.indices.filter { picked.contains($0) }.map { suggestions[$0] }
        let skipped = suggestions.count - selected.count
        saving = true
        showFailure(nil)
        sync()
        let current = token
        CleanupRuleSuggestSheet.backend(["app", "hints-add"], ["rules": selected.map(\.payload)]) { [weak self] result in
            guard let self = self, current == self.token else { return }
            guard result["ok"] as? Bool == true else {
                self.saving = false
                self.showFailure(RuleSuggestText.applyFailed(result["error"] as? String))
                self.sync()
                return
            }
            let added = (result["added"] as? NSNumber)?.intValue ?? 0
            self.close()
            self.onApplied(RuleSuggestText.applied(added: added, skipped: skipped))
        }
    }
}
