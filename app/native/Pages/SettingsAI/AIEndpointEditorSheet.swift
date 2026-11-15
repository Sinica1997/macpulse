// 添加或编辑一个 AI 接口的对话框。
// 对话框里改的是草稿：点“存储”并且后端保存成功之后，已保存的设置才会改变；取消或失败都不影响现有接口。
// API Key 用密码框输入，不会回显已保存的 Key——留空表示保留钥匙串里现有的。

import AppKit

final class AIEndpointEditorSheet {
    private static var current: AIEndpointEditorSheet?
    private static let controlWidth: CGFloat = 360

    let shell: EditorSheetShell
    private let backend: SettingsBackendCall
    private let editing: Bool
    private let builtin: AIEndpoint?
    private(set) var draft: AIEndpoint
    private(set) var models: [String] = []
    private var saving = false
    private var fetching = false
    private var testing = false

    /// 提交草稿（`removing` 为 true 表示移除这个接口）。完成后回调是否成功；失败时附说明，对话框保持打开。
    var onCommit: ((_ draft: AIEndpoint, _ removing: Bool, _ completion: @escaping (_ ok: Bool, _ message: String) -> Void) -> Void)?
    var onClose: (() -> Void)?

    let nameField: FormField
    let baseField: FormField
    let keyField: FormField
    let modelField: FormField
    let catalogField: FormField
    let proxyField: FormField
    private(set) var protocolPopup: PopupSelect!
    private(set) var modelPopup: PopupSelect!
    private(set) var enabledSwitch: ToggleSwitch!
    private(set) var keyRow: FormRow!
    private(set) var modelsButton: ActionButton!
    private(set) var testButton: ActionButton!
    private(set) var saveButton: ActionButton!
    private(set) var cancelButton: ActionButton!
    private(set) var removeButton: ActionButton?
    private(set) var presetButton: ActionButton?
    let catalogStatus = Label("", size: 11.5, color: Theme.muted, lines: 0)
    let testStatus = Label("", size: 11.5, color: Theme.muted, lines: 0)
    let status = Label("", size: 11.5, color: Theme.muted, lines: 0)
    private let removeConfirm = ArmedAction(title: "移除 API", armedTitle: "再点一次移除")

