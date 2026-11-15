// 编辑一条清理规则的对话框：名称、分类、路径、说明、启用状态，以及随输入更新的命中预览。
// “完成”只把修改放回规则列表，仍需在分栏里点“存储”才会写入。

import AppKit

final class RuleEditorSheet {
    private static var current: RuleEditorSheet?
    private static let controlWidth: CGFloat = 330

    let shell: EditorSheetShell
    private let editing: Bool
    private(set) var draft: CleanupRule
    private let minimumMB: Double
    private let problem: (CleanupRule) -> String?
    private let preview: (CleanupRule) -> RulePreview
    /// 点“完成”且检查通过：参数是整理后的规则。
    var onDone: ((CleanupRule) -> Void)?
    var onDelete: (() -> Void)?
    var onClose: (() -> Void)?

    let nameField: FormField
    let pathField: FormField
    let noteText: FormTextView
    private(set) var categoryPopup: PopupSelect!
    private(set) var enabledSwitch: ToggleSwitch!
    private(set) var doneButton: ActionButton!
    private(set) var deleteButton: ActionButton?
    let message = Label("", size: 12, color: Theme.critical, lines: 0)
    let previewSummary = Label("", size: 12.5, color: Theme.ink, lines: 0)
    private let previewList = VStack(spacing: 3)

    /// `rule` 为 nil 表示新增。`problem` 返回不能保存的原因；`preview` 给出草稿的命中情况。
    init(rule: CleanupRule?, categories: [String], minimumMB: Double,
         problem: @escaping (CleanupRule) -> String?, preview: @escaping (CleanupRule) -> RulePreview) {
        editing = rule != nil
        draft = rule ?? CleanupRule()
        self.minimumMB = minimumMB
        self.problem = problem
        self.preview = preview
        shell = EditorSheetShell(title: rule == nil ? "添加规则" : "编辑规则", width: 560)
        let width = RuleEditorSheet.controlWidth
        nameField = FormField(draft.name, placeholder: "例如：npm 缓存", width: width)
        pathField = FormField(draft.path, placeholder: "例如 ~/Library/Caches/Homebrew", width: width, monospaced: true)
        noteText = FormTextView(draft.note, height: 62)
        noteText.constrain(width: width)
        nameField.field.setAccessibilityLabel("名称")
        pathField.field.setAccessibilityLabel("路径")
        noteText.textView.setAccessibilityLabel("说明")
        nameField.onInput = { [weak self] text in
            self?.draft.name = text
            self?.message.set("")
        }
        pathField.onInput = { [weak self] text in
            self?.draft.path = text
            self?.message.set("")
            self?.refreshPreview()
        }
        noteText.onChange = { [weak self] text in self?.draft.note = text }
        let names = categories.contains(draft.category) ? categories : categories + [draft.category]
        categoryPopup = PopupSelect(names.map { (value: $0, title: $0) }, selected: draft.category, small: false) { [weak self] value in
            self?.draft.category = value
        }
        enabledSwitch = ToggleSwitch(draft.enabled, label: "启用此规则", small: false) { [weak self] on in
            self?.draft.enabled = on
            self?.refreshPreview()
        }
        shell.body.add(FormSection(rows: [
            FormRow("名称", controls: [nameField]),
            FormRow("分类", controls: [categoryPopup]),
            FormRow("路径", description: "* 匹配任意部分，例如 */node_modules", controls: [pathField]),
            FormRow("说明", description: "可选，分析时提供给 AI 参考", controls: [noteText]),
            FormRow("启用", controls: [enabledSwitch]),
        ]))
        // 预览区定高：输入时内容在变，但对话框不跟着跳动
        let previewBox = VStack(spacing: 6)
        previewBox.add(previewSummary).add(previewList)
        let holder = NSView()
        holder.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(previewBox)
        NSLayoutConstraint.activate([
            previewBox.topAnchor.constraint(equalTo: holder.topAnchor), previewBox.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
            previewBox.trailingAnchor.constraint(equalTo: holder.trailingAnchor), previewBox.bottomAnchor.constraint(lessThanOrEqualTo: holder.bottomAnchor),
            holder.heightAnchor.constraint(equalToConstant: 124),
        ])
        shell.body.add(FormSection("命中预览", tip: "按最近一次扫描的结果估算。按顺序第一条命中的规则生效，所以排在前面的规则会优先认领。",
                                   rows: [FormBlock(holder)]))

        if editing {
            let button = ActionButton("删除规则", style: .destructive, tip: "从列表中移除这条规则（存储后生效）") { [weak self] in
                // 关闭会释放对本对象的最后一个引用：先留住它，再通知删除
                guard let self = self else { return }
                self.close()
                self.onDelete?()
            }
            deleteButton = button
            shell.footer.add(button)
        }
        shell.footer.add(message)
        shell.footer.addSpacer(minimum: 8)
        let cancel = ActionButton("取消") { [weak self] in self?.close() }
        cancel.keyEquivalent = "\u{1b}"
        doneButton = ActionButton(editing ? "完成" : "添加", style: .primary) { [weak self] in self?.done() }
        doneButton.keyEquivalent = "\r"
        shell.footer.add(cancel).add(doneButton)
        refreshPreview()
    }

