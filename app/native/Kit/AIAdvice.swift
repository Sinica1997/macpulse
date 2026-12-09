// AI 清理建议：单项分析、整页批量分析、结果缓存，以及展示结果的对话框。
// 分析由按需启动的 Python 后端完成；这里只保存结果并更新界面。

import AppKit

/// AI 总结使用彩色标签区分概括与建议，正文支持复制。
final class AIConclusionView: NSView {
    init(summary: String, recommendation: String, prominent: Bool = true) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = VStack(spacing: 6)
        if !summary.isEmpty {
            stack.add(section("概括", text: summary, weight: prominent ? .medium : .regular))
        }
        if !recommendation.isEmpty {
            stack.add(section("建议", text: recommendation, weight: .regular))
        }
        addSubview(stack)
        stack.pin(to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func section(_ title: String, text: String, weight: NSFont.Weight) -> NSView {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2
        let body = WrappingText(NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: weight), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph,
        ]))
        body.isSelectable = true
        let label = Label(title, size: 12, weight: .semibold, color: title == "概括" ? Theme.s7 : Theme.accent)
        label.constrain(width: 34)
        let row = HStack(spacing: 8, alignment: .firstBaseline)
        row.add(label).add(body)
        return row
    }
}

/// 收起展示内容时保留标题与分析入口，进行中的请求继续运行。
final class AICollapseButton: NSButton {
    private(set) var isCollapsed = false
    var onToggle: ((Bool) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        imagePosition = .imageOnly
        contentTintColor = Theme.s7
        target = self
        action = #selector(toggle)
        constrain(width: 24, height: 24)
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setCollapsed(_ collapsed: Bool) {
        guard collapsed != isCollapsed else { return }
        isCollapsed = collapsed
        updateAppearance()
        onToggle?(collapsed)
    }

    private func updateAppearance() {
        image = .symbol(isCollapsed ? "chevron.down" : "chevron.up", size: 12, weight: .semibold)
        let label = isCollapsed ? "展开 AI 分析建议" : "收起 AI 分析建议"
        toolTip = label
        setAccessibilityLabel(label)
    }

    @objc private func toggle() { setCollapsed(!isCollapsed) }
}

/// macOS disclosure row. The preview stays compact while the complete text
/// remains available through the disclosure button and keyboard navigation.
final class AIResultDisclosure: NSView {
    private let disclosure = NSButton()
    private let detail: NSView
    private let preview: Label
    private var expanded = false
    var onToggle: (() -> Void)?

    init(title: String, summary: String, detail: NSView, trailing: [NSView] = []) {
        self.detail = detail
        preview = Label(summary, size: 12, color: .secondaryLabelColor)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        disclosure.setButtonType(.pushOnPushOff)
        disclosure.bezelStyle = .disclosure
        disclosure.title = ""
        disclosure.imagePosition = .imageOnly
        disclosure.target = self
        disclosure.action = #selector(toggle)
        disclosure.setAccessibilityLabel("展开" + title)
        disclosure.constrain(width: 16, height: 20)
        let heading = HStack(spacing: 6)
        let name = Label(title, size: 13, weight: .medium)
        name.toolTip = title
        heading.add(disclosure).add(name).addSpacer(minimum: 8).add(trailing)
        let text = VStack(spacing: 4, insets: NSEdgeInsets(top: 0, left: 22, bottom: 0, right: 0))
        preview.toolTip = summary
        preview.isHidden = summary.isEmpty
        detail.isHidden = true
        text.add(preview).add(detail)
        let stack = VStack(spacing: 2)
        stack.add(heading).add(text)
        addSubview(stack)
        stack.pin(to: self, insets: NSEdgeInsets(top: 5, left: 0, bottom: 5, right: 0))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func toggle() {
        expanded = disclosure.state == .on
        detail.isHidden = !expanded
        preview.isHidden = expanded || preview.stringValue.isEmpty
        disclosure.setAccessibilityValue(expanded ? "已展开" : "已收起")
        onToggle?()
    }
}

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

    var json: [String: Any] {
        ["verdict": verdict, "what": what, "detail": detail, "owner": owner, "impact": impact,
         "how": how, "confidence": confidence, "ts": ts]
    }
}

final class AIAdvisor {
    static let shared = AIAdvisor()
    private static var scenes: [String: AIAdvisor] = [:]

