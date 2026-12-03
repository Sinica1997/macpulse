// “清理规则”和“AI 模型”两个分栏共用的小构件：对话框骨架、需要再点一次的按钮、读取中的占位等。

import AppKit

/// 调用后端的入口（参数、JSON 参数、回调）。分栏默认走 Backend；测试时可以换成假的实现。
typealias SettingsBackendCall = (_ arguments: [String], _ payload: [String: Any]?, _ completion: @escaping ([String: Any]) -> Void) -> Void

let liveSettingsBackend: SettingsBackendCall = { arguments, payload, completion in
    Backend.shared.call(arguments, payload, completion: completion)
}

/// 数据文件的修改标记。分栏每次显示都会被要求“读取最新状态”；文件没有变化时不必为此再启动一次后端。
struct DataFileStamp: Equatable {
    private let parts: [String]

    init(_ names: [String]) {
        parts = names.map { name in
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: dataDir.appendingPathComponent(name).path) else { return "-" }
            let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(modified):\((attributes[.size] as? NSNumber)?.int64Value ?? 0)"
        }
    }

    /// 自定义的清理规则（不存在时使用内置规则）。
    static var rules: DataFileStamp { DataFileStamp(["hints.json"]) }
    /// AI 接口与提示词设置。
    static var aiConfig: DataFileStamp { DataFileStamp(["ai.json"]) }
    /// AI 调用记录所在的数据库。
    static var aiUsage: DataFileStamp { DataFileStamp(["history.db", "history.db-wal"]) }
}

/// 附在主窗口上的表单对话框的骨架：标题、可滚动的内容区、底部按钮栏。
/// 内容加到 `body`，按钮加到 `footer`；内容变化后调用 `relayout()` 重新确定高度。
final class EditorSheetShell {
    let panel: NSPanel
    let body = VStack(spacing: 16)
    let footer = HStack(spacing: 8)
    /// 已经关闭（之后到达的回调不应再改动它）。
    private(set) var isClosed = false
    private let scroll = NSScrollView()
    private let document = FlippedView()
    private var scrollHeight: NSLayoutConstraint!
    private let width: CGFloat
    private weak var parent: NSWindow?
    private var onClose: (() -> Void)?

    init(title: String, width: CGFloat) {
        self.width = width
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 320), styleMask: [.titled], backing: .buffered, defer: true)
        let head = HStack(insets: NSEdgeInsets(top: 16, left: 20, bottom: 12, right: 20))
        head.add(Label(title, size: 15, weight: .semibold)).addSpacer()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        document.addSubview(body)
        body.pin(to: document, insets: NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20))
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
        ])
        scrollHeight = scroll.heightAnchor.constraint(equalToConstant: 120)
        scrollHeight.isActive = true
        footer.edgeInsets = NSEdgeInsets(top: 12, left: 20, bottom: 14, right: 20)
        let root = VStack(spacing: 0)
        root.add(head).add(Divider()).add(scroll).add(Divider()).add(footer)
        let content = NSView()
        content.addSubview(root)
        root.pin(to: content)
        content.widthAnchor.constraint(equalToConstant: width).isActive = true
        panel.contentView = content
        panel.backgroundColor = Theme.page
        panel.autorecalculatesKeyViewLoop = true
    }

    var contentView: NSView { panel.contentView! }

    /// 按内容确定高度；内容太多时在对话框内滚动，不超出主窗口。
    func relayout() {
        guard !isClosed else { return }
        let content = contentView
        content.layoutSubtreeIfNeeded()
        let limit = max(220, (parent?.frame.height ?? 800) - 200)
        let wanted = min(limit, max(60, document.frame.height))
        if abs(scrollHeight.constant - wanted) > 0.5 {
            scrollHeight.constant = wanted
            content.layoutSubtreeIfNeeded()
        }
        panel.setContentSize(NSSize(width: width, height: content.fittingSize.height))
    }

    func present(in window: NSWindow, onClose: @escaping () -> Void) {
        parent = window
        self.onClose = onClose
        relayout()
        window.beginSheet(panel) { [weak self] _ in self?.finish() }
    }

    func close() {
        guard !isClosed else { return }
        if let parent = panel.sheetParent { parent.endSheet(panel) } else { panel.orderOut(nil) }
        finish()
    }

    /// 无论以哪种方式结束，关闭的回调只执行一次。
    private func finish() {
        guard !isClosed else { return }
        isClosed = true
        let handler = onClose
        onClose = nil
        handler?()
    }

    /// 存储期间停用输入框、选择框、开关和按钮（文字标签不受影响）。
    func setControlsEnabled(_ enabled: Bool) {
        func visit(_ view: NSView) {
            if let field = view as? NSTextField {
                if field.isEditable { field.isEnabled = enabled }
            } else if let control = view as? NSControl, control is NSButton || control is NSSwitch {
                control.isEnabled = enabled
            }
            for sub in view.subviews { visit(sub) }
        }
        visit(contentView)
    }
}

/// 会丢弃内容的操作：第一次点按只改按钮上的文字，3 秒内再点一次才执行。
final class ArmedAction {
    weak var button: NSButton?
    private let title: String
    private let armedTitle: String
    private var armedUntil = Date.distantPast

    init(title: String, armedTitle: String) {
        self.title = title
        self.armedTitle = armedTitle
    }

