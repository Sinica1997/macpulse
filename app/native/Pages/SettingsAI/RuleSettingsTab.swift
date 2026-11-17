// 设置 · 清理规则：存储清理的显示门槛，以及规则的查看、搜索、增删改和命中预览。
// 修改先留在界面上（“有未存储的更改”），点“存储”后交给后端写入，并按新规则重新生成清理建议。

import AppKit

final class RuleSettingsTab: SettingsTab {
    /// 后端调用入口；测试时替换。
    var backend: SettingsBackendCall = liveSettingsBackend
    private(set) var form: RuleForm?
    private(set) var query = ""
    private var request = 0
    private var loading = false
    /// 正在存储或恢复默认。
    private var busy = false
    private var loadError: String?
    private var loadedStamp: DataFileStamp?
    private var visible = false
    private var sheetOpen = false
    private var shown = ""

    private(set) var minimumField: FormField!
    /// 应用卸载：匹配范围与 Spotlight 内容索引。
    private var sensitivitySelect: PopupSelect!
    private var contentSwitch: ToggleSwitch!
    let appCleanerStatus = FormStatus()
    let minimumStatus = FormStatus()
    private var minimumSaving = false
    private var minimumPending: Double?
    let stateTag = Pill("")
    let search = NSSearchField()
    private let listHolder = VStack(spacing: 0)
    let list = RuleListView()
    let summary = Label("", size: 11.5, color: Theme.muted, lines: 0)
    let status = FormStatus()
    private(set) var discardButton: ActionButton!
    private(set) var resetButton: ActionButton!
    private(set) var addButton: ActionButton!
    private(set) var saveButton: ActionButton!
    private let resetConfirm = ArmedAction(title: "恢复默认", armedTitle: "再点一次恢复默认")
    private var fit: NSLayoutConstraint?

    private var appCleanerSensitivity: String {
        let value = config["app_cleaner_sensitivity"] as? String ?? "deep"
        return AppCleanerSession.sensitivities.contains { $0.value == value } ? value : "deep"
    }

    /// 应用卸载的两项设置：改动立即保存（与「显示」一样，不需要点“存储”）。
    private func saveAppCleaner(_ key: String, _ value: Any) {
        save(key, value, status: appCleanerStatus) { [weak self] _, _ in self?.syncAppCleaner() }
    }

    /// 控件同步到已保存的设置；内容索引只在深度匹配时可用。
    private func syncAppCleaner() {
        guard let select = sensitivitySelect, let toggle = contentSwitch else { return }
        let level = appCleanerSensitivity
        if select.selectedValue != level { select.setItems(AppCleanerSession.sensitivities, selected: level) }
        toggle.isOn = config["app_cleaner_content_search"] as? Bool ?? false
        toggle.isEnabled = level == "deep"
    }

    /// 存储清理的显示门槛（MB）；命中预览用同一个值。
    private var minimumMB: Double {
        let value = (config["cleanup_min_mb"] as? NSNumber)?.doubleValue ?? 0
        return value > 0 ? value : 100
    }