    static func scoped(_ scope: String) -> AIAdvisor {
        if scope == "storage" { return shared }
        if let advisor = scenes[scope] { return advisor }
        let advisor = AIAdvisor(scope: scope)
        advisor.configured = shared.configured
        scenes[scope] = advisor
        return advisor
    }

    init(scope: String = "storage") {
        if scope != "storage" {
            explainCall = { path, refresh, completion in
                Backend.shared.call(["ai", "explain", path, "--scope", scope] + (refresh ? ["--refresh"] : []), completion: completion)
            }
            explainBatchCall = { paths, refresh, completion in
                Backend.shared.call(["ai", "explain-batch"], ["scope": scope, "paths": paths, "refresh": refresh], completion: completion)
            }
        }
    }

    private func notifyChange() {
        changed.notify(())
        if self !== AIAdvisor.shared { AIAdvisor.shared.changed.notify(()) }
    }

    enum State {
        case none, queued, running
        case failed(String)
        case done(AIAdvice)
    }

    struct Batch {
        let group: String
        var stopping = false
    }

    private(set) var configured = false
    private var cache: [String: AIAdvice] = [:]
    private var jobs: [String: State] = [:]
    private var responses: [String: [String: Any]] = [:]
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

    /// 整页只发起一次请求，收到完整回复后再统一更新各行。
    var explainBatchCall: (_ paths: [String], _ refresh: Bool, _ completion: @escaping ([String: Any]) -> Void) -> Void = { paths, refresh, completion in
        Backend.shared.call(["ai", "explain-batch"], ["paths": paths, "refresh": refresh], completion: completion)
    }

    /// 载入扫描数据里已有的分析结果。
    func seed(configured: Bool, cache entries: [String: Any]) {
        self.configured = configured
        for advisor in AIAdvisor.scenes.values { advisor.configured = configured }
        for (path, value) in entries {
            if let json = value as? [String: Any] {
                let advice = AIAdvice(json)
                if cache[path] == nil || advice.ts > cache[path]!.ts {
                    cache[path] = advice
                    responses[path] = nil
                }
            }
        }
        notifyChange()
    }

    func setConfigured(_ value: Bool) {
        guard value != configured else { return }
        configured = value
        for advisor in AIAdvisor.scenes.values { advisor.configured = value }
        notifyChange()
    }

    /// 用户清理分析记录时释放缓存，进行中的请求继续完成。
    func reset() {
        if self === AIAdvisor.shared { for advisor in AIAdvisor.scenes.values { advisor.reset() } }
        // 单项请求独立于窗口生命周期，避免关窗后丢失进行状态或重复发起请求。
        jobs = jobs.filter { if case .running = $0.value { return true }; return false }
        cache = cache.filter { jobs[$0.key] != nil }
        responses = responses.filter { jobs[$0.key] != nil }
        batch?.stopping = true
    }

    func advice(for path: String) -> AIAdvice? { cache[path] }

    func result(for path: String) -> [String: Any]? {
        if let response = responses[path] { return response }
        guard let advice = cache[path] else { return nil }
        return ["ok": true, "result": advice.json, "ts": advice.ts, "cached": true]
    }

    func state(of path: String) -> State {
        if let job = jobs[path] {
            if case .failed = job, let advice = cache[path] { return .done(advice) }
            return job
        }
        if let advice = cache[path] { return .done(advice) }
        return .none
    }

    /// 分析一个项目；结果写入缓存并通知界面。`completion` 收到后端的完整回复。
    @discardableResult
    func explain(_ path: String, refresh: Bool = false, completion: (([String: Any]) -> Void)? = nil) -> Bool {
        if case .running = jobs[path] { return false }
        jobs[path] = .running
        AIAdvisor.shared.beginRequest()
        notifyChange()
        explainCall(path, refresh) { [weak self] result in
            guard let self = self else { return }
            AIAdvisor.shared.endRequest()
            if result["ok"] as? Bool == true, let json = result["result"] as? [String: Any] {
                self.cache[path] = AIAdvice(json, ts: (result["ts"] as? NSNumber)?.doubleValue)
                self.responses[path] = result
                self.jobs[path] = nil
            } else {
                self.jobs[path] = .failed(result["error"] as? String ?? "分析失败")
            }
            self.notifyChange()
            completion?(result)
        }
        return true
    }

