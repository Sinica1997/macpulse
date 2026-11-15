// AI 清理建议：单项分析、整页批量分析、结果缓存，以及展示结果的对话框。
// 分析由按需启动的 Python 后端完成；这里只保存结果并更新界面。

import AppKit

struct AIAdvice {
    let verdict: String        // safe / caution / keep
    let what: String
    let detail: String
    let owner: String
    let impact: String
    let how: String
    let confidence: String
    let ts: Double

    init(_ json: [String: Any], ts: Double? = nil) {
        func text(_ key: String) -> String { (json[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        let raw = text("verdict")
        verdict = ["safe", "caution", "keep"].contains(raw) ? raw : "caution"
        what = text("what"); detail = text("detail"); owner = text("owner"); impact = text("impact"); how = text("how")
        confidence = text("confidence")
        self.ts = ts ?? (json["ts"] as? NSNumber)?.doubleValue ?? 0
    }

    var label: String { ["safe": "可以删除", "caution": "谨慎删除", "keep": "不建议删除"][verdict] ?? "谨慎删除" }
    /// 存储管理里的说法（删除 / 部分清理 / 保留）。
    var storageLabel: String { ["safe": "删除", "caution": "部分清理", "keep": "保留"][verdict] ?? "部分清理" }
    var color: NSColor { verdict == "safe" ? Theme.good : verdict == "keep" ? Theme.critical : Theme.warning }
    var symbol: String { verdict == "safe" ? "trash" : verdict == "keep" ? "lock" : "info.circle" }

    var summary: String {
        [what, detail, owner.isEmpty ? "" : "所属应用：" + owner, impact.isEmpty ? "" : "影响：" + impact, how.isEmpty ? "" : "建议：" + how]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

final class AIAdvisor {
    static let shared = AIAdvisor()
    static let pageMaximum = 60
    static let workers = 2

    enum State {
        case none, queued, running
        case failed(String)
        case done(AIAdvice)
    }

    struct Batch {
        let group: String
        var done = 0
        var total = 0
        var stopping = false
    }

    private(set) var configured = false
    private var cache: [String: AIAdvice] = [:]
    private var jobs: [String: State] = [:]
    private(set) var batch: Batch?
    /// 正在进行的 AI 请求数（单项、整页、规则生成等都计入）。清除分析记录前要等它归零。
    private(set) var activeRequests = 0
    func beginRequest() { activeRequests += 1 }
    func endRequest() { activeRequests = max(0, activeRequests - 1) }
    /// 任一项目的状态变化（界面据此刷新可见的行和按钮）。
    let changed = Observers<Void>()
    /// 测试时替换：实际执行分析的调用。
    var explainCall: (_ path: String, _ refresh: Bool, _ completion: @escaping ([String: Any]) -> Void) -> Void = { path, refresh, completion in
        Backend.shared.call(["ai", "explain", path] + (refresh ? ["--refresh"] : []), completion: completion)
    }

    /// 载入扫描数据里已有的分析结果。
    func seed(configured: Bool, cache entries: [String: Any]) {
        self.configured = configured
        for (path, value) in entries {
            if let json = value as? [String: Any] { cache[path] = AIAdvice(json) }
        }
        changed.notify(())
    }

    func setConfigured(_ value: Bool) {
        guard value != configured else { return }
        configured = value
        changed.notify(())
    }

    /// 主窗口关闭时释放缓存。
    func reset() {
        cache.removeAll()
        jobs.removeAll()
        batch?.stopping = true
    }

    func advice(for path: String) -> AIAdvice? { cache[path] }

    func state(of path: String) -> State {
        if let job = jobs[path] {
            if case .failed = job, let advice = cache[path] { return .done(advice) }
            return job
        }
        if let advice = cache[path] { return .done(advice) }
        return .none
    }

    /// 分析一个项目；结果写入缓存并通知界面。`completion` 收到后端的完整回复。
    func explain(_ path: String, refresh: Bool = false, completion: (([String: Any]) -> Void)? = nil) {
        beginRequest()
        explainCall(path, refresh) { [weak self] result in
            guard let self = self else { return }
            self.endRequest()
            if result["ok"] as? Bool == true, let json = result["result"] as? [String: Any] {
                self.cache[path] = AIAdvice(json, ts: (result["ts"] as? NSNumber)?.doubleValue)
                self.jobs[path] = nil
            } else {
                self.jobs[path] = .failed(result["error"] as? String ?? "分析失败")
            }
            self.changed.notify(())
            completion?(result)
        }
    }

    /// 一次分析一组项目（最多 pageMaximum 项，两个并发）。完成后回调一句结果说明。
    func runBatch(group: String, paths: [String], refresh: Bool, completion: @escaping (String) -> Void) {
        guard batch == nil else { completion("另一页正在分析，请稍候"); return }
        let todo = Array((refresh ? paths : paths.filter { cache[$0] == nil }).prefix(AIAdvisor.pageMaximum))
        guard !todo.isEmpty else { return }
        batch = Batch(group: group, done: 0, total: todo.count)
        for path in todo { jobs[path] = .queued }
        changed.notify(())
        var queue = todo
        var failed = 0, firstError = "", active = 0
        func finish() {
            let run = batch
            for path in todo {
                switch jobs[path] {
                case .queued?, .running?: jobs[path] = nil
                default: break
                }
            }
            batch = nil
            changed.notify(())
            guard let run = run else { return }
            completion(run.stopping ? "已停止分析，已完成 \(run.done)/\(run.total) 项"
                       : failed > 0 ? "分析完成，\(failed) 项失败：\(firstError.split(separator: "\n").first.map(String.init) ?? "")"
                       : "已完成 \(todo.count) 项分析")
        }
        func next() {
            guard let run = batch else { return }
            if queue.isEmpty || run.stopping {
                if active == 0 { finish() }
                return
            }
            let path = queue.removeFirst()
            active += 1
            jobs[path] = .running
            changed.notify(())
            explain(path, refresh: refresh) { [weak self] result in
                guard let self = self else { return }
                active -= 1
                if result["ok"] as? Bool != true {
                    failed += 1
                    if firstError.isEmpty { firstError = result["error"] as? String ?? "分析失败" }
                }
                self.batch?.done += 1
                self.changed.notify(())
                next()
            }
        }
        for _ in 0..<min(AIAdvisor.workers, todo.count) { next() }
    }

    func stopBatch() {
        batch?.stopping = true
        changed.notify(())
    }
}

/// 文件列表所处的环境：保护规则需要的扫描根目录、最近扫描时间，以及页面间跳转。
struct FileContext {
    var roots: [String] = []
    var protectedOwn: [String] = []
    /// 最近一次扫描的时间：此后删除的项目在列表中标为已删除。
    var scanTime: Double = 0
    weak var window: NSWindow?
    var openAISettings: () -> Void = {}
    /// 在“存储感知”中定位到某个路径。
    var navigate: ((String) -> Void)?

    func blockedReason(_ path: String) -> String? {
        FileActions.protectedReason(path, roots: roots, extraProtected: protectedOwn)
    }

    func gone(_ path: String) -> DeletedRegistry.Entry? { DeletedRegistry.shared.info(path, since: scanTime) }

    func delete(_ path: String, kb: Double, completion: ((String?) -> Void)? = nil) {
        FileActions.requestDelete(path: path, bytes: kb * 1024, in: window, roots: roots, extraProtected: protectedOwn, completion: completion)
    }
}

/// AI 建议标签：显示某个路径当前的分析状态，点击打开详情。
final class VerdictChip: NSView {
    private let pill = Pill("")
    private let plain = Label("—", size: 12, color: Theme.muted)
    /// 标签文字的颜色：警告色在浅色底上对比度不够，文字用加深的版本。
    static func textColor(for advice: AIAdvice) -> NSColor { advice.verdict == "caution" ? Theme.warningText : advice.color }
    private let spinner = NSProgressIndicator()
    private var shown = ""
    var onOpen: (() -> Void)?
    /// 存储管理页使用另一套说法。
    var storageWording = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        let row = HStack(spacing: 5)
        row.add(spinner).add(pill).add(plain)
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor), heightAnchor.constraint(greaterThanOrEqualToConstant: 20),
        ])
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(open)))
        show(.none)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func open() { onOpen?() }

