import AppKit

/// 卡片内的滚动内容：小窗口和展开日志时仍能访问全部操作。
final class BrewScrollStack: NSScrollView {
    let stack = VStack(spacing: 10)
    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        drawsBackground = false; hasVerticalScroller = true; autohidesScrollers = true
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        documentView = document
        document.addSubview(stack)
        stack.pin(to: document)
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: contentView.widthAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 窄窗口把详情排到列表下面，整块内容可以滚动；宽窗口保持双栏各自滚动。
final class BrewSplitView: NSView {
    private let scroll = NSScrollView()
    private let document = FlippedView()
    private let list: NSView
    private let detail: NSView
    init(list: NSView, detail: NSView) {
        self.list = list; self.detail = detail
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false; scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        document.autoresizesSubviews = false
        scroll.documentView = document
        addSubview(scroll); scroll.pin(to: self)
        list.translatesAutoresizingMaskIntoConstraints = true
        detail.translatesAutoresizingMaskIntoConstraints = true
        document.addSubview(list); document.addSubview(detail)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() {
        super.layout()
        let compact = bounds.width < 650
        scroll.hasVerticalScroller = compact
        let width = scroll.contentView.bounds.width
        let height = scroll.contentView.bounds.height
        // 内容卡片不向窗口传播双栏的最小宽度，否则窗口无法缩到切换断点。
        if compact {
            document.frame = NSRect(x: 0, y: 0, width: width, height: max(height, 674))
            list.frame = NSRect(x: 0, y: 0, width: width, height: 280)
            detail.frame = NSRect(x: 0, y: 294, width: width, height: 380)
        } else {
            let detailWidth = min(320, max(240, width * 0.35))
            let listWidth = max(0, width - detailWidth - 14)
            document.frame = NSRect(x: 0, y: 0, width: width, height: height)
            list.frame = NSRect(x: 0, y: 0, width: listWidth, height: height)
            detail.frame = NSRect(x: listWidth + 14, y: 0, width: detailWidth, height: height)
        }
    }
}

struct BrewListRow: Equatable {
    let id: String
    let title: String
    let subtitle: String
    let version: String
    var appPath = ""
    var symbol = "shippingbox.fill"
    var status = ""
    var tone = BrewStatusTone.neutral
}

enum BrewStatusTone {
    case neutral, update, pinned
    var color: NSColor {
        switch self { case .neutral: return Theme.ink2; case .update: return Theme.warningText; case .pinned: return Theme.accent }
    }
}

/// 应用使用系统的真实图标，其余包使用统一的工具图标；只在路径变化时读取。
final class BrewPackageIcon: BoxView {
    private let image = NSImageView()
    private let size: CGFloat
    private var shownPath: String?
    init(size: CGFloat) {
        self.size = size
        super.init(frame: .zero)
        radius = 8
        constrain(width: size, height: size)
        image.translatesAutoresizingMaskIntoConstraints = false
        image.imageScaling = .scaleProportionallyUpOrDown
        addSubview(image)
        image.pin(to: self, insets: NSEdgeInsets(top: 3, left: 3, bottom: 3, right: 3))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func set(path: String = "", symbol: String = "shippingbox.fill") {
        if !path.isEmpty {
            if shownPath != path { image.image = AppIconCache.shared.icon(forApp: path, size: size) }
            image.contentTintColor = nil; fill = nil
        } else {
            image.image = .symbol(symbol, size: size * 0.55)
            image.contentTintColor = symbol == "terminal.fill" ? Theme.warningText : Theme.accent
            fill = Theme.hover
        }
        shownPath = path
    }
}

final class BrewSummaryView: CardView {
    enum Destination: String { case formula, cask, outdated, taps }
    var onSelect: ((Destination) -> Void)?
    private var buttons: [BrewSummaryButton] = []
    init() {
        super.init(frame: .zero)
        setPadding(NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16))
        let row = HStack(spacing: 12)
        row.distribution = .fillEqually
        let items: [(Destination, String, String)] = [(.formula, "Formula", "terminal"), (.cask, "Cask", "app"), (.outdated, "可更新", "arrow.down.circle"), (.taps, "软件源", "folder")]
        for (destination, title, symbol) in items {
            let button = BrewSummaryButton(title: title, symbol: symbol) { [weak self] in self?.onSelect?(destination) }
            button.identifier = NSUserInterfaceItemIdentifier("brew-summary-" + destination.rawValue)
            row.add(button)
            buttons.append(button)
        }
        content.add(row)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func set(formulae: Int, casks: Int, outdated: Int?, taps: Int) {
        for (button, text) in zip(buttons, [String(formulae), String(casks), outdated.map(String.init) ?? "未检查", String(taps)]) {
            button.set(text)
        }
    }
}

/// 整个统计项都是原生按钮，文字和图标区域同样响应点击与键盘操作。
private final class BrewSummaryButton: NSButton {
    private let value = Label("—", size: 21, weight: .semibold, digits: true)
    private let handler: () -> Void
    private var hovering = false { didSet { needsDisplay = true } }

