// 设置界面的构件：仿 macOS「系统设置」的分组列表。
// FormSection 是一个分组（标题 + 圆角分组框 + 脚注），FormRow 是其中一行（左侧名称与说明，右侧控件）。

import AppKit

/// 拖动时更新读数，松开后只保存一次；键盘调整同样会提交。
final class FormSlider: NSView {
    private final class TrackingSlider: NSSlider {
        private(set) var tracking = false
        var onEndTracking: (() -> Void)?

        override func mouseDown(with event: NSEvent) {
            tracking = true
            super.mouseDown(with: event)
            tracking = false
            onEndTracking?()
        }
    }

    private let slider = TrackingSlider()
    private let reading = Label("", size: 12.5, color: Theme.ink2, digits: true)
    private let format: (Double) -> String
    var onCommit: ((Double) -> Void)?
    var isTracking: Bool { slider.tracking }
    var value: Double {
        get { slider.doubleValue.rounded() }
        set { slider.doubleValue = newValue; updateReading() }
    }

    init(_ value: Double, range: ClosedRange<Double>, label: String, format: @escaping (Double) -> String) {
        self.format = format
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        slider.minValue = range.lowerBound
        slider.maxValue = range.upperBound
        slider.doubleValue = value
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(changed)
        slider.setAccessibilityLabel(label)
        slider.constrain(width: 130)
        slider.onEndTracking = { [weak self] in
            guard let self = self else { return }
            self.onCommit?(self.value)
        }
        reading.alignment = .right
        reading.constrain(width: 42)
        let row = HStack(spacing: 8)
        row.add(slider).add(reading)
        addSubview(row)
        row.pin(to: self)
        updateReading()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func updateReading() { reading.set(format(value)) }

    @objc private func changed() {
        updateReading()
        if !slider.tracking { onCommit?(value) }
    }
}

/// 一行：左边是名称和说明，右边是控件。
final class FormRow: NSView {
    let titleLabel: Label
    let descriptionLabel: Label
    let controls = HStack(spacing: 8)

    init(_ title: String, description: String? = nil, tip: String? = nil, controls views: [NSView] = []) {
        titleLabel = Label(title, size: 13)
        descriptionLabel = Label(description ?? "", size: 11.5, color: Theme.muted, lines: 0)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        descriptionLabel.isHidden = (description ?? "").isEmpty
        let texts = VStack(spacing: 2)
        if let tip = tip, !tip.isEmpty {
            let heading = HStack(spacing: 5)
            heading.add(titleLabel).add(InfoTip(tip, label: title + "说明"))
            texts.add(heading, fill: false)
        } else {
            texts.add(titleLabel, fill: false)
        }
        texts.add(descriptionLabel)
        texts.setContentHuggingPriority(.defaultLow, for: .horizontal)
        controls.add(views)
        controls.setContentHuggingPriority(.required, for: .horizontal)
        controls.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = HStack(spacing: 16)
        row.add(texts).add(controls)
        addSubview(row)
        row.pin(to: self, insets: NSEdgeInsets(top: 9, left: 14, bottom: 9, right: 14))
        heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setDescription(_ text: String) {
        descriptionLabel.set(text)
        descriptionLabel.isHidden = text.isEmpty
    }
}

/// 分组框里的自由内容（留出与行一致的内边距）。
final class FormBlock: NSView {
    init(_ content: NSView, insets: NSEdgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        content.pin(to: self, insets: insets)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 分组：标题（可附说明图标和右侧控件）+ 圆角分组框（行之间是细分隔线）+ 脚注。
final class FormSection: NSView {
    private let group = BoxView(fill: Theme.surface, stroke: Theme.border, radius: 10)
    private let rowsStack = VStack(spacing: 0)
    let footerLabel = Label("", size: 11.5, color: Theme.muted, lines: 0)
    private let outer = VStack(spacing: 7)

    init(_ title: String? = nil, tip: String? = nil, trailing: [NSView] = [], rows: [NSView] = [], footer: String? = nil) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        if let title = title, !title.isEmpty {
            let head = HStack(spacing: 6, insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 2))
            head.add(Label(title, size: 13, weight: .semibold))
            if let tip = tip { head.add(InfoTip(tip, label: title + "说明")) }
            head.addSpacer()
            head.add(trailing)
            outer.add(head)
        }
        group.addSubview(rowsStack)
        rowsStack.pin(to: group)
        outer.add(group)
        footerLabel.set(footer ?? "")
        footerLabel.isHidden = (footer ?? "").isEmpty
        let foot = HStack(insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4))
        foot.add(footerLabel)
        outer.add(foot)
        foot.isHidden = footerLabel.isHidden
        addSubview(outer)
        outer.pin(to: self)
        setRows(rows)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setRows(_ rows: [NSView]) {
        rowsStack.removeAll()
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let line = Divider()
                let holder = NSView()
                holder.translatesAutoresizingMaskIntoConstraints = false
                holder.addSubview(line)
                NSLayoutConstraint.activate([
                    line.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 14), line.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
                    line.topAnchor.constraint(equalTo: holder.topAnchor), line.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
                ])
                rowsStack.add(holder)
            }
            rowsStack.add(row)
        }
        group.isHidden = rows.isEmpty
    }

    func setFooter(_ text: String, color: NSColor = Theme.muted) {
        footerLabel.set(text, color: color)
        footerLabel.isHidden = text.isEmpty
        footerLabel.superview?.isHidden = text.isEmpty
    }
}

