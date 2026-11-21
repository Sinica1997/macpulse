// AI 模型 · 隐私与提示词：说明分析时发送哪些信息，编辑系统 / 用户提示词，并可预览某个路径实际发送的内容。
// 预览只在本机拼出提示词，不会请求任何接口。

import AppKit

final class AIPromptSection: NSView {
    private let backend: SettingsBackendCall
    /// 提示词存储成功（参数是后端返回的完整设置）。
    var onSaved: (([String: Any]) -> Void)?
    var onToast: ((String) -> Void)?
    private(set) var state: AIPromptState?
    private var saving = false
    private var previewSequence = 0

    let systemText = FormTextView("", height: 120)
    let userText = FormTextView("", height: 68)
    let systemTag = Pill("")
    let userTag = Pill("")
    private let warningHolder = VStack(spacing: 0)
    private let format = monoTextBox("")
    let status = FormStatus()
    private(set) var resetButton: ActionButton!
    private(set) var saveButton: ActionButton!
    private(set) var previewButton: ActionButton!
    let previewPath = FormField("~/Library/Caches", placeholder: "文件或文件夹路径")
    let previewOutput = FormTextView("", height: 260, monospaced: true)
    private let resetConfirm = ArmedAction(title: "恢复默认", armedTitle: "再点一次恢复默认")

    init(backend: @escaping SettingsBackendCall) {
        self.backend = backend
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = VStack(spacing: 14)
        stack.add(FormSection("发送给 AI 的内容", tip: "在存储感知、缓存清理等页面分析文件或文件夹时发送", rows: [
            FormRow("路径与名称", description: "主目录显示为 ~"),
            FormRow("类型、大小、近期变化、修改时间"),
            FormRow("子项数量、主要扩展名及最大的 20 个子项", description: "仅文件夹"),
            FormRow("命中的内置清理规则"),
        ], footer: "不包含文件内容。API Key 存储于钥匙串，仅用于请求认证。"))
        warningHolder.isHidden = true
        stack.add(warningHolder)

        systemText.onChange = { [weak self] _ in self?.refreshButtons() }
        userText.onChange = { [weak self] _ in self?.refreshButtons() }
        // 提示词编辑与预览平时用不到：收起，点击再展开
        let editors = VStack(spacing: 12)
        editors.add(AIPromptSection.titled("系统提示词", tag: systemTag, content: systemText, footer: nil))
        editors.add(AIPromptSection.titled("用户提示词", tag: userTag, content: userText,
                                           footer: "{context} 会替换为上方列出的数据。修改仅对之后的分析生效。"))
        editors.add(DisclosureView(title: "输出格式（自动附加）", content: format.box))

        resetButton = ActionButton("恢复默认", tip: "丢弃自定义的提示词，恢复默认内容") { [weak self] in self?.resetPrompt() }
        resetConfirm.button = resetButton
        saveButton = ActionButton("存储", style: .primary) { [weak self] in self?.saveEdited() }
        let actions = HStack(spacing: 8, insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0))
        actions.add(status.label).addSpacer(minimum: 8).add(resetButton).add(saveButton)
        editors.add(actions)
        stack.add(DisclosureView(title: "编辑存储感知的提示词", content: editors))