    func show(_ state: AIAdvisor.State) {
        let signature: String
        switch state {
        case .none: signature = "none"
        case .queued: signature = "queued"
        case .running: signature = "running"
        case .failed(let reason): signature = "failed:" + reason
        case .done(let advice): signature = "done:\(advice.verdict):\(advice.ts):\(storageWording)"
        }
        guard signature != shown else { return }
        shown = signature
        pill.isHidden = true
        plain.isHidden = true
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        toolTip = nil
        switch state {
        case .none:
            plain.isHidden = false
            plain.set("—")
        case .queued:
            plain.isHidden = false
            plain.set("等待分析")
        case .running:
            spinner.isHidden = false
            spinner.startAnimation(nil)
            plain.isHidden = false
            plain.set("分析中")
        case .failed(let reason):
            pill.isHidden = false
            pill.set("分析失败", color: Theme.muted, background: Theme.hover)
            toolTip = reason + "\n点击单独分析"
        case .done(let advice):
            pill.isHidden = false
            pill.set(storageWording ? advice.storageLabel : advice.label, color: VerdictChip.textColor(for: advice),
                     background: advice.color.withAlphaComponent(0.14))
            toolTip = advice.summary.isEmpty ? "尚无详细分析，请重新分析此项目。" : advice.summary
        }
    }
}