/// 单行输入框。`onCommit` 在按回车或离开输入框时触发；`onInput` 在每次输入时触发。
final class FormField: NSView, NSTextFieldDelegate {
    let field: NSTextField
    var onInput: ((String) -> Void)?
    var onCommit: ((String) -> Void)?
    private var committed: String

    init(_ value: String = "", placeholder: String = "", width: CGFloat? = nil, secure: Bool = false, monospaced: Bool = false,
         alignment: NSTextAlignment = .left) {
        field = secure ? NSSecureTextField() : NSTextField()
        committed = value
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        field.stringValue = value
        field.placeholderString = placeholder
        field.font = monospaced ? .monospacedSystemFont(ofSize: 12, weight: .regular) : Theme.digits(13)
        field.alignment = alignment
        field.bezelStyle = .roundedBezel
        field.delegate = self
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        addSubview(field)
        field.pin(to: self)
        if let width = width { widthAnchor.constraint(equalToConstant: width).isActive = true }
        else { setContentHuggingPriority(.defaultLow, for: .horizontal) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var text: String {
        get { field.stringValue }
        set { field.stringValue = newValue; committed = newValue }
    }

    var isEnabled: Bool {
        get { field.isEnabled }
        set { field.isEnabled = newValue }
    }

    /// 标出取值不合法（红色文字）。
    var invalid = false { didSet { field.textColor = invalid ? Theme.critical : Theme.ink } }

    func controlTextDidChange(_ notification: Notification) { onInput?(field.stringValue) }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard field.stringValue != committed else { return }
        committed = field.stringValue
        onCommit?(field.stringValue)
    }
}

/// 多行文字编辑（提示词、规则说明等）。
final class FormTextView: NSView, NSTextViewDelegate {
    let textView = NSTextView()
    private let scroll = NSScrollView()
    var onChange: ((String) -> Void)?

    init(_ value: String = "", height: CGFloat = 120, monospaced: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        textView.string = value
        textView.font = monospaced ? .monospacedSystemFont(ofSize: 12, weight: .regular) : Theme.font(13)
        textView.textColor = Theme.ink
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.allowsUndo = true
        textView.delegate = self
        textView.textContainerInset = NSSize(width: 6, height: 7)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.drawsBackground = false
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let box = BoxView(fill: Theme.surface, stroke: Theme.border, radius: 7)
        addSubview(box)
        box.pin(to: self)
        box.addSubview(scroll)
        scroll.pin(to: box, insets: NSEdgeInsets(top: 1, left: 1, bottom: 1, right: 1))
        heightAnchor.constraint(equalToConstant: height).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var text: String {
        get { textView.string }
        set { if textView.string != newValue { textView.string = newValue } }
    }

    var isEditable: Bool {
        get { textView.isEditable }
        set { textView.isEditable = newValue }
    }

    func textDidChange(_ notification: Notification) { onChange?(textView.string) }
}

/// 存储状态的小字（“正在存储…”、错误说明）。
final class FormStatus {
    let label: Label = {
        let label = Label("", size: 11.5, color: Theme.muted, lines: 0)
        label.isHidden = true
        return label
    }()
    private var sequence = 0

    func show(_ text: String, error: Bool = false) {
        label.set(text, color: error ? Theme.critical : Theme.muted)
        label.isHidden = text.isEmpty
    }

    func begin() -> Int {
        sequence += 1
        show("正在存储…")
        return sequence
    }

    /// 只有最后一次保存的结果才更新文字。
    func finish(_ token: Int, ok: Bool, message: String) {
        guard token == sequence else { return }
        show(ok ? "" : "存储失败：" + message, error: !ok)
    }
}
