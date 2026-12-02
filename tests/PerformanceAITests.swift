// Compile with the native sources except App/main.swift. Uses synthetic samples only.
import AppKit

@main
struct PerformanceAITests {
    static func check(_ condition: Bool, _ message: String) {
        if !condition { fatalError(message) }
    }

    static func main() {
        checkMenuBar()
        let first = ProcessRow(pid: 900_001, start: "100:1", name: "Editor", appPath: "/Applications/Editor.app",
                               appName: "Editor", cpu: 20, memory: 1e9)
        let helper = ProcessRow(pid: 900_002, start: "100:2", name: "Editor Helper", appPath: first.appPath,
                                appName: "Editor", cpu: 10, memory: 2e9)
        func snapshot(_ rows: [ProcessRow]) -> ProcessSnapshot {
            ProcessSnapshot(sampledAt: 100, rows: rows, diskSupported: false, netSupported: false,
                            gpuSupported: false, netReason: "")
        }
        let processes = snapshot([first, helper])
        check(Set(PerformanceAIProcesses.match("editor", in: processes).map(\.key)) == Set([first.key, helper.key]),
              "An application must retain all sampled process identities")
        check(PerformanceAIProcesses.match("Editor Helper", in: processes).map(\.key) == [helper.key],
              "An exact process name must resolve to its sampled identity")
        check(PerformanceAIProcesses.match("Editor (high CPU)", in: processes).isEmpty,
              "An AI name with extra text must not select a process by substring")
        var duplicate = first
        duplicate.pid = 900_003
        duplicate.appPath = "/Other/Editor.app"
        check(PerformanceAIProcesses.match("Editor", in: snapshot([first, duplicate])).isEmpty,
              "Applications with identical display names must not resolve ambiguously")
        check(PerformanceAIProcesses.canEnd(first), "A user process with a complete identity should allow confirmation")
        var protected = first
        protected.system = true
        check(!PerformanceAIProcesses.canEnd(protected), "System processes must not offer direct termination")
        protected = first
        protected.name = "WindowServer"
        check(!PerformanceAIProcesses.canEnd(protected), "Core processes must not offer direct termination")
        protected = first
        protected.start = ""
        check(!PerformanceAIProcesses.canEnd(protected), "An incomplete identity must not offer direct termination")

        var confirmations = 0, signals = 0, completed = false
        let terminator = ProcessTerminator(.init(
            processName: { _ in first.name }, processStart: { _ in "200:1" },
            signal: { _, _ in signals += 1; return 0 }, ownPid: -1,
            inform: { _, _ in }, confirm: { _, _, _, _ in confirmations += 1 }, after: { _, _ in }))
        terminator.request(pid: first.pid, name: first.name, start: first.start) { _, ok, message in
            check(!ok && !message.isEmpty, "A reused PID must report that the process changed")
            completed = true
        }
        check(completed && signals == 0 && confirmations == 0, "A stale analysis must never signal a replacement process")

        var sample = Sample(t: 100)
        sample.systemPower = 18.5
        sample.cpu = CPUSample(total: 28)
        sample.memory = MemorySample(total: 16e9, used: 14e9, pressure: 1, pressurePercent: 38)
        sample.processes = processes
        let payload = PerformanceAISnapshot.build(sample, recent: [sample], machine: MachineInfo())
        let now = payload["now"] as! [String: Any]
        check(now["system_power_watts"] as? Double == 18.5, "Power must be sent in watts")
        let result = PerformanceAIResult(["ok": true, "result": ["headline": "正常"]], sample: sample)!
        sample.systemPower = nil
        check(result.sample.systemPower == 18.5 && result.sample.processes?.rows.first?.start == first.start,
              "Analysis readings and process identities must retain the original sample")
        let missing = PerformanceAISnapshot.build(sample, recent: [], machine: MachineInfo())["now"] as! [String: Any]
        check(missing["system_power_watts"] is NSNull, "Unavailable power must remain unknown")
        check(PerformanceAIReadingsView.reading(for: "整机功耗", sample: sample) == "—",
              "Unavailable power must not display zero watts")

        var before = Sample(t: 40)
        var earlier = first
        earlier.memory = 0.5e9
        before.processes = ProcessSnapshot(sampledAt: 40, rows: [earlier], diskSupported: false, netSupported: false, gpuSupported: false, netReason: "")
        var other = first
        other.pid = 900_010
        other.name = "Other App"
        other.appPath = "/Applications/Other.app"
        var selectedSample = sample
        selectedSample.processes = snapshot([first, helper, other])
        before.processesFresh = true
        selectedSample.processesFresh = true
        let engine = SamplingEngine()
        engine.recordRecentSample(before)
        engine.recordRecentSample(before)
        engine.recordRecentSample(selectedSample)
        check(engine.recent().allSatisfy { $0.processes == nil }, "Ordinary sample history must not retain raw processes")
        let selectedPayload = ApplicationAISnapshot.build(selectedSample, appKey: first.appKey, recent: engine.recentApplications())!
        let application = selectedPayload["application"] as! [String: Any]
        check(application["memory_gb"] as? Double == 3, "Selected application totals must include its helper processes")
        let selectedProcesses = selectedPayload["processes"] as! [[String: Any]]
        check(Set(selectedProcesses.compactMap { $0["name"] as? String }) == Set(["Editor", "Editor Helper"]), "Other applications must not enter an application analysis")
        let trend = selectedPayload["last_5_minutes"] as! [String: Any]
        check(trend["samples"] as? Int == 2, "Repeated references to one process snapshot must count as one observation")
        let memoryTrend = trend["memory_gb"] as! [String: Any]
        check(memoryTrend["first"] as? Double == 0.5 && memoryTrend["latest"] as? Double == 3,
              "Application analysis must receive real retained application growth across sampler observations")
        let performancePayload = PerformanceAISnapshot.build(selectedSample, recent: engine.recent(), machine: MachineInfo(),
                                                              applications: engine.recentApplications())
        let topApplications = performancePayload["top_apps"] as! [[String: Any]]
        let editorTrend = topApplications.first { $0["name"] as? String == "Editor" }!["last_5_minutes"] as! [String: Any]
        check(editorTrend["samples"] as? Int == 2 && editorTrend["memory_first_gb"] as? Double == 0.5
              && editorTrend["memory_latest_gb"] as? Double == 3,
              "System analysis must use the sampler's compact application history")
        check(editorTrend["processes_first"] as? Int == 1 && editorTrend["processes_latest"] as? Int == 2,
              "Compact application observations must retain helper-process counts")
        check(application["disk_mb_per_s"] is NSNull, "Unmeasured application rates must remain unknown")
        check(ApplicationAISnapshot.build(sample, appKey: "missing", recent: []) == nil, "An exited application must not analyze a different target")
        let serialized = String(data: try! JSONSerialization.data(withJSONObject: selectedPayload), encoding: .utf8)!
        check(!serialized.contains("/Applications/"), "Application paths must stay on the device")
        var bounded = ApplicationMetricHistory()
        weak var discardedSnapshot: ProcessSnapshot?
        do {
            let transient = ProcessSnapshot(sampledAt: 0, rows: [first], diskSupported: false, netSupported: false,
                                            gpuSupported: false, netReason: "")
            discardedSnapshot = transient
            bounded.append(transient)
        }
        check(discardedSnapshot == nil, "Compact application history must not retain full process snapshots")
        for index in 1...400 {
            bounded.append(ProcessSnapshot(sampledAt: Double(index), rows: [first], diskSupported: false,
                                           netSupported: false, gpuSupported: false, netReason: ""))
        }
        check(bounded.points.count <= ApplicationMetricHistory.pointLimit && bounded.points.first!.sampledAt >= 100,
              "Application history must have both a five-minute time bound and a fixed point bound")
        let manyRows = (0..<700).map { index -> ProcessRow in
            var row = first
            row.pid = pid_t(910_000 + index)
            row.appPath = "/Applications/Fixture-\(index).app"
            return row
        }
        bounded.append(ProcessSnapshot(sampledAt: 405, rows: manyRows, diskSupported: false, netSupported: false,
                                       gpuSupported: false, netReason: ""))
        check(bounded.points.last!.groups.count == ApplicationMetricHistory.groupLimit,
              "An unusually large process inventory must not grow compact history without a group bound")
        engine.clearRecent()
        check(engine.recentApplications().isEmpty && engine.recent().isEmpty, "Clearing history must also clear application observations")

        let nodes: [[Any]] = (0..<30).map { index in ["/fixture/file-\(index).log", Double(1000 + index), 1, Double(100 + index)] }
        let culprits: [[Any]] = (0..<30).map { index in ["/fixture/file-\(index).log", Double(1000 + index), Double(100 + index)] }
        let report = ReportData(json: ["nodes": nodes, "latest": ["ts": 1000], "period_keys": ["7d"],
                                      "periods": ["7d": ["base_ts": 400, "span": 600]], "culprits": ["7d": culprits]])!
        let defaults = UserDefaults(suiteName: "MacPulseAnalysisFixtures")!
        let periods = PeriodSelection(defaults: defaults, defaultsKey: "FixturePeriod", defaultKey: "7d", loadsCustomHistory: false)
        let growth = GrowthAISnapshot.build(data: report, periods: periods, displayed: [])!
        let coverage = growth["coverage"] as! [String: Any]
        check(coverage["growing_sources"] as? Int == 30, "Growth summary must count beyond the twenty displayed rows")
        let candidates = growth["candidates"] as! [[String: Any]]
        check(candidates.contains { $0["path"] as? String == "/fixture/file-29.log" }, "The fastest file must be included independently of displayed rows")
        let growthPeriod = growth["period"] as! [String: Any]
        check(growthPeriod["seconds"] as? Double == 600, "Growth rates must use the actual comparison span")
        print("Performance AI regression checks passed")
    }

