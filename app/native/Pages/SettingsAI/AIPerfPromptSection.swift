// AI 模型 · 性能分析的隐私与提示词：与存储感知的提示词分开保存。
// 发送内容的开关在后端执行：关闭的内容在发出请求前被移除，不会离开本机。

import AppKit

/// 性能分析的提示词与发送内容（ai get-config 回复里的 perf）。
struct AIPerfPromptState: Equatable {
    static let sendKeys: [(key: String, title: String, detail: String)] = [
        ("processes", "程序与进程", "占用最高的应用和进程名称，及其 CPU、内存、磁盘、网络读数"),
        ("trend", "所选时段历史走势", "所选周期内的整机统计、应用 CPU 与内存走势和异常事件，用于检查持续占用、瓶颈和疑似泄漏"),
        ("hardware", "硬件读数", "GPU、温度、风扇转速、电池、整机功耗"),
        ("machine", "芯片型号与系统版本", "例如 Apple M1 Pro、macOS 版本"),
    ]

    var system = "", user = "", process = ""
    var customSystem = false, customUser = false, customProcess = false
    var format = ""
    var send: [String: Bool] = [:]

    init?(response: [String: Any]) {
        guard response["ok"] as? Bool == true, let perf = response["perf"] as? [String: Any] else { return nil }
        system = perf["system"] as? String ?? ""
        user = perf["user"] as? String ?? ""
        process = perf["process"] as? String ?? ""
        customSystem = perf["custom_system"] as? Bool ?? false
        customUser = perf["custom_user"] as? Bool ?? false
        customProcess = perf["custom_process"] as? Bool ?? false
        format = perf["format"] as? String ?? ""
        send = (perf["send"] as? [String: Any] ?? [:]).compactMapValues { $0 as? Bool }
    }

    var custom: Bool { customSystem || customUser || customProcess }
}

final class AIPerfPromptSection: NSView {
    private let backend: SettingsBackendCall
    var onSaved: (([String: Any]) -> Void)?
    var onToast: ((String) -> Void)?
    private(set) var state: AIPerfPromptState?
    private var saving = false
    private var previewSequence = 0

    private var toggles: [String: ToggleSwitch] = [:]
    private let editor = AIPromptEditor(contextNote: "{context} 会替换为所选时段的历史与当前读数（JSON）。修改仅对之后的分析生效。")
    var systemText: FormTextView { editor.systemText }
    var userText: FormTextView { editor.userText }
    let processText = FormTextView("", height: 120)
    private let processTag = Pill("")
    let status = FormStatus()
    private var resetButton: ActionButton!
    private var saveButton: ActionButton!
    private var previewButton: ActionButton!
    let previewOutput = FormTextView("", height: 260, monospaced: true)
    private let resetConfirm = ArmedAction(title: "恢复默认", armedTitle: "确认丢弃自定义提示词")

