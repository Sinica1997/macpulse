// AI 生成规则的页内预览。分析进度交给发起按钮展示，结果在缓存清理页面选择与应用。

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
        if !item.appName.isEmpty {
            let icon = AppIconCache.shared.imageView(forApp: item.appPath, size: 20)
            icon.constrain(width: 20, height: 20)
            top.add(icon).add(Label(item.appName, size: 13, weight: .semibold))
        }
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

final class CleanupRuleSuggestionsView: NSView {

    /// 测试时替换：调用后端。
    static var backend: (_ args: [String], _ payload: [String: Any]?, _ completion: @escaping ([String: Any]) -> Void) -> Void = { args, payload, completion in
        Backend.shared.call(args, payload, completion: completion)
    }
    static var analyze: (_ progress: @escaping ([String: Any]) -> Void, _ cancellation: BackendCancellation,
                         _ completion: @escaping ([String: Any]) -> Void) -> Void = { progress, cancellation, completion in
        Backend.shared.run(["ai", "suggest-rules", "--progress"], progress: progress, cancellation: cancellation) { completion($0.json) }
    }

    private let openAISettings: () -> Void
    private let onApplied: (String) -> Void
    private let onProgress: (String?, String?) -> Void
    private let body = VStack(spacing: 12)
    private let footer = HStack(spacing: 8)
    private let scroll = NSScrollView()
    private let document = FlippedView()
    private var scrollHeight: NSLayoutConstraint!
    private var token = 0
    private var cancellation: BackendCancellation?

    // 候选规则与勾选
    private var suggestions: [RuleSuggestion] = []
    private var picked: Set<Int> = []
    private var saving = false
    private var rows: [CleanupSuggestionRow] = []
    private var lockable: [NSControl] = []
    private var applyButton: ActionButton?
    private var headerClose: ActionButton!
    // 选择情况和保存失败的原因放在滚动区之外，候选规则再多也一直看得见
    private let selection = Label("", size: 12.5, color: Theme.ink2)
    private let failure = Label.selectable("", size: 12.5, color: Theme.critical)
    private var failureBox: BoxView!

    var isRunning: Bool { cancellation != nil }

