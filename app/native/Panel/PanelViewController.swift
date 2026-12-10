// 菜单栏面板（原生）：各监控项的摘要与详情、进程排行、自身占用、轻量模式开关。
// 只有弹出时才订阅样本；关闭后整个视图释放。

import AppKit

final class PanelViewController: NSViewController {
    static let width: CGFloat = 392

    private let core = AppCore.shared
    private var subscription: Subscription?
    private var history: [Sample] = []
    private var historyRevision = 0
    private var historyRequest = 0
    private var configSubscription: Subscription?
    private let stack = VStack(spacing: 6, insets: NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10))
    private let moduleGrid = VStack(spacing: 6)
    private var panelLayout = PanelLayout(saved: UserDefaults.standard.dictionary(forKey: PanelLayout.defaultsKey))
    private let layoutOwner = UUID()
    private var itemViews: [String: PanelItemView] = [:]
    private var auxiliaryModules: [String: PanelModule] = [:]
    private var auxiliaryUpdaters: [String: (Sample, [Sample]) -> Void] = [:]
    private var editing = false
    private var selectedItem = "mem"
    private var editButton: ActionButton!
    private var editor: NSView!
    private let selectionLabel = Label("", size: 11, weight: .medium)
    private var moveButtons: [PanelLayout.Direction: ActionButton] = [:]
    private var halfButton: ActionButton!
    private var fullButton: ActionButton!
    private let scroll = NSScrollView()
    private var modules: [Metric: PanelModule] = [:]
    private var updaters: [Metric: (Sample, [Sample]) -> Void] = [:]
    private var selfModule: PanelModule!
    private let selfCPU = Label("—", size: 12, weight: .semibold, digits: true), selfMemory = Label("—", size: 12, weight: .semibold, digits: true)
    private var selfChart: DualAxisChartView?
    private var selfStatus: Label?
    private var selfChartLoadedAt = 0.0
    private let feedback = Label("", size: 11.5, color: Theme.ink2, lines: 2)
    private let settingsError = Label("", size: 11.5, color: Theme.critical, lines: 2)
    private var lightweightSwitch: PanelToggleSwitch!
    private let trashDetail = Label("正在计算…", size: 11, color: Theme.muted, digits: true)
    private let trashSize = Label("—", size: 13, weight: .semibold, digits: true)
    private var trashButton: ActionButton!
    private var trashSubscriptions: [Subscription] = []
    private var temperatureKey = "cpu"
    private var expanded: Set<String>

    var onOpenWindow: ((_ metric: String?) -> Void)?
    var onOpenSettings: (() -> Void)?
    var onOpenActivityMonitor: (() -> Void)?
    var onScan: (() -> Void)?
    var onQuit: (() -> Void)?
    /// 清空废纸篓（确认框不依赖面板，由外层负责关闭面板后弹出）。
    var onEmptyTrash: (() -> Void)?
    var onKill: ((ProcessRow, @escaping (String, Bool, String) -> Void) -> Void)?
    var onResize: ((CGFloat) -> Void)?
    /// 展开或收起了一个模块（内核据此决定要不要遍历进程）。
    var onExpandedChange: ((Set<String>) -> Void)?

    init(expanded: Set<String>) {
        self.expanded = expanded
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var expandedModules: Set<String> { expanded }

    override func loadView() {
        let root = MenuBarGlassView(frame: NSRect(x: 0, y: 0, width: PanelViewController.width, height: 480))
        root.setTransparency(core.preferences.panelTransparency)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document
        root.addSubview(scroll)
        scroll.pin(to: root)
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalToConstant: PanelViewController.width),
            stack.topAnchor.constraint(equalTo: document.topAnchor), stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor), stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
        ])
        view = root
        build()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        subscription = core.samples.add { [weak self] sample in self?.update(sample) }
        configSubscription = core.configChanged.add { [weak self] _ in self?.build() }
        if let latest = core.engine.latest { update(latest) }
        loadHistory()
        trashSubscriptions = [
            TrashUsage.changed.add { [weak self] in self?.updateTrash() },
            TrashActions.changed.add { [weak self] in self?.updateTrash() },
        ]
        TrashUsage.refresh()
        updateTrash()
        reportSize()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        subscription = nil
        configSubscription = nil
        trashSubscriptions.removeAll()
        historyRequest += 1
        history.removeAll()
    }

    private func loadHistory() {
        guard let store = core.store else { return }
        historyRequest += 1
        let request = historyRequest, revision = core.engine.historyRevision
        historyRevision = revision
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let now = Date().timeIntervalSince1970
            let points = store.history(seconds: PanelHistory.seconds, maxPoints: 60, now: now)
            let samples = PanelHistory.samples(points, now: now)
            DispatchQueue.main.async { [weak self] in
                guard let self, request == self.historyRequest, revision == self.core.engine.historyRevision else { return }
                self.history = samples
                self.selfChartLoadedAt = 0
                if let latest = self.core.engine.latest { self.update(latest) }
            }
        }
    }

    override func cancelOperation(_ sender: Any?) { view.window?.performClose(nil) }

    // MARK: 构建

    private func build() {
        (view as? MenuBarGlassView)?.setTransparency(core.preferences.panelTransparency)
        clearGrid()
        stack.removeAll()
        modules.removeAll()
        updaters.removeAll()
        itemViews.removeAll()
        auxiliaryModules.removeAll()
        auxiliaryUpdaters.removeAll()
        selfChart = nil
        selfStatus = nil
        let top = HStack(spacing: 8)
        top.add(Label("MacPulse", size: 14, weight: .bold)).addSpacer()
        editButton = ActionButton(editing ? "完成" : "编辑", symbol: "slider.horizontal.3") { [weak self] in self?.toggleEditing() }
        editButton.controlSize = .small
        top.add(editButton)
        top.add(ActionButton("仪表盘 →", style: .link) { [weak self] in self?.onOpenWindow?(nil) })
        let activityMonitor = ActionButton("", symbol: "waveform.path.ecg.rectangle", style: .icon, tip: "打开活动监视器") { [weak self] in self?.onOpenActivityMonitor?() }
        activityMonitor.setAccessibilityLabel("打开活动监视器")
        top.add(activityMonitor)
        let settings = ActionButton("", symbol: "gearshape", style: .icon, tip: "打开设置") { [weak self] in self?.onOpenSettings?() }
        settings.setAccessibilityLabel("打开设置")
        top.add(settings)
        top.add(ActionButton("", symbol: "power", style: .icon, tip: "退出 MacPulse") { [weak self] in self?.onQuit?() })
        stack.add(top)
        editor = makeEditor()
        stack.add(editor)

        let cards = core.preferences.monitored.compactMap(Metric.init(rawValue:))
        if cards.isEmpty {
            let empty = BoxView(fill: nil, stroke: Theme.border, radius: 10)
            let label = Label("未开启任何监控项", size: 12.5, color: Theme.muted)
            empty.addSubview(label)
            label.pin(to: empty, insets: NSEdgeInsets(top: 14, left: 12, bottom: 14, right: 12))
            stack.add(empty)
        }
        for metric in cards {
            let module = makeModule(metric)
            modules[metric] = module
            addItem(metric.rawValue, module: module)
        }
        if cards.contains(.mem) { addAuxiliaryModule("swap", title: "交换区", symbol: "arrow.left.arrow.right", color: Theme.muted) }
        if cards.contains(.battery) { addAuxiliaryModule("power", title: "整机功耗", symbol: "bolt", color: SystemPowerSection.color) }

        let values = HStack(spacing: 12)
        for (caption, value, color) in [("CPU", selfCPU, Theme.color(for: .cpu)), ("内存", selfMemory, Theme.color(for: .mem))] {
            let cell = VStack(spacing: 0, alignment: .trailing)
            cell.add(Label(caption, size: 10, color: color), fill: false).add(value, fill: false)
            values.add(cell)
        }
        selfModule = PanelModule(metric: nil, title: "MacPulse 占用", symbol: "waveform.path.ecg", color: Theme.accent,
                                 trailing: values, showsSubtitle: false) { [weak self] in
            guard let self = self else { return [] }
            // 用图例说明两条线（颜色与两侧刻度一致），悬停时在图例下方显示该时刻的读数
            let chart = DualAxisChartView(), status = Label("", size: 10, color: Theme.muted, digits: true)
            chart.onHover = { [weak status] point in
                guard let status = status else { return }
                // 空字符串仍占一行：悬停时读数出现，面板高度不会跳动
                status.set(point.map { "\(formatClock($0.t, seconds: true)) · CPU \($0.cpu.map { String(format: "%.1f%%", $0) } ?? "—") · 内存 \($0.memory.map(formatBytes) ?? "—")" } ?? "")
            }
            self.selfChart = chart
            self.selfStatus = status
            self.selfChartLoadedAt = 0
            let head = HStack(spacing: 12)
            head.add(Label("最近 10 分钟", size: 10.5, color: Theme.muted)).addSpacer()
            for (name, color) in [("CPU", Theme.color(for: .cpu)), ("内存", Theme.color(for: .mem))] {
                let item = HStack(spacing: 5)
                item.add(BoxView(fill: color, radius: 1.5).constrain(width: 14, height: 3)).add(Label(name, size: 10.5, color: Theme.ink2))
                head.add(item)
            }
            return [head, chart, status]
        }
        selfModule.toolTip = "包含 MacPulse 主程序和后台扫描。CPU 按整机全部核心归一化，内存为实际占用。"
        selfModule.setExpanded(expanded.contains("self"))
        selfModule.onToggle = { [weak self] in self?.moduleToggled("self") }
        addItem("self", module: selfModule)
        addItem("trash", module: makeTrashCard())
        expanded.formIntersection(itemViews.keys)
        if itemViews[selectedItem] == nil { selectedItem = panelLayout.order.first(where: { itemViews[$0] != nil }) ?? "self" }
        stack.add(moduleGrid)
        rebuildGrid()
        feedback.isHidden = true
        stack.add(feedback)

        let lightweightIcon = NSImageView(image: .symbol("leaf", size: 14))
        lightweightIcon.contentTintColor = Theme.ink2
        lightweightSwitch = PanelToggleSwitch(core.preferences.lightweightMode, label: "轻量模式") { [weak self] on in self?.setLightweight(on) }
        let lightweight = HStack(spacing: 7, insets: NSEdgeInsets(top: 3, left: 4, bottom: 2, right: 4))
        lightweight.add(lightweightIcon).add(Label("轻量模式", size: 12.5)).addSpacer().add(lightweightSwitch)
        lightweight.toolTip = "只保留菜单栏和后台监控：关闭主窗口后隐藏程序坞图标，并释放全部界面资源"
        stack.add(lightweight)
        settingsError.isHidden = true
        stack.add(settingsError)

        let scan = ActionButton("立即扫描") { [weak self] in self?.onScan?() }
        let open = ActionButton("打开主窗口", style: .primary) { [weak self] in self?.onOpenWindow?(nil) }
        let foot = HStack(spacing: 8)
        foot.distribution = .fillEqually
        foot.add(scan).add(open)
        stack.add(foot)
        if let latest = core.engine.latest { update(latest) }
        reportSize()
    }

    private var visibleItems: Set<String> { Set(itemViews.keys) }

    private func addItem(_ id: String, module: PanelModule) {
        let item = PanelItemView(id: id, module: module, owner: layoutOwner)
        item.onSelect = { [weak self] in
            self?.selectedItem = id
            self?.updateEditor()
        }
        item.onMove = { [weak self] direction in self?.moveSelected(direction) }
        item.onDrop = { [weak self] source in
            guard let self, self.editing, self.itemViews[source] != nil else { return }
            self.selectedItem = source
            self.panelLayout.swap(source, id)
            self.saveLayout()
        }
        itemViews[id] = item
    }

    private func clearGrid() {
        for row in moduleGrid.arrangedSubviews.compactMap({ $0 as? HStack }) { row.removeAll() }
        moduleGrid.removeAll()
    }

    private func rebuildGrid() {
        clearGrid()
        for ids in panelLayout.rows(visible: visibleItems, expanded: expanded) {
            let row = HStack(spacing: 6, alignment: .top)
            row.distribution = .fillEqually
            for id in ids {
                guard let item = itemViews[id] else { continue }
                let half = panelLayout.halfWidth.contains(id) && !item.module.isExpanded
                item.module.setHalfWidth(half)
                row.add(item)
            }
            if ids.count == 1, let id = ids.first, panelLayout.halfWidth.contains(id), !expanded.contains(id) {
                row.add(NSView())
            }
            moduleGrid.add(row)
        }
        updateEditor()
    }

    private func makeEditor() -> NSView {
        moveButtons.removeAll()
        let box = BoxView(fill: Theme.hover, radius: 8)
        let content = VStack(spacing: 6)
        let heading = HStack(spacing: 6)
        heading.add(selectionLabel).addSpacer().add(Label("拖动模块或使用方向按钮", size: 10.5, color: Theme.muted))
        content.add(heading)
        let controls = HStack(spacing: 4)
        let titles: [(PanelLayout.Direction, String, String)] = [(.up, "上移", "arrow.up"), (.down, "下移", "arrow.down"),
                                                               (.left, "左移", "arrow.left"), (.right, "右移", "arrow.right")]
        for (direction, title, symbol) in titles {
            let button = ActionButton("", symbol: symbol, tip: title + "模块") { [weak self] in self?.moveSelected(direction) }
            button.controlSize = .small
            button.setAccessibilityLabel(title + "模块")
            moveButtons[direction] = button
            controls.add(button)
        }
        halfButton = ActionButton("半宽") { [weak self] in self?.setSelectedHalfWidth(true) }
        fullButton = ActionButton("整行") { [weak self] in self?.setSelectedHalfWidth(false) }
        for button in [halfButton!, fullButton!] {
            button.controlSize = .small
            button.setButtonType(.pushOnPushOff)
        }
        controls.addSpacer().add(halfButton).add(fullButton)
        content.add(controls)
        box.addSubview(content)
        content.pin(to: box, insets: NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8))
        return box
    }

    private func toggleEditing() {
        editing.toggle()
        if editing {
            for item in itemViews.values { item.module.setExpanded(false) }
        }
        updateEditor()
        reportSize()
    }

    private func updateEditor() {
        guard editor != nil else { return }
        editor.isHidden = !editing
        editButton.title = editing ? "完成" : "编辑"
        selectionLabel.set(itemViews[selectedItem]?.module.accessibilityLabel() ?? "选择模块")
        for (id, item) in itemViews {
            item.editing = editing
            item.selected = id == selectedItem
        }
        for (direction, button) in moveButtons {
            button.isEnabled = panelLayout.neighbor(of: selectedItem, direction: direction, visible: visibleItems, expanded: expanded) != nil
        }
        let half = panelLayout.halfWidth.contains(selectedItem)
        halfButton.state = half ? .on : .off
        fullButton.state = half ? .off : .on
    }

    private func moveSelected(_ direction: PanelLayout.Direction) {
        guard editing, let neighbor = panelLayout.neighbor(of: selectedItem, direction: direction, visible: visibleItems, expanded: expanded) else { return }
        panelLayout.swap(selectedItem, neighbor)
        saveLayout()
    }

    private func setSelectedHalfWidth(_ half: Bool) {
        guard editing else { return }
        if half { panelLayout.halfWidth.insert(selectedItem) } else { panelLayout.halfWidth.remove(selectedItem) }
        saveLayout()
    }

    private func saveLayout() {
        UserDefaults.standard.set(panelLayout.saved, forKey: PanelLayout.defaultsKey)
        rebuildGrid()
        if let item = itemViews[selectedItem] { view.window?.makeFirstResponder(item) }
        reportSize()
    }

    private func addAuxiliaryModule(_ id: String, title: String, symbol: String, color: NSColor) {
        let module = PanelModule(metric: nil, title: title, symbol: symbol, color: color) { [weak self] in
            self?.makeAuxiliaryBody(id) ?? []
        }
        module.setExpanded(expanded.contains(id))
        module.onToggle = { [weak self] in self?.moduleToggled(id) }
        auxiliaryModules[id] = module
        addItem(id, module: module)
    }

    private func makeAuxiliaryBody(_ id: String) -> [NSView] {
        let isPower = id == "power"
        let list = KeyValueList(isPower ? [("current", "当前功耗", nil), ("average", "平均功耗", nil), ("peak", "峰值功耗", nil)]
                                        : [("current", "交换区用量", nil), ("tier", "交换区压力", nil), ("rate", "交换读写", nil)])
        let chart = TimeChartView(height: 96)
        chart.range = PanelHistory.seconds
        chart.newestOnLeft = true
        chart.leftMargin = 48
        chart.format = isPower ? { formatWatts($0, digits: 1) } : { formatBytes($0) }
        auxiliaryUpdaters[id] = { sample, samples in
            let current = isPower ? sample.systemPower : sample.memory?.swapUsed
            list.set("current", isPower ? formatWatts(current, digits: 1) : current.map(formatBytes) ?? "—")
            if isPower {
                let values = samples.compactMap(\.systemPower).filter(\.isFinite)
                list.set("average", values.isEmpty ? "—" : formatWatts(values.reduce(0, +) / Double(values.count), digits: 1))
                list.set("peak", formatWatts(values.max(), digits: 1))
            } else {
                list.set("tier", sample.memory?.swapTier.title ?? "—")
                list.set("rate", sample.memory.map { formatRate($0.swapRate) } ?? "—")
            }
            chart.end = sample.t
            chart.series = [ChartSeries(name: isPower ? "整机功耗" : "交换区", color: isPower ? SystemPowerSection.color : Theme.color(for: .mem),
                                        points: samples.enumerated().map { index, item in
                ChartPoint(t: item.t, value: isPower ? item.systemPower : item.memory?.swapUsed, peak: nil,
                           gap: index > 0 && item.t - samples[index - 1].t > 20)
            })]
        }
        return [list, TitledDivider("最近 10 分钟"), chart]
    }

    /// 废纸篓的数字与清空操作随模块一起移动。
    private func makeTrashCard() -> PanelModule {
        trashButton = ActionButton("清空", style: .destructive, tip: "永久删除废纸篓中的所有项目") { [weak self] in self?.onEmptyTrash?() }
        trashButton.controlSize = .small
        trashSize.alignment = .right
        trashSize.setContentCompressionResistancePriority(.required, for: .horizontal)
        let values = HStack(spacing: 6)
        values.add(trashSize).add(trashButton)
        let card = PanelModule(metric: nil, title: "废纸篓", symbol: "trash", color: Theme.ink2, trailing: values, subtitle: trashDetail) {
            [Label("移到废纸篓的文件仍占用磁盘空间，清空后才会释放。", size: 11, color: Theme.muted, lines: 0)]
        }
        card.setExpanded(expanded.contains("trash"))
        card.onToggle = { [weak self] in self?.moduleToggled("trash") }
        card.toolTip = "移到废纸篓的文件仍占用磁盘空间，清空后才会释放。清空前可在主窗口「清理历史」中把 MacPulse 清理的项目放回原处。"
        updateTrash()
        return card
    }

    private func updateTrash() {
        guard trashButton != nil else { return }
        if TrashActions.busy {
            trashDetail.set("正在清空…", color: Theme.muted)
            trashSize.isHidden = true
            trashButton.isHidden = true
        } else if TrashUsage.denied {
            trashDetail.set("需要磁盘读取权限", color: Theme.muted)
            trashSize.isHidden = true
            trashButton.isHidden = false
            trashButton.isEnabled = true
        } else if let bytes = TrashUsage.bytes {
            let empty = bytes < 1e6
            trashDetail.set(empty ? "是空的" : "清空后可释放", color: Theme.muted)
            trashSize.set(formatBytes(bytes), color: empty ? Theme.muted : Theme.ink)
            trashSize.isHidden = false
            trashButton.isHidden = empty
            trashButton.isEnabled = true
        } else {
            trashDetail.set("正在计算…", color: Theme.muted)
            trashSize.isHidden = true
            trashButton.isHidden = true
        }
        // 清空后废纸篓变化：等后台算完再刷新数字
        if !TrashActions.busy { TrashUsage.refresh() }
    }

    private func moduleToggled(_ id: String) {
        let isOpen = itemViews[id]?.module.isExpanded ?? false
        if isOpen { expanded.insert(id) } else { expanded.remove(id) }
        onExpandedChange?(expanded)
        rebuildGrid()
        if let latest = core.engine.latest { update(latest) }
        reportSize()
    }

    func reportSize() {
        view.layoutSubtreeIfNeeded()
        onResize?(stack.fittingSize.height)
    }

    private func setLightweight(_ on: Bool) {
        lightweightSwitch.isEnabled = false
        settingsError.isHidden = true
        Backend.shared.saveConfig(["lightweight_mode=" + (on ? "on" : "off")] + (on ? ["menubar_visible=on"] : [])) { [weak self] ok, _, _ in
            guard let self = self else { return }
            self.lightweightSwitch.isEnabled = true
            if ok { self.core.reloadConfig() } else {
                self.lightweightSwitch.isOn = self.core.preferences.lightweightMode
                self.settingsError.set("未能保存轻量模式，请重试。")
                self.settingsError.isHidden = false
                self.reportSize()
            }
        }
    }

    private func kill(_ row: ProcessRow) {
        feedback.isHidden = true
        onKill?(row) { [weak self] name, ok, message in
            guard let self = self else { return }
            self.feedback.set(ok ? "已结束 \(name)" : (message.isEmpty ? "未能结束 \(name)" : message), color: ok ? Theme.ink2 : Theme.critical)
            self.feedback.isHidden = false
            self.reportSize()
        }
    }

    private func processEntries(_ rows: [ProcessRow], _ values: (ProcessRow) -> [String], gpu: Bool = false) -> [PanelProcessList.Entry] {
        rows.map { row in
            PanelProcessList.Entry(key: row.key, name: gpu ? row.displayName : row.name, appPath: row.appPath, values: values(row),
                                   tip: "\(row.name) · PID \(row.pid)", row: row)
        }
    }

    // MARK: 各模块

    private func makeModule(_ metric: Metric) -> PanelModule {
        let color = Theme.color(for: metric)
        let module = PanelModule(metric: metric, title: metric == .sensors ? "温度" : metric.panelTitle, symbol: metric.symbolName, color: color) { [weak self] in
            self?.makeBody(metric) ?? []
        }
        // 先恢复展开状态，再挂上回调：构建过程中不触发刷新
        module.setExpanded(expanded.contains(metric.rawValue))
        module.onToggle = { [weak self] in self?.moduleToggled(metric.rawValue) }
        return module
    }

    private func makeBody(_ metric: Metric) -> [NSView] {
        switch metric {
        case .cpu:
            let ring = RingView(colors: [Theme.color(for: .cpu)])
            let list = KeyValueList([("user", "用户", nil), ("sys", "系统", nil), ("e", "能效核心", Theme.s3), ("p", "性能核心", Theme.s7), ("load", "负载", nil)])
            let cores = BarColumnsView(height: 30, labels: false)
            let processes = makeProcessList(["CPU"])
            let efficiency = core.engine.machine.efficiencyCores
            updaters[.cpu] = { [weak self] sample, _ in
                guard let cpu = sample.cpu else { return }
                ring.set([cpu.total / 100], text: formatPercent(cpu.total), caption: "使用率")
                list.set("user", formatPercent(cpu.user)); list.set("sys", formatPercent(cpu.system))
                func average(_ slice: ArraySlice<Float>) -> Double { slice.isEmpty ? 0 : Double(slice.reduce(0, +)) / Double(slice.count) }
                list.set("e", efficiency > 0 ? formatPercent(average(cpu.cores.prefix(efficiency))) : "—")
                list.set("p", efficiency > 0 ? formatPercent(average(cpu.cores.dropFirst(efficiency))) : formatPercent(cpu.total))
                list.set("load", cpu.load.map { String(format: "%.2f", $0) }.joined(separator: " / "), tip: "平均负载（最近 1 / 5 / 15 分钟）")
                cores.bars = cpu.cores.enumerated().map { i, value in
                    BarColumnsView.Bar(value: Double(value), label: "", color: i < efficiency ? Theme.s3 : Theme.s7, tip: "核心 \(i + 1)：\(Int(value))%")
                }
                self?.updateProcesses(processes, sample, { $0.cpu }, { [$0.cpu.map { String(format: "%.1f%%", $0) } ?? "—"] })
            }
            let row = HStack(spacing: 14, alignment: .centerY)
            row.add(ring).add(list)
            return [row, cores, processes]
        case .mem:
            let ring = RingView(colors: [Theme.s1, Theme.s2, Theme.s3])
            let list = KeyValueList([("used", "已用", nil), ("app", "App 内存", Theme.s1), ("wired", "联动内存", Theme.s2), ("comp", "被压缩", Theme.s3),
                                     ("swap", "交换区压力", nil), ("swapRate", "交换读写", nil), ("pressure", "内存压力", nil)])
            let processes = makeProcessList(["内存"])
            updaters[.mem] = { [weak self] sample, _ in
                guard let m = sample.memory else { return }
                let total = max(1, m.total)
                ring.set([m.app / total, m.wired / total, m.compressed / total], text: formatPercent(m.usedPercent), caption: "已用")
                list.set("used", formatBytes(m.used)); list.set("app", formatBytes(m.app)); list.set("wired", formatBytes(m.wired))
                list.set("comp", formatBytes(m.compressed))
                let swapTier = m.swapTier
                list.set("swap", "\(formatBytes(m.swapUsed)) · \(swapTier.title)", color: Theme.textColor(Theme.color(for: swapTier)),
                         tip: "\(swapTier.rule)。\(swapTier.meaning)")
                list.set("swapRate", formatRate(m.swapRate))
                let tier = m.pressureTier
                let pressure = m.pressurePercent.map { formatPercent($0) } ?? "—"
                list.set("pressure", tier.map { "\(pressure) · \($0.title)" } ?? pressure,
                         color: Theme.memoryPressureTextColor(tier))
                self?.updateProcesses(processes, sample, { $0.memory }, { [formatBytes($0.memory)] })
            }
            let row = HStack(spacing: 14, alignment: .centerY)
            row.add(ring).add(list)
            return [row, processes]
        case .disk:
            let ring = RingView(colors: [Theme.color(for: .disk)])
            let list = KeyValueList([("name", "名称", nil), ("used", "已用", nil), ("free", "可用", nil)])
            let io = KeyValueList([("r", "读取速度", Theme.rateA), ("w", "写入速度", Theme.rateB)], valueAlignment: .left)
            let spark = MirrorSparkView()
            let processes = makeProcessList(["读取", "写入"])
            updaters[.disk] = { [weak self] sample, recent in
                guard let self = self, let d = sample.disk else { return }
                let low = d.free.map { $0 < self.core.alertFreeBytes } ?? false
                let used = d.usedPercent
                ring.set([(used ?? 0) / 100], text: formatPercent(used), caption: "已用", firstColor: low ? Theme.critical : Theme.color(for: .disk))
                var tip = "容量：启动数据卷；读写：所属物理磁盘（包括同盘其他卷）"
                if !d.physicalStores.isEmpty { tip += "\n设备：" + d.physicalStores.joined(separator: "、") }
                if !d.sharedWith.isEmpty { tip += "\n与 \(d.sharedWith.joined(separator: "、")) 共享物理盘，读写不能相加" }
                if !d.ioAvailable { tip += "\n读写统计暂不可用" }
                list.set("name", d.volume.isEmpty ? "数据卷" : d.volume, tip: tip)
                list.set("used", d.total.flatMap { t in d.free.map { formatBytes(t - $0) } } ?? "—")
                list.set("free", d.free.map(formatBytes) ?? "—", color: low ? Theme.critical : Theme.ink)
                io.set("w", formatRate(d.write)); io.set("r", formatRate(d.read))
                spark.upper = recent.suffix(60).map { $0.disk?.write }; spark.lower = recent.suffix(60).map { $0.disk?.read }
                self.updateProcesses(processes, sample, { $0.diskTotal }, { [formatRate($0.diskRead), formatRate($0.diskWrite)] },
                                     supported: sample.processes?.diskSupported, reason: "当前权限无法读取进程磁盘统计")
            }
            let top = HStack(spacing: 14, alignment: .centerY)
            top.add(ring).add(list)
            let rates = HStack(spacing: 12, alignment: .centerY)
            rates.add(io).add(spark)
            return [top, rates, processes]
        case .net:
            let io = KeyValueList([("tx", "上传", Theme.rateB), ("rx", "下载", Theme.rateA)], valueAlignment: .left)
            let spark = MirrorSparkView()
            let list = KeyValueList([("iface", "接口", nil), ("ip", "本地 IP", nil)])
            let processes = makeProcessList(["下载", "上传"])
            updaters[.net] = { [weak self] sample, recent in
                guard let n = sample.network else { return }
                io.set("tx", formatRate(n.tx)); io.set("rx", formatRate(n.rx))
                list.set("iface", n.interface.isEmpty ? "未连接" : n.interface); list.set("ip", n.ip.isEmpty ? "—" : n.ip)
                spark.upper = recent.suffix(60).map { $0.network?.tx }; spark.lower = recent.suffix(60).map { $0.network?.rx }
                self?.updateProcesses(processes, sample, { $0.netTotal }, { [formatRate($0.netIn), formatRate($0.netOut)] },
                                      supported: sample.processes?.netSupported, reason: sample.processes?.netReason ?? "")
            }
            let rates = HStack(spacing: 12, alignment: .centerY)
            rates.add(io).add(spark)
            return [rates, list, processes]
        case .gpu:
            let ring = RingView(colors: [Theme.color(for: .gpu)])
            let list = KeyValueList([("name", "型号", nil), ("renderer", "渲染器", nil), ("tiler", "拼贴器", nil), ("mem", "显存", nil)])
            let processes = makeProcessList(["GPU 时间"], showsKill: false)
            updaters[.gpu] = { sample, _ in
                let g = sample.gpu ?? GPUSample()
                ring.set([(g.utilization ?? 0) / 100], text: formatPercent(g.utilization), caption: "利用率")
                list.set("name", sample.gpu == nil ? "未检测到" : g.name + (g.cores.map { " · \($0) 核" } ?? ""))
                list.set("renderer", formatPercent(g.renderer)); list.set("tiler", formatPercent(g.tiler))
                list.set("mem", g.memory.map(formatBytes) ?? "—")
                let apps = sample.processes?.gpuApps.prefix(PanelProcessList.maximumEntries) ?? []
                let entries = apps.map { app in
                    PanelProcessList.Entry(key: app.group.key, name: app.group.name, appPath: app.group.appPath,
                                           values: [String(format: "%.1f ms/s", app.gpuMs)], tip: "\(app.processes) 个进程", row: nil)
                }
                let note = sample.processes == nil ? "正在统计进程…" : sample.processes!.gpuSupported ? "当前采样内没有活跃的 GPU 应用" : "此系统暂不提供应用的 GPU 时间"
                processes.update(Array(entries), emptyNote: note)
            }
            let row = HStack(spacing: 14, alignment: .centerY)
            row.add(ring).add(list)
            return [row, processes]
        case .sensors:
            let tiles = SensorTilesView(selected: [temperatureKey]) { [weak self] key, _ in
                self?.temperatureKey = key
                if let latest = self?.core.engine.latest { self?.update(latest) }
            }
            let heading = Label("", size: 11.5, color: Theme.ink2), value = Label("", size: 11.5, weight: .semibold, digits: true)
            let chart = TimeChartView(height: 110)
            chart.range = 120
            chart.leftMargin = 38
            chart.floorTop = 60
            chart.format = { String(format: "%.0f°C", $0) }
            let fans = VStack(spacing: 8)
            var fanSignature = ""
            updaters[.sensors] = { [weak self] sample, recent in
                guard let self = self else { return }
                let sensor = sample.sensors ?? SensorSample()
                tiles.update(sensor, selected: [self.temperatureKey])
                let name = SensorSample.groups.first { $0.key == self.temperatureKey }?.name ?? "CPU"
                let current = sensor.value(self.temperatureKey)
                heading.set(name + " 温度曲线")
                heading.toolTip = current == nil ? (sensor.reason ?? "当前未提供 \(name) 温度读数。") : "点击温度卡片切换曲线。缺失读数和采集间断会留空。"
                value.set(current.map { String(format: "%.1f°C", $0) } ?? "—")
                chart.end = sample.t
                chart.emptyText = "暂无\(name)温度数据"
                var previous: Double?
                chart.series = [ChartSeries(name: "", color: Theme.color(for: .sensors), points: recent.map { item in
                    defer { previous = item.t }
                    return ChartPoint(t: item.t, value: item.sensors?.value(self.temperatureKey), peak: nil, gap: previous.map { item.t - $0 > 12 } ?? false)
                })]
                let signature = sensor.fans.map { "\($0.name)|\(Int($0.rpm))" }.joined(separator: ";")
                if signature != fanSignature {
                    fanSignature = signature
                    fans.removeAll()
                    if sensor.fans.isEmpty { fans.add(Label("未检测到可读取的风扇；设备可能采用无风扇设计。", size: 11.5, color: Theme.muted, lines: 2)) }
                    for fan in sensor.fans {
                        let line = HStack()
                        line.add(Label(fan.name, size: 12)).addSpacer().add(Label("\(Int(fan.rpm.rounded()).formatted()) RPM", size: 12, weight: .semibold, digits: true))
                        let meter = MeterView(height: 5)
                        meter.fraction = min(1, max(0, fan.rpm) / (fan.maxRpm ?? 7000))
                        fans.add(line, spacingAfter: 4).add(meter)
                    }
                    self.reportSize()
                }
            }
            let head = HStack()
            head.add(heading).addSpacer().add(value)
            return [tiles, head, chart, fans]
        case .battery:
            // 电池图形与电量、状态排成一行（之前是 118×52 的大图形单独占一块，太显眼）；下面是电量历史、整机功耗和详细信息
            let glyph = BatteryGlyphView(width: 46, height: 22)
            let level = Label("—", size: 20, weight: .semibold, digits: true)
            let status = Pill.status("—", Theme.ink2)
            let summary = Label("", size: 11, color: Theme.muted)
            let texts = VStack(spacing: 1)
            texts.add(level, fill: false).add(summary, fill: false)
            let head = HStack(spacing: 10, alignment: .centerY)
            head.add(glyph).add(texts).addSpacer(minimum: 6).add(status)
            let historyTitle = TitledDivider("电量历史（最近 10 分钟）")
            let bars = BarColumnsView(height: 44, labels: false)
            // 整机功耗：当前瓦数 + 最近 10 分钟的平均与峰值 + 曲线（“现在”在左边，越往右越早）
            let powerTitle = TitledDivider("整机功耗（最近 10 分钟）")
            let powerIcon = NSImageView(image: .symbol("bolt.fill", size: 11, weight: .semibold))
            powerIcon.contentTintColor = SystemPowerSection.color
            let powerValue = Label("—", size: 15, weight: .semibold, digits: true)
            let powerStats = Label("", size: 11, color: Theme.muted, digits: true)
            let powerHead = HStack(spacing: 6)
            powerHead.add(powerIcon).add(powerValue).addSpacer(minimum: 6).add(powerStats)
            powerHead.toolTip = BatteryText.systemPowerHelp
            let powerChart = TimeChartView(height: 96)
            powerChart.range = PanelHistory.seconds
            powerChart.leftMargin = 38
            powerChart.floorTop = 10
            powerChart.newestOnLeft = true
            powerChart.format = { String(format: $0 < 10 ? "%.1f W" : "%.0f W", $0) }
            powerChart.emptyText = "暂无整机功耗记录"
            let powerViews: [NSView] = [powerTitle, powerHead, powerChart]
            let details = BatteryDetailsView(columns: true, compact: true)
            updaters[.battery] = { sample, samples in
                let powerColor = sample.systemPower == nil ? Theme.muted : Theme.textColor(for: StatusModel.thermalSeverity(sample.thermalState))
                powerValue.set(formatWatts(sample.systemPower, digits: 1), color: powerColor)
                let values = samples.compactMap(\.systemPower).filter(\.isFinite)
                powerStats.set(values.isEmpty ? "" : String(format: "平均 %.1f W · 峰值 %.1f W", values.reduce(0, +) / Double(values.count), values.max()!))
                powerChart.end = sample.t
                var previous: Double?
                powerChart.series = [ChartSeries(name: "整机功耗", color: SystemPowerSection.color, points: samples.map { item in
                    defer { previous = item.t }
                    return ChartPoint(t: item.t, value: item.systemPower, peak: nil, gap: previous.map { item.t - $0 > 20 } ?? false)
                })]
                guard let b = sample.battery else { return }
                glyph.level = b.percentage
                glyph.state = b.state
                level.set(b.present ? formatPercent(b.percentage) : "—")
                let state = BatteryText.status(b)
                status.set(state.text, color: Theme.textColor(state.color), background: Theme.alpha(state.color, 0.14))
                status.toolTip = b.state == .paused ? BatteryText.pausedHelp : nil
                summary.set(BatteryText.summary(b))
                // 固定 60 格、每格 10 秒（共 10 分钟），没有记录的时段留空槽：刚开始采集时柱子不会变宽
                let color = Theme.color(for: .battery)
                bars.bars = PanelViewController.bucketed(samples, now: sample.t, seconds: PanelHistory.seconds, slots: 60).map { item in
                    let value = item?.battery?.percentage
                    return BarColumnsView.Bar(value: value ?? 0, label: "", color: value == nil ? Theme.track : color,
                                              tip: value.flatMap { value in item.map { "\(formatClock($0.t))  \(formatPercent(value))" } } ?? "")
                }
                details.update(b)
            }
            return [head, historyTitle, bars] + powerViews + [details]
        }
    }

    /// 把样本对齐到固定宽度的时间槽（用于固定格数的柱状图）：每格取落在该时段内的最后一个样本。
    static func bucketed(_ samples: [Sample], now: Double, seconds: Double, slots: Int) -> [Sample?] {
        guard slots > 0, seconds > 0 else { return [] }
        let width = seconds / Double(slots)
        var out = [Sample?](repeating: nil, count: slots)
        for sample in samples {
            let age = now - sample.t
            guard age >= 0, age < seconds else { continue }
            let index = slots - 1 - Int(age / width)
            if out.indices.contains(index) { out[index] = sample }
        }
        return out
    }

    static func powerText(_ source: String) -> String { ["ac": "电源适配器", "battery": "使用电池"][source] ?? source }

    static func conditionText(_ condition: String) -> String {
        ["Good": "正常", "Fair": "一般", "Poor": "较差", "Service Recommended": "建议维修"][condition] ?? condition
    }

    /// 面板里的进程排行：固定显示最高的 5 项，不可滚动；行数变化时重新计算面板高度。
    private func makeProcessList(_ columns: [String], showsKill: Bool = true) -> PanelProcessList {
        let list = PanelProcessList(columns: columns, showsKill: showsKill)
        list.onKill = { [weak self] in self?.kill($0) }
        list.onLayoutChange = { [weak self] in self?.reportSize() }
        return list
    }

    private func updateProcesses(_ list: PanelProcessList, _ sample: Sample, _ rank: @escaping (ProcessRow) -> Double?,
                                 _ values: @escaping (ProcessRow) -> [String], supported: Bool? = true, reason: String = "") {
        guard let snapshot = sample.processes else { list.update([], emptyNote: "正在统计进程…"); return }
        let rows = snapshot.top({ row in rank(row).flatMap { $0 > 0 ? $0 : nil } }, limit: PanelProcessList.maximumEntries)
        list.update(processEntries(rows, values), emptyNote: supported == false ? (reason.isEmpty ? "当前无法读取程序占用" : reason) : "当前采样内没有活跃进程")
    }

    // MARK: 刷新

    private func update(_ sample: Sample) {
        if historyRevision != core.engine.historyRevision {
            history.removeAll()
            historyRevision = core.engine.historyRevision
        }
        let combined = PanelHistory.merge(history: history, live: core.engine.recent(), now: sample.t)
        let recent = Array(combined.suffix(60))
        for (metric, module) in modules {
            switch metric {
            case .cpu:
                if let c = sample.cpu {
                    module.setSummary(value: formatPercent(c.total), sub: "\(c.cores.count) 个核心",
                                      color: Theme.textColor(for: StatusModel.cpuSeverity(c.total)))
                }
                module.mini.values = recent.map { $0.cpu?.total }
            case .mem:
                if let m = sample.memory {
                    let tier = m.pressureTier, swapTier = m.swapTier
                    let color = Theme.textColor(for: StatusModel.memorySeverity(m))
                    module.setSummary(value: formatPercent(m.pressurePercent), sub: "已用 \(formatBytes(m.used))", color: color)
                    module.toolTip = "内存压力：\(tier?.title ?? "未知")。\n交换区：\(formatBytes(m.swapUsed)) · \(swapTier.title)，读写 \(formatRate(m.swapRate))。\n\(swapTier.meaning)"
                }
                module.mini.values = recent.map { $0.memory?.pressurePercent }
            case .disk:
                if let d = sample.disk {
                    module.setSummary(value: "读 \(formatRate(d.read))\n写 \(formatRate(d.write))",
                                      sub: d.free.map { formatBytes($0) + " 可用" } ?? "容量不可用", small: true)
                }
                module.mini.values = recent.map { $0.disk?.totalRate }
            case .net:
                if let n = sample.network {
                    module.setSummary(value: "↓ \(formatRate(n.rx))\n↑ \(formatRate(n.tx))", sub: n.interface.isEmpty ? "未连接网络" : n.interface, small: true)
                }
                module.mini.values = recent.map { $0.network?.rx }
            case .gpu:
                module.setSummary(value: formatPercent(sample.gpu?.utilization), sub: sample.gpu?.name ?? "未检测到 GPU")
                module.mini.values = recent.map { $0.gpu?.utilization }
            case .sensors:
                let sensor = sample.sensors ?? SensorSample()
                let name = SensorSample.groups.first { $0.key == temperatureKey }?.name ?? "CPU"
                module.setSummary(value: sensor.value(temperatureKey).map { String(format: "%.0f°C", $0) } ?? "—", sub: "\(name) · \(sensor.fans.count) 个风扇")
                module.mini.values = recent.map { $0.sensors?.value(temperatureKey) }
            case .battery:
                let battery = sample.battery
                module.setSummary(value: battery?.present == true ? formatPercent(battery?.percentage) : "—",
                                  sub: battery.map { $0.present ? BatteryText.status($0).text : "此设备没有电池" } ?? "正在采集…")
                module.mini.values = recent.map { $0.battery?.percentage }
            }
            if module.isExpanded { updaters[metric]?(sample, combined) }
        }
        if let swap = auxiliaryModules["swap"] {
            let memory = sample.memory
            let tier = memory?.swapTier
            let color = tier.map { $0.rawValue >= SwapTier.moderate.rawValue ? Theme.textColor(Theme.color(for: $0)) : Theme.ink } ?? Theme.muted
            swap.setSummary(value: memory.map { formatBytes($0.swapUsed) } ?? "—",
                            sub: memory.map { "\($0.swapTier.title) · 读写 \(formatRate($0.swapRate))" } ?? "正在采集…", color: color)
            swap.toolTip = tier.map { "\($0.rule)。\($0.meaning)" }
            swap.mini.values = recent.map { $0.memory?.swapUsed }
        }
        if let power = auxiliaryModules["power"] {
            let color = sample.systemPower == nil ? Theme.muted : Theme.textColor(for: StatusModel.thermalSeverity(sample.thermalState))
            power.setSummary(value: formatWatts(sample.systemPower, digits: 1), sub: sample.systemPower == nil ? "暂时无法读取功耗" : "当前实时功耗", color: color)
            power.toolTip = BatteryText.systemPowerHelp + "\n功耗颜色采用 macOS 系统热压力等级。"
            power.mini.values = recent.map(\.systemPower)
        }
        for (id, module) in auxiliaryModules where module.isExpanded { auxiliaryUpdaters[id]?(sample, combined) }
        if let usage = sample.selfUsage {
            selfCPU.set(usage.cpu.map { String(format: "%.1f%%", $0) } ?? "—")
            selfMemory.set(formatBytes(usage.memory))
        }
        if let module = selfModule, module.isExpanded, let chart = selfChart, sample.t - selfChartLoadedAt >= 5 {
            selfChartLoadedAt = sample.t
            var previous: Double?
            chart.end = sample.t          // 横轴右端跟到当前：否则窗口停在打开面板时的那一刻，新数据画不进来
            chart.points = combined.map { item in
                defer { previous = item.t }
                return DualAxisChartView.Point(t: item.t, cpu: item.selfUsage?.cpu,
                                               memory: item.selfUsage.flatMap { $0.memory.isFinite ? $0.memory : nil },
                                               gap: previous.map { item.t - $0 > 15 } ?? true)
            }
        }
    }
}

