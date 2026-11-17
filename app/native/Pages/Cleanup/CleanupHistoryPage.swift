// 清理历史页：MacPulse 移到废纸篓的项目按批列出，可以整批放回原位置。
// 每一项现在能不能放回在后台检查；页面隐藏后不做任何工作。

import AppKit

final class CleanupHistoryPage: PageViewController {
    private static let subtitle = "MacPulse 每次移到废纸篓的项目按批记录，可以整批放回原位置。已清空废纸篓、或原位置已有同名项目的会跳过。"

    private let scroll = PageScrollView()
    private let card = CardView()
    private let caption = Label("", size: 12, color: Theme.muted, digits: true)
    private let list = VStack(spacing: 0)
    private var clearButton: ActionButton!
    private var subscriptions: [Subscription] = []
    /// 每一批的状态（后台算好）；批次 id → 各项状态。
    private var states: [String: [CleanupItemState]] = [:]
    private var request = 0

    override func loadView() {
        super.loadView()
        view.addSubview(scroll)
        scroll.pin(to: view)
        let header = PageHeader("清理历史", subtitle: CleanupHistoryPage.subtitle)
        clearButton = ActionButton("清除记录…", symbol: "xmark.bin", tip: "只删除这里的记录，不影响废纸篓中的文件") { [weak self] in self?.confirmClear() }
        header.tools.add(clearButton)
        header.tools.add(ActionButton("刷新", symbol: "arrow.clockwise") { [weak self] in self?.refresh() })
        scroll.stack.add(header, spacingAfter: 12)
        card.addHeader("移到废纸篓的记录", tip: "只记录移到废纸篓的操作：缓存清理、AI 工具缓存、应用卸载、大文件、存储感知等页面里的删除。"
                       + "永久删除和清空废纸篓无法恢复，不记录。\n恢复时外层文件夹先放回；原来的上级文件夹已不存在时会重新创建。",
                       trailing: [caption])
        card.content.add(list)
        scroll.stack.add(card)
    }

    override func pageDidShow() {
        super.pageDidShow()
        subscriptions = [
            CleanupHistory.shared.changed.add { [weak self] in self?.refresh() },
            // 废纸篓清空或移走了东西：能否恢复跟着变
            TrashActions.changed.add { [weak self] in if !TrashActions.busy { self?.refresh() } },
        ]
        refresh()
    }

    override func pageDidHide() {
        super.pageDidHide()
        subscriptions.removeAll()
        request += 1
    }

    // MARK: 内容

