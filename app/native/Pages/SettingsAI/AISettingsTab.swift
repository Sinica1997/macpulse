// 设置 · AI 模型：接口管理（添加、编辑、启用、顺序）、调用方式、使用统计，以及隐私与提示词。
// 接口的每次改动都立即交给后端保存；界面只在保存成功后才换成新的内容。

import AppKit

/// 接口列表里的一行：名称、摘要（模型 · 主机）、启用开关、顺序和编辑按钮。
final class AIEndpointRow: NSView {
    let toggle: ToggleSwitch
    let editButton: ActionButton
    private(set) var upButton: ActionButton?
    private(set) var downButton: ActionButton?

    init(_ endpoint: AIEndpoint, index: Int, count: Int, onToggle: @escaping (Bool) -> Void, onMove: @escaping (Int) -> Void, onEdit: @escaping () -> Void) {
        let title = endpoint.title(at: index)
        let state = Label(endpoint.enabled ? "已启用" : "已停用", size: 12, color: Theme.ink2)
        toggle = ToggleSwitch(endpoint.enabled, label: "\(endpoint.name.isEmpty ? "API" : endpoint.name) 启用状态") { [weak state] on in
            state?.set(on ? "已启用" : "已停用")         // 文字立即跟上开关；保存失败时整行会按已保存的状态重画
            onToggle(on)
        }
        editButton = ActionButton("编辑…", handler: onEdit)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let name = Label(title, size: 13, weight: .medium)
        name.toolTip = title
        // 名称比摘要更不容易被截断，但仍让位于窗口大小
        name.setContentCompressionResistancePriority(.init(400), for: .horizontal)
        name.widthAnchor.constraint(lessThanOrEqualToConstant: 180).isActive = true
        let summary = Label(endpoint.summary, size: 12, color: Theme.ink2)
        summary.toolTip = endpoint.summary
        state.setContentCompressionResistancePriority(.required, for: .horizontal)
        state.setContentHuggingPriority(.required, for: .horizontal)
        let row = HStack(spacing: 12)
        row.add(name).add(summary).addSpacer(minimum: 4).add(state).add(toggle)
        if count > 1 {
            // 顺序调用时排在前面的接口优先
            let up = ActionButton("", symbol: "arrow.up", style: .icon, tip: "上移：顺序调用时优先使用排在前面的 API") { onMove(-1) }
            let down = ActionButton("", symbol: "arrow.down", style: .icon, tip: "下移") { onMove(1) }
            up.isEnabled = index > 0
            down.isEnabled = index < count - 1
            for button in [up, down] { button.constrain(width: 20, height: 22) }
            let arrows = HStack(spacing: 0)
            arrows.add(up).add(down)
            row.add(arrows)
            upButton = up
            downButton = down
        }
        row.add(editButton)
        addSubview(row)
        row.pin(to: self, insets: NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 14))
        heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class AISettingsTab: SettingsTab {
    /// 后端调用入口；测试时替换。
    var backend: SettingsBackendCall = liveSettingsBackend
    private(set) var form: AIConfigForm?
    private var request = 0
    private var loading = false
    private var saving = false
    private var loadError: String?
    private var configStamp: DataFileStamp?
    private var sheetOpen = false
    private var shown = ""

    private let placeholder = VStack(spacing: 0)
    private let content = VStack(spacing: 18)
    private(set) var endpointsSection: FormSection!
    private(set) var endpointRows: [AIEndpointRow] = []
    let saveStatus = FormStatus()
    private(set) var addButton: ActionButton!
    private(set) var strategyPopup: PopupSelect!
    private(set) var usage: AIUsageSection!
    private(set) var prompt: AIPromptSection!
    private(set) var perfPrompt: AIPerfPromptSection!
    private var usageDisclosure: DisclosureView!
    /// 隐私与提示词：存储感知 / 性能分析分开设置。
    private var promptScope = UserDefaults.standard.string(forKey: "MacPulseAIPromptScope") ?? "storage"

    override func build() {
        // 子部件通过这个入口调用后端：始终使用分栏当前的 backend
        let call: SettingsBackendCall = { [weak self] arguments, payload, completion in
            (self?.backend ?? liveSettingsBackend)(arguments, payload, completion)
        }
        endpointsSection = FormSection("API 管理", footer: "支持 Responses 与 Chat Completions 协议，可连接兼容这些协议的 API 服务。")
        addButton = ActionButton("添加 API…") { [weak self] in self?.editEndpoint(at: nil) }
        let actions = HStack(spacing: 8, insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0))
        actions.add(saveStatus.label).addSpacer(minimum: 8).add(addButton)
        strategyPopup = PopupSelect(AIConfigForm.strategies, selected: "round_robin") { [weak self] value in self?.changeStrategy(value) }
        let strategy = FormSection("调用方式", rows: [
            FormRow("多个 API 的调用顺序", description: "请求失败后自动尝试下一个启用的 API。", controls: [strategyPopup]),
        ])
        usage = AIUsageSection(backend: call)
        prompt = AIPromptSection(backend: call)
        prompt.onToast = { [weak self] text in self?.toast(text) }
        prompt.onSaved = { [weak self] _ in self?.configStamp = .aiConfig }       // 提示词与接口存在同一个文件里
        perfPrompt = AIPerfPromptSection(backend: call)
        perfPrompt.onToast = { [weak self] text in self?.toast(text) }
        perfPrompt.onSaved = { [weak self] _ in self?.configStamp = .aiConfig }
        // 隐私与提示词放在使用记录之前；两类分析各自设置
        let scopeTabs = SegmentedTabs([("storage", "存储感知"), ("perf", "性能分析")], selected: promptScope == "perf" ? "perf" : "storage") { [weak self] key in
            self?.showPromptScope(key)
        }
        let scopeHead = HStack(spacing: 10, insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0))
        scopeHead.add(Label("隐私与提示词", size: 13, weight: .semibold)).add(InfoTip("存储感知（分析文件与文件夹）和性能分析（分析资源占用）发送的内容不同，提示词也分开保存。")).addSpacer().add(scopeTabs)
        // 使用记录平时用不到：收起，展开时才读取
        usageDisclosure = DisclosureView(title: "API 使用统计与调用记录", content: usage)
        usageDisclosure.onToggle = { [weak self] open in if open { self?.usage.refreshIfNeeded() } }
        content.add(endpointsSection, spacingAfter: 8).add(actions).add(strategy)
        content.add(scopeHead, spacingAfter: 10).add(prompt).add(perfPrompt).add(usageDisclosure)
        showPromptScope(promptScope)
        stack.add(placeholder).add(content)
        render()
    }

    // MARK: 显示

    override func tabDidShow() {
        if !sheetOpen, !saving, !loading, form == nil || DataFileStamp.aiConfig != configStamp { loadConfig() }
        if usageDisclosure.isOpen { usage.refreshIfNeeded() }
    }

    private func showPromptScope(_ key: String) {
        promptScope = key == "perf" ? "perf" : "storage"
        UserDefaults.standard.set(promptScope, forKey: "MacPulseAIPromptScope")
        prompt.isHidden = promptScope != "storage"
        perfPrompt.isHidden = promptScope != "perf"
    }

    private func loadConfig() {
        request += 1
        let current = request
        loading = true
        loadError = nil
        render()
        backend(["ai", "get-config"], nil) { [weak self] result in
            guard let self = self, current == self.request else { return }
            self.loading = false
            guard let fresh = AIConfigForm(response: result) else {
                let message = result["error"] as? String ?? "读取设置失败"
                if self.form == nil { self.loadError = message } else { self.saveStatus.show("读取设置失败：" + message, error: true) }
                self.render()
                return
            }
            self.form = fresh
            self.configStamp = .aiConfig
            if let state = AIPromptState(response: result) { self.prompt.apply(state, force: false) }
            if let state = AIPerfPromptState(response: result) { self.perfPrompt.apply(state, force: false) }
            // 其他页面的 AI 按钮据此决定是否可用
            AIAdvisor.shared.setConfigured(fresh.configured)
            // 扫描数据里记的状态已经过时（例如设置是在别处改的）：顺便更新
            if let recorded = self.report?.ai["configured"] as? Bool, recorded != fresh.configured { self.refreshReportData() }
            self.render()
        }
    }

    /// 还没有读到设置时显示占位或错误；读到之后显示内容。
    private func render() {
        let wanted = form != nil ? "content" : loadError != nil ? "error:" + (loadError ?? "") : "loading"
        if wanted != shown {
            shown = wanted
            placeholder.removeAll()
            if form == nil {
                if let error = loadError {
                    placeholder.add(failureNotice(error) { [weak self] in self?.loadConfig() })
                } else {
                    placeholder.add(loadingPlaceholder("正在读取 API 设置…"))
                }
            }
            placeholder.isHidden = form != nil
            content.isHidden = form == nil
        }
        redraw()
    }

    /// 按当前（已保存的）设置重画接口列表与调用方式。
    private func redraw() {
        guard let form = form else { return }
        if form.endpoints.isEmpty {
            endpointRows = []
            endpointsSection.setRows([FormRow("尚未添加 API", description: "添加 API 后选择模型，即可使用 AI 分析。")])
        } else {
            let count = form.endpoints.count
            endpointRows = form.endpoints.enumerated().map { index, endpoint in
                AIEndpointRow(endpoint, index: index, count: count,
                              onToggle: { [weak self] on in self?.setEnabled(on, at: index) },
                              onMove: { [weak self] offset in self?.moveEndpoint(at: index, by: offset) },
                              onEdit: { [weak self] in self?.editEndpoint(at: index) })
            }
            endpointsSection.setRows(endpointRows)
        }
        strategyPopup.setItems(AIConfigForm.strategies, selected: form.strategy)
        prompt.setWarning(form.plainHTTPWarning)
    }

    // MARK: 存储

    /// 存储接口设置。同一时间只进行一次；成功后界面换成后端返回的内容，失败时回到已保存的状态。
    func saveConfig(_ next: AIConfigForm, completion: ((_ ok: Bool, _ message: String) -> Void)? = nil) {
        if saving {
            saveStatus.show("正在存储，请稍候…")
            redraw()
            completion?(false, "正在存储，请稍候…")
            return
        }
        saving = true
        saveStatus.show("正在存储…")
        backend(["ai", "save-config"], next.payload) { [weak self] result in
            guard let self = self else { return }
            self.saving = false
            guard let fresh = AIConfigForm(response: result) else {
                let reason = result["error"] as? String ?? ""
                let message = "存储失败：" + (reason.isEmpty ? "请重试" : reason)
                self.redraw()
                self.saveStatus.show(message, error: true)
                completion?(false, message)
                return
            }
            self.request += 1                   // 作废还在路上的读取：这次回复更新
            self.loading = false
            let wasConfigured = self.form?.configured
            self.form = fresh
            self.configStamp = .aiConfig
            self.render()
            self.saveStatus.show("")
            AIAdvisor.shared.setConfigured(fresh.configured)
            if wasConfigured != fresh.configured { self.refreshReportData() }
            completion?(true, "")
        }
    }

    /// “是否已配置 AI”也记在扫描数据里：主窗口下次打开时，各页面的 AI 按钮据此决定初始状态。
    /// 它发生变化后重新生成扫描数据，免得下次打开时读到旧的状态。
    private func refreshReportData() {
        backend(["app", "report-data"], nil) { [weak self] result in
            if result["ok"] as? Bool == true { self?.page?.report?.reloadIfChanged() }
        }
    }

    func setEnabled(_ enabled: Bool, at index: Int) {
        guard let form = form else { return }
        saveConfig(form.settingEnabled(enabled, at: index))
    }

    func moveEndpoint(at index: Int, by offset: Int) {
        guard let form = form else { return }
        saveConfig(form.moving(at: index, by: offset))
    }

    func changeStrategy(_ value: String) {
        guard let form = form, value != form.strategy else { return }
        saveConfig(form.settingStrategy(value))
    }

    // MARK: 编辑

    /// 创建编辑对话框；`index` 为 nil 表示新增。对话框提交的是草稿，这里把它放进设置再交给后端。
    func makeEditor(at index: Int?) -> AIEndpointEditorSheet? {
        guard let form = form else { return nil }
        if let index = index, !form.endpoints.indices.contains(index) { return nil }
        let call: SettingsBackendCall = { [weak self] arguments, payload, completion in
            (self?.backend ?? liveSettingsBackend)(arguments, payload, completion)
        }
        let sheet = AIEndpointEditorSheet(endpoint: index.map { form.endpoints[$0] }, builtin: form.offersBuiltin ? form.builtin : nil, backend: call)
        sheet.onCommit = { [weak self] draft, removing, completion in
            guard let self = self, let current = self.form else { completion(false, "设置尚未读取"); return }
            let next: AIConfigForm
            if let index = index {
                next = removing ? current.removing(at: index) : current.replacing(at: index, with: draft)
            } else {
                next = current.appending(draft)
            }
            self.saveConfig(next, completion: completion)
        }
        sheet.onClose = { [weak self] in self?.sheetOpen = false }
        return sheet
    }

    private func editEndpoint(at index: Int?) {
        guard let window = window, !sheetOpen, let sheet = makeEditor(at: index) else { return }
        sheetOpen = true
        sheet.present(in: window)
    }
}