/// 四个温度卡片（CPU / GPU / SSD / 电池）：点击切换下方曲线。
final class SensorTilesView: NSView {
    private var tiles: [String: (box: BoxView, value: Label)] = [:]
    private let colors: [String: NSColor]
    private let onSelect: (String, NSEvent.ModifierFlags) -> Void

    /// `colors` 不为空时，每张卡片带上对应曲线的颜色，没选中的卡片变淡。
    init(selected: Set<String>, colors: [String: NSColor] = [:], onSelect: @escaping (String, NSEvent.ModifierFlags) -> Void) {
        self.colors = colors
        self.onSelect = onSelect
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let grid = VStack(spacing: 7)
        var row: HStack?
        for (index, group) in SensorSample.groups.enumerated() {
            if index % 2 == 0 {
                row = HStack(spacing: 7)
                row!.distribution = .fillEqually
                grid.add(row!)
            }
            let box = BoxView(fill: Theme.hover, radius: 8)
            let value = Label("—", size: 19, weight: .semibold, digits: true)
            let content = VStack(spacing: 0)
            let name = Label(group.name, size: 11, color: Theme.muted)
            if let color = colors[group.key] {
                let heading = HStack(spacing: 5)
                heading.add(BoxView(fill: color, radius: 1.5).constrain(width: 10, height: 3)).add(name).addSpacer()
                content.add(heading).add(value, fill: false)
            } else {
                content.add(name, fill: false).add(value, fill: false)
            }
            box.addSubview(content)
            content.pin(to: box, insets: NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8))
            let click = NSClickGestureRecognizer(target: self, action: #selector(tapped(_:)))
            box.addGestureRecognizer(click)
            box.identifier = NSUserInterfaceItemIdentifier(group.key)
            box.setAccessibilityLabel(group.name + " 温度曲线")
            tiles[group.key] = (box, value)
            row!.add(box)
        }
        addSubview(grid)
        grid.pin(to: self)
        select(selected)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func tapped(_ recognizer: NSClickGestureRecognizer) {
        guard let key = recognizer.view?.identifier?.rawValue else { return }
        onSelect(key, NSApp.currentEvent?.modifierFlags ?? [])
    }

    private func select(_ keys: Set<String>) {
        for (id, tile) in tiles {
            let on = keys.contains(id)
            if let color = colors[id] {
                tile.box.stroke = on ? color : nil
                tile.box.alphaValue = on ? 1 : 0.45
            } else {
                tile.box.stroke = on ? Theme.accent : nil
            }
        }
    }

    func update(_ sensor: SensorSample, selected: Set<String>) {
        select(selected)
        for (key, tile) in tiles {
            let value = sensor.value(key)
            tile.value.set(value.map { String(format: "%.0f°C", $0) } ?? "—", color: Theme.temperature(value))
        }
    }
}
