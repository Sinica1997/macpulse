import AppKit

@main
struct PerformanceMonitoringTests {
    static func main() {
        _ = NSApplication.shared
        ChartsRegressionTests.run()
        SamplingRegressionTests.run()
        EventsRegressionTests.run()
        WidgetRegressionTests.run()
        checkProcessTables()
        checkApplicationPresentation()
        checkDisclosuresAndPresets()
        checkSelfSectionLayout()
        let preferences = MonitorPreferences(["menubar_visible": false, "alerts_enabled": false, "app_alerts_enabled": false])
        var history = Attention()
        history.historyPage = true
        var page = Attention()
        page.livePage = true
        page.processLists = true
        page.networkProcesses = true
        var glance = page
        glance.passive = true
        let watching = preferences.samplingDemand(for: page), passive = preferences.samplingDemand(for: glance)
        precondition(watching.live && !passive.live && passive.fast == preferences.samplingDemand(for: Attention()).fast,
                     "A visible page the user is not looking at must sample at the background rate")
        precondition(passive.processInterval != nil && passive.processInterval! > watching.processInterval! && !passive.liveProcesses,
                     "Process lists on a passive page must keep updating at the background process interval")
        glance.panelOpen = true
        precondition(preferences.samplingDemand(for: glance).live, "The menu bar panel is always live")
        var aligned = SamplingDemand()
        aligned.fast = [.cpu]
        aligned.interval = 3
        aligned.hardwareInterval = 10
        aligned.processInterval = 6
        precondition(aligned.interval(for: .sensors) == 9 && aligned.walkInterval == 6,
                     "Slow readings must align to the timer cadence so they share one wake-up and one UI refresh")
        precondition(preferences.samplingDemand(for: history) == preferences.samplingDemand(for: Attention()),
            "A history-only page must retain background sampling intervals")
        print("Performance monitoring regression checks passed.")
    }

    private static func checkProcessTables() {
        let first = ProcessRow(pid: 900_001, start: "first", name: "First", cpu: 10, memory: 100)
        let second = ProcessRow(pid: 900_002, start: "second", name: "Second", cpu: 20, memory: 200)
        let view = ProcessTableView(columns: [.init(title: "CPU", width: 60, text: { "\($0.cpu ?? 0)" })])
        let scroll = view.subviews.compactMap { $0 as? NSScrollView }.first!
        let table = scroll.documentView as! NSTableView
        var selected: String?
        view.onSelect = { selected = $0.key }
        view.setRows([first, second])
        precondition(table.numberOfRows == 2, "Initial table rows must be available through the normal data source")
        view.setRows([second, first])
        _ = view.tableView(table, shouldSelectRow: 0)
        precondition(selected == second.key, "A reordered row must act on its current process identity")

        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        view.setRows([first])
        view.setRows([second])
        precondition(view.count == 2, "Live scrolling must defer replacing process rows")
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        precondition(table.numberOfRows == 1, "Scrolling completion must update the actual row count")
        _ = view.tableView(table, shouldSelectRow: 0)
        precondition(selected == second.key, "Scrolling completion must apply the latest pending process rows")

        var submissions: [() -> Void] = []
        view.scheduleUpdate = { submissions.append($0) }
        view.setRows([first, second])
        view.setRows([first])
        submissions.forEach { $0() }
        precondition(view.count == 1, "A stale deferred table update must not overwrite the latest request")
        _ = view.tableView(table, shouldSelectRow: 0)
        precondition(selected == first.key, "Deferred actions must retain the latest process identity")
        view.scheduleUpdate = nil
        view.setRows([])
        precondition(table.numberOfRows == 0, "Removing all processes must update the table row count")
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        view.setRows([first])
        view.viewDidMoveToWindow()
        view.setRows([second])
        precondition(view.count == 1, "Detaching a scrolling table must reset its pending interaction state")
        precondition(!view.isVisibleForUpdates, "A detached view must not trigger live UI work")
    }

