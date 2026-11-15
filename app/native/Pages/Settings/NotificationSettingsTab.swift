// 设置 · 通知：系统通知与应用异常横幅的开关、通知权限检查。

import AppKit

final class NotificationSettingsTab: SettingsFormTab {
    private var permissionRow: FormRow!
    private var permissionButton: ActionButton!

    override func build() {
        typealias T = NotificationSettingsText
        permissionButton = ActionButton(T.permissionButton) { [weak self] in self?.checkPermission() }
        permissionRow = formRow(T.permission, description: T.permissionDetail, controls: [permissionButton])
        let section = formSection(T.section, tip: T.sectionTip, rows: [
            formRow(T.notify, description: T.notifyDetail, controls: [toggle("notify", true, label: T.notify)]),
            formRow(T.appAlerts, description: T.appAlertsDetail, controls: [toggle("notify_app_alerts", true, label: T.appAlerts)]),
            permissionRow,
        ])
        stack.add(section)
        addStatus(after: section)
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
}
