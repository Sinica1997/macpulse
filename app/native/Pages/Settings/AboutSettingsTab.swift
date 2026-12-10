import AppKit

final class AboutSettingsTab: SettingsFormTab {
    private var updater: AppUpdater? { page?.appDelegate?.updater }
    private var subscription: Subscription?
    private var checkButton: ActionButton!
    private var installButton: ActionButton!
    private var statusRow: FormRow!
    private var releaseSection: FormSection!
    private var releaseNotes: MarkdownTextView!
    private var switches: [AppUpdater.Preference: ToggleSwitch] = [:]

    override func build() {
        guard let updater else { return }
        checkButton = ActionButton("检查更新", symbol: "arrow.triangle.2.circlepath") { [weak self] in self?.updater?.check() }
        let icon = NSImageView(image: NSImage(named: "AppIcon") ?? .symbol("waveform.path.ecg", size: 44))
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.constrain(width: 56, height: 56)
        icon.setAccessibilityLabel("MacPulse 图标")
        let identity = VStack(spacing: 4)
        identity.add(Label("MacPulse", size: 21, weight: .semibold), fill: false)
        identity.add(Label("版本 \(updater.currentVersion)", size: 13, color: Theme.ink2), fill: false)
        let header = HStack(spacing: 14)
        header.add(icon).add(identity).addSpacer().add(checkButton)
        let project = ActionButton("项目主页", symbol: "globe") {
            NSWorkspace.shared.open(URL(string: "https://github.com/\(UpdateRelease.repository)")!)
        }
        let releases = ActionButton("更新日志", symbol: "arrow.up.right.square") { NSWorkspace.shared.open(UpdateRelease.releasesURL) }
        let links = HStack(spacing: 10)
        links.add(project).add(releases).addSpacer()
        statusRow = formRow("更新状态")
        stack.add(formSection(rows: [FormBlock(header), FormBlock(links), statusRow]))
        stack.add(formSection("自动更新", rows: [
            preference(.automaticChecks, "自动检查更新", "启动时及运行期间每 6 小时检查一次。"),
            preference(.automaticInstall, "自动下载并安装", "自动检查发现新版后下载，窗口关闭且任务结束时安装并重启。"),
            preference(.prompts, "更新提示", "发现新版时在侧栏“设置”下方显示下载图标，并弹出系统横幅（启动时仍未更新会再提醒，每天至多一次）。"),
        ], footer: updater.installBlockReason))
        installButton = ActionButton("下载并更新", symbol: "arrow.down.to.line", style: .primary) { [weak self] in self?.confirmInstall() }
        let notes = ActionButton("查看发布说明", style: .link) { [weak self] in
            if let url = self?.updater?.release?.html_url { NSWorkspace.shared.open(url) }
        }
        releaseNotes = MarkdownTextView()
        releaseNotes.setContentCompressionResistancePriority(SettingsLayout.wrapPriority, for: .horizontal)
        releaseSection = formSection("可用更新", rows: [
            formRow("", controls: [notes, installButton]), FormBlock(releaseNotes),
        ])
        stack.add(releaseSection)
        subscription = updater.changed.add { [weak self] in self?.refresh() }
        refresh()
    }

    private func preference(_ key: AppUpdater.Preference, _ title: String, _ description: String) -> FormRow {
        let toggle = ToggleSwitch(updater?.enabled(key) == true, label: title) { [weak self] on in self?.updater?.set(key, on) }
        switches[key] = toggle
        return formRow(title, description: description, controls: [toggle])
    }

    override func tabDidShow() { refresh() }

    private func refresh() {
        guard let updater, checkButton != nil else { return }
        switches.forEach { $0.value.isOn = updater.enabled($0.key) }
        checkButton.isEnabled = !updater.busy
        installButton.isEnabled = !updater.busy && updater.installBlockReason == nil
        installButton.title = updater.phase == .ready ? "重启并安装" : "下载并更新"
        var text = updater.message
        if let checked = updater.lastChecked { text += (text.isEmpty ? "" : "\n") + "上次检查 " + formatDateTime(checked.timeIntervalSince1970) }
        statusRow.setDescription(text.isEmpty ? "尚未检查更新" : text)
        releaseSection.isHidden = updater.release == nil
        releaseNotes.set(updater.release.map {
            MarkdownText.releaseNotes(version: $0.version, markdown: $0.body, baseURL: $0.html_url)
        } ?? NSAttributedString())
        switches[.automaticInstall]?.isEnabled = updater.installBlockReason == nil
    }

    private func confirmInstall() {
        guard let updater else { return }
        UpdatePrompt.confirm(updater, window: window, details: nil)
    }
}

/// 侧栏下载图标、状态栏菜单和设置页共用的更新文案与确认框（参照 Codex：“现在更新 {应用}？… 将退出以安装更新”）。
enum UpdatePrompt {
    static func title(for updater: AppUpdater) -> String {
        let version = updater.release?.version ?? ""
        switch updater.phase {
        case .downloading: return "正在下载 \(version)…"
        case .installing: return "正在准备重启…"
        case .ready: return "重启以完成更新"
        case .failed: return "更新失败，点击查看"
        default: return version.isEmpty ? "有可用更新" : "更新到 \(version)"
        }
    }

    /// 确认框的文字内容。回归检查替换 `present` 后只读取这些文字，不创建 NSAlert：
    /// NSAlert 的界面会加载应用图标，在没有图形会话的环境（CI）里可能一直等待系统图标服务。
    struct Content: Equatable {
        let message: String
        let detail: String
        let buttons: [String]
    }

    /// `details` 不为空时多一个“查看更新内容”按钮（打开设置里的关于页面）。
    static func confirm(_ updater: AppUpdater, window: NSWindow?, details: (() -> Void)?) {
        guard let release = updater.release else { details?(); return }
        if let reason = updater.installBlockReason {
            present(Content(message: "无法在当前位置自动更新", detail: reason, buttons: ["前往 GitHub 下载", "取消"]), window) { choice in
                if choice == 0 { NSWorkspace.shared.open(release.html_url) }
            }
            return
        }
        let ready = updater.phase == .ready
        let detail = ready
            ? "MacPulse \(release.version) 已下载并校验。MacPulse 将退出并重新打开以完成安装。"
            : "将下载 MacPulse \(release.version) 并校验安装包，完成后 MacPulse 会退出并重新打开以完成安装。正在进行的扫描、清理或 AI 分析需要先结束。"
        var buttons = [ready ? "重启并更新" : "更新", "取消"]
        if details != nil { buttons.append("查看更新内容") }
        present(Content(message: "现在更新 MacPulse？", detail: detail, buttons: buttons), window) { [weak updater] choice in
            switch choice {
            case 0: updater?.download()        // 已下载时直接重启安装
            case 2: details?()
            default: break
            }
        }
    }

    /// 弹出确认框，`finish` 收到所选按钮的序号（从 0 开始）；回归检查替换它直接给出选择，不显示窗口。
    static var present: (Content, NSWindow?, @escaping (Int) -> Void) -> Void = { content, window, finish in
        let alert = NSAlert()
        alert.messageText = content.message
        alert.informativeText = content.detail
        content.buttons.forEach { alert.addButton(withTitle: $0) }
        let handle: (NSApplication.ModalResponse) -> Void = {
            finish($0.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue)
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: handle) }
        else { handle(alert.runModal()) }
    }
}