    init(title: String, symbol: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(frame: .zero)
        self.title = ""; isBordered = false
        setButtonType(.momentaryChange)
        target = self; action = #selector(activate)
        focusRingType = .exterior
        toolTip = "查看" + title
        setAccessibilityLabel("查看" + title)
        let icon = NSImageView(image: .symbol(symbol, size: 15))
        icon.contentTintColor = Theme.accent; icon.constrain(width: 20)
        let texts = VStack(spacing: 2).add(Label(title, size: 11, color: Theme.muted)).add(value)
        let row = HStack(spacing: 9).add(icon).add(texts)
        addSubview(row)
        row.pin(to: self, insets: NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func set(_ text: String) {
        value.set(text)
        value.font = Theme.digits(text == "未检查" ? 13 : 21, .semibold)
        setAccessibilityValue(text)
    }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func draw(_ dirtyRect: NSRect) {
        if hovering || isHighlighted {
            (isHighlighted ? Theme.highlight : Theme.hover).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        }
    }
    @objc private func activate() { handler() }
}

/// 虚拟列表：软件目录较大时只创建可见行，刷新时按稳定标识保留选择。
final class BrewListView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let empty = Label("", size: 12, color: Theme.muted, lines: 0)
    private var rows: [BrewListRow] = []
    private var applying = false
    private var selectedID: String?
    var onSelect: ((String?) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        let name = NSTableColumn(identifier: .init("name"))
        name.title = "软件包 / 软件源"; name.minWidth = 150
        let version = NSTableColumn(identifier: .init("version"))
        version.title = "版本 / 状态"; version.width = 112; version.minWidth = 76; version.maxWidth = 140
        table.addTableColumn(name); table.addTableColumn(version)
        table.dataSource = self; table.delegate = self
        table.rowHeight = 56
        table.intercellSpacing = NSSize(width: 10, height: 0)
        table.style = .plain
        table.headerView = nil
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.usesAlternatingRowBackgroundColors = false
        table.focusRingType = .none
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.allowsColumnReordering = false
        table.allowsEmptySelection = true
        table.setAccessibilityLabel("Homebrew 软件包和软件源")
        scroll.documentView = table
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.contentView.wantsLayer = true
        scroll.contentView.layer?.masksToBounds = true
        let heading = HStack(spacing: 10)
        let versionTitle = Label("版本 / 状态", size: 11, color: Theme.muted)
        versionTitle.alignment = .right; versionTitle.constrain(width: 112)
        heading.add(Label("软件包 / 软件源", size: 11, color: Theme.muted)).addSpacer().add(versionTitle)
        addSubview(heading)
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: topAnchor), heading.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            heading.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7), heading.heightAnchor.constraint(equalToConstant: 24),
        ])
        let line = Divider(); addSubview(line)
        NSLayoutConstraint.activate([
            line.topAnchor.constraint(equalTo: heading.bottomAnchor), line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        addSubview(scroll); scroll.pin(to: self, insets: NSEdgeInsets(top: 28, left: 0, bottom: 0, right: 0))
        empty.alignment = .center
        addSubview(empty)
        NSLayoutConstraint.activate([
            empty.centerXAnchor.constraint(equalTo: centerXAnchor), empty.centerYAnchor.constraint(equalTo: centerYAnchor),
            empty.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(_ rows: [BrewListRow], selected: String?, placeholder: String) {
        empty.set(placeholder); empty.isHidden = !rows.isEmpty
        guard rows != self.rows || selected != selectedID else { return }
        applying = true
        self.rows = rows
        selectedID = selected
        table.reloadData()
        if let index = rows.firstIndex(where: { $0.id == selected }) { table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) }
        else { table.deselectAll(nil) }
        applying = false
    }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !applying else { return }
        onSelect?(rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].id : nil)
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let item = rows[row]
        if tableColumn?.identifier.rawValue == "version" {
            let id = NSUserInterfaceItemIdentifier("brew-version")
            let cell = tableView.makeView(withIdentifier: id, owner: self) as? BrewVersionCell ?? BrewVersionCell()
            cell.identifier = id; cell.set(item)
            return cell
        }
        let id = NSUserInterfaceItemIdentifier("brew-name")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? BrewNameCell ?? BrewNameCell()
        cell.identifier = id
        cell.title.set(item.title); cell.subtitle.set(item.subtitle)
        cell.icon.set(path: item.appPath, symbol: item.symbol)
        cell.toolTip = item.title + "\n" + item.subtitle
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { BrewSelectionRow() }
}

private final class BrewSelectionRow: NSTableRowView {
    private var hovering = false
    override var isSelected: Bool { didSet { needsDisplay = true } }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override func drawBackground(in dirtyRect: NSRect) {
        guard isSelected || hovering else { return }
        (isSelected ? Theme.highlight : Theme.hover).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 8, yRadius: 8).fill()
        if isSelected {
            Theme.accent.setFill()
            NSBezierPath(roundedRect: NSRect(x: 3, y: 12, width: 3, height: max(0, bounds.height - 24)), xRadius: 1.5, yRadius: 1.5).fill()
        }
    }
    override func drawSelection(in dirtyRect: NSRect) {}
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
}

private final class BrewNameCell: NSTableCellView {
    let icon = BrewPackageIcon(size: 32)
    let title = Label("", size: 12.5, weight: .medium)
    let subtitle = Label("", size: 10.5, color: Theme.muted)
    override init(frame: NSRect) {
        super.init(frame: frame)
        let stack = VStack(spacing: 3)
        stack.add(title).add(subtitle)
        let row = HStack(spacing: 10).add(icon).add(stack)
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class BrewVersionCell: NSTableCellView {
    private let version = Label("", size: 11.5, color: Theme.ink2, digits: true)
    private let status = Pill("")
    override init(frame: NSRect) {
        super.init(frame: frame)
        version.alignment = .right
        let stack = VStack(spacing: 3, alignment: .trailing)
        stack.add(version).add(status, fill: false)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func set(_ row: BrewListRow) {
        version.set(row.version.isEmpty ? "—" : row.version)
        version.toolTip = row.version
        status.isHidden = row.status.isEmpty
        status.set(row.status, color: row.tone.color, background: Theme.alpha(row.tone.color, 0.10))
    }
}

/// 普通详情使用独立字段；只有展开后才展示路径、依赖和原始卸载规则。
final class BrewDetailsView: NSView {
    private let icon = BrewPackageIcon(size: 42)
    private let title = Label("选择软件包", size: 17, weight: .semibold, lines: 2)
    private let token = Label("", size: 11, color: Theme.muted)
    private let descriptionLabel = Label.selectable("", size: 12)
    private let badges = HStack(spacing: 6)
    private let facts = VStack(spacing: 9)
    private let advanced = VStack(spacing: 8)
    private let advancedText = Label.selectable("", size: 11)
    private var toggle: AppCleanerDisclosureButton!
    private var open = false
    private var signature: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        let names = VStack(spacing: 3).add(title).add(token)
        let heading = HStack(spacing: 10, alignment: .centerY).add(icon).add(names)
        toggle = AppCleanerDisclosureButton(color: Theme.ink2) { [weak self] in
            guard let self = self else { return }; self.open.toggle(); self.syncDisclosure()
        }
        advanced.add(Divider()).add(toggle, fill: false).add(advancedText)
        let stack = VStack(spacing: 14).add(heading).add(descriptionLabel).add(badges, fill: false).add(facts).add(advanced)
        addSubview(stack); stack.pin(to: self)
        syncDisclosure()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func syncDisclosure() {
        toggle.set(title: "安装位置与规则", open: open)
        advancedText.isHidden = !open
    }

    func set(package p: BrewPackage?, tap: String?, latest: String?) {
        let detail = p.map(BrewRepository.detail) ?? ""
        let key = (p?.id ?? tap ?? "") + detail + (p?.appPath ?? "") + (latest ?? "")
        guard key != signature else { return }
        signature = key; open = false; syncDisclosure()
        title.set(tap ?? p?.title ?? "选择软件包")
        token.set(p?.name ?? ""); token.isHidden = p == nil
        icon.set(path: p?.appPath ?? "", symbol: tap != nil ? "folder.fill" : p?.kind == .formula ? "terminal.fill" : "shippingbox.fill")
        descriptionLabel.set(tap != nil ? "管理这个软件源及其提供的软件包。" : p == nil ? "选择一项，查看版本、来源与依赖。" : p!.description)
        descriptionLabel.isHidden = descriptionLabel.stringValue.isEmpty
        badges.removeAll(); facts.removeAll()
        guard let p = p else { advanced.isHidden = true; return }
        badges.add(Pill(p.kind.title, color: Theme.accent, background: Theme.hover))
        badges.add(Pill(latest != nil ? "可更新" : p.installed ? "已安装" : "未安装", color: latest != nil ? Theme.warningText : Theme.ink2))
        if p.pinned { badges.add(Pill("已固定", color: Theme.accent)) }
        var entries = [(p.installed ? "当前版本" : "可用版本", p.version.isEmpty ? "未知" : p.version)]
        let available = latest ?? p.availableVersion
        if p.installed, !available.isEmpty, available != p.version { entries.append(("可用版本", available)) }
        if !p.tap.isEmpty { entries.append(("软件源", p.tap)) }
        if p.kind == .formula, p.installed { entries.append(("安装方式", p.installedOnRequest ? "主动安装" : "作为依赖")) }
        for (label, value) in entries {
            let key = Label(label, size: 11.5, color: Theme.muted); key.constrain(width: 60)
            let row = HStack(spacing: 10, alignment: .top).add(key).add(Label.selectable(value, size: 12, color: Theme.ink))
            facts.add(row)
        }
        advanced.isHidden = false
        var extra = [p.path.isEmpty ? "" : "安装位置\n" + displayPath(p.path)]
        if p.installedVersions.count > 1 { extra.append("已安装版本\n" + p.installedVersions.joined(separator: "、")) }
        if !p.dependencies.isEmpty { extra.append("依赖\n" + p.dependencies.joined(separator: "、")) }
        let artifacts = p.metadata["artifacts"] as? [[String: Any]] ?? []
        let rules = artifacts.filter { $0["uninstall"] != nil || $0["zap"] != nil }
        if let data = try? JSONSerialization.data(withJSONObject: rules, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), !rules.isEmpty {
            extra.append("卸载 / 配置清理规则\n" + String(decoding: data, as: UTF8.self))
        }
        advancedText.set(extra.filter { !$0.isEmpty }.joined(separator: "\n\n"))
        advanced.isHidden = advancedText.stringValue.isEmpty
    }
}

/// 可复制的详情和操作输出，不随每次状态刷新重建 NSTextView。
final class BrewTextView: NSScrollView {
    private let text = NSTextView()
    private let followsOutput: Bool
    init(monospaced: Bool = false, followsOutput: Bool = false) {
        self.followsOutput = followsOutput
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        drawsBackground = false
        hasVerticalScroller = true; autohidesScrollers = true
        text.isEditable = false; text.isSelectable = true
        text.drawsBackground = false
        text.font = monospaced ? .monospacedSystemFont(ofSize: 11, weight: .regular) : Theme.font(12)
        text.textColor = Theme.ink2
        text.textContainerInset = NSSize(width: 4, height: 6)
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.minSize = .zero; text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        documentView = text
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func set(_ value: String) {
        guard text.string != value else { return }
        let wasAtBottom = documentVisibleRect.maxY >= text.bounds.maxY - 24
        text.string = value
        if followsOutput && wasAtBottom { text.scrollToEndOfDocument(nil) }
    }
}