/// 页面上的“AI 分析建议”按钮：一次分析列表中尚未分析的项目。
final class AIBatchButton: NSView {
    private let group: String
    private var paths: [String] = []
    private var button: ActionButton!
    private var confirmUntil = Date.distantPast
    private var subscription: Subscription?
    /// 未配置接口时调用（跳到设置）。
    var onNeedsSetup: (() -> Void)?
    var onMessage: ((String) -> Void)?

    init(group: String) {
        self.group = group
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        button = ActionButton("AI 分析建议", symbol: "sparkles", style: .primary) { [weak self] in self?.clicked() }
        addSubview(button)
        button.pin(to: self)
        subscription = AIAdvisor.shared.changed.add { [weak self] in self?.refresh() }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setPaths(_ paths: [String]) {
        self.paths = paths
        refresh()
    }

    private var pending: Int { paths.filter { AIAdvisor.shared.advice(for: $0) == nil }.count }

    private func refresh() {
        isHidden = paths.isEmpty
        let advisor = AIAdvisor.shared
        if let run = advisor.batch, run.group == group {
            button.title = "分析中 \(run.done)/\(run.total) · 停止"
            button.toolTip = "停止分析"
            return
        }
        let todo = pending
        if todo > 0 {
            button.title = "AI 分析建议（\(min(todo, AIAdvisor.pageMaximum)) 项）"
            button.toolTip = "一次分析列表中尚未分析的项目" + (todo > AIAdvisor.pageMaximum ? "（单次最多 \(AIAdvisor.pageMaximum) 项）" : "")
        } else if Date() < confirmUntil {
            button.title = "再点一次，重新分析"
            button.toolTip = "列表中的项目均已分析"
        } else {
            button.title = "重新分析"
            button.toolTip = "列表中的项目均已分析"
        }
    }

    private func clicked() {
        let advisor = AIAdvisor.shared
        if let run = advisor.batch {
            if run.group == group { advisor.stopBatch() } else { onMessage?("另一页正在分析，请稍候") }
            return
        }
        guard advisor.configured else {
            onMessage?("请先在「设置 → AI 模型」中添加接口")
            onNeedsSetup?()
            return
        }
        let todo = pending
        if todo == 0 && Date() >= confirmUntil {
            confirmUntil = Date().addingTimeInterval(3)
            refresh()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.1) { [weak self] in self?.refresh() }
            return
        }
        confirmUntil = .distantPast
        advisor.runBatch(group: group, paths: paths, refresh: todo == 0) { [weak self] message in self?.onMessage?(message) }
    }
}