    /// 返回 true 表示这一次点按应当执行。
    func confirm() -> Bool {
        if Date() < armedUntil {
            disarm()
            return true
        }
        armedUntil = Date().addingTimeInterval(3)
        button?.title = armedTitle
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.05) { [weak self] in
            guard let self = self, Date() >= self.armedUntil else { return }
            self.disarm()
        }
        return false
    }

    func disarm() {
        armedUntil = .distantPast
        button?.title = title
    }
}

/// 状态小标签：内置 / 默认用中性色，已修改 / 自定义用提醒色。
func setStateTag(_ pill: Pill, _ text: String, highlighted: Bool) {
    pill.set(text, color: highlighted ? Theme.warningText : Theme.ink2, background: highlighted ? Theme.alpha(Theme.warning, 0.14) : Theme.hover)
}

/// 读取中的占位：转圈和一句说明，居中显示。
func loadingPlaceholder(_ text: String) -> NSView {
    let spinner = NSProgressIndicator()
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.startAnimation(nil)
    let row = HStack(spacing: 8)
    row.add(spinner).add(Label(text, size: 12.5, color: Theme.ink2))
    let box = NSView()
    box.translatesAutoresizingMaskIntoConstraints = false
    box.addSubview(row)
    NSLayoutConstraint.activate([
        row.centerXAnchor.constraint(equalTo: box.centerXAnchor), row.topAnchor.constraint(equalTo: box.topAnchor, constant: 26),
        row.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -26),
    ])
    return box
}

/// 读取失败的提示条，附“重试”按钮。
func failureNotice(_ text: String, retry: @escaping () -> Void) -> NSView {
    NoticeView(text, symbol: "exclamationmark.triangle", color: Theme.critical, trailing: [ActionButton("重试", handler: retry)])
}

/// 圆角分组框，内容按圆角裁切（里面放表格时不会露出直角）。
final class ClippedBox: BoxView {
    override func updateLayer() {
        super.updateLayer()
        layer?.masksToBounds = true
    }
}

/// 两类分析共用的提示词工作区，切换字段时保留各自的编辑内容与滚动位置。
final class AIPromptEditor: NSView {
    let systemText = FormTextView("", height: 248)
    let userText = FormTextView("", height: 248)
    let systemTag = Pill(""), userTag = Pill("")
    private let formatText = FormTextView("", height: 248, monospaced: true)
    private let formatTag = Pill("自动附加", color: Theme.ink2, background: Theme.hover)
    private let help = InfoTip("", label: "提示词说明")
    private let contextNote: String

    init(contextNote: String) {
        self.contextNote = contextNote
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let tabs = SegmentedTabs([("system", "系统提示词"), ("user", "用户提示词"), ("format", "输出格式")], selected: "system") { [weak self] key in
            self?.select(key)
        }
        let toolbar = HStack(spacing: 8)
        toolbar.add(tabs).add(help).addSpacer().add(systemTag).add(userTag).add(formatTag)
        let fields = VStack(spacing: 0)
        fields.add(systemText).add(userText).add(formatText)
        let content = VStack(spacing: 10)
        content.add(toolbar).add(fields)
        addSubview(content)
        content.pin(to: self)
        systemText.textView.setAccessibilityLabel("系统提示词")
        userText.textView.setAccessibilityLabel("用户提示词")
        formatText.textView.setAccessibilityLabel("自动附加的输出格式")
        formatText.isEditable = false
        select("system")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setFormat(_ text: String) { formatText.text = text }

    private func select(_ key: String) {
        systemText.isHidden = key != "system"
        userText.isHidden = key != "user"
        formatText.isHidden = key != "format"
        systemTag.isHidden = key != "system"
        userTag.isHidden = key != "user"
        formatTag.isHidden = key != "format"
        switch key {
        case "user": help.toolTip = contextNote
        case "format": help.toolTip = "分析时自动附加到提示词中，可选中复制。"
        default: help.toolTip = "定义 AI 的分析方式与回答要求。修改对之后的分析生效。"
        }
    }
}

/// 可展开的一段内容：标题行带箭头，点按展开或收起。收起时内容不占位置。
final class DisclosureView: NSView {
    private let button = NSButton(title: "", target: nil, action: nil)
    private let content: NSView
    private var title: String
    private(set) var isOpen: Bool

    init(title: String, content: NSView, open: Bool = false) {
        self.title = title
        self.content = content
        isOpen = open
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        button.isBordered = false
        button.imagePosition = .imageLeading
        button.contentTintColor = Theme.muted
        button.target = self
        button.action = #selector(toggle)
        button.setContentHuggingPriority(.required, for: .horizontal)
        let head = HStack()
        head.add(button).addSpacer()
        let stack = VStack(spacing: 8)
        stack.add(head).add(content)
        addSubview(stack)
        stack.pin(to: self)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setTitle(_ text: String) {
        guard text != title else { return }
        title = text
        refresh()
    }

    /// 展开或收起后调用（例如展开时才读取内容）。
    var onToggle: ((Bool) -> Void)?

    func setOpen(_ open: Bool) {
        guard open != isOpen else { return }
        isOpen = open
        refresh()
        onToggle?(open)
    }

    @objc private func toggle() { setOpen(!isOpen) }

    private func refresh() {
        button.image = .symbol(isOpen ? "chevron.down" : "chevron.right", size: 10, weight: .semibold)
        button.attributedTitle = NSAttributedString(string: " " + title, attributes: [.foregroundColor: Theme.ink2, .font: Theme.font(12.5)])
        content.isHidden = !isOpen
    }

    override func resetCursorRects() { addCursorRect(convert(button.bounds, from: button), cursor: .pointingHand) }
}