    /// 将列表中所有待分析项目放在一次请求中；结果统一发布，不逐项刷新进度。
    func runBatch(group: String, paths: [String], refresh: Bool, completion: @escaping (String) -> Void) {
        guard batch == nil else { completion("另一页正在分析，请稍候"); return }
        var seen = Set<String>()
        let todo = paths.filter {
            if case .running = jobs[$0] { return false }
            return seen.insert($0).inserted && (refresh || cache[$0] == nil)
        }
        guard !todo.isEmpty else { completion("列表中的项目均已分析"); return }
        batch = Batch(group: group)
        for path in todo { jobs[path] = .running }
        AIAdvisor.shared.beginRequest()
        notifyChange()
        explainBatchCall(todo, refresh) { [weak self] response in
            guard let self else { return }
            AIAdvisor.shared.endRequest()
            guard let run = self.batch else { return }
            var failed = 0, firstError = ""
            let results = response["results"] as? [String: [String: Any]] ?? [:]
            let errors = response["errors"] as? [String: String] ?? [:]
            for path in todo {
                if run.stopping {
                    self.jobs[path] = nil
                } else if response["ok"] as? Bool == true, let result = results[path] {
                    self.cache[path] = AIAdvice(result)
                    self.responses[path] = nil
                    self.jobs[path] = nil
                } else {
                    let error = errors[path] ?? response["error"] as? String ?? "AI 未返回该项结果"
                    self.jobs[path] = .failed(error)
                    failed += 1
                    if firstError.isEmpty { firstError = error.split(separator: "\n").first.map(String.init) ?? error }
                }
            }
            self.batch = nil
            self.notifyChange()
            completion(run.stopping ? "已停止分析"
                       : failed > 0 ? "分析完成，\(failed) 项未能返回建议：\(firstError)"
                       : "已完成 \(todo.count) 项分析")
        }
    }

    func stopBatch() {
        batch?.stopping = true
        notifyChange()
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
    /// 从哪个页面删除的（记入清理历史）。
    var source = "文件删除"
    var aiScope = "storage"
    var advisor: AIAdvisor { AIAdvisor.scoped(aiScope) }

    func blockedReason(_ path: String) -> String? {
        FileActions.protectedReason(path, roots: roots, extraProtected: protectedOwn)
    }

    func gone(_ path: String) -> DeletedRegistry.Entry? { DeletedRegistry.shared.info(path, since: scanTime) }

    func delete(_ path: String, kb: Double, completion: ((String?) -> Void)? = nil) {
        FileActions.requestDelete(path: path, bytes: kb * 1024, in: window, roots: roots, extraProtected: protectedOwn, source: source,
                                  completion: completion)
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
                     background: Theme.alpha(advice.color, 0.14))
            toolTip = advice.summary.isEmpty ? "尚无详细分析，请重新分析此项目。" : advice.summary
        }
    }
}

/// 页面上的“AI 分析建议”按钮：一次分析列表中尚未分析的项目。
final class AIBatchButton: NSView {
    private let group: String
    private var advisor: AIAdvisor { AIAdvisor.scoped(group == "browse" ? "storage" : group) }
    private var paths: [String] = []
    private var button: ActionButton!
    private var confirmUntil = Date.distantPast
    private var subscription: Subscription?
    /// 未配置接口时调用（跳到设置）。
    var onNeedsSetup: (() -> Void)?
    var onMessage: ((String) -> Void)?
    var onBegin: (() -> Void)?
    var onStop: (() -> Void)?