    private static func checkApplicationPresentation() {
        var rows: [ProcessRow] = []
        for index in 0..<30 {
            let application = index < 2 ? "Editor" : "Other"
            let cpu: Double? = index == 0 ? nil : Double(index)
            let memory = Double(index + 1) * 100
            rows.append(ProcessRow(pid: pid_t(900_100 + index), start: String(index), name: "Worker \(index)",
                                   appPath: "/Applications/\(application).app", appName: application, cpu: cpu, memory: memory))
        }
        let snapshot = ProcessSnapshot(sampledAt: 100, rows: rows, diskSupported: false, netSupported: false,
                                       gpuSupported: false, netReason: "")
        let hot = PerformanceAppPresentation(snapshot: snapshot, query: "", mode: "hot", sort: "cpu", selected: nil, off: [])
        let cpuOrdered = rows.sorted { ($0.cpu ?? -1) > ($1.cpu ?? -1) }
        let memoryOrdered = rows.sorted { $0.memory > $1.memory }
        let expectedCPU = cpuOrdered.prefix(10).map { $0.key }
        let expectedMemory = memoryOrdered.prefix(10).map { $0.key }
        precondition(hot.cpuRows.map(\.key) == expectedCPU,
            "Bounded CPU ranking must preserve the existing top ten semantics")
        precondition(hot.memoryRows.map(\.key) == expectedMemory,
            "Bounded memory ranking must preserve the existing top ten semantics")
        let filtered = PerformanceAppPresentation(snapshot: snapshot, query: "editor", mode: "groups", sort: "mem",
                                                   selected: rows[0].appKey, off: [])
        precondition(filtered.groupRows.count == 1 && filtered.groupRows[0].memory == 300,
            "Filtering must retain the complete matching application totals")
        precondition(filtered.detailRows.count == 2, "An application's detail rows must retain all of its helpers")
        let search = PerformanceAppPresentation(snapshot: snapshot, query: String(rows[5].pid), mode: "hot", sort: "mem", selected: nil, off: [])
        precondition(search.memoryRows.map(\.key) == [rows[5].key], "Search must continue matching process IDs")

        var volumes = rows
        volumes[0].diskReadBytes = 5e9; volumes[0].diskWriteBytes = 1e9
        volumes[1].diskWriteBytes = 2e9
        volumes[1].diskRead = 7e6
        volumes[2].diskReadBytes = 1e9; volumes[2].diskWriteBytes = 1e9
        volumes[3].system = true
        let volumeSnapshot = ProcessSnapshot(sampledAt: 100, rows: volumes, diskSupported: true, netSupported: false,
                                             gpuSupported: false, netReason: "")
        let volume = PerformanceAppPresentation(snapshot: volumeSnapshot, query: "", mode: "diskVolume", sort: "mem",
                                                selected: volumes[0].appKey, off: [])
        precondition(AppRanking.Kind(mode: "diskVolume") == .diskVolume && AppRanking.Kind(mode: "groups") == nil,
            "The disk volume view must map to its own ranking")
        precondition(volume.rankedRows.first?.appName == "Editor" && volume.rankedRows.first?.diskReadBytes == 5e9
                     && volume.rankedRows.first?.diskWriteBytes == 3e9 && volume.rankedRows.first?.diskRead == nil,
            "Disk volume ranking must sum each app's cumulative bytes, rank by read + write and not mix in rates")
        precondition(volume.rankedRows.dropFirst().first?.diskWriteBytes == 1e9 && volume.status.contains("累计读写"),
            "Following apps must be ranked by their own cumulative totals with a volume status line")
        precondition(volume.detailRows.first?.key == volumes[0].key
                     && volume.detailSummary.contains("已写入 \(formatBytes(3e9))"),
            "An application's detail must list its processes by cumulative bytes")
    }
    /// MacPulse 自身一组：先用分隔线与系统监控项隔开，组内 AI 分析在上，程序占用与日志缓存两张卡片并排对齐。
    private static func checkSelfSectionLayout() {
        let monitor = PerformanceMonitorView(PerformanceContext())
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let stack = monitor.subviews.compactMap { $0 as? NSStackView }.first!
        let arranged = stack.arrangedSubviews
        func index(of text: String) -> Int? {
            arranged.firstIndex { view in descendants(view).contains { ($0 as? Label)?.stringValue == text } }
        }
        let header = index(of: "MacPulse 自身"), analysis = index(of: "MacPulse 占用 AI 分析")
        let usage = index(of: "MacPulse 程序占用"), storage = index(of: "MacPulse 日志与缓存写入")
        precondition(header != nil && analysis != nil && usage != nil && storage == usage,
                     "MacPulse usage and storage cards must stay together in one grid row")
        precondition(header! < analysis! && analysis! < usage!, "AI analysis must sit above the MacPulse usage and storage cards")
        precondition(header! > 0 && arranged[header! - 1] is Divider,
                     "A divider must separate the MacPulse section from the system metrics above")
        precondition(arranged[header! - 1].constraints.contains { $0.firstAttribute == .height && $0.constant == 1 },
                     "The section divider must be a full-width one-point rule")
    }