    private func refresh() {
        let batches = CleanupHistory.shared.batches
        render(batches)
        request += 1
        let current = request
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var computed: [String: [CleanupItemState]] = [:]
            for batch in batches { computed[batch.id] = batch.items.map(CleanupHistory.state) }
            DispatchQueue.main.async {
                guard let self = self, current == self.request else { return }
                self.states = computed
                self.render(CleanupHistory.shared.batches)
            }
        }
    }

    private func render(_ batches: [CleanupBatch]) {
        list.removeAll()
        clearButton.isEnabled = !batches.isEmpty
        let total = batches.reduce(0) { $0 + $1.bytes }
        caption.set(batches.isEmpty ? "" : "\(batches.count) 批 · 共 \(formatBytes(total))")
        guard !batches.isEmpty else {
            list.add(emptyState("还没有清理记录。在 MacPulse 中把项目移到废纸篓后，会在这里出现，可以整批放回原位置。"))
            return
        }
        for (index, batch) in batches.enumerated() {
            if index > 0 { list.add(Divider()) }
            list.add(row(batch, states: states[batch.id]))
        }
    }

    private static func symbol(for source: String) -> String {
        switch source {
        case "应用卸载": return "app.badge.checkmark"
        case "AI 工具缓存": return "sparkles"
        case "缓存清理": return "sparkles.rectangle.stack"
        case "大文件": return "doc.fill"
        case "存储感知": return "folder.fill"
        default: return "trash"
        }
    }

    private func row(_ batch: CleanupBatch, states: [CleanupItemState]?) -> NSView {
        let icon = NSImageView(image: .symbol(CleanupHistoryPage.symbol(for: batch.source), size: 15))
        icon.contentTintColor = Theme.accent
        icon.constrain(width: 22)
        let title = Label(formatDateTime(batch.time) + "  ·  " + batch.source + (batch.title.isEmpty ? "" : " · " + batch.title),
                          size: 13, weight: .semibold)
        var facts = ["\(batch.items.count) 项", formatBytes(batch.bytes)]
        let restorable = states?.filter { $0 == .restorable }.count ?? 0
        var trailing: NSView
        if let states = states {
            let restored = states.filter { $0 == .restored }.count
            let gone = states.filter { $0 == .gone }.count
            let occupied = states.filter { $0 == .occupied }.count
            if restorable > 0 && restorable < states.count { facts.append("可恢复 \(restorable) 项") }
            if restored > 0 && restored < states.count { facts.append("已恢复 \(restored) 项") }
            if gone > 0 && gone < states.count { facts.append("\(gone) 项已不在废纸篓") }
            if occupied > 0 { facts.append("\(occupied) 项原位置已有同名项目") }
            if restorable > 0 {
                trailing = ActionButton("恢复", symbol: "arrow.uturn.backward", style: .accent,
                                        tip: "把这一批里还在废纸篓中的 \(restorable) 项放回原位置") { [weak self] in self?.restore(batch) }
                (trailing as? NSButton)?.isEnabled = !CleanupHistory.shared.restoring
            } else if restored == states.count {
                trailing = Pill.status("已恢复", Theme.good)
            } else if gone == states.count {
                trailing = Pill.status("已不在废纸篓", Theme.muted)
            } else {
                trailing = Pill.status("无法恢复", Theme.muted)
            }
        } else {
            trailing = Label("正在检查…", size: 11.5, color: Theme.muted)
        }
        let paths = batch.items.map { displayPath($0.original) }
        let preview = paths.prefix(2).joined(separator: "、") + (paths.count > 2 ? " 等 \(paths.count) 项" : "")
        let detail = Label(facts.joined(separator: " · "), size: 12, color: Theme.ink2, digits: true)
        let pathLabel = Label(preview, size: 11.5, color: Theme.muted)
        pathLabel.lineBreakMode = .byTruncatingMiddle
        let texts = VStack(spacing: 3)
        texts.add(title).add(detail).add(pathLabel)
        let line = HStack(spacing: 10, alignment: .centerY, insets: NSEdgeInsets(top: 10, left: 2, bottom: 10, right: 2))
        line.add(icon).add(texts).addSpacer(minimum: 12).add(trailing)
        texts.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // 悬停查看这一批的全部路径（最多 40 个）
        line.toolTip = paths.prefix(40).joined(separator: "\n") + (paths.count > 40 ? "\n… 共 \(paths.count) 项" : "")
        return line
    }

    // MARK: 操作

    private func restore(_ batch: CleanupBatch) {
        toast("正在放回原位置…")
        CleanupHistory.shared.restore(batch.id) { [weak self] result in
            guard let self = self else { return }
            if result.skipped.isEmpty {
                self.toast("已放回 \(result.restored.count) 项", seconds: 3)
            } else {
                let lines = result.skipped.prefix(6).map { displayPath($0.path) + "：" + $0.reason }
                FileActions.alert(result.restored.isEmpty ? "没有放回任何项目" : "已放回 \(result.restored.count) 项，跳过 \(result.skipped.count) 项",
                                  lines.joined(separator: "\n") + (result.skipped.count > 6 ? "\n…" : ""), in: self.view.window)
            }
            // 扫描数据里的大小不会因为恢复而改变；存储感知等页面按删除标记的变化自行刷新
        }
    }

    private func confirmClear() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "清除全部清理记录？"
        alert.informativeText = "只删除这里的记录，废纸篓中的文件不受影响；清除后无法再从这里整批恢复，但仍可在废纸篓中手动放回。"
        alert.addButton(withTitle: "取消").keyEquivalent = "\r"
        let confirm = alert.addButton(withTitle: "清除记录")
        confirm.hasDestructiveAction = true
        confirm.keyEquivalent = ""
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertSecondButtonReturn { CleanupHistory.shared.clear() }
        }
        if let window = view.window, window.isVisible { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
    }
}
