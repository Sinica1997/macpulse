// AI 模型 · 性能分析的隐私与提示词：与存储感知的提示词分开保存。
// 发送内容的开关在后端执行：关闭的内容在发出请求前被移除，不会离开本机。

import AppKit

/// 性能分析的提示词与发送内容（ai get-config 回复里的 perf）。
struct AIPerfPromptState: Equatable {
    static let sendKeys: [(key: String, title: String, detail: String)] = [
        ("processes", "程序与进程", "占用最高的应用和进程名称，及其 CPU、内存、磁盘、网络读数"),
        ("trend", "最近 5 分钟走势", "整机平均值与峰值，以及应用内存、进程数量的变化，用于检查持续占用和疑似泄漏"),
        ("hardware", "硬件读数", "GPU、温度、风扇转速、电池、整机功耗"),
        ("machine", "芯片型号与系统版本", "例如 Apple M1 Pro、macOS 版本"),
    ]

    var system = "", user = ""
    var customSystem = false, customUser = false
    var format = ""
    var send: [String: Bool] = [:]

    init?(response: [String: Any]) {
        guard response["ok"] as? Bool == true, let perf = response["perf"] as? [String: Any] else { return nil }
        system = perf["system"] as? String ?? ""
        user = perf["user"] as? String ?? ""
        customSystem = perf["custom_system"] as? Bool ?? false
        customUser = perf["custom_user"] as? Bool ?? false
        format = perf["format"] as? String ?? ""
        send = (perf["send"] as? [String: Any] ?? [:]).compactMapValues { $0 as? Bool }
    }

    var custom: Bool { customSystem || customUser }
}

final class AIPerfPromptSection: NSView {
    private let backend: SettingsBackendCall
    var onSaved: (([String: Any]) -> Void)?
    var onToast: ((String) -> Void)?
    private(set) var state: AIPerfPromptState?
    private var saving = false
    private var previewSequence = 0

    private var toggles: [String: ToggleSwitch] = [:]
    let systemText = FormTextView("", height: 120)
    let userText = FormTextView("", height: 68)
    private let systemTag = Pill(""), userTag = Pill("")
    private let format = monoTextBox("")
    let status = FormStatus()
    private var resetButton: ActionButton!
    private var saveButton: ActionButton!
    private var previewButton: ActionButton!
    let previewOutput = FormTextView("", height: 260, monospaced: true)
    private let resetConfirm = ArmedAction(title: "恢复默认", armedTitle: "再点一次恢复默认")

    init(backend: @escaping SettingsBackendCall) {
        self.backend = backend
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = VStack(spacing: 14)

        var rows: [NSView] = [FormRow("整机读数", description: "CPU、内存、内存压力、交换、磁盘、网络（始终发送）")]
        for item in AIPerfPromptState.sendKeys {
            let toggle = ToggleSwitch(true, label: "发送" + item.title) { [weak self] on in self?.saveSend(item.key, on) }
            toggles[item.key] = toggle
            rows.append(FormRow(item.title, description: item.detail, controls: [toggle]))
        }
        stack.add(FormSection("发送给 AI 的内容", tip: "适用于性能监控中的整机分析和应用占用分析", rows: rows,
                              footer: "不发送文件内容、窗口内容或文档名称。关闭的项目在发出请求前被移除，不会离开本机。"))

        systemText.onChange = { [weak self] _ in self?.refreshButtons() }
        userText.onChange = { [weak self] _ in self?.refreshButtons() }
        resetButton = ActionButton("恢复默认", tip: "丢弃自定义的提示词，恢复默认内容") { [weak self] in self?.resetPrompt() }
        resetConfirm.button = resetButton
        saveButton = ActionButton("存储", style: .primary) { [weak self] in self?.save(system: self?.systemText.text ?? "", user: self?.userText.text ?? "", message: nil) }
        let actions = HStack(spacing: 8, insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0))
        actions.add(status.label).addSpacer(minimum: 8).add(resetButton).add(saveButton)
        let editors = VStack(spacing: 12)
        editors.add(AIPerfPromptSection.titled("系统提示词", tag: systemTag, content: systemText, footer: nil))
        editors.add(AIPerfPromptSection.titled("用户提示词", tag: userTag, content: userText,
                                               footer: "{context} 会替换为当前读数（JSON）。修改仅对之后的分析生效。"))
        editors.add(DisclosureView(title: "输出格式（自动附加）", content: format.box)).add(actions)
        stack.add(DisclosureView(title: "编辑性能分析的提示词", content: editors))

        previewButton = ActionButton("用当前读数生成") { [weak self] in self?.generatePreview() }
        previewOutput.isEditable = false
        previewOutput.isHidden = true
        let previewBody = VStack(spacing: 8)
        let previewRow = HStack(spacing: 8)
        previewRow.add(Label("查看此刻分析时实际发送给 AI 的内容；只在本机生成，不会发出请求。", size: 12, color: Theme.ink2)).addSpacer().add(previewButton)
        previewBody.add(previewRow).add(previewOutput)
        stack.add(DisclosureView(title: "预览发送内容", content: previewBody))
        addSubview(stack)
        stack.pin(to: self)
        refreshButtons()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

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

    var isDirty: Bool {
        guard let state = state else { return false }
        return systemText.text != state.system || userText.text != state.user
    }

    func apply(_ fresh: AIPerfPromptState, force: Bool) {
        let keep = !force && isDirty
        state = fresh
        if !keep {
            systemText.text = fresh.system
            userText.text = fresh.user
        }
        for (key, toggle) in toggles { toggle.state = fresh.send[key] != false ? .on : .off }
        for (tag, custom) in [(systemTag, fresh.customSystem), (userTag, fresh.customUser)] {
            tag.set(custom ? "自定义" : "默认", color: custom ? Theme.accent : Theme.ink2, background: custom ? Theme.highlight : Theme.hover)
        }
        format.label.set(fresh.format)
        refreshButtons()
    }

    private func refreshButtons() {
        let ready = state != nil && !saving
        saveButton.isEnabled = ready && isDirty
        resetButton.isEnabled = ready && (state?.custom == true || isDirty)
        previewButton.isEnabled = state != nil
        for toggle in toggles.values { toggle.isEnabled = ready }
    }

    private func resetPrompt() {
        guard state != nil, !saving, resetConfirm.confirm() else { return }
        save(system: "", user: "", message: nil)
    }

    private func saveSend(_ key: String, _ on: Bool) {
        send(["send": [key: on]], message: nil)
    }

    private func save(system: String, user: String, message: String?) {
        send(["system": system, "user": user], message: message)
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
        guard let sample = engine.latest else { previewOutput.text = "暂无读数，请稍后再试。"; return }
        previewOutput.text = "正在生成…"
        let snapshot = PerformanceAISnapshot.build(sample, recent: engine.recent(), machine: engine.machine,
                                                   applications: engine.recentApplications())
        let send = toggles.mapValues { $0.state == .on }
        backend(["ai", "perf-preview"], ["snapshot": snapshot, "system": systemText.text, "user": userText.text, "send": send]) { [weak self] result in
            guard let self = self, current == self.previewSequence else { return }
            self.previewOutput.text = AIPromptState.previewText(result)
        }
    }
}