    override func build() {
        minimumField = FormField(RuleForm.megabytesText(minimumMB), width: 76, alignment: .right)
        minimumField.field.setAccessibilityLabel("存储清理只显示不小于（MB）")
        minimumField.onInput = { [weak self] _ in self?.minimumField.invalid = false }
        minimumField.onCommit = { [weak self] text in self?.commitMinimum(text) }
        stack.add(FormSection("显示", trailing: [minimumStatus.label], rows: [
            FormRow("存储清理只显示不小于", description: "同时用于大文件列表，以及 AI 生成规则时检查的项目",
                    controls: [minimumField, Label("MB", size: 12.5, color: Theme.ink2)]),
        ]))

        sensitivitySelect = PopupSelect(AppCleanerSession.sensitivities, selected: appCleanerSensitivity) { [weak self] value in
            self?.saveAppCleaner("app_cleaner_sensitivity", value)
        }
        sensitivitySelect.setAccessibilityLabel("应用卸载的匹配范围")
        sensitivitySelect.setContentCompressionResistancePriority(.required, for: .horizontal)
        contentSwitch = ToggleSwitch(config["app_cleaner_content_search"] as? Bool ?? false, label: "搜索 Spotlight 内容索引") { [weak self] on in
            self?.saveAppCleaner("app_cleaner_content_search", on)
        }
        stack.add(FormSection("应用卸载", trailing: [appCleanerStatus.label], rows: [
            FormRow("关联文件匹配范围", description: "严格：精确匹配名称、标识和权限信息；增强：增加名称的部分匹配；深度：扩展至开发者及更多元数据（默认），请逐项核实",
                    controls: [sensitivitySelect]),
            FormRow("搜索 Spotlight 内容索引", description: "仅在深度匹配时可用：查询本机 Spotlight 已有索引，AI 不读取文件内容",
                    controls: [contentSwitch]),
        ]))
        syncAppCleaner()

        search.placeholderString = "搜索名称或路径"
        search.sendsSearchStringImmediately = true
        search.target = self
        search.action = #selector(searchChanged)
        search.translatesAutoresizingMaskIntoConstraints = false
        search.widthAnchor.constraint(equalToConstant: 200).isActive = true
        let toolbar = HStack(spacing: 8, insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0))
        toolbar.add(Label("清理规则", size: 15, weight: .semibold)).add(stateTag).addSpacer().add(search)
        stack.add(toolbar, spacingAfter: 10)

        list.onOpen = { [weak self] index in
            // 表格还在处理这次点按，稍后再弹出对话框
            DispatchQueue.main.async { self?.editRule(at: index) }
        }
        list.onToggle = { [weak self] index, on in self?.setEnabled(on, at: index) }
        list.onDelete = { [weak self] index in self?.removeRule(at: index) }
        stack.add(listHolder, spacingAfter: 8)