    /// `endpoint` 为 nil 表示新增；`builtin` 不为 nil 时提供“使用默认 API”。
    init(endpoint: AIEndpoint?, builtin: AIEndpoint?, backend: @escaping SettingsBackendCall) {
        editing = endpoint != nil
        self.builtin = endpoint == nil ? builtin : nil
        self.backend = backend
        var start = endpoint ?? AIEndpoint.blank
        start.apiKey = ""                       // 草稿从不带入 Key：只有本次输入的才会提交
        draft = start
        shell = EditorSheetShell(title: endpoint == nil ? "添加 API" : "编辑 API", width: 600)
        let width = AIEndpointEditorSheet.controlWidth
        nameField = FormField("", placeholder: "例如：日常分析", width: width)
        baseField = FormField("", placeholder: "https://api.example.com/v1", width: width)
        keyField = FormField("", width: width, secure: true)
        modelField = FormField("", placeholder: "选择或输入模型 ID", width: width)
        catalogField = FormField("", placeholder: "留空使用 API Base URL + /models", width: width)
        proxyField = FormField("", placeholder: "可选，例如 http://127.0.0.1:7890", width: width)
        for (field, label) in [(nameField, "名称"), (baseField, "API Base URL"), (keyField, "API Key"), (modelField, "模型"),
                               (catalogField, "模型列表地址"), (proxyField, "代理")] {
            field.field.setAccessibilityLabel(label)
        }

        nameField.onInput = { [weak self] text in self?.draft.name = text }
        baseField.onInput = { [weak self] text in self?.draft.baseURL = text }
        keyField.onInput = { [weak self] text in self?.draft.apiKey = text }
        modelField.onInput = { [weak self] text in self?.draft.model = text }
        catalogField.onInput = { [weak self] text in self?.draft.modelCatalogURL = text }
        proxyField.onInput = { [weak self] text in self?.draft.proxy = text }
        protocolPopup = PopupSelect(AIEndpoint.protocols, selected: draft.wireAPI, small: false) { [weak self] value in self?.draft.wireAPI = value }
        modelPopup = PopupSelect([], selected: "", small: false) { [weak self] value in
            // 只有主动选择才会改动模型；获取列表本身不改
            guard let self = self, !value.isEmpty else { return }
            self.draft.model = value
            self.modelField.text = value
        }
        modelPopup.isHidden = true
        enabledSwitch = ToggleSwitch(draft.enabled, label: "启用此 API", small: false) { [weak self] on in self?.draft.enabled = on }
        modelsButton = ActionButton("获取模型列表") { [weak self] in self?.fetchModels() }
        testButton = ActionButton("测试连接") { [weak self] in self?.testConnection() }

        if self.builtin != nil {
            let button = ActionButton("使用默认 API") { [weak self] in self?.useBuiltin() }
            presetButton = button
            shell.body.add(FormSection(rows: [FormRow("快速填写", description: "也可以在下方填写其他 API 服务。", controls: [button])]))
        }
        let catalogTools = HStack(spacing: 8)
        catalogTools.add(catalogStatus).addSpacer(minimum: 4).add(modelsButton)
        let catalog = VStack(spacing: 8)
        catalog.add(modelPopup).add(catalogTools)
        catalog.constrain(width: width)
        let testRow = HStack(spacing: 12)
        testRow.add(testStatus).addSpacer(minimum: 4).add(testButton)
        keyRow = FormRow("API Key", description: "仅存入 macOS 钥匙串。", controls: [keyField])
        shell.body.add(FormSection(rows: [
            FormRow("名称", controls: [nameField]),
            FormRow("接口协议", controls: [protocolPopup]),
            FormRow("API Base URL", description: "根据协议自动补全请求路径", controls: [baseField]),
            keyRow,
            FormRow("模型", description: "模型列表来自当前接口；也可手动输入模型 ID", controls: [modelField]),
            FormRow("可用模型", controls: [catalog]),
            FormRow("模型列表地址", controls: [catalogField]),
            FormRow("代理", description: "仅支持 HTTP 代理", controls: [proxyField]),
            FormRow("启用", controls: [enabledSwitch]),
            FormBlock(testRow, insets: NSEdgeInsets(top: 9, left: 14, bottom: 9, right: 14)),
        ]))

        if editing {
            let button = ActionButton("移除 API", style: .destructive, tip: "移除这个接口，并从钥匙串删除它的 Key") { [weak self] in
                guard let self = self, self.removeConfirm.confirm() else { return }
                self.commit(removing: true)
            }
            removeConfirm.button = button
            removeButton = button
            shell.footer.add(button)
        }
        shell.footer.add(status)
        shell.footer.addSpacer(minimum: 8)
        cancelButton = ActionButton("取消") { [weak self] in
            guard let self = self, !self.saving else { return }
            self.close()
        }
        cancelButton.keyEquivalent = "\u{1b}"
        saveButton = ActionButton("存储", style: .primary) { [weak self] in self?.commit(removing: false) }
        saveButton.keyEquivalent = "\r"
        shell.footer.add(cancelButton).add(saveButton)
        fill()
    }

    func present(in window: NSWindow) {
        AIEndpointEditorSheet.current?.close()
        AIEndpointEditorSheet.current = self
        shell.panel.initialFirstResponder = nameField.field
        shell.present(in: window) { [weak self] in
            // 放开对本对象的最后一个引用之前先留住它，保证关闭的回调一定送达
            guard let self = self else { return }
            if AIEndpointEditorSheet.current === self { AIEndpointEditorSheet.current = nil }
            self.onClose?()
        }
    }

    func close() { shell.close() }

    /// 把草稿的内容填入各个控件。
    private func fill() {
        nameField.text = draft.name
        baseField.text = draft.baseURL
        keyField.text = draft.apiKey
        keyField.field.placeholderString = draft.hasKey ? "已配置，留空保持不变" : "填写 API 凭据"
        keyRow.setDescription(draft.hasKey ? "已存于钥匙串，留空保留现有 Key。" : "仅存入 macOS 钥匙串。")
        modelField.text = draft.model
        catalogField.text = draft.modelCatalogURL
        proxyField.text = draft.proxy
        protocolPopup.setItems(AIEndpoint.protocols, selected: draft.wireAPI)
        enabledSwitch.isOn = draft.enabled
        fillModels()
    }