/// AI 分析详情对话框（以表单形式附在主窗口上）。
final class AIAdviceSheet: NSObject {
    private static var current: AIAdviceSheet?

    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 320), styleMask: [.titled], backing: .buffered, defer: true)
    private let path: String
    private let kb: Double
    private let context: FileContext
    private let body = VStack(spacing: 12)
    private let footer = HStack(spacing: 8)
    private let scroll = NSScrollView()
    private let document = FlippedView()
    private var scrollHeight: NSLayoutConstraint!
    private var token = 0
    private var contextShown = false

    static func present(path: String, kb: Double, context: FileContext, refresh: Bool = false) {
        guard let window = context.window else { return }
        current?.close()
        let sheet = AIAdviceSheet(path: path, kb: kb, context: context)
        current = sheet
        window.beginSheet(sheet.panel) { _ in if current === sheet { current = nil } }
        sheet.start(refresh: refresh)
    }

    /// 仅构建内容视图（离屏截图与测试使用）。
    static func preview(path: String, kb: Double, context: FileContext, result: [String: Any]?) -> NSView {
        let sheet = AIAdviceSheet(path: path, kb: kb, context: context)
        current = sheet
        if let result = result { sheet.render(result) } else { sheet.renderLoading(refresh: false) }
        return sheet.panel.contentView!
    }

    private init(path: String, kb: Double, context: FileContext) {
        self.path = path
        self.kb = kb
        self.context = context
        super.init()
        let icon = NSImageView(image: .symbol("sparkles", size: 14, weight: .semibold))
        icon.contentTintColor = Theme.accent
        let head = HStack(spacing: 7)
        head.add(icon).add(Label("AI 分析", size: 15, weight: .semibold)).addSpacer()
        let where_ = Label.selectable(displayPath(path) + (kb > 0 ? " · " + formatBytes(kb * 1024) : ""), size: 12, color: Theme.muted)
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
        let root = VStack(spacing: 10, insets: NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20))
        root.add(head).add(where_, spacingAfter: 12).add(scroll, spacingAfter: 12).add(Divider()).add(footer)
        let content = NSView()
        content.addSubview(root)
        root.pin(to: content)
        content.widthAnchor.constraint(equalToConstant: 560).isActive = true
        panel.contentView = content
        panel.backgroundColor = Theme.page
    }

    private func close() {
        token += 1
        if let parent = panel.sheetParent { parent.endSheet(panel) } else { panel.orderOut(nil) }
    }

    private func start(refresh: Bool) {
        guard AIAdvisor.shared.configured else { renderSetup(); return }
        renderLoading(refresh: refresh)
        token += 1
        let current = token
        AIAdvisor.shared.explain(path, refresh: refresh) { [weak self] result in
            guard let self = self, current == self.token else { return }      // 已关闭或已重新发起
            self.render(result)
        }
    }

    // MARK: 内容

    private func setBody(_ views: [NSView]) {
        body.removeAll()
        body.add(views)
        relayout()
    }

    private func setFooter(_ build: (HStack) -> Void) {
        footer.removeAll()
        build(footer)
    }

    private func relayout() {
        guard let content = panel.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let wanted = min(460, max(72, document.frame.height))
        if abs(scrollHeight.constant - wanted) > 0.5 {
            scrollHeight.constant = wanted
            content.layoutSubtreeIfNeeded()
        }
        panel.setContentSize(NSSize(width: 560, height: content.fittingSize.height))
    }

    private func button(_ title: String, symbol: String? = nil, style: ActionButton.Style = .standard, _ action: @escaping () -> Void) -> ActionButton {
        ActionButton(title, symbol: symbol, style: style, handler: action)
    }

    private func centered(_ views: [NSView]) -> NSView {
        let stack = VStack(spacing: 8, insets: NSEdgeInsets(top: 22, left: 0, bottom: 18, right: 0), alignment: .centerX)
        for view in views { stack.add(view, fill: false) }
        return stack
    }

    private func renderSetup() {
        let icon = NSImageView(image: .symbol("gearshape", size: 22))
        icon.contentTintColor = Theme.muted
        setFooter { row in
            row.addSpacer()
            row.add(button("关闭") { [weak self] in self?.close() })
            row.add(button("前往 API 管理", style: .primary) { [weak self] in
                self?.close()
                self?.context.openAISettings()
            })
        }
        setBody([centered([icon, Label("尚未配置 API", size: 14, weight: .semibold),
                           Label("添加支持 Responses 或 Chat Completions 协议的 API 后即可分析。", size: 12.5, color: Theme.ink2, lines: 0)])])
    }

    private func renderLoading(refresh: Bool) {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.startAnimation(nil)
        setFooter { row in
            row.addSpacer()
            row.add(button("取消") { [weak self] in self?.close() })
        }
        setBody([centered([spinner, Label(refresh ? "正在重新分析…" : "正在分析…", size: 13),
                           Label("仅发送路径、名称与大小，不含文件内容", size: 12, color: Theme.muted)])])
    }

    private func section(_ title: String, _ text: String, code: Bool = false) -> NSView? {
        guard !text.isEmpty else { return nil }
        let stack = VStack(spacing: 4)
        stack.add(Label(title, size: 11.5, weight: .semibold, color: Theme.muted), fill: false)
        let value = Label.selectable(text, size: 13, color: Theme.ink)
        if code { value.font = .monospacedSystemFont(ofSize: 12, weight: .regular) }
        stack.add(value)
        return stack
    }

    static func looksLikeCommand(_ text: String) -> Bool {
        text.range(of: #"(^|\s)(rm|brew|npm|pnpm|yarn|pip|conda|docker|xcrun|tmutil|sudo|defaults|huggingface-cli)\s"#, options: .regularExpression) != nil
    }

    private func render(_ result: [String: Any]) {
        guard result["ok"] as? Bool == true, let json = result["result"] as? [String: Any] else {
            let message = Label.selectable(result["error"] as? String ?? "分析失败", size: 13, color: Theme.critical)
            setFooter { row in
                row.add(button("检查 API 设置") { [weak self] in
                    self?.close()
                    self?.context.openAISettings()
                })
                row.addSpacer()
                row.add(button("关闭") { [weak self] in self?.close() })
                row.add(button("重试", style: .primary) { [weak self] in self?.start(refresh: true) })
            }
            setBody([NoticeViewBox(message, color: Theme.critical)])
            return
        }
        let ts = (result["ts"] as? NSNumber)?.doubleValue ?? 0
        let advice = AIAdvice(json, ts: ts)
        var views: [NSView] = []
        // 结论
        let banner = BoxView(fill: advice.color.withAlphaComponent(0.12), radius: 10)
        let icon = NSImageView(image: .symbol(advice.symbol, size: 16, weight: .semibold))
        icon.contentTintColor = advice.color
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let texts = VStack(spacing: 3)
        texts.add(Label(advice.label, size: 15, weight: .semibold, color: advice.color), fill: false)
        if !advice.what.isEmpty { texts.add(Label.selectable(advice.what, size: 13, color: Theme.ink)) }
        let row = HStack(spacing: 10, alignment: .top)
        row.add(icon).add(texts)
        banner.addSubview(row)
        row.pin(to: banner, insets: NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
        views.append(banner)
        for item in [section("详细说明", advice.detail), section("所属应用 / 来源", advice.owner), section("删除后的影响", advice.impact),
                     section("推荐的清理方式", advice.how, code: AIAdviceSheet.looksLikeCommand(advice.how))] {
            if let item = item { views.append(item) }
        }
        let confidence = ["high": "高", "medium": "中", "low": "低"][advice.confidence] ?? advice.confidence
        let endpoint = result["endpoint"] as? String ?? "API"
        let model = result["model"] as? String ?? ""
        var foot = (result["cached"] as? Bool == true ? "缓存结果 · " : "") + formatDateTime(ts) + " · " + endpoint + (model.isEmpty ? "" : " / " + model)
        if !confidence.isEmpty { foot += " · 可信度 " + confidence }
        views.append(Label(foot, size: 11.5, color: Theme.muted, lines: 2))
        if let errors = result["fallback_errors"] as? [String], !errors.isEmpty {
            views.append(Label("以下接口失败后已自动切换：" + errors.joined(separator: "；"), size: 11.5, color: Theme.muted, lines: 0))
        }
        if let sent = result["context"] as? String, !sent.isEmpty {
            let detail = Label.selectable(sent, size: 11.5, color: Theme.ink2)
            detail.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            detail.isHidden = !contextShown
            let toggle = ActionButton(contextShown ? "收起发送给 AI 的信息" : "查看发送给 AI 的信息", style: .link) {}
            let disclosure = VStack(spacing: 6)
            disclosure.add(toggle, fill: false).add(detail)
            views.append(disclosure)
            toggle.target = self
            toggle.action = #selector(toggleContext(_:))
            contextDetail = detail
        }
        let blocked = context.blockedReason(path), gone = context.gone(path)
        views.append(Label(blocked ?? (gone != nil ? "此项目已删除。" : "AI 判断仅供参考。删除默认移到废纸篓，可以恢复。"), size: 12, color: Theme.muted, lines: 0))
        setFooter { row in
            row.add(button("在 Finder 中显示", symbol: "arrow.up.forward.square") { [path] in FileActions.reveal(path) })
            row.add(button("复制路径", symbol: "doc.on.doc") { [path] in FileActions.copyPath(path) })
            if blocked == nil && gone == nil {
                row.add(button("删除…", symbol: "trash", style: .destructive) { [weak self] in
                    guard let self = self else { return }
                    let context = self.context, path = self.path, kb = self.kb
                    self.close()
                    context.delete(path, kb: kb)
                })
            }
            row.addSpacer()
            row.add(button("重新分析") { [weak self] in self?.start(refresh: true) })
            row.add(button("完成", style: .primary) { [weak self] in self?.close() })
        }
        setBody(views)
    }

    private weak var contextDetail: NSView?

    @objc private func toggleContext(_ sender: NSButton) {
        contextShown.toggle()
        contextDetail?.isHidden = !contextShown
        sender.attributedTitle = NSAttributedString(string: contextShown ? "收起发送给 AI 的信息" : "查看发送给 AI 的信息",
                                                    attributes: [.foregroundColor: Theme.accent, .font: Theme.font(12.5)])
        relayout()
    }
}

/// 带底色的文字块（错误说明）。
private func NoticeViewBox(_ label: NSView, color: NSColor) -> NSView {
    let box = BoxView(fill: color.withAlphaComponent(0.10), radius: 9)
    box.addSubview(label)
    label.pin(to: box, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
    return box
}