        let foot = HStack(insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4))
        foot.add(summary)
        stack.add(foot, spacingAfter: 12)

        discardButton = ActionButton("放弃更改", tip: "丢弃尚未存储的修改，重新读取规则") { [weak self] in self?.discardChanges() }
        resetButton = ActionButton("恢复默认", tip: "丢弃自定义的规则，恢复内置规则") { [weak self] in self?.resetRules() }
        resetConfirm.button = resetButton
        addButton = ActionButton("添加规则") { [weak self] in self?.editRule(at: nil) }
        saveButton = ActionButton("存储", style: .primary) { [weak self] in self?.saveRules() }
        let actions = HStack(spacing: 8, insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0))
        actions.add(status.label).addSpacer(minimum: 8).add(discardButton).add(resetButton).add(addButton).add(saveButton)
        stack.add(actions)
        render()
    }

    // MARK: 显示与隐藏

    override func tabDidShow() {
        visible = true
        activateFit()
        syncMinimumField()
        guard !sheetOpen, !busy, !loading else { return }
        if form == nil {
            load()
        } else if DataFileStamp.rules != loadedStamp, form?.dirty != true {
            load()               // 规则在别处被改过（例如在“缓存清理”里采用了 AI 生成的规则）
        } else {
            if DataFileStamp.rules != loadedStamp {
                // 界面上还有未存储的修改：不覆盖，只提醒
                status.show("规则已在别处更新。存储会覆盖那些更新；点“放弃更改”可以重新读取。", error: true)
            }
            refreshList()        // 扫描数据或显示门槛可能已经变化
            refreshChrome()
        }
    }

    override func tabDidHide() {
        visible = false
        fit?.isActive = false
    }

    override func configChanged() {
        syncAppCleaner()
        guard visible else { return }
        syncMinimumField()
        refreshList()
    }

    override func reportDidChange() {
        guard visible else { return }
        refreshList()
        refreshChrome()
    }

    /// 规则较多时让整页正好占满窗口：列表在自己的区域内滚动，上方的设置和下方的按钮始终可见。
    private func activateFit() {
        guard let scroll = stack.enclosingScrollView, let document = scroll.documentView else { return }
        if fit == nil || fit?.firstItem !== document {
            fit?.isActive = false
            let constraint = document.heightAnchor.constraint(lessThanOrEqualTo: scroll.contentView.heightAnchor)
            // 强于列表“按内容定高”的意愿，弱于窗口保持大小和其他内容的固有高度：只会压缩列表，不会改变窗口
            constraint.priority = RuleListView.pageFitPriority
            fit = constraint
        }
        fit?.isActive = true
    }

    // MARK: 显示门槛

    /// 把输入框同步到已保存的值；正在输入、内容不合法或正在保存时保持原样。
    private func syncMinimumField() {
        guard minimumField.field.currentEditor() == nil, !minimumField.invalid, !minimumSaving else { return }
        let text = RuleForm.megabytesText(minimumMB)
        if minimumField.text != text { minimumField.text = text }
    }

    func commitMinimum(_ text: String) {
        guard let value = RuleForm.parseMinimum(text) else {
            minimumField.invalid = true
            minimumStatus.show("取值范围为 10–100000", error: true)
            return
        }
        minimumField.invalid = false
        minimumField.text = RuleForm.megabytesText(value)
        storeMinimum(value)
    }

    /// 保存排队执行：每次保存是一个独立的后端进程，两个同时运行时谁后写入并不确定。
    private func storeMinimum(_ value: Double) {
        if minimumSaving {
            minimumPending = value
            return
        }
        minimumSaving = true
        // 门槛影响清理建议的内容：存储后重新生成扫描数据
        save("cleanup_min_mb", value, status: minimumStatus, regenerate: true) { [weak self] ok, _ in
            guard let self = self else { return }
            self.minimumSaving = false
            if let next = self.minimumPending {
                self.minimumPending = nil
                self.storeMinimum(next)
                return
            }
            if ok { self.page?.report?.reloadIfChanged() }
            self.syncMinimumField()             // 没存进去时回到已保存的值
        }
    }

    // MARK: 读取与存储

    private func load() {
        request += 1
        let current = request
        loading = true
        loadError = nil
        if form != nil { status.show("正在读取…") }
        render()
        backend(["app", "hints-get"], nil) { [weak self] result in
            guard let self = self, current == self.request else { return }
            self.loading = false
            if let fresh = RuleForm(response: result) {
                self.adopt(fresh)
            } else {
                self.form = nil
                self.loadError = result["error"] as? String ?? "读取失败"
                self.status.show("")
                self.render()
            }
        }
    }

    private func adopt(_ fresh: RuleForm) {
        form = fresh
        loadedStamp = .rules
        loadError = nil
        status.show("")
        resetConfirm.disarm()
        render()
    }

    func discardChanges() {
        guard !busy, !loading else { return }
        load()
    }

    func saveRules() {
        guard let form = form, form.dirty, !busy, !loading else { return }
        busy = true
        status.show("正在存储…")
        refreshChrome()
        backend(["app", "hints-save"], form.payload) { [weak self] result in self?.finish(result, message: nil) }
    }

    func resetRules() {
        guard form != nil, !busy, !loading, resetConfirm.confirm() else { return }       // 会丢弃自定义的规则，再点一次才执行
        busy = true
        status.show("正在恢复…")
        refreshChrome()
        backend(["app", "hints-reset"], nil) { [weak self] result in self?.finish(result, message: "已恢复内置的清理规则") }
    }

    private func finish(_ result: [String: Any], message: String?) {
        busy = false
        guard let fresh = RuleForm(response: result) else {
            status.show("存储失败：" + (result["error"] as? String ?? ""), error: true)
            refreshChrome()
            return
        }
        adopt(fresh)
        if let message = message { toast(message) }
        // 后端已按新规则重新生成扫描数据：载入后“缓存清理”等页面随之更新
        page?.report?.reloadIfChanged()
    }

    // MARK: 编辑

    private func markEdited() {
        status.show(form?.dirty == true ? "有未存储的更改" : "")
        refreshChrome()
    }

    func setEnabled(_ enabled: Bool, at index: Int) {
        guard !busy, !loading else { refreshList(); return }
        form?.setEnabled(enabled, at: index)
        refreshList()
        markEdited()
    }

    func removeRule(at index: Int) {
        guard !busy, !loading else { return }
        form?.remove(at: index)
        refreshList()
        markEdited()
    }

    /// 应用编辑结果；`index` 为 nil 表示新增。
    func apply(_ rule: CleanupRule, at index: Int?) {
        guard form != nil else { return }
        if let index = index {
            form?.replace(at: index, with: rule)
        } else {
            form?.insert(rule)
            query = ""                      // 清空搜索，保证新规则可见
            search.stringValue = ""
        }
        refreshList()
        list.reveal(rule: index ?? 0)
        markEdited()
    }

    /// 打开编辑对话框；`index` 为 nil 表示新增。
    func makeEditor(at index: Int?) -> RuleEditorSheet? {
        guard let form = form, !busy, !loading else { return nil }
        if let index = index, !form.rules.indices.contains(index) { return nil }
        let sheet = RuleEditorSheet(rule: index.map { form.rules[$0] }, categories: form.categories, minimumMB: minimumMB,
                                    problem: { [weak self] draft in self?.form?.problem(with: draft, at: index) },
                                    preview: { [weak self] draft in self?.preview(of: draft, at: index) ?? .noScan })
        sheet.onDone = { [weak self] rule in self?.apply(rule, at: index) }
        if let index = index { sheet.onDelete = { [weak self] in self?.removeRule(at: index) } }
        sheet.onClose = { [weak self] in self?.sheetOpen = false }
        return sheet
    }

    private func editRule(at index: Int?) {
        guard let window = window, !sheetOpen, let sheet = makeEditor(at: index) else { return }
        sheetOpen = true
        sheet.present(in: window)
    }

    // MARK: 命中预览

    private func scanNodes() -> LazyMapSequence<[ReportNode], (path: String, kb: Double, isFile: Bool)>? {
        report.map { data in data.nodes.lazy.map { node in (path: node.path, kb: node.kb, isFile: node.isFile) } }
    }

    private func preview(of draft: CleanupRule, at index: Int?) -> RulePreview {
        guard let form = form else { return .noScan }
        return form.preview(of: draft, at: index, nodes: scanNodes(), home: report?.home ?? NSHomeDirectory(), minimumMB: minimumMB)
    }

    private func currentHits() -> [RuleMatcher.Hit]? {
        guard let form = form, let data = report, let nodes = scanNodes() else { return nil }
        return form.hits(nodes: nodes, home: data.home, minimumMB: minimumMB)
    }

    // MARK: 界面

    @objc private func searchChanged() {
        let text = search.stringValue
        guard text != query else { return }
        query = text
        refreshList(resetScroll: true)
    }

    /// 列表区显示规则、读取中的占位或错误说明。
    private func render() {
        let wanted = form != nil ? "list" : loadError != nil ? "error:" + (loadError ?? "") : "loading"
        if wanted != shown {
            shown = wanted
            listHolder.removeAll()
            if form != nil {
                listHolder.add(list)
            } else if let error = loadError {
                listHolder.add(failureNotice(error) { [weak self] in self?.load() })
            } else {
                listHolder.add(loadingPlaceholder("正在读取清理规则…"))
            }
        }
        refreshList()
        refreshChrome()
    }

    private func refreshList(resetScroll: Bool = false) {
        guard let form = form else { return }
        let rows = form.rows(matching: query)
        list.emptyText = form.rules.isEmpty ? "没有规则" : "没有符合搜索条件的规则"
        list.show(rules: form.rules, rows: rows, hits: currentHits(), resetScroll: resetScroll)
    }

    private func refreshChrome() {
        let custom = form?.custom == true, dirty = form?.dirty == true
        setStateTag(stateTag, custom ? "已修改" : "内置", highlighted: custom)
        stateTag.isHidden = form == nil
        var text = form?.summary ?? ""
        if form != nil && report == nil { text += " 还没有扫描数据，暂时无法显示命中情况。" }
        summary.set(text)
        let idle = form != nil && !busy && !loading
        discardButton.isHidden = !dirty
        resetButton.isHidden = !(custom || dirty)
        discardButton.isEnabled = idle
        resetButton.isEnabled = idle
        addButton.isEnabled = idle
        saveButton.isEnabled = idle && dirty
        search.isEnabled = form != nil
    }
}
