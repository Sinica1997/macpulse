// AI 模型 · 隐私与提示词：说明分析时发送哪些信息，编辑系统 / 用户提示词，并可预览某个路径实际发送的内容。
// 预览只在本机拼出提示词，不会请求任何接口。

import AppKit

final class AIPromptSection: NSView {
    private let backend: SettingsBackendCall
    let scope: String
    /// 提示词存储成功（参数是后端返回的完整设置）。
    var onSaved: (([String: Any]) -> Void)?
    var onToast: ((String) -> Void)?
    private(set) var state: AIPromptState?
    private var saving = false
    private var previewSequence = 0

    private let editor: AIPromptEditor
    var systemText: FormTextView { editor.systemText }
    var userText: FormTextView { editor.userText }
    let status = FormStatus()
    private(set) var resetButton: ActionButton!
    private(set) var saveButton: ActionButton!
    private(set) var previewButton: ActionButton!
    let previewPath = FormField("~/Library/Caches", placeholder: "文件或文件夹路径")
    let previewOutput = FormTextView("", height: 260, monospaced: true)
    private let resetConfirm = ArmedAction(title: "恢复默认", armedTitle: "确认丢弃自定义提示词")

    init(backend: @escaping SettingsBackendCall, scope: String = "storage") {
        self.backend = backend
        self.scope = scope
        self.editor = AIPromptEditor(contextNote: "{context} 会替换为此场景的分析数据。修改仅对之后的分析生效。")
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = VStack(spacing: 20)
        stack.add(FormSection("发送给 AI 的内容", rows: [
            FormRow(AIAnalysisScene.dataDescription(scope)),
        ], footer: "API Key 存储于钥匙串，仅用于请求认证。"))
        systemText.onChange = { [weak self] _ in self?.refreshButtons() }
        userText.onChange = { [weak self] _ in self?.refreshButtons() }
        resetButton = ActionButton("恢复默认", tip: "丢弃自定义的提示词，恢复默认内容") { [weak self] in self?.resetPrompt() }
        resetConfirm.button = resetButton
        saveButton = ActionButton("存储", style: .primary) { [weak self] in self?.saveEdited() }
        let actions = HStack(spacing: 8)
        status.label.setContentCompressionResistancePriority(SettingsLayout.wrapPriority, for: .horizontal)
        actions.add(status.label).addSpacer(minimum: 8).add(resetButton).add(saveButton)
        stack.add(FormSection("提示词", rows: [FormBlock(editor), FormBlock(actions)]))

        previewButton = ActionButton("生成预览") { [weak self] in self?.generatePreview() }
        previewPath.field.setAccessibilityLabel("预览文件或文件夹路径")
        previewOutput.textView.setAccessibilityLabel("文件分析请求预览")
        // 在路径框里按回车也生成（离开输入框不触发）
        previewPath.field.target = self
        previewPath.field.action = #selector(previewRequested)
        let row = HStack(spacing: 8)
        row.add(previewPath).add(previewButton)
        previewOutput.isEditable = false
        previewOutput.isHidden = true
        let previewBody = VStack(spacing: 10)
        previewBody.add(row).add(previewOutput)
        if AIAnalysisScene.pathScopes.contains(scope) {
            stack.add(FormSection("请求预览", tip: "按当前提示词与路径在本机生成，展示分析时发送给 AI 的内容。", rows: [FormBlock(previewBody)]))
        }
        addSubview(stack)
        stack.pin(to: self)
        refreshButtons()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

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
        editor.setFormat(fresh.format)
        refreshButtons()
    }

    private func refreshButtons() {
        let ready = state != nil && !saving
        saveButton.isEnabled = ready && isDirty
        resetButton.isEnabled = ready && (state?.custom == true || isDirty)
        previewButton.isEnabled = state != nil
        for (tag, dirty, custom) in [(editor.systemTag, systemText.text != state?.system, state?.customSystem == true),
                                     (editor.userTag, userText.text != state?.user, state?.customUser == true)] {
            setStateTag(tag, dirty && state != nil ? "未存储" : custom ? "自定义" : "默认", highlighted: dirty && state != nil)
        }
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
        backend(["ai", scope == "storage" ? "save-prompt" : "save-scene"], ["scope": scope, "system": system, "user": user]) { [weak self] result in
            guard let self = self else { return }
            self.saving = false
            guard let fresh = AIPromptState(response: result, scope: self.scope) else {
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
        backend(["ai", "preview", path.isEmpty ? "~/Library/Caches" : path], ["scope": scope, "system": systemText.text, "user": userText.text]) { [weak self] result in
            guard let self = self, current == self.previewSequence else { return }
            self.previewOutput.text = AIPromptState.previewText(result)
        }
    }
}
