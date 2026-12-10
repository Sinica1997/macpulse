// 通知：总开关、权限与紧凑的类型入口；阈值仅在点击后打开的小窗口里显示。

import AppKit

final class NotificationSettingsTab: SettingsFormTab {
    private var permissionRow: FormRow!
    private var permissionButton: ActionButton!
    private var testButton: ActionButton!
    private var categoryRows: [NotificationCategory: FormRow] = [:]
    private var detailWindow: SettingsDetailWindow?

    override func build() {
        typealias T = NotificationSettingsText
        permissionButton = ActionButton(T.permissionButton) { [weak self] in self?.checkPermission() }
        testButton = ActionButton(T.testButton) { [weak self] in self?.testNotification() }
        permissionRow = formRow(T.permission, tip: T.permissionDetail, controls: [permissionButton, testButton])
        let section = formSection(T.section, tip: T.sectionTip, rows: [
            formRow(T.notify, controls: [toggle("notify", true, label: T.notify)]),
            permissionRow,
        ])
        stack.add(section)
        addStatus(after: section)
        let rows = NotificationCategory.allCases.filter { $0 != .recording }.map { category in makeCategoryRow(category) }
        stack.add(formSection("异常通知类型", rows: rows))
        stack.add(formSection(rows: [makeCategoryRow(.recording)]))
    }

    private func makeCategoryRow(_ category: NotificationCategory) -> FormRow {
        let button = ActionButton(category == .recording ? "设置…" : "设置阈值…") { [weak self] in self?.openCategory(category) }
        button.setAccessibilityLabel("设置" + category.title)
        let controls: [NSView] = category.notificationKey.map { [toggle($0, true, label: category.title + "通知"), button] } ?? [button]
        let row = formRow(category.title, description: category.summary(config), controls: controls)
        categoryRows[category] = row
        return row
    }

    private func openCategory(_ category: NotificationCategory) {
        guard let page = page, let window = window else { return }
        detailWindow?.close()
        let tab = AlertSettingsTab()
        tab.category = category
        let detail = SettingsDetailWindow(title: category.title, tab: tab, page: page) { [weak self] in self?.detailWindow = nil }
        detailWindow = detail
        detail.present(in: window)
    }

    override func configChanged() {
        super.configChanged()
        for (category, row) in categoryRows { row.setDescription(category.summary(config)) }
    }

    /// 首次检查时系统会弹出授权询问；之后只返回当前的授权状态。结果留在这一行的说明里。
    private func checkPermission() {
        guard let delegate = page?.appDelegate else { return }
        permissionButton.isEnabled = false
        permissionRow.setDescription(NotificationSettingsText.permissionChecking)
        delegate.requestNotificationPermission { [weak self] granted, error in
            guard let self = self else { return }
            self.permissionButton.isEnabled = true
            self.permissionRow.setDescription(NotificationSettingsText.permissionDescription(granted: granted, error: error))
        }
    }

    private func testNotification() {
        guard let delegate = page?.appDelegate else { return }
        testButton.isEnabled = false
        permissionRow.setDescription(NotificationSettingsText.testSending)
        delegate.sendTestNotification { [weak self] error in
            guard let self else { return }
            self.testButton.isEnabled = true
            self.permissionRow.setDescription(error ?? NotificationSettingsText.testSubmitted)
        }
    }
}
