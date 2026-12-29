import AppKit

final class AboutSettingsTab: SettingsFormTab {
    private var updater: AppUpdater? { page?.appDelegate?.updater }
    private var subscription: Subscription?
    private var checkButton: ActionButton!
    private var installButton: ActionButton!
    private var statusRow: FormRow!
    private var releaseSection: FormSection!
    private var releaseNotes: MarkdownTextView!
    private var installRow: FormRow!
    private var notesBlock: FormBlock!
    /// 下载、校验、准备重启时的进度条（只在这些阶段显示）。
    private var progressRow: FormBlock!
    private let progressTitle = Label("", size: 12.5, weight: .medium)
    private let progressDetail = Label("", size: 11.5, color: Theme.muted, digits: true)
    private let progressMeter = MeterView(height: 6)
    private let progressSpinner = NSProgressIndicator()
    private var showingProgress = false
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
        installRow = formRow("", controls: [notes, installButton])
        notesBlock = FormBlock(releaseNotes)
        progressRow = FormBlock(progressView())
        releaseSection = formSection("可用更新", rows: [installRow, notesBlock])
        stack.add(releaseSection)
        subscription = updater.changed.add { [weak self] in self?.refresh() }
        refresh()
    }

    /// 下载进度：上方是阶段和数字，下方是进度条；安装包总大小未知时改用不定长指示条。
    private func progressView() -> NSView {
        progressDetail.alignment = .right
        progressSpinner.style = .bar
        progressSpinner.isIndeterminate = true
        progressSpinner.controlSize = .small
        progressSpinner.isDisplayedWhenStopped = false
        progressSpinner.translatesAutoresizingMaskIntoConstraints = false
        progressSpinner.heightAnchor.constraint(equalToConstant: 6).isActive = true
        progressMeter.setAccessibilityLabel("下载进度")
        let head = HStack(spacing: 8)
        head.add(progressTitle).addSpacer().add(progressDetail)
        let column = VStack(spacing: 7)
        column.add(head).add(progressMeter).add(progressSpinner)
        return column
    }

    /// 下载、校验、准备重启期间在“可用更新”里显示进度条，其余时候不占位置。
    private func updateProgress(_ updater: AppUpdater) {
        let active = [.downloading, .installing].contains(updater.phase)
        if active != showingProgress {
            showingProgress = active
            releaseSection.setRows(active ? [installRow, progressRow, notesBlock] : [installRow, notesBlock])
        }
        guard active else {
            progressSpinner.stopAnimation(nil)
            return
        }
        let fraction = updater.verifying ? 1 : updater.downloadFraction
        progressTitle.set(updater.verifying ? "正在校验并准备更新…" : updater.message)
        if updater.verifying {
            progressDetail.set("100%")
        } else if let fraction {
            progressDetail.set("\(Int((fraction * 100).rounded()))% · \(formatBytes(Double(updater.downloadedBytes))) / \(formatBytes(Double(updater.downloadTotalBytes ?? 0)))")
        } else if updater.phase == .downloading {
            progressDetail.set("已下载 \(formatBytes(Double(updater.downloadedBytes)))")
        } else {
            progressDetail.set("")
        }
        progressMeter.isHidden = fraction == nil
        progressSpinner.isHidden = fraction != nil
        if let fraction {
            progressMeter.fraction = fraction
            progressSpinner.stopAnimation(nil)
        } else {
            progressSpinner.startAnimation(nil)
        }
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
        installButton.title = installTitle(updater.phase)
        // 进行中或不可用时退为低调样式：只是禁用的蓝色主按钮仍像在提示“点这里”，容易误解。
        installButton.muted = !installButton.isEnabled
        updateProgress(updater)
        var text = updater.message
        if let checked = updater.lastChecked { text += (text.isEmpty ? "" : "\n") + "上次检查 " + formatDateTime(checked.timeIntervalSince1970) }
        statusRow.setDescription(text.isEmpty ? "尚未检查更新" : text)
        releaseSection.isHidden = updater.release == nil
        releaseNotes.set(updater.release.map {
            MarkdownText.releaseNotes(version: $0.version, markdown: $0.body, baseURL: $0.html_url)
        } ?? NSAttributedString())
        switches[.automaticInstall]?.isEnabled = updater.installBlockReason == nil
    }

    private func installTitle(_ phase: AppUpdater.Phase) -> String {
        switch phase {
        case .ready: return "重启并安装"
        case .downloading: return "正在下载…"
        case .installing: return "正在准备重启…"
        default: return "下载并更新"
        }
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
    /// `started`：用户确认更新后调用（开始下载，或已下载时重启安装），用来把界面切到更新页看进度。
    static func confirm(_ updater: AppUpdater, window: NSWindow?, details: (() -> Void)?, started: (() -> Void)? = nil) {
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
            case 0: updater?.download(); started?()        // 已下载时直接重启安装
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