    init(backend: @escaping SettingsBackendCall) {
        self.backend = backend
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = VStack(spacing: 20)

        var rows: [NSView] = [FormRow("整机读数（始终发送）", tip: "CPU、内存、内存压力、交换、磁盘、网络")]
        for item in AIPerfPromptState.sendKeys {
            let toggle = ToggleSwitch(true, label: "发送" + item.title) { [weak self] on in self?.saveSend(item.key, on) }
            toggles[item.key] = toggle
            rows.append(FormRow(item.title, tip: item.detail, controls: [toggle]))
        }
        stack.add(FormSection("发送给 AI 的内容", tip: "适用于性能监控中的整机分析和应用占用分析", rows: rows,
                              footer: "不发送文件内容、窗口内容或文档名称。关闭的项目在发出请求前被移除，不会离开本机。"))

        systemText.onChange = { [weak self] _ in self?.refreshButtons() }
        userText.onChange = { [weak self] _ in self?.refreshButtons() }
        processText.onChange = { [weak self] _ in self?.refreshButtons() }
        processText.textView.setAccessibilityLabel("进程说明提示词")
        resetButton = ActionButton("恢复默认", tip: "丢弃自定义的提示词，恢复默认内容") { [weak self] in self?.resetPrompt() }
        resetConfirm.button = resetButton
        saveButton = ActionButton("存储", style: .primary) { [weak self] in
            guard let self else { return }
            self.send(["system": self.systemText.text, "user": self.userText.text, "process": self.processText.text], message: nil)
        }
        let actions = HStack(spacing: 8)
        status.label.setContentCompressionResistancePriority(SettingsLayout.wrapPriority, for: .horizontal)
        actions.add(status.label).addSpacer(minimum: 8).add(resetButton).add(saveButton)
        let processHeader = HStack(spacing: 8)
        processHeader.add(Label("进程说明提示词", size: 13, weight: .medium))
            .add(InfoTip("整机分析与热门进程分析完成后，为本次分析覆盖的进程更新悬浮说明。修改后存储，再次分析时生效。"))
            .addSpacer().add(processTag)
        let processEditor = VStack(spacing: 8)
        processEditor.add(processHeader).add(processText)
        stack.add(FormSection("提示词", rows: [FormBlock(editor), FormBlock(processEditor), FormBlock(actions)]))

        previewButton = ActionButton("生成性能分析预览") { [weak self] in self?.generatePreview() }
        previewOutput.textView.setAccessibilityLabel("性能分析请求预览")
        previewOutput.isEditable = false
        previewOutput.isHidden = true
        let previewBody = VStack(spacing: 10)
        let previewRow = HStack(spacing: 8)
        previewRow.addSpacer().add(previewButton)
        previewBody.add(previewRow).add(previewOutput)
        stack.add(FormSection("请求预览", tip: "按性能监控页所选时段、当前提示词与读数在本机生成，展示分析时发送给 AI 的内容。", rows: [FormBlock(previewBody)]))
        addSubview(stack)
        stack.pin(to: self)
        refreshButtons()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var isDirty: Bool {
        guard let state = state else { return false }
        return systemText.text != state.system || userText.text != state.user || processText.text != state.process
    }

    func apply(_ fresh: AIPerfPromptState, force: Bool) {
        let keep = !force && isDirty
        state = fresh
        if !keep {
            systemText.text = fresh.system
            userText.text = fresh.user
            processText.text = fresh.process
        }
        for (key, toggle) in toggles { toggle.state = fresh.send[key] != false ? .on : .off }
        editor.setFormat(fresh.format)
        refreshButtons()
    }

    private func refreshButtons() {
        let ready = state != nil && !saving
        saveButton.isEnabled = ready && isDirty
        resetButton.isEnabled = ready && (state?.custom == true || isDirty)
        previewButton.isEnabled = state != nil
        for toggle in toggles.values { toggle.isEnabled = ready }
        for (tag, dirty, custom) in [(editor.systemTag, systemText.text != state?.system, state?.customSystem == true),
                                     (editor.userTag, userText.text != state?.user, state?.customUser == true),
                                     (processTag, processText.text != state?.process, state?.customProcess == true)] {
            setStateTag(tag, dirty && state != nil ? "未存储" : custom ? "自定义" : "默认", highlighted: dirty && state != nil)
        }
    }

    private func resetPrompt() {
        guard state != nil, !saving, resetConfirm.confirm() else { return }
        send(["system": "", "user": "", "process": ""], message: nil)
    }

    private func saveSend(_ key: String, _ on: Bool) {
        send(["send": [key: on]], message: nil)
    }

    private func send(_ payload: [String: Any], message: String?) {
        guard state != nil, !saving else { return }
        saving = true
        status.show("正在存储…")
        refreshButtons()
        backend(["ai", "save-perf-prompt"], payload) { [weak self] result in
            guard let self = self else { return }
            self.saving = false
            guard let fresh = AIPerfPromptState(response: result) else {
                self.status.show("存储失败：" + (result["error"] as? String ?? ""), error: true)
                if let state = self.state { self.apply(state, force: false) }      // 开关退回已保存的状态
                return
            }
            self.status.show("")
            self.resetConfirm.disarm()
            // 只切换开关时保留编辑框里尚未存储的修改
            self.apply(fresh, force: payload["system"] != nil)
            self.onSaved?(result)
            if let message = message { self.onToast?(message) }
        }
    }

    /// 用此刻的读数（与点击分析时相同的快照）和编辑框里的提示词生成预览。
    private func generatePreview() {
        guard state != nil else { return }
        previewSequence += 1
        let current = previewSequence
        previewOutput.isHidden = false
        let engine = AppCore.shared.engine
        let sample = engine.latest ?? Sample(t: Date().timeIntervalSince1970)
        previewOutput.text = "正在生成…"
        let snapshot = PerformanceAISnapshot.build(sample, recent: engine.recent(), machine: engine.machine,
                                                   applications: engine.recentApplications())
        let send = toggles.mapValues { $0.state == .on }
        let saved = UserDefaults.standard.double(forKey: "mp-performance-range")
        let seconds = TimeRangeSelect.clamp(saved > 0 ? saved : 3600, maximumSeconds: Double(AppCore.shared.historyConfig.days) * 86_400)
        let period = PerformanceAnalysisPeriod(seconds: seconds, end: Date().timeIntervalSince1970)
        let store = AppCore.shared.store
        let system = systemText.text, user = userText.text, process = processText.text
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let history = PerformanceAIHistory.load(store: store, period: period)
            DispatchQueue.main.async {
                guard let self, current == self.previewSequence else { return }
                self.backend(["ai", "perf-preview"], ["snapshot": history.merging(snapshot), "system": system, "user": user,
                                                     "process": process, "send": send]) { [weak self] result in
                    guard let self, current == self.previewSequence else { return }
                    self.previewOutput.text = AIPromptState.previewText(result)
                }
            }
        }
    }
}
