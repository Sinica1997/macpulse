import AppKit

final class HomebrewPage: PageViewController {
    private let service = HomebrewService.shared
    private var subscription: Subscription?
    private let header = PageHeader("Homebrew", subtitle: "软件包、应用与软件源")
    private var tabs: SegmentedTabs!
    private var kindSelect: PopupSelect!
    private var stateSelect: PopupSelect!
    private let query = AppCleanerSearchField(placeholder: "搜索包名或描述…", label: "搜索 Homebrew 软件包")
    private let tapName = NSTextField(string: "")
    private var searchButton: ActionButton!
    private var refreshButton: ActionButton!
    private var checkButton: ActionButton!
    private var upgradeAllButton: ActionButton!
    private var addTapButton: ActionButton!
    private var tabsKey = "installed"
    private var kindKey = "all"
    private var stateKey = "all"
    private let toolbar = VStack(spacing: 8)
    private let tapToolbar = HStack(spacing: 8)
    private let statusLabel = Label("", size: 12, color: Theme.ink2, lines: 3)
    private let countLabel = Label("", size: 11, color: Theme.muted)
    private let spinner = NSProgressIndicator()
    private let summary = BrewSummaryView()
    private let list = BrewListView()
    private let listCard = CardView(padding: NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8))
    private let detailCard = CardView(padding: NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14))
    private let details = BrewDetailsView()
    private var detailButton: ActionButton!
    private var installButton: ActionButton!
    private var pinButton: ActionButton!
    private var removeButton: ActionButton!
    private var revealButton: ActionButton!
    private let zap = NSButton(checkboxWithTitle: "同时清理配置与数据", target: nil, action: nil)
    private lazy var body = BrewSplitView(list: listCard, detail: detailCard)
    private let maintenance = VStack(spacing: 12)
    private let maintenanceScroll = BrewScrollStack()
    private var maintenanceButtons: [ActionButton] = []
    private let missing = AppCleanerEmptyView()
    private let logText = BrewTextView(monospaced: true, followsOutput: true)
    private var logButton: ActionButton!
    private var copyButton: ActionButton!
    private var logOpen = false
    private var selectedID: String?
    private var selectedDetail: BrewPackage?
    private var shownPackages: [BrewPackage] = []
    private var confirming = false
    private var wasMutating = false
    private var wasBusy = false

    override func loadView() {
        super.loadView()
        refreshButton = ActionButton("刷新", symbol: "arrow.clockwise") { [weak self] in guard let self = self else { return }; self.service.refresh(delegate: self.appDelegate) }
        checkButton = ActionButton("检查更新", symbol: "arrow.triangle.2.circlepath") { [weak self] in self?.execute(.outdated) }
        header.tools.add(refreshButton).add(checkButton)
        tabs = SegmentedTabs([("installed", "已安装"), ("search", "搜索安装"), ("taps", "软件源"), ("maintenance", "维护")], selected: tabsKey) { [weak self] key in
            guard let self = self else { return }
            self.tabsKey = key; self.selectedID = nil; self.selectedDetail = nil; self.render()
        }
        summary.onSelect = { [weak self] destination in self?.showSummary(destination) }
        kindSelect = PopupSelect([("all", "全部类型"), ("formula", "Formula · 命令行"), ("cask", "Cask · 应用")], selected: kindKey) { [weak self] key in
            self?.kindKey = key; self?.render()
        }
        stateSelect = PopupSelect([("all", "全部状态"), ("outdated", "可更新"), ("requested", "主动安装"), ("dependency", "作为依赖"), ("pinned", "已固定")], selected: stateKey) { [weak self] key in self?.stateKey = key; self?.render() }
        query.onChange = { [weak self] _ in self?.render() }
        searchButton = ActionButton("搜索") { [weak self] in
            guard let self = self else { return }
            self.selectedID = nil; self.selectedDetail = nil
            self.service.search(self.query.stringValue, kind: BrewKind(rawValue: self.kindKey), delegate: self.appDelegate)
        }
        upgradeAllButton = ActionButton("全部更新") { [weak self] in self?.request(.upgradeAll) }
        let filters = HStack(spacing: 8)
        filters.add(kindSelect).add(stateSelect).add(searchButton).addSpacer().add(upgradeAllButton)
        toolbar.add(query).add(filters)
        tapName.placeholderString = "owner/repository"
        tapName.font = Theme.font(12)
        tapName.isBezeled = true; tapName.bezelStyle = .roundedBezel
        tapName.setAccessibilityLabel("Homebrew 软件源名称")
        addTapButton = ActionButton("添加软件源") { [weak self] in
            guard let self = self else { return }
            self.request(.tap(self.tapName.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        tapToolbar.add(tapName).add(addTapButton)

        spinner.style = .spinning; spinner.controlSize = .small; spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.constrain(width: 16, height: 16)
        let statusRow = HStack(spacing: 8, alignment: .top)
        statusRow.add(spinner).add(statusLabel).addSpacer()
        list.onSelect = { [weak self] id in
            self?.selectedID = id; self?.selectedDetail = nil; self?.zap.state = .off; self?.renderDetail()
        }
        listCard.content.add(list)
        buildDetail()
        buildMaintenance()
        maintenanceScroll.stack.add(maintenance)
        missing.onAction = { if let url = URL(string: "https://brew.sh") { NSWorkspace.shared.open(url) } }
        missing.show(symbol: "shippingbox", title: "尚未安装 Homebrew", detail: "安装 Homebrew 后，点击刷新即可管理软件包。", action: "打开 Homebrew 官网")

        logButton = ActionButton("显示操作日志", symbol: "terminal") { [weak self] in
            guard let self = self else { return }; self.logOpen.toggle(); self.render()
        }
        copyButton = ActionButton("复制日志", symbol: "doc.on.doc") { [weak self] in
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(self?.service.log ?? "", forType: .string)
        }
        let logTools = HStack(spacing: 8)
        logTools.add(logButton).addSpacer().add(copyButton)
        let logHeight = logText.heightAnchor.constraint(equalToConstant: 138)
        logHeight.priority = .init(480); logHeight.isActive = true
        let contentArea = NSView()
        contentArea.translatesAutoresizingMaskIntoConstraints = false
        for child in [body, maintenanceScroll, missing] as [NSView] { contentArea.addSubview(child); child.pin(to: contentArea) }
        let minContentHeight = contentArea.heightAnchor.constraint(greaterThanOrEqualToConstant: 100)
        minContentHeight.priority = .init(490); minContentHeight.isActive = true
        let head = VStack(spacing: 12)
        head.add(header).add(tabs, fill: false).add(summary).add(toolbar).add(tapToolbar).add(statusRow).add(countLabel)
        let filling = VStack(spacing: 10)
        filling.add(contentArea).add(logTools).add(logText)
        SpacePageLayout.install(head: head, filling: filling, in: view)
        render()
    }

    private func buildDetail() {
        detailButton = ActionButton("读取详细信息", symbol: "info.circle", style: .quiet) { [weak self] in
            guard let self = self, let package = self.currentPackage else { return }
            self.service.details(package, delegate: self.appDelegate) { [weak self] detail in
                guard self?.selectedID == package.id else { return }; self?.selectedDetail = detail; self?.renderDetail()
            }
        }
        installButton = ActionButton("安装", style: .primary) { [weak self] in
            guard let self = self, let p = self.currentPackage else { return }
            self.request(p.installed ? .upgrade(p) : .install(p))
        }
        pinButton = ActionButton("固定版本") { [weak self] in
            guard let self = self, let p = self.currentPackage else { return }; self.request(.pin(p, pinned: !p.pinned))
        }
        removeButton = ActionButton("卸载…", style: .destructive) { [weak self] in
            guard let self = self else { return }
            if self.tabsKey == "taps", let id = self.selectedID { self.request(.untap(id)); return }
            guard let p = self.currentPackage else { return }; self.request(.uninstall(p, zap: self.zap.state == .on))
        }
        revealButton = ActionButton("在 Finder 中显示", symbol: "folder") { [weak self] in
            guard let path = self?.currentPackage?.path, !path.isEmpty else { return }; FileActions.reveal(path)
        }
        zap.font = Theme.font(11)
        zap.controlSize = .small
        zap.toolTip = "执行 Homebrew Cask 的 zap 规则；可能包括用户配置或数据。默认保留。"
        let scroll = BrewScrollStack()
        let packageActions = HStack(spacing: 8).add(installButton).add(pinButton).addSpacer()
        let fileActions = HStack(spacing: 8).add(removeButton).add(revealButton).addSpacer()
        scroll.stack.spacing = 14
        scroll.stack.add(details).add(detailButton, fill: false).add(packageActions).add(zap, fill: false).add(fileActions)
        detailCard.content.add(scroll)
    }

    private func buildMaintenance() {
        func card(_ title: String, _ symbol: String, _ note: String, _ actions: [(String, BrewCommand)]) -> CardView {
            let card = CardView()
            let icon = NSImageView(image: .symbol(symbol, size: 19)); icon.contentTintColor = Theme.accent; icon.constrain(width: 26)
            card.content.add(HStack(spacing: 10).add(icon).add(Label(title, size: 15, weight: .semibold)))
            card.content.add(Label(note, size: 12, color: Theme.ink2, lines: 0))
            let row = HStack(spacing: 8)
            for (text, command) in actions {
                let button = ActionButton(text) { [weak self] in
                    if command.mutates { self?.request(command) } else { self?.execute(command) }
                }
                maintenanceButtons.append(button); row.add(button)
            }
            row.addSpacer(); card.content.add(row)
            return card
        }
        maintenance.add(card("软件源与环境", "arrow.triangle.2.circlepath", "更新 Homebrew 和软件目录，或检查当前环境。", [("更新软件源", .update), ("检查环境", .doctor)]))
        maintenance.add(card("缓存与旧版本", "archivebox", "按 Homebrew 自身规则列出或清理可回收项目。", [("预览", .cleanup(preview: true)), ("清理…", .cleanup(preview: false))]))
        maintenance.add(card("无用依赖", "shippingbox", "由 Homebrew 判断哪些依赖已不再被其他软件包需要。", [("预览", .autoremove(preview: true)), ("移除…", .autoremove(preview: false))]))
    }

    override func pageDidShow() {
        super.pageDidShow()
        if subscription == nil {
            subscription = service.changed.add { [weak self] in
                guard let self = self else { return }
                if self.wasMutating && !self.service.busy { self.selectedDetail = nil }
                if self.wasBusy && !self.service.busy && self.service.failed { self.logOpen = true }
                self.wasMutating = self.service.mutating
                self.wasBusy = self.service.busy
                self.render()
            }
        }
        if !service.loaded && !service.busy { service.refresh(delegate: appDelegate) }
        render()
    }
    override func pageDidHide() {
        super.pageDidHide()
        subscription = nil; spinner.stopAnimation(nil)
    }

    private var currentPackage: BrewPackage? {
        guard let p = shownPackages.first(where: { $0.id == selectedID }) else { return nil }
        return service.installedPackage(p) ?? p
    }

    private func showSummary(_ destination: BrewSummaryView.Destination) {
        tabsKey = destination == .taps ? "taps" : "installed"
        kindKey = destination == .formula ? "formula" : destination == .cask ? "cask" : "all"
        stateKey = destination == .outdated ? "outdated" : "all"
        query.stringValue = ""
        selectedID = nil; selectedDetail = nil; zap.state = .off
        tabs.selectedKey = tabsKey
        kindSelect.selectedValue = kindKey
        stateSelect.selectedValue = stateKey
        render()
        if destination == .outdated, service.outdated == nil, !service.busy { execute(.outdated) }
    }

    private func render() {
        guard isViewLoaded else { return }
        let present = service.installation != nil
        let idle = present && !service.busy && !confirming
        header.setSubtitle(service.installation?.prefix ?? "软件包、应用与软件源")
        summary.isHidden = !present
        summary.set(formulae: service.packages.filter { $0.kind == .formula }.count,
                    casks: service.packages.filter { $0.kind == .cask }.count,
                    outdated: service.outdated.map { _ in service.packages.filter { service.latest($0) != nil }.count }, taps: service.taps.count)
        statusLabel.set(service.status, color: service.failed ? Theme.critical : Theme.ink2)
        if service.busy && isCurrent { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        refreshButton.isEnabled = !service.busy && !confirming
        checkButton.isEnabled = idle
        searchButton.isEnabled = idle && !query.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        addTapButton.isEnabled = idle
        upgradeAllButton.isEnabled = idle && service.packages.contains { service.latest($0) != nil && !$0.pinned }
        stateSelect.isHidden = tabsKey != "installed"
        searchButton.isHidden = tabsKey != "search"
        upgradeAllButton.isHidden = tabsKey != "installed"
        toolbar.isHidden = !present || !["installed", "search"].contains(tabsKey)
        tapToolbar.isHidden = !present || tabsKey != "taps"
        body.isHidden = !present || tabsKey == "maintenance"
        maintenanceScroll.isHidden = !present || tabsKey != "maintenance"
        missing.isHidden = present || !service.loaded
        for button in maintenanceButtons { button.isEnabled = idle }
        logText.isHidden = !logOpen
        logButton.title = logOpen ? "收起操作日志" : "显示操作日志"
        copyButton.isHidden = !logOpen; copyButton.isEnabled = !service.log.isEmpty
        if logOpen { logText.set(service.log.isEmpty ? "操作日志将在这里显示。" : service.log) }

        if tabsKey == "taps" {
            shownPackages = []
            list.set(service.taps.map { BrewListRow(id: $0, title: $0, subtitle: "Homebrew Tap", version: "", symbol: "folder.fill") }, selected: selectedID,
                     placeholder: "没有额外的软件源。Homebrew 官方包可通过 API 使用。")
            countLabel.set("\(service.taps.count) 个软件源")
        } else {
            let needle = query.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            shownPackages = (tabsKey == "search" ? service.searchResults : service.packages).filter { p in
                if kindKey != "all" && p.kind.rawValue != kindKey { return false }
                if tabsKey == "search" { return true }
                if !needle.isEmpty && ![p.name, p.title, p.description].contains(where: { $0.lowercased().contains(needle) }) { return false }
                switch stateKey {
                case "outdated": return service.latest(p) != nil
                case "requested": return p.kind == .cask || p.installedOnRequest
                case "dependency": return p.kind == .formula && !p.installedOnRequest
                case "pinned": return p.pinned
                default: return true
                }
            }
            let rows = shownPackages.map { original -> BrewListRow in
                let p = service.installedPackage(original) ?? original
                let status = service.latest(p) != nil ? "可更新" : p.pinned ? "已固定" : p.installed ? (p.kind == .formula && !p.installedOnRequest ? "依赖" : "已安装") : "未安装"
                return BrewListRow(id: p.id, title: p.title, subtitle: p.kind.title + " · " + p.name, version: p.version,
                    appPath: p.appPath, symbol: p.kind == .formula ? "terminal.fill" : "app.fill", status: status,
                    tone: service.latest(p) != nil ? .update : p.pinned ? .pinned : .neutral)
            }
            let placeholder = service.busy ? "正在读取…" : tabsKey == "search" ? "输入搜索词并点击“搜索”。" : (stateKey == "outdated" && service.outdated == nil ? "请先点击“检查更新”。" : "没有符合条件的软件包。")
            list.set(rows, selected: selectedID, placeholder: placeholder)
            var summary = tabsKey == "search" ? service.searchNote : "显示 \(shownPackages.count) / \(service.packages.count) 项"
            if tabsKey == "installed", let checked = service.checkedAt { summary += " · 更新检查于 " + DateFormatter.localizedString(from: checked, dateStyle: .none, timeStyle: .short) }
            countLabel.set(summary)
        }
        countLabel.isHidden = !present || tabsKey == "maintenance"
        if let id = selectedID, tabsKey != "taps", !shownPackages.contains(where: { $0.id == id }) {
            selectedID = nil; selectedDetail = nil; zap.state = .off
        }
        renderDetail()
    }

    private func renderDetail() {
        guard isViewLoaded else { return }
        let p = currentPackage
        let tap = tabsKey == "taps" ? selectedID.flatMap { service.taps.contains($0) ? $0 : nil } : nil
        let idle = !service.busy && !confirming
        details.set(package: selectedDetail ?? p, tap: tap, latest: p.flatMap { service.latest($0) })
        detailButton.isHidden = p == nil
        detailButton.isEnabled = idle
        installButton.isHidden = p == nil || (p?.installed == true && p.flatMap { service.latest($0) } == nil)
        installButton.title = p?.installed == true ? "更新…" : "安装…"
        installButton.isEnabled = idle && p?.pinned != true
        pinButton.isHidden = p?.kind != .formula || p?.installed != true
        pinButton.title = p?.pinned == true ? "取消固定版本" : "固定当前版本"
        pinButton.isEnabled = idle
        zap.isHidden = p?.kind != .cask || p?.installed != true
        zap.isEnabled = idle
        removeButton.isHidden = p?.installed != true && tap == nil
        removeButton.title = tap == nil ? "卸载…" : "移除软件源…"
        removeButton.isEnabled = idle
        revealButton.isHidden = p?.path.isEmpty != false
        revealButton.isEnabled = idle
    }

    private func request(_ command: BrewCommand) {
        guard !service.busy, !confirming else { return }
        do { _ = try command.arguments() }
        catch { toast(error.localizedDescription, seconds: 3); return }
        let alert = NSAlert()
        alert.messageText = command.title + "？"
        alert.informativeText = command.impact
        alert.alertStyle = .warning
        alert.addButton(withTitle: "继续")
        alert.addButton(withTitle: "取消")
        switch command { case .uninstall, .untap, .cleanup, .autoremove: alert.buttons.first?.hasDestructiveAction = true; default: break }
        confirming = true; render()
        let complete: (NSApplication.ModalResponse) -> Void = { [weak self] result in
            guard let self = self else { return }; self.confirming = false
            if result == .alertFirstButtonReturn { self.execute(command) } else { self.render() }
        }
        if let window = view.window { alert.beginSheetModal(for: window, completionHandler: complete) }
        else { complete(alert.runModal()) }
    }

    private func execute(_ command: BrewCommand) {
        service.perform(command, delegate: appDelegate)
        render()
    }
}
