// 缓存清理 ·「已删除但仍占用」分栏：文件已被删除、但还被程序打开着的空间，按占用它的程序列出。
// 数据来自扫描时的统计；“重新统计”按需调用一次后端，没有定时刷新。

import AppKit

final class CleanupOpenDeletedView: NSView {
    private static let usageWidth: CGFloat = 96, filesWidth: CGFloat = 48
    private static let releaseShare: CGFloat = 0.3, releaseRange: ClosedRange<CGFloat> = 150...230

    private weak var page: CleanupPage?
    private var header: CleanupCardHeader!
    private var refreshButton: ActionButton!
    private let body = VStack(spacing: 0)
    /// “重新统计”得到的结果；比扫描数据里的新时显示它。
    private var refreshed: OpenDeleted?
    private var refreshing = false
    /// 测试时替换：向后端重新统计。
    var fetch: (_ completion: @escaping ([String: Any]) -> Void) -> Void = { completion in
        Backend.shared.call(["app", "open-deleted"], completion: completion)
    }

    init(page: CleanupPage) {
        self.page = page
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        refreshButton = ActionButton("重新统计") { [weak self] in self?.refresh() }
        header = CleanupCardHeader("已删除但仍被占用的空间", tip: OpenDeleted.tip, trailing: [refreshButton])
        let card = CardView()
        card.content.spacing = 12
        card.content.add(header).add(body)
        addSubview(card)
        card.pin(to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 按当前的数据重画。
    func update() {
        let store = page?.report
        let current = OpenDeleted.newer(OpenDeleted(store?.data?.openDeleted), refreshed)
        body.removeAll()
        header.setCaption(current?.caption ?? "")
        guard let current = current else {
            // 扫描数据里没有这一项，说明生成数据时 lsof 没能运行；数据还没载入时照实说明
            let text = store?.data != nil ? "无法统计（需要系统自带的 lsof）" : store?.loading == true ? "正在读取扫描数据…" : store?.error ?? "暂无扫描记录"
            body.add(emptyState(text))
            return
        }
        guard !current.isNegligible else {
            body.add(emptyState("暂无此类文件"))
            return
        }
        body.add(row(name: label("程序"), usage: label("占用"), files: label("文件数"), release: label("释放方式"), height: 30))
        for app in current.listed {
            body.add(Divider())
            let name = HStack(spacing: 8)
            let title = Label(app.name, size: 13)
            title.lineBreakMode = .byTruncatingMiddle      // 程序名常是 com.apple.… 这样的长标识，首尾都有用
            title.toolTip = app.name
            name.add(title)
            if app.system {
                let tag = Pill("系统组件")
                tag.label.setContentCompressionResistancePriority(.required, for: .horizontal)     // 窄窗口里让名称省略，标记保持完整
                name.add(tag)
            }
            let usage = VStack(spacing: 1)
            usage.add(Label(formatBytes(app.size), size: 13, digits: true), fill: false)
            if app.shared > 0 { usage.add(Label("\(formatBytes(app.shared)) 为共享", size: 11, color: Theme.muted, digits: true), fill: false) }
            let release = Label(app.release, size: 13, color: Theme.ink2, lines: 2)
            release.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)     // 放不下就折行，不要把窗口撑宽
            release.toolTip = app.release
            body.add(row(name: name, usage: usage, files: Label("\(app.files)", size: 13, color: Theme.muted, digits: true), release: release, height: 44))
        }
    }

    private func label(_ text: String) -> Label { Label(text, size: 12, weight: .medium, color: Theme.muted) }

    /// 一行四栏：“占用”“文件数”定宽，“释放方式”占行宽的三成（放不下时折成两行），程序名占满其余。
    /// 每一行用同样的约束，所以各行对齐。
    private func row(name: NSView, usage: NSView, files: NSView, release: NSView, height: CGFloat) -> NSView {
        func cell(_ content: NSView, fill: Bool = false) -> NSView {
            let box = NSView()
            box.translatesAutoresizingMaskIntoConstraints = false
            content.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(content)
            let trailing = fill ? content.trailingAnchor.constraint(equalTo: box.trailingAnchor)
                                : content.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor)
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: box.leadingAnchor), trailing,
                content.centerYAnchor.constraint(equalTo: box.centerYAnchor), box.heightAnchor.constraint(greaterThanOrEqualTo: content.heightAnchor),
            ])
            return box
        }
        let nameCell = cell(name), usageCell = cell(usage), filesCell = cell(files), releaseCell = cell(release, fill: true)
        nameCell.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = HStack(spacing: 12, insets: NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2))
        row.add([nameCell, usageCell, filesCell, releaseCell])
        let share = releaseCell.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: CleanupOpenDeletedView.releaseShare)
        share.priority = NSLayoutConstraint.Priority(490)      // 低于窗口保持自身大小的优先级，否则会为了凑比例把窗口改窄
        NSLayoutConstraint.activate([
            usageCell.widthAnchor.constraint(equalToConstant: CleanupOpenDeletedView.usageWidth),
            filesCell.widthAnchor.constraint(equalToConstant: CleanupOpenDeletedView.filesWidth),
            share, releaseCell.widthAnchor.constraint(greaterThanOrEqualToConstant: CleanupOpenDeletedView.releaseRange.lowerBound),
            releaseCell.widthAnchor.constraint(lessThanOrEqualToConstant: CleanupOpenDeletedView.releaseRange.upperBound),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: height),
        ])
        return row
    }

    // MARK: 重新统计

    private func refresh() {
        guard !refreshing else { return }
        refreshing = true
        refreshButton.isEnabled = false
        refreshButton.title = "统计中…"
        fetch { [weak self] result in
            guard let self = self else { return }
            self.refreshing = false
            self.refreshButton.isEnabled = true
            self.refreshButton.title = "重新统计"
            if result["ok"] as? Bool == true, let fresh = OpenDeleted(result) {
                self.refreshed = fresh
                self.page?.toast("已重新统计")
            } else {
                self.page?.toast("统计失败：" + (result["error"] as? String ?? ""), seconds: 4)
            }
            self.update()
        }
    }
}