    /// 默认只展开 CPU、内存的程序列表；磁盘、网络、GPU 收起且不建表，点开后建表并记住选择。
    private static func checkDisclosuresAndPresets() {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: PerformanceMonitorView.disclosuresKey)
        defer {
            if let previous { defaults.set(previous, forKey: PerformanceMonitorView.disclosuresKey) }
            else { defaults.removeObject(forKey: PerformanceMonitorView.disclosuresKey) }
        }
        defaults.removeObject(forKey: PerformanceMonitorView.disclosuresKey)
        let context = PerformanceContext()
        let monitor = PerformanceMonitorView(context)
        monitor.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let disclosures = descendants(monitor).compactMap { $0 as? ProcessDisclosure }
        precondition(disclosures.count == 5, "The monitor tab must keep its five process-list disclosures")
        let open = disclosures.filter(\.isOpen)
        precondition(open.count == 2, "Only the CPU and memory process lists must be open by default")
        precondition(open.allSatisfy { $0.table != nil } && disclosures.filter { !$0.isOpen }.allSatisfy { $0.table == nil },
                     "Collapsed process lists must not build their table until opened")
        let collapsed = disclosures.first { !$0.isOpen && $0.table == nil }!
        collapsed.setOpen(true)
        precondition(collapsed.table != nil, "Opening a disclosure must build its table")
        precondition(defaults.stringArray(forKey: PerformanceMonitorView.disclosuresKey)?.count == 3,
                     "Expanding a disclosure must be remembered")
        let replacement = PerformanceMonitorView(context)
        let reopened = descendants(replacement).compactMap { $0 as? ProcessDisclosure }.filter(\.isOpen)
        precondition(reopened.count == 3 && reopened.allSatisfy { $0.table != nil },
                     "A rebuilt page must restore the remembered disclosure choices")

        func batteryDetails(_ page: NSView) -> [BatteryDetailsView] {
            descendants(page).compactMap { $0 as? BatteryDetailsView }
        }
        precondition(batteryDetails(monitor).isEmpty, "Collapsed battery details must be built lazily")
        let batteryButton = descendants(monitor).compactMap { $0 as? ActionButton }.first { $0.title == "电池详情" }!
        batteryButton.performClick(nil)
        let details = batteryDetails(monitor)
        precondition(details.count == 1 && !details[0].isHidden)
        batteryButton.performClick(nil)
        precondition(details[0].isHidden)
        batteryButton.performClick(nil)
        let expanded = batteryDetails(monitor)
        precondition(expanded.count == 1 && expanded[0] === details[0] && !expanded[0].isHidden)
        let restored = batteryDetails(PerformanceMonitorView(context))
        precondition(restored.count == 1 && !restored[0].isHidden, "Restore expanded battery details")

        // 图标按名称、字号、字重共用同一份。
        let icon = NSImage.symbol("cpu", size: 13)
        precondition(icon === NSImage.symbol("cpu", size: 13), "Identical symbols must reuse one cached image")
        precondition(icon !== NSImage.symbol("cpu", size: 16), "Different symbol sizes must not share an image")

        // 「超低」档设置全部频率，并能被识别回来。
        let ultra = SamplingPreset.ultraLow
        precondition(SamplingPreset.allCases.first == ultra && ultra.title == "超低")
        var config: [String: Any] = [:]
        for change in ultra.changes {
            let parts = change.split(separator: "=")
            config[String(parts[0])] = Int(parts[1])!
        }
        precondition(config.count == SamplingSettings.fields.count && SamplingPreset.selected(in: config) == .ultraLow,
                     "The ultra-low preset must set and be recognised by all sampling intervals")
        let values = SamplingSettings(config)
        precondition(values["live_sample_seconds"] == 5 && values["live_process_seconds"] == 15 && values["live_hardware_seconds"] == 30,
                     "Ultra-low live intervals must match the measured configuration")
        precondition(SamplingSettings.fields.allSatisfy { values[$0.key] <= $0.maximum },
                     "Ultra-low intervals must stay inside the supported ranges")
    }

}
