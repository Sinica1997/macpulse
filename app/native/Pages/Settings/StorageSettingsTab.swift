// 设置 · 存储与缓存：MacPulse 自己占用的空间（缓存与日志、历史与设置、应用文件）、性能日志的保留设置与清理。
// 占用由后端统计，可能较慢：分栏显示时在后台取回再填充；离开分栏后到达的结果不再使用。

import AppKit

final class StorageSettingsTab: SettingsFormTab {
    private typealias T = StorageSettingsText

    // 数据与状态
    private var inventory: SettingsStorageInventory?
    private var loadError: String?
    private var loading = false
    private var token = 0                       // 只采用最后一次请求的结果
    private var shown = false
    private var cleaning = false                // 等待确认或正在清理：期间停用各个按钮
    private var expanded: Set<String> = []      // 展开的分组（group.<id>）与条目（item.<id>），重新统计后保持

    // 视图
    private let placeholder = HStack(insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4))
    private var errorSection: FormSection!
    private var errorRow: FormRow!
    private let overview = CardView(padding: NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20))
    private let totalLabel = Label("", size: 30, weight: .semibold, digits: true)
    private let bar = SettingsStorageBar()
    private var legend: [String: SettingsStorageLegendItem] = [:]
    private let noteLabel = SettingsLayout.note("")
    private let countingLabel = Label(StorageSettingsText.recounting, size: 11.5, color: Theme.muted)
    private var refreshButton: ActionButton!
    private let feedbackRow = HStack(insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4))
    private let feedbackLabel = SettingsLayout.note("")
    private let scanBlock = VStack(spacing: 7)
    private let scanUsageLabel = SettingsLayout.note("", size: 11.5, color: Theme.muted)
    private let performanceBlock = VStack(spacing: 7)
    private let performanceUsageLabel = Label("", size: 11.5, color: Theme.muted)
    private var maintenanceSection: FormSection!
    private var keepDaysField: FormField!
    private let groupsBox = BoxView(fill: Theme.surface, stroke: Theme.border, radius: 10)
    private let groupsStack = VStack(spacing: 0)
    private var groupViews: [String: SettingsStorageDisclosure] = [:]
    /// 清理期间停用的控件；条目里的清理按钮还要看这一项现在能不能清理。
    private var fixedControls: [NSControl] = []
    private var itemControls: [(control: NSControl, enabled: Bool)] = []

    private static func color(_ group: String) -> NSColor {
        group == "cache" ? Theme.accent : group == "data" ? Theme.s3 : Theme.ink2
    }

    // MARK: 构建

    override func build() {
        placeholder.add(SettingsLayout.note(T.counting, color: Theme.muted))
        stack.add(placeholder)

        errorRow = formRow(T.retryLater, controls: [ActionButton(T.retry) { [weak self] in self?.reload() }])
        errorSection = formSection(T.loadFailed, rows: [errorRow])
        stack.add(errorSection)

        buildOverview()
        stack.add(overview)

        feedbackRow.add(feedbackLabel)
        feedbackRow.isHidden = true
        stack.add(feedbackRow)

        buildScanHistory()
        stack.add(scanBlock)

        buildPerformance()
        stack.add(performanceBlock)

        buildMaintenance()
        stack.add(maintenanceSection)

        groupsBox.addSubview(groupsStack)
        groupsStack.pin(to: groupsBox)
        stack.add(groupsBox)

        updateVisibility()
    }

    private func buildOverview() {
        refreshButton = ActionButton(T.refresh) { [weak self] in self?.reload() }
        let heading = HStack(spacing: 8)
        heading.add(Label(T.overview, size: 13, weight: .medium, color: Theme.ink2)).addSpacer().add(countingLabel).add(refreshButton)
        bar.onSelect = { [weak self] group in self?.showGroup(group) }
        let legendRow = HStack(spacing: 16, alignment: .top)
        legendRow.distribution = .fillEqually
        for group in SettingsStorageGroup.definitions {
            let item = SettingsStorageLegendItem(label: group.label, color: StorageSettingsTab.color(group.id))
            item.onPress = { [weak self] in self?.showGroup(group.id) }
            legend[group.id] = item
            legendRow.add(item)
        }
        overview.content.add(heading, spacingAfter: 2)
        overview.content.add(totalLabel, fill: false, spacingAfter: 12)
        overview.content.add(bar, spacingAfter: 14)
        overview.content.add(legendRow, spacingAfter: 12)
        overview.content.add(noteLabel)
    }

    private func buildScanHistory() {
        let limit = numberField("scan_history_max_gb", 1, SettingNumberRule(0.01, 100), label: T.limit, saved: { [weak self] in
            SelfStorageStore.shared.invalidate()
            if self?.shown == true { self?.reload() }
        })
        let history = ActionButton(T.scanHistoryButton) { [weak self] in self?.page?.windowController?.showPage("scan-history") }
        let section = formSection(T.scanHistory, tip: T.scanHistoryTip, rows: [
            formRow(T.limit, description: T.scanLimitDetail, controls: [limit, unit(T.gigabytes)]),
            formRow(T.scanRecords, description: T.scanRecordsDetail, controls: [history]),
        ])
        let footer = HStack(insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4))
        footer.add(scanUsageLabel)
        scanBlock.add(section).add(footer)
        fixedControls += [limit.field, history]
    }

    /// 性能日志的保留设置。历史由常驻的原生内核写入，设置保存后内核立即采用。
    private func buildPerformance() {
        let retention = choice("performance_history_days", 1,
                               SettingChoices(presets: (1...7).map { (value: Double($0), title: T.retentionOption(Double($0))) },
                                              custom: T.retentionCustomOption),
                               label: T.retention, normalize: { min(7, max(1, $0.rounded(.towardZero))) })
        let limit = numberField("performance_history_max_gb", 1, SettingNumberRule(0.01, 100), label: T.limit)
        let section = formSection(T.performance, tip: T.performanceTip, rows: [
            formRow(T.retention, description: T.retentionDetail, controls: [retention]),
            formRow(T.limit, description: T.limitDetail, controls: [limit, unit(T.gigabytes)]),
        ])
        // 分组下面一行：左边是数据库的实际占用，右边是存储状态（平时为空，不另占一行）
        let footer = HStack(spacing: 12, insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4))
        footer.add(performanceUsageLabel).addSpacer().add(status.label)
        performanceBlock.add(section).add(footer)
        fixedControls += [retention, limit.field]
    }

    private func buildMaintenance() {
        let clearCaches = ActionButton(T.clearCachesButton) { [weak self] in self?.clean(SettingsStorageRules.allCaches) }
        keepDaysField = FormField("0", width: 56, alignment: .right)
        keepDaysField.field.setAccessibilityLabel(T.keepDaysLabel)
        keepDaysField.setContentCompressionResistancePriority(.required, for: .horizontal)
        let clearHistory = ActionButton(T.clearHistoryButton, style: .destructive) { [weak self] in self?.clearHistory() }
        for button in [clearCaches, clearHistory] { button.setContentCompressionResistancePriority(.required, for: .horizontal) }
        maintenanceSection = formSection(T.maintenance, rows: [
            formRow(T.clearCaches, description: T.clearCachesDetail, controls: [clearCaches]),
            formRow(T.clearHistory, description: T.clearHistoryDetail,
                    controls: [unit(T.keepRecent), keepDaysField, unit(T.keepDaysUnit), clearHistory]),
        ], footer: T.maintenanceFoot)
        fixedControls += [clearCaches, clearHistory, keepDaysField.field]
    }

    // MARK: 统计

    override func tabDidShow() {
        shown = true
        guard !loading else { return }
        reload(force: false)
    }

    override func tabDidHide() {
        shown = false
        guard loading else { return }
        // 离开后到达的结果不再使用；回来时重新统计
        token += 1
        loading = false
        updateVisibility()
    }

    private func reload(force: Bool = true) {
        token += 1
        let current = token
        loading = true
        if inventory == nil { loadError = nil }     // 重试时回到“正在统计…”
        updateVisibility()
        SelfStorageStore.shared.load(force: force) { [weak self] snapshot, error in
            guard let self = self, current == self.token else { return }
            self.loading = false
            if let snapshot {
                self.inventory = snapshot.inventory
                self.loadError = nil
                let bytes = snapshot.inventory.groups.flatMap(\.items).first { $0.id == "database" }?.bytes ?? 0
                self.scanUsageLabel.set(T.scanUsage(bytes: bytes))
                self.refreshPerformanceUsage(current, inventory: snapshot.inventory)
            } else {
                self.inventory = nil
                self.loadError = error ?? T.loadFailed
            }
            self.render()
        }
    }

    /// 大小取共用清单；最早记录时间由原生内核读取，避免两处大小口径不同。
    private func refreshPerformanceUsage(_ current: Int, inventory: SettingsStorageInventory) {
        let bytes = inventory.groups.flatMap(\.items).first { $0.id == "performance" }?.bytes ?? 0
        guard let store = AppCore.shared.store else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let info = store.storageInfo()
            DispatchQueue.main.async {
                guard let self = self, current == self.token else { return }
                self.performanceUsageLabel.set(T.performanceUsage(bytes: bytes, earliest: info.earliest.map(formatDateTime)))
            }
        }
    }

    // MARK: 显示

    /// 首次统计完成前只显示“正在统计…”；统计失败时显示原因和性能日志设置；之后各部分原地更新。
    private func updateVisibility() {
        let hasData = inventory != nil, failed = loadError != nil && !hasData
        placeholder.isHidden = hasData || failed
        errorSection.isHidden = !failed
        overview.isHidden = !hasData
        scanBlock.isHidden = !hasData && !failed
        performanceBlock.isHidden = !hasData && !failed
        maintenanceSection.isHidden = !hasData
        groupsBox.isHidden = !hasData
        countingLabel.isHidden = !(loading && hasData)
        refreshButton.isEnabled = !loading && !cleaning
    }

    private func render() {
        updateVisibility()
        errorRow.setDescription(loadError ?? "")
        guard let inventory = inventory else { return }
        totalLabel.set(inventory.totalText)
        bar.segments = inventory.groups.filter { $0.bytes > 0 }.map {
            SettingsStorageBar.Segment(key: $0.id, bytes: $0.bytes, color: StorageSettingsTab.color($0.id), tip: "\($0.label) \(formatBytes($0.bytes))")
        }
        for group in inventory.groups { legend[group.id]?.set(formatBytes(group.bytes)) }
        noteLabel.set(inventory.total > 0 ? T.noteHasFiles : T.noteEmpty)

        groupsStack.removeAll()
        groupViews.removeAll()
        itemControls.removeAll()
        for (index, group) in inventory.groups.enumerated() {
            if index > 0 { groupsStack.add(Divider()) }
            let view = groupView(group)
            groupViews[group.id] = view
            groupsStack.add(view)
        }
    }

    private func remember(_ key: String, open: Bool) {
        if open { expanded.insert(key) } else { expanded.remove(key) }
    }

    /// 从分布条或图例跳到某个分组：展开并滚动到它。
    private func showGroup(_ id: String) {
        guard let view = groupViews[id] else { return }
        expanded.insert("group." + id)
        view.setOpen(true)
        DispatchQueue.main.async { [weak view] in      // 等展开后的布局完成
            guard let view = view else { return }
            view.window?.contentView?.layoutSubtreeIfNeeded()
            view.scrollToVisible(view.bounds)
        }
    }

    private func sizeLabel(_ text: String, size: CGFloat) -> Label {
        let label = Label(text, size: size, color: Theme.ink2, digits: true)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .horizontal)
        return label
    }

    private func groupView(_ group: SettingsStorageGroup) -> SettingsStorageDisclosure {
        let icon = NSImageView(image: .symbol(group.symbol, size: 14))
        icon.contentTintColor = StorageSettingsTab.color(group.id)
        icon.translatesAutoresizingMaskIntoConstraints = false
        let iconBox = BoxView(fill: Theme.hover, radius: 8).constrain(width: 32, height: 32)
        iconBox.addSubview(icon)
        NSLayoutConstraint.activate([icon.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor), icon.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor)])
        let names = VStack(spacing: 2)
        names.add(Label(group.label, size: 13, weight: .medium), fill: false).add(Label(group.detail, size: 12, color: Theme.ink2), fill: false)
        let content = HStack(spacing: 12)
        content.add(iconBox).add(names).addSpacer().add(sizeLabel(formatBytes(group.bytes), size: 13))
        let key = "group." + group.id
        let view = SettingsStorageDisclosure(content: content, insets: NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16),
                                             label: group.label, open: expanded.contains(key)) { [weak self] in
            self?.groupBody(group) ?? NSView()
        }
        view.onToggle = { [weak self] open in self?.remember(key, open: open) }
        return view
    }

    private func groupBody(_ group: SettingsStorageGroup) -> NSView {
        let column = VStack(spacing: 0, insets: NSEdgeInsets(top: 0, left: 16, bottom: 14, right: 16))
        let items = group.listed
        var last: NSView?
        if items.isEmpty {
            let empty = Label(T.noFiles, size: 12, color: Theme.ink2)
            column.add(empty)
            column.edgeInsets.top = 12
            last = empty
        }
        for (index, item) in items.enumerated() {
            if index > 0 { column.add(Divider()) }
            let view = itemView(item)
            column.add(view)
            last = view
        }
        if let last = last { column.setCustomSpacing(12, after: last) }
        if !group.foot.isEmpty { column.add(SettingsLayout.note(group.foot)) }
        let body = VStack(spacing: 0)
        body.add(Divider()).add(column)
        return body
    }

    private func itemView(_ item: SettingsStorageItem) -> SettingsStorageDisclosure {
        let content = HStack(spacing: 8)
        content.add(Label(item.displayLabel, size: 13)).addSpacer().add(sizeLabel(item.sizeText, size: 12.5))
        let key = "item." + item.id
        let view = SettingsStorageDisclosure(content: content, insets: NSEdgeInsets(top: 10, left: 0, bottom: 10, right: 0), minimumHeight: 40,
                                             label: item.displayLabel, open: expanded.contains(key)) { [weak self] in
            self?.itemBody(item) ?? NSView()
        }
        view.onToggle = { [weak self] open in self?.remember(key, open: open) }
        return view
    }

    /// 条目展开后的内容：说明、文件位置（名称 + 上级目录，不直接摆出完整路径）和操作按钮。
    private func itemBody(_ item: SettingsStorageItem) -> NSView {
        let column = VStack(spacing: 10, insets: NSEdgeInsets(top: 0, left: 0, bottom: 14, right: 0))
        for line in [item.detail] + item.notes where !line.isEmpty {
            column.add(SettingsLayout.note(line))
        }
        let actions = HStack(spacing: 8)
        if let action = item.action {
            let button = ActionButton(T.actionButton(action), style: item.group == "data" ? .destructive : .standard,
                                      tip: SettingsStorageRules.unavailableReason(for: item.id)) { [weak self] in self?.clean(item.id) }
            button.isEnabled = item.clearable && !cleaning
            itemControls.append((button, item.clearable))
            actions.add(button)
        }
        if let tab = item.tab {
            actions.add(ActionButton(T.openSettings) { [weak self] in self?.page?.select(tab) })
        }
        let hasActions = !actions.arrangedSubviews.isEmpty
        if !item.existingPaths.isEmpty || hasActions {
            let footer = HStack(spacing: 12)
            if item.existingPaths.isEmpty {
                footer.addSpacer()
            } else {
                let locations = VStack(spacing: 6)
                for path in item.existingPaths { locations.add(locationRow(path)) }
                locations.setAccessibilityLabel(T.locations)
                footer.add(locations)
            }
            if hasActions { footer.add(actions) }
            column.add(footer)
        }
        return column
    }

    private func locationRow(_ path: String) -> NSView {
        let cell = FileNameCell()
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        cell.configure(FileRow(path: path, kb: 0, isFile: !isDirectory.boolValue), gone: false)
        cell.constrain(height: FileTableView.rowHeight)
        let open = SettingsStoragePressable()
        open.addSubview(cell)
        cell.pin(to: open)
        open.setAccessibilityLabel("在存储感知中查看：" + displayPath(path))
        open.toolTip = "在存储感知中查看：" + displayPath(path)
        open.onPress = { [weak self] in self?.page?.windowController?.showPage("browse", route: path) }
        return open
    }

    // MARK: 清理

    /// 清理的进度与结果，显示在占用概览下面；出现后一直保留到下一次清理。
    private func showFeedback(_ feedback: SettingsStorageRules.Feedback) {
        feedbackLabel.set(feedback.text, color: feedback.ok ? Theme.ink2 : Theme.critical)
        if feedbackRow.isHidden {
            feedbackRow.isHidden = false
            stack.setCustomSpacing(10, after: overview)     // 这句话属于上面的概览，靠近一些
        }
    }

    private func applyBusy() {
        for control in fixedControls { control.isEnabled = !cleaning }
        for entry in itemControls { entry.control.isEnabled = entry.enabled && !cleaning }
        refreshButton.isEnabled = !loading && !cleaning
    }

    private func clearHistory() {
        guard let days = SettingsStorageRules.keepDays(from: keepDaysField.text) else {
            showFeedback(SettingsStorageRules.Feedback(ok: false, text: T.keepDaysInvalid))
            window?.makeFirstResponder(keepDaysField.field)
            return
        }
        clean(SettingsStorageRules.allHistory, keepDays: Double(days))
    }

    /// 发起一项清理。确认、执行与善后都在 SettingsStorageCleanup 里；这里只管界面的忙碌状态与结果。
    private func clean(_ category: String, keepDays: Double? = nil) {
        guard !cleaning else { return }
        cleaning = true
        showFeedback(SettingsStorageRules.Feedback(ok: true, text: T.waiting))
        applyBusy()
        SettingsStorageCleanup.request(category: category, keepDays: keepDays, window: window, delegate: page?.appDelegate,
                                       report: page?.report) { [weak self] reply in
            guard let self = self else { return }
            self.cleaning = false
            self.showFeedback(SettingsStorageRules.feedback(for: reply))
            self.applyBusy()
            // 取消时什么都没变，不必重新统计
            guard reply["cancelled"] as? Bool != true else { return }
            SelfStorageStore.shared.invalidate()
            if self.shown { self.reload() }
        }
    }
}
