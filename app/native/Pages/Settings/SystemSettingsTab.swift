// 设置 · 系统设置：登录时启动、菜单栏显示与刷新间隔、轻量模式。

import AppKit

final class SystemSettingsTab: SettingsFormTab {
    private var loginSwitch: ToggleSwitch!
    private var loginRow: FormRow!
    private var loginError: String?
    private var activation: NSObjectProtocol?

    override func build() {
        typealias T = SystemSettingsText
        loginSwitch = ToggleSwitch(false, label: T.login) { [weak self] on in self?.setLoginItem(on) }
        loginSwitch.isEnabled = false
        loginRow = formRow(T.login, description: T.loginLoading, controls: [loginSwitch])
        stack.add(formSection(T.startup, rows: [loginRow]))

        let refresh = choice("menubar_refresh_seconds", 2,
                             SettingChoices(presets: T.refreshPresets.map { (value: $0, title: T.refreshOption($0)) }, custom: T.refreshCustomOption),
                             label: T.refresh,
                             normalize: { min(10, max(1, $0)) })       // 与内核实际采用的范围一致
        let metrics = ActionButton(T.metricsButton) { [weak self] in self?.page?.windowController?.showPage("perf") }
        let menubar = formSection(T.menubar, rows: [
            formRow(T.menubarVisible, description: T.menubarVisibleDetail, controls: [toggle("menubar_visible", true, label: T.menubarVisible)]),
            formRow(T.refresh, description: T.refreshDetail, controls: [refresh]),
            formRow(T.metrics, description: T.metricsDetail, controls: [metrics]),
            // 关闭菜单栏显示会同时退出轻量模式，开启轻量模式会打开菜单栏显示：
            // 保存后两个开关都按后端写回的设置刷新（见 SettingsFormTab.store）
            formRow(T.lightweight, description: T.lightweightDetail, controls: [toggle("lightweight_mode", false, label: T.lightweight)]),
        ])
        stack.add(menubar)
        addStatus(after: menubar)
    }

    override func tabDidShow() {
        reloadLoginItem()
        // 用户去「系统设置 → 登录项」批准后回到本程序时，重新读取状态
        if activation == nil {
            activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.reloadLoginItem()
            }
        }
    }

    override func tabDidHide() { stopObserving() }

    deinit { stopObserving() }

    private func stopObserving() {
        if let activation = activation { NotificationCenter.default.removeObserver(activation) }
        activation = nil
    }

    private func setLoginItem(_ on: Bool) {
        loginError = page?.appDelegate?.setLoginItem(on)
        refreshLoginItem()
    }

    /// 重新向系统查询；上一次修改失败的说明不再保留。
    private func reloadLoginItem() {
        loginError = nil
        refreshLoginItem()
    }

    /// 登录项不在设置文件里，状态以系统返回的为准。
    private func refreshLoginItem() {
        guard let delegate = page?.appDelegate else {
            loginSwitch.isEnabled = false
            loginRow.setDescription(SystemSettingsText.loginLoading)
            return
        }
        let state = delegate.loginItemStatus
        loginSwitch.isOn = state.enabled
        loginSwitch.isEnabled = true
        loginRow.setDescription(SystemSettingsText.loginDescription(error: loginError, requiresApproval: state.requiresApproval))
    }
}