    static func checkMenuBar() {
        func severity(_ sample: Sample, _ key: String) -> StatusModel.Severity {
            let model = StatusModel(sample: sample, cards: [key], alertFree: 20e9)
            guard case let .stat(_, _, severity) = model.segments.first else { fatalError("Missing menu bar stat") }
            return severity
        }
        var sample = Sample(t: 100)
        for (cpu, expected): (Double, StatusModel.Severity) in [
            (49.9, .normal), (50, .caution), (74.9, .caution), (75, .warning), (89.9, .warning), (90, .critical)
        ] {
            sample.cpu = CPUSample(total: cpu)
            check(severity(sample, "cpu") == expected, "CPU color must change at each threshold")
        }
        for (rate, expected): (Double, StatusModel.Severity) in [
            (99e6, .normal), (100e6, .caution), (499e6, .caution), (500e6, .warning), (999e6, .warning), (1e9, .critical)
        ] {
            sample.disk = DiskSample(free: 100e9, read: rate / 2, write: rate / 2)
            check(severity(sample, "disk") == expected, "SSD color must use combined read and write throughput")
        }
        sample.disk = DiskSample(free: 10e9, read: 0, write: 0)
        check(severity(sample, "disk") == .critical, "Low free space must retain its critical color")
        sample.systemPower = 25
        sample.sensors = SensorSample(temperatures: [TemperatureReading(name: "CPU", group: "CPU", celsius: 60)])
        for (state, expected): (ProcessInfo.ThermalState, StatusModel.Severity) in [
            (.nominal, .normal), (.fair, .caution), (.serious, .warning), (.critical, .critical)
        ] {
            sample.thermalState = state
            check(severity(sample, "power") == expected, "Power color must follow the system thermal state")
            check(severity(sample, "sensors") == expected, "Temperature color must follow the system thermal state")
        }
        sample.thermalState = .nominal
        sample.systemPower = 100
        check(severity(sample, "power") == .normal, "Watts alone must not override the system thermal assessment")
        sample.thermalState = .critical
        sample.systemPower = nil
        check(StatusModel(sample: sample, cards: ["power"], alertFree: 0).segments == [
            .stat(caption: "POWER", value: "--", severity: .normal)
        ], "Missing power must remain unknown")
        let preferences = MonitorPreferences(["menubar_order": ["power"],
            "menubar_off": Metric.allCases.map(\.rawValue)])
        check(preferences.menubar == ["power"], "Old menu bar configurations must include the new power item")
        let demand = preferences.samplingDemand(liveMetrics: false, processLists: false, networkProcesses: false, gpuProcesses: false)
        check(demand.fast == [.battery], "Visible power must refresh its shared SMC sample at menu bar frequency")
        let disabled = MonitorPreferences(["perf_off": ["battery"]])
        check(!disabled.menubar.contains("power"), "Power must follow the shared battery monitoring switch")
        let cycled = MonitorPreferences(["menubar_cycle": true, "menubar_cycle_items": ["power"]])
        check(cycled.cycling.contains("power"), "Power must support menu bar cycling")
    }
}