    func present(in window: NSWindow) {
        RuleEditorSheet.current?.close()
        RuleEditorSheet.current = self
        shell.panel.initialFirstResponder = nameField.field
        shell.present(in: window) { [weak self] in
            // 放开对本对象的最后一个引用之前先留住它，保证关闭的回调一定送达
            guard let self = self else { return }
            if RuleEditorSheet.current === self { RuleEditorSheet.current = nil }
            self.onClose?()
        }
    }

    func close() { shell.close() }

    /// 检查并交回规则；有问题时在对话框里说明，不关闭。
    func done() {
        draft.name = nameField.text
        draft.path = pathField.text
        draft.note = noteText.text
        if let reason = problem(draft) {
            message.set(reason)
            shell.relayout()
            return
        }
        let rule = draft.tidied
        close()
        onDone?(rule)
    }

    private func refreshPreview() {
        previewList.removeAll()
        var text = ""
        var color = Theme.ink2
        switch preview(draft) {
        case .needsPath: text = "填写路径后，这里会显示它在最近一次扫描中命中的文件夹。"
        case .invalidPattern:
            text = "路径里的方括号范围无效（例如 [z-a]），无法匹配。"
            color = Theme.critical
        case .disabled: text = "规则已停用，不参与匹配。"
        case .noScan: text = "还没有扫描数据，暂时无法预览。"
        case .none:
            text = "未命中：最近一次扫描里没有不小于 \(RuleForm.megabytesText(minimumMB)) MB 的匹配文件夹，或者它们已被排在前面的规则命中。"
        case .hit(let hit):
            text = "命中 \(hit.count) 项 · \(formatBytes(hit.kb * 1024))"
            color = Theme.ink
            let shown = hit.top.prefix(4)
            for match in shown {
                let path = Label(displayPath(match.path), size: 11.5, color: Theme.ink2)
                path.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
                path.lineBreakMode = .byTruncatingMiddle
                path.toolTip = match.path
                let size = Label(formatBytes(match.kb * 1024), size: 11.5, color: Theme.muted, digits: true)
                size.setContentCompressionResistancePriority(.required, for: .horizontal)
                size.setContentHuggingPriority(.required, for: .horizontal)
                let row = HStack(spacing: 10)
                row.add(path).addSpacer(minimum: 8).add(size)
                previewList.add(row)
            }
            var rest: [String] = []
            if hit.top.count > shown.count { rest.append("另有 \(hit.top.count - shown.count) 项未列出") }
            if hit.count > hit.top.count { rest.append("\(hit.count - hit.top.count) 项位于其他命中项内部，大小不重复计算") }
            if !rest.isEmpty { previewList.add(Label(rest.joined(separator: "；"), size: 11.5, color: Theme.muted)) }
        }
        previewSummary.set(text, color: color)
    }
}