    init(group: String) {
        self.group = group
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        button = ActionButton("AI 分析建议", symbol: "sparkles", style: .ai) { [weak self] in self?.clicked() }
        addSubview(button)
        button.pin(to: self)
        button.heightAnchor.constraint(equalToConstant: 32).isActive = true
        setContentCompressionResistancePriority(.required, for: .vertical)
        setContentHuggingPriority(.required, for: .horizontal)
        subscription = AIAdvisor.shared.changed.add { [weak self] in self?.refresh() }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { button?.intrinsicContentSize ?? super.intrinsicContentSize }

    func setPaths(_ paths: [String]) {
        var seen = Set<String>()
        self.paths = paths.filter { seen.insert($0).inserted }
        refresh()
    }

    private var pending: Int { paths.filter { advisor.advice(for: $0) == nil }.count }

    private func refresh() {
        defer { invalidateIntrinsicContentSize() }
        isHidden = paths.isEmpty
        let advisor = self.advisor
        button.isEnabled = true
        if let run = advisor.batch, run.group == group {
            button.tone = .subdued          // 旧版：分析进行中是灰底
            button.title = run.stopping ? "正在停止分析…" : "统一分析中 · 停止"
            button.toolTip = "将全部项目一起分析，完成后统一显示建议"
            button.isEnabled = !run.stopping
            return
        }
        let todo = pending
        button.tone = todo == 0 && Date() < confirmUntil ? .warning : .normal     // 旧版：“再点一次”是橙底
        if todo > 0 {
            button.title = "AI 分析建议（\(todo) 项）"
            button.toolTip = "将列表中尚未分析的项目一起分析，统一返回结果"
        } else if Date() < confirmUntil {
            button.title = "再点一次，重新分析"
            button.toolTip = "列表中的项目均已分析"
        } else {
            button.title = "重新分析"
            button.toolTip = "列表中的项目均已分析"
        }
    }

    private func clicked() {
        let advisor = self.advisor
        if let run = advisor.batch {
            if run.group == group {
                advisor.stopBatch()
                onStop?()
            } else { onMessage?("另一页正在分析，请稍候") }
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
        onBegin?()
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
    private var contextShown = false

    static func present(path: String, kb: Double, context: FileContext, refresh: Bool = false) {
        guard let window = context.window else { return }
        let advisor = context.advisor
        if advisor.configured {
            if case .running = advisor.state(of: path) {
                ToastView.show("正在后台分析，完成后点击建议查看", in: window.contentView, seconds: 3)
                return
            }
            if refresh || advisor.advice(for: path) == nil {
                if case .failed = advisor.state(of: path), !refresh {
                    // 失败详情保留重试和接口设置入口。
                } else {
                    advisor.explain(path, refresh: refresh)
                    ToastView.show("已开始后台分析，可继续浏览；完成后点击建议查看", in: window.contentView, seconds: 3)
                    return
                }
            }
        }
        current?.close()
        let sheet = AIAdviceSheet(path: path, kb: kb, context: context)
        current = sheet
        window.beginSheet(sheet.panel) { _ in if current === sheet { current = nil } }
        sheet.start(refresh: refresh)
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
        head.add(ActionButton("", symbol: "xmark", style: .icon, tip: "关闭 AI 分析建议") { [weak self] in self?.close() })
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
        if let parent = panel.sheetParent { parent.endSheet(panel) } else { panel.orderOut(nil) }
    }

    private func start(refresh: Bool) {
        guard context.advisor.configured else { renderSetup(); return }
        if refresh {
            close()
            context.advisor.explain(path, refresh: true)
            ToastView.show("正在后台重新分析，完成后点击建议查看", in: context.window?.contentView, seconds: 3)
        } else if let result = context.advisor.result(for: path) {
            render(result)
        } else if case .failed(let reason) = context.advisor.state(of: path) {
            render(["ok": false, "error": reason])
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

    private func section(_ title: String, _ text: String, code: Bool = false) -> NSView? {
        guard !text.isEmpty else { return nil }
        let label = Label(title, size: 12, color: .secondaryLabelColor)
        label.constrain(width: 96)
        let value = Label.selectable(text, size: 13, color: Theme.ink)
        if code { value.font = .monospacedSystemFont(ofSize: 12, weight: .regular) }
        let row = HStack(spacing: 10, alignment: .firstBaseline)
        row.add(label).add(value)
        return row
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
        let banner = BoxView(fill: Theme.alpha(advice.color, 0.12), radius: 10)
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
        let deletionNote = TrashActions.contains(path) ? "此项目已在废纸篓内，清理会永久删除，无法恢复。" : "AI 判断仅供参考。删除默认移到废纸篓，可以恢复。"
        views.append(Label(blocked ?? (gone != nil ? gone!.label : deletionNote), size: 12, color: Theme.muted, lines: 0))
        setFooter { row in
            row.add(button("在 Finder 中显示", symbol: "arrow.up.forward.square") { [path] in FileActions.reveal(path) })
            row.add(button("复制路径", symbol: "doc.on.doc") { [path] in FileActions.copyPath(path) })
            if blocked == nil && gone == nil {
                let title = path == TrashActions.store.root.path ? "清空废纸篓…" : TrashActions.contains(path) ? "永久删除…" : "删除…"
                row.add(button(title, symbol: "trash", style: .destructive) { [weak self] in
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
    let box = BoxView(fill: Theme.alpha(color, 0.10), radius: 9)
    box.addSubview(label)
    label.pin(to: box, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
    return box
}