    private func fillModels() {
        let items = [(value: "", title: "选择模型（\(models.count) 个）")] + models.map { (value: $0, title: $0) }
        modelPopup.setItems(items, selected: models.contains(draft.model) ? draft.model : "")
        let hidden = models.isEmpty
        if modelPopup.isHidden != hidden {
            modelPopup.isHidden = hidden
            shell.relayout()
        }
    }

    /// 输入法正在组字时，输入框的回调可能还没到：提交前以控件里的内容为准。
    private func syncDraft() {
        draft.name = nameField.text
        draft.baseURL = baseField.text
        draft.apiKey = keyField.text
        draft.model = modelField.text
        draft.modelCatalogURL = catalogField.text
        draft.proxy = proxyField.text
        draft.wireAPI = protocolPopup.selectedValue.isEmpty ? draft.wireAPI : protocolPopup.selectedValue
        draft.enabled = enabledSwitch.isOn
    }

    /// 用内置的默认接口填写草稿（Key 仍需自己填写）。
    func useBuiltin() {
        guard let builtin = builtin, !saving else { return }
        draft = builtin.asDraft
        models = []
        catalogStatus.set("")
        testStatus.set("")
        fill()
        shell.relayout()
    }

    private func setSaving(_ on: Bool) {
        saving = on
        shell.setControlsEnabled(!on)
        modelsButton.isEnabled = !on && !fetching
        testButton.isEnabled = !on && !testing
    }

    /// 向接口查询可用的模型。只更新可选列表，不改动已填写的模型。
    func fetchModels() {
        guard !fetching, !saving else { return }
        syncDraft()
        fetching = true
        modelsButton.isEnabled = false
        catalogStatus.set("正在获取…", color: Theme.muted)
        backend(["ai", "models"], draft.payload) { [weak self] result in
            guard let self = self else { return }
            self.fetching = false
            self.modelsButton.isEnabled = !self.saving
            guard result["ok"] as? Bool == true else {
                self.catalogStatus.set(result["error"] as? String ?? "获取失败，可直接输入模型 ID", color: Theme.critical)
                self.shell.relayout()
                return
            }
            self.models = result["models"] as? [String] ?? []
            self.fillModels()
            self.catalogStatus.set(self.models.isEmpty ? "接口没有返回可用模型，可直接输入模型 ID" : "\(self.models.count) 个可用模型", color: Theme.muted)
            self.shell.relayout()
        }
    }

    /// 用草稿的内容发一次最小的请求，确认接口可用。
    func testConnection() {
        guard !testing, !saving else { return }
        syncDraft()
        testing = true
        testButton.isEnabled = false
        testStatus.set("正在测试…", color: Theme.muted)
        backend(["ai", "test"], draft.payload) { [weak self] result in
            guard let self = self else { return }
            self.testing = false
            self.testButton.isEnabled = !self.saving
            if result["ok"] as? Bool == true {
                self.testStatus.set("连接成功 · \((result["latency_ms"] as? NSNumber)?.intValue ?? 0) 毫秒", color: Theme.good)
            } else {
                var text = "连接失败：" + (result["error"] as? String ?? "未知错误")
                if let url = result["url"] as? String, !url.isEmpty { text += "\n请求地址：" + url }
                self.testStatus.set(text, color: Theme.critical)
            }
            self.shell.relayout()
        }
    }

    /// 存储或移除。成功后关闭；失败时保留草稿并显示原因。
    func commit(removing: Bool) {
        guard !saving else { return }
        syncDraft()
        setSaving(true)
        status.set("正在存储…", color: Theme.muted)
        guard let onCommit = onCommit else { setSaving(false); return }
        onCommit(draft, removing) { [weak self] ok, message in
            guard let self = self else { return }
            self.setSaving(false)
            if ok {
                self.close()
            } else {
                self.status.set(message, color: Theme.critical)
                self.shell.relayout()
            }
        }
    }
}
