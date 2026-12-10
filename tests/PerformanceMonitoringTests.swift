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
}