    init(openAISettings: @escaping () -> Void, onApplied: @escaping (String) -> Void,
         onProgress: @escaping (String?, String?) -> Void) {
        self.openAISettings = openAISettings
        self.onApplied = onApplied
        self.onProgress = onProgress
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        let icon = NSImageView(image: .symbol("sparkles", size: 14, weight: .semibold))
        icon.contentTintColor = Theme.accent
        let head = HStack(spacing: 7)
        // 后端按当前设置的门槛挑选候选，所以这里读实时设置
        head.add(icon).add(Label(RuleSuggestText.title, size: 15, weight: .semibold))
            .add(InfoTip(RuleSuggestText.subtitle(minimumMB: CleanupModel.minimumMB(AppCore.shared.config)), label: "AI 生成规则说明")).addSpacer()
        headerClose = ActionButton("", symbol: "xmark", style: .icon, tip: "关闭 AI 规则建议") { [weak self] in self?.close() }
        head.add(headerClose)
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
        root.add(head, spacingAfter: 12).add(scroll, spacingAfter: 12).add(failureBox, spacingAfter: 12).add(Divider()).add(footer)
        addSubview(root)
        root.pin(to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { cancellation?.cancel() }

    func cancel() { close() }

    private func close() {
        token += 1      // 还在进行的分析或保存，结果不再处理
        cancellation?.cancel()
        cancellation = nil
        isHidden = true
        onProgress(nil, nil)
    }

    func start() {
        guard !saving, !isRunning else { return }
        guard AIAdvisor.shared.configured else { renderSetup(); return }
        renderLoading()
        token += 1
        let current = token
        let cancellation = BackendCancellation()
        self.cancellation = cancellation
        AIAdvisor.shared.beginRequest()         // 分析期间不允许清理 AI 缓存
        CleanupRuleSuggestionsView.analyze({ [weak self] event in
            guard let self = self, current == self.token else { return }
            let progress = RuleSuggestionProgress(event)
            let text = "上传 \(progress.uploaded)/\(progress.total) · 分析 \(progress.analyzed)/\(progress.total)"
            let tip = "全部目录压缩后统一提交，收到完整结果后显示建议。点击取消。"
            self.onProgress(text, tip)
        }, cancellation) { [weak self] result in
            AIAdvisor.shared.endRequest()
            guard let self = self, current == self.token else { return }      // 已关闭或已重新发起
            self.cancellation = nil
            self.onProgress(nil, nil)
            self.render(result)
        }
    }

    // MARK: 版面

    private func setBody(_ views: [NSView]) {
        isHidden = false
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

    /// 预览区域按内容伸缩，长列表在页内滚动。
    private func relayout() {
        layoutSubtreeIfNeeded()
        let wanted = min(440, max(72, document.frame.height))
        if abs(scrollHeight.constant - wanted) > 0.5 {
            scrollHeight.constant = wanted
            layoutSubtreeIfNeeded()
        }
        invalidateIntrinsicContentSize()
    }

    private func button(_ title: String, style: ActionButton.Style = .standard, _ action: @escaping () -> Void) -> ActionButton {
        ActionButton(title, style: style, handler: action)
    }

    /// 收起页内预览。
    private func closeButton(_ title: String) -> ActionButton {
        let item = button(title) { [weak self] in self?.close() }
        return item
    }

    private func centered(_ views: [NSView]) -> NSView {
        let stack = VStack(spacing: 8, insets: NSEdgeInsets(top: 22, left: 0, bottom: 18, right: 0), alignment: .centerX)
        for view in views {
            stack.add(view, fill: false)
            view.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func tinted(_ content: NSView, _ color: NSColor, alpha: CGFloat = 0.10) -> BoxView {
        let box = BoxView(fill: Theme.alpha(color, alpha), radius: 9)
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
        isHidden = true
        onProgress("正在整理目录…", "全部符合筛选条件的目录压缩后一次提交给 AI，点击取消。")
    }

    private func render(_ result: [String: Any]) {
        let progress = RuleSuggestionProgress(result)
        let errors = result["batch_errors"] as? [[String: Any]] ?? []
        var warning = errors.prefix(3).map {
            let message = String(($0["error"] as? String ?? "分析失败").prefix(180))
            return "\(($0["count"] as? NSNumber)?.intValue ?? 0) 个目录，\(message)"
        }.joined(separator: "\n")
        if errors.count > 3 { warning += "\n另有 \(errors.count - 3) 个请求尚未完成" }
        guard result["ok"] as? Bool == true else {
            let text = [result["error"] as? String ?? RuleSuggestText.failed, progress.total > 0 ? progress.text : "", warning].filter { !$0.isEmpty }.joined(separator: "\n")
            let message = Label.selectable(text, size: 13, color: Theme.critical)
            setFooter([closeButton("关闭"), button("重试", style: .primary) { [weak self] in self?.start() }])
            setBody([tinted(message, Theme.critical)])
            return
        }
        let list = RuleSuggestion.list(result)
        guard !list.isEmpty else {
            setFooter([closeButton("关闭")])
            setBody([centered([Label(errors.isEmpty ? RuleSuggestText.emptyTitle : "部分目录尚未分析完成", size: 14, weight: .semibold),
                               Label(progress.text, size: 12.5, color: Theme.ink2),
                               Label(RuleSuggestText.emptyDetail(candidates: progress.analyzed), size: 12.5, color: Theme.ink2, lines: 0)])])
            if !errors.isEmpty {
                setFooter([closeButton("关闭"), button("重新分析全部", style: .primary) { [weak self] in self?.start() }])
                showFailure(warning)
            }
            return
        }
        renderList(list, summaryText: progress.text, warning: warning)
    }

    private func renderList(_ list: [RuleSuggestion], summaryText: String, warning: String) {
        suggestions = list
        picked = []
        saving = false
        let summary = VStack(spacing: 4)
        summary.add(Label(RuleSuggestText.summaryTitle(count: list.count), size: 13, weight: .semibold), fill: false)
        summary.add(Label(summaryText, size: 12.5, color: Theme.ink2, lines: 0))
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
        setBody([tinted(summary, Theme.ink, alpha: 0.05), chooser, listing,
                 Label(RuleSuggestText.footnote, size: 12, color: Theme.muted, lines: 0)])
        if !warning.isEmpty { showFailure("部分分析未完成，请核对以下信息。\n" + warning) }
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
        headerClose.isEnabled = !saving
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
        CleanupRuleSuggestionsView.backend(["app", "hints-add"], ["rules": selected.map(\.payload)]) { [weak self] result in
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