        previewButton = ActionButton("生成") { [weak self] in self?.generatePreview() }
        // 在路径框里按回车也生成（离开输入框不触发）
        previewPath.field.target = self
        previewPath.field.action = #selector(previewRequested)
        let row = HStack(spacing: 8)
        row.add(previewPath).add(previewButton)
        previewOutput.isEditable = false
        previewOutput.isHidden = true
        let previewBody = VStack(spacing: 8)
        previewBody.add(FormSection(rows: [FormBlock(row, insets: NSEdgeInsets(top: 9, left: 14, bottom: 9, right: 14))],
                                    footer: "查看分析某个路径时实际发送给 AI 的内容。只在本机生成，不会发出请求。")).add(previewOutput)
        stack.add(DisclosureView(title: "预览发送内容", content: previewBody))
        addSubview(stack)
        stack.pin(to: self)
        refreshButtons()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 标题（右侧带状态标签）+ 内容 + 脚注，样式与 FormSection 的标题和脚注一致。
    private static func titled(_ title: String, tag: Pill, content: NSView, footer: String?) -> NSView {
        let head = HStack(spacing: 6, insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 2))
        head.add(Label(title, size: 13, weight: .semibold)).addSpacer().add(tag)
        let block = VStack(spacing: 7)
        block.add(head).add(content)
        if let footer = footer {
            let foot = HStack(insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4))
            foot.add(Label(footer, size: 11.5, color: Theme.muted, lines: 0))
            block.add(foot)
        }
        return block
    }

    /// 编辑框里有尚未存储的修改。
    var isDirty: Bool {
        guard let state = state else { return false }
        return systemText.text != state.system || userText.text != state.user
    }

    /// 采用后端给出的提示词。有尚未存储的修改时不覆盖编辑框，除非 `force`。
    func apply(_ fresh: AIPromptState, force: Bool) {
        let keep = !force && isDirty
        state = fresh
        if !keep {
            systemText.text = fresh.system
            userText.text = fresh.user
        }
        setStateTag(systemTag, fresh.customSystem ? "自定义" : "默认", highlighted: fresh.customSystem)
        setStateTag(userTag, fresh.customUser ? "自定义" : "默认", highlighted: fresh.customUser)
        format.label.set(fresh.format)
        refreshButtons()
    }

    /// 启用的接口使用 HTTP 时的提醒；nil 表示不需要。
    func setWarning(_ text: String?) {
        warningHolder.removeAll()
        if let text = text { warningHolder.add(NoticeView(text, symbol: "exclamationmark.triangle", color: Theme.warning)) }
        warningHolder.isHidden = text == nil
    }

    private func refreshButtons() {
        let ready = state != nil && !saving
        saveButton.isEnabled = ready && isDirty
        resetButton.isEnabled = ready && (state?.custom == true || isDirty)
        previewButton.isEnabled = state != nil
    }

    func saveEdited() {
        save(system: systemText.text, user: userText.text, message: nil)
    }

    /// 恢复默认提示词：会丢弃自定义的内容，再点一次才执行。
    func resetPrompt() {
        guard state != nil, !saving, resetConfirm.confirm() else { return }
        save(system: "", user: "", message: nil)
    }

    private func save(system: String, user: String, message: String?) {
        guard state != nil, !saving else { return }
        saving = true
        status.show("正在存储…")
        refreshButtons()
        backend(["ai", "save-prompt"], ["system": system, "user": user]) { [weak self] result in
            guard let self = self else { return }
            self.saving = false
            guard let fresh = AIPromptState(response: result) else {
                self.status.show("存储失败：" + (result["error"] as? String ?? ""), error: true)
                self.refreshButtons()
                return
            }
            self.status.show("")
            self.resetConfirm.disarm()
            self.apply(fresh, force: true)
            self.onSaved?(result)
            if let message = message { self.onToast?(message) }
        }
    }

    @objc private func previewRequested() { generatePreview() }

    /// 预览：按编辑框里（可能尚未存储）的提示词，拼出分析这个路径时会发送的内容。
    func generatePreview() {
        guard state != nil else { return }
        let path = previewPath.text.trimmingCharacters(in: .whitespaces)
        previewSequence += 1
        let current = previewSequence
        previewOutput.isHidden = false
        previewOutput.text = "正在生成…"
        backend(["ai", "preview", path.isEmpty ? "~/Library/Caches" : path], ["system": systemText.text, "user": userText.text]) { [weak self] result in
            guard let self = self, current == self.previewSequence else { return }
            self.previewOutput.text = AIPromptState.previewText(result)
        }
    }
}
