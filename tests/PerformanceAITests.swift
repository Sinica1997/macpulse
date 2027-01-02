// Compile with the native sources except App/main.swift. Uses synthetic samples only.
import AppKit

@main
struct PerformanceAITests {
    static func check(_ condition: Bool, _ message: String) {
        if !condition { fatalError(message) }
    }

    static func checkAppGrowthAIButton() {
        _ = NSApplication.shared
        var opened = false
        let table = FileTableView(nameTitle: "应用", columns: [
            .init(key: "ai", title: "AI 分析", width: 88, sortable: false,
                  make: { AppGrowthAIButton() }, update: { view, _ in
                let control = view as! AppGrowthAIButton
                control.configure(nil, enabled: true)
                control.onOpen = { opened = true }
            }),
        ], showsAI: false, showsActions: false, widthsKey: "app-growth-button-regression")
        table.setRows([FileRow(path: "/fixture/Example.app", kb: 1, isFile: false)])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 160),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let host = window.contentView!
        host.addSubview(table)
        table.pin(to: host)
        host.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let nativeTable = descendants(table).compactMap { $0 as? NSTableView }.first!
        let cell = nativeTable.view(atColumn: 1, row: 0, makeIfNecessary: true)!
        host.layoutSubtreeIfNeeded()
        cell.layoutSubtreeIfNeeded()
        let control = descendants(cell).compactMap { $0 as? AppGrowthAIButton }.first!
        let button = descendants(control).compactMap { $0 as? NSButton }.first!
        check(control.bounds.height >= button.intrinsicContentSize.height && button.bounds.height > 0,
              "The application analysis control must preserve its button's intrinsic height")
        for offset: CGFloat in [-8, 0, 8] {
            let point = host.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY + offset), from: button)
            check(host.hitTest(point) === button, "The visible application analysis button must receive mouse clicks")
        }
        let point = host.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), from: button)
        (host.hitTest(point) as! NSButton).performClick(nil)
        check(opened, "Clicking an application's analysis button must invoke its action")
    }

    static func checkAIAnalysisScenes() {
        let sceneReply: [String: Any] = ["ok": true, "scenes": [
            "cleanup": ["prompt": ["system": "清理建议", "user": "{context}"], "format": "JSON"],
            "cleanup_rules": ["prompt": ["system": "生成规则", "user": "{context}"], "format": "数组"],
        ]]
        check(AIPromptState(response: sceneReply, scope: "cleanup")?.system == "清理建议", "Cleanup advice must read its own prompt")
        check(AIPromptState(response: sceneReply, scope: "cleanup_rules")?.system == "生成规则", "Cleanup rules must read a separate prompt")
        var savedScope = ""
        let section = AIPromptSection(backend: { args, payload, completion in
            check(args == ["ai", "save-scene"], "Scene prompt edits must use the scene save command")
            savedScope = payload?["scope"] as? String ?? ""
            completion(sceneReply)
        }, scope: "cleanup_rules")
        section.apply(AIPromptState(response: sceneReply, scope: "cleanup_rules")!, force: true)
        section.systemText.text = "新的规则要求"
        section.saveEdited()
        check(savedScope == "cleanup_rules", "Prompt saves must retain the selected scene")
        let storage = AIAdvisor.scoped("storage"), cleanup = AIAdvisor.scoped("cleanup")
        storage.seed(configured: true, cache: ["/fixture/cache": ["what": "存储结果", "verdict": "safe"]])
        check(cleanup.advice(for: "/fixture/cache") == nil, "Path results must not leak between page caches")

        let data = AppGrowthSnapshot(["latest_ts": 10000, "base_ts": 2800, "span": 7200, "apps": [[
            "path": "/Applications/Fixture.app", "name": "Fixture", "bytes": 20e6, "delta": 2e6, "rate": 0.1,
            "partial": true, "parts": [["path": "/fixture/cache", "partial": true]],
        ], [
            "path": "/fixture/shared", "name": "共享目录", "shared": true, "partial": true,
        ]]])
        let payload = AppGrowthAISnapshot.build(data.items[0], data: data, requested: "两小时")
        let candidate = (payload["candidates"] as! [[String: Any]])[0]
        check(candidate["growth_mb_per_hour"] as? Double == 1, "App growth speed must use the comparison duration")
        check(candidate["growth_fraction"] as? Double == 0.1, "Percentage changes must remain distinct from storage speed")
        let part = (candidate["parts"] as! [[String: Any]])[0]
        check(part["current_mb"] is NSNull && part["growth_mb"] is NSNull, "Unknown measurements must remain unknown in AI requests")
        let overall = AppGrowthAISnapshot.build(data.items, data: data, requested: "两小时")
        let applications = overall["candidates"] as! [[String: Any]]
        check(applications.count == 2 && applications.map { $0["id"] as! Int } == [1, 2],
              "Page analysis must include every selected application with a distinct result ID")
        check(applications[1]["growth_mb"] is NSNull && applications[1]["shared"] as? Bool == true,
              "Overall analysis must retain unknown growth and shared ownership")
        let coverage = overall["coverage"] as! [String: Any]
        check(coverage["comparable_applications"] as? Int == 1 && coverage["shared_entries"] as? Int == 1,
              "Overall analysis must report comparison and shared-directory coverage")
    }

    static func checkFolderConclusion() {
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let box = BrowseAdviceBox()
        box.show(.done(AIAdvice(["what": "这是软件临时保存的文件。", "how": "先退出软件，再在软件内清理。", "verdict": "caution", "ts": 1])), progress: "")
        let labels = descendants(box).compactMap { $0 as? Label }.map(\.stringValue)
        check(labels.contains("概括") && labels.contains("建议"), "Folder summaries must distinguish the overview from its action")
        check(descendants(box).contains { $0 is AIConclusionView }, "Storage browsing must use the shared readable conclusion layout")
        box.show(.running, progress: "")
        check(!descendants(box).contains { $0 is AIConclusionView }, "A new folder request must clear the previous displayed advice")
        box.show(.done(AIAdvice(["detail": "旧格式的文件夹说明。", "verdict": "keep", "ts": 2])), progress: "")
        let paragraphs = descendants(box).compactMap { $0 as? WrappingText }.map(\.stringValue)
        check(paragraphs.contains("旧格式的文件夹说明。"), "Legacy advice must remain readable when a short overview is absent")
    }

    static func main() {
        SelfPerformanceTests.run()
        try! AIInteractionRegressionTests.run()
        checkFolderConclusion()
        checkCompactAISummaries()
        checkHistoricalPerformance()
        checkAIUsageLogs()
        CleanupRegressionTests.run()
        checkAppGrowthAIButton()
        AppGrowthLayoutRegressionTests.run()
        checkMenuBar()
        checkCompactMenuBar()
        checkMenuBarEditing()
        checkPanelPresentation()
        let first = ProcessRow(pid: 900_001, start: "100:1", name: "Editor", appPath: "/Applications/Editor.app",
                               appName: "Editor", cpu: 20, memory: 1e9)
        let helper = ProcessRow(pid: 900_002, start: "100:2", name: "Editor Helper", appPath: first.appPath,
                                appName: "Editor", cpu: 10, memory: 2e9)
        func snapshot(_ rows: [ProcessRow]) -> ProcessSnapshot {
            ProcessSnapshot(sampledAt: 100, rows: rows, diskSupported: false, netSupported: false,
                            gpuSupported: false, netReason: "")
        }
        let processes = snapshot([first, helper])
        checkProcessExplanations(first, helper, snapshot: processes)
        checkProcessPromptSettings()
        checkAIAnalysisScenes()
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
        let selectedPayload = ApplicationAISnapshot.build(selectedSample, recent: engine.recentApplications())!
        let application = (selectedPayload["top_apps"] as! [[String: Any]]).first { $0["name"] as? String == "Editor" }!
        check(application["memory_gb"] as? Double == 3, "Hot application totals must include helper processes")
        let hotProcesses = (selectedPayload["top_processes_by_cpu"] as! [[String: Any]])
            + (selectedPayload["top_processes_by_memory"] as! [[String: Any]])
        check(Set(hotProcesses.compactMap { $0["name"] as? String }) == Set(["Editor", "Editor Helper", "Other App"]),
              "Default analysis must include popular processes across applications")
        let trend = application["last_5_minutes"] as! [String: Any]
        check(trend["samples"] as? Int == 2, "Repeated process snapshots must count as one observation")
        check(trend["memory_first_gb"] as? Double == 0.5 && trend["memory_latest_gb"] as? Double == 3,
              "Hot application analysis must retain each application's actual memory trend")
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
        check(ApplicationAISnapshot.build(Sample(t: 100), recent: []) == nil, "Missing process readings must remain unavailable")
        let context = PerformanceContext()
        context.latest = selectedSample
        let card = ApplicationAICard(context: context)
        card.sampleArrived(selectedSample)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        check(!descendants(card).contains { $0 is PopupSelect }, "Hot process analysis must not require an application selector")
        let analyze = descendants(card).compactMap { $0 as? NSButton }.first { $0.title == "分析热门进程" }
        check(analyze?.isEnabled == true, "Analysis must be available without selecting an application")
        var ioSample = selectedSample
        var diskProcess = first
        diskProcess.pid = 900_020
        diskProcess.name = "Disk Worker"
        diskProcess.diskRead = 2e6
        diskProcess.diskWrite = 3e6
        var networkProcess = other
        networkProcess.pid = 900_021
        networkProcess.name = "Sync Worker"
        networkProcess.netIn = 4e6
        networkProcess.netOut = 1e6
        ioSample.processes = ProcessSnapshot(sampledAt: 100, rows: [diskProcess, networkProcess],
            diskSupported: true, netSupported: true, gpuSupported: false, netReason: "")
        let ioPayload = ApplicationAISnapshot.build(ioSample, recent: [])!
        check((ioPayload["top_processes_by_disk"] as? [[String: Any]])?.first?["name"] as? String == "Disk Worker",
              "Disk-heavy processes must enter the default analysis")
        check((ioPayload["top_processes_by_network"] as? [[String: Any]])?.first?["name"] as? String == "Sync Worker",
              "Network-heavy processes must enter the default analysis")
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
        check(bounded.points.last!.groupCount == ApplicationMetricHistory.groupLimit,
              "An unusually large process inventory must not grow compact history without a group bound")
        // 紧凑存放后仍能按应用名称取回数值；没有出现过的应用返回 nil。
        let second = engine.recentApplications().last!
        let editorKey = engine.recentApplications().first!.value(for: first.appKey)
        check(editorKey?.memory == 0.5e9 && editorKey?.processes == 1, "Compact history must round-trip the first observation")
        check(second.value(for: first.appKey)?.memory == 3e9 && second.value(for: first.appKey)?.processes == 2,
              "Compact history must round-trip helper-process totals")
        check(second.value(for: "Never Seen") == nil, "Absent applications must stay unknown")
        // 名称表超过上限时整理，不丢失仍在使用中的应用。
        var large = ApplicationMetricHistory()
        for index in 1...10 {
            var rows: [ProcessRow] = []
            for slot in 0..<480 {
                var row = first
                row.pid = pid_t(950_000 + index * 1000 + slot)
                row.name = "Fixture \(index)-\(slot)"
                row.appPath = "/Applications/Fixture-\(index)-\(slot).app"
                rows.append(row)
            }
            large.append(ProcessSnapshot(sampledAt: Double(index * 5), rows: rows, diskSupported: false, netSupported: false,
                                         gpuSupported: false, netReason: ""))
        }
        check(large.points.count == 10 && large.points.first?.value(for: "/Applications/Fixture-1-0.app") != nil
              && large.points.last?.value(for: "/Applications/Fixture-10-479.app") != nil,
              "Compacting a large application name table must keep live observations")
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
        let growthFile = candidates.first { $0["path"] as? String == "/fixture/file-29.log" }!
        check(growthFile["growth_mb"] as? Double == 129 * 1024 / 1e6 && growthFile["current_mb"] as? Double == 1029 * 1024 / 1e6,
              "Growth AI data must convert stored KiB values into decimal MB")
        check(growthFile["growth_kb"] == nil && coverage["source_growth_kb"] == nil,
              "Growth AI payloads must use MB field names")
        check(GrowthAISnapshot.formatGrowth(megabytes: 0.5) == "+0.50 MB", "Small growth must use fractional MB")
        check(GrowthAISnapshot.formatGrowth(megabytes: 1500).contains("GB"), "Large growth must use readable GB")
        check(GrowthAISnapshot.formatGrowth(megabytes: -0.001) == "−<0.01 MB", "Tiny decreases must remain visible in MB")
        let growthPeriod = growth["period"] as! [String: Any]
        check(growthPeriod["seconds"] as? Double == 600, "Growth rates must use the actual comparison span")
        print("Performance AI regression checks passed")
    }

    static func checkHistoricalPerformance() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try! PerfStore(directory: directory)
        store.configure(retentionDays: 7, maxGB: 1)
        store.flushInterval = .greatestFiniteMagnitude
        let database = try! SQLiteDatabase(path: store.path)
        try! database.exec("INSERT INTO app_names(id,key,name) VALUES(1,'/Applications/Exited.app','Exited'),(2,'/Applications/Selected.app','Selected'),(3,'process:Other','Other')")
        store.reloadApplicationNames()
        func write(_ minute: Int64, _ entries: [PerfStore.AppMinuteEntry]) {
            try! database.prepare("INSERT INTO app_1m(minute,data) VALUES(?,?)")
                .bind(1, minute).bind(2, PerfStore.encodeAppMinute(entries)!).run()
        }
        write(10860, [.init(id: 1, cpu: 85, cpuPeak: 99, memory: 4e9, memoryPeak: 5e9),
                      .init(id: 2, cpu: 5, cpuPeak: 10, memory: 1e9, memoryPeak: 1e9)])
        write(14340, [.init(id: 2, cpu: 99, cpuPeak: 99, memory: 9e9, memoryPeak: 9e9),
                      .init(id: 3, cpu: 1, cpuPeak: 1, memory: 1e8, memoryPeak: 1e8)])
        for (time, average, peak) in [(10860, 10.0, 99.0), (14340, 80.0, 85.0)] {
            try! database.prepare("INSERT INTO perf_10s(bucket,flags,data) VALUES(?,0,?)")
                .bind(1, time).bind(2, PerfStore.encodeRow([(.cpuTotal, average, peak)])!).run()
        }
        var sample = Sample(t: 14350)
        sample.freshMetrics = []
        let selected = ProcessRow(pid: 900_123, start: "fixture", name: "Selected", appPath: "/Applications/Selected.app",
                                  appName: "Selected", cpu: 20, memory: 3e9)
        sample.processes = ProcessSnapshot(sampledAt: sample.t, rows: [selected], diskSupported: false,
                                          netSupported: false, gpuSupported: false, netReason: "")
        sample.processesFresh = true
        store.ingest(sample)
        let period = PerformanceAnalysisPeriod(seconds: 3600, end: 14460)
        let all = PerformanceAIHistory.load(store: store, period: period)
        let applications = all.payload["historical_apps"] as! [[String: Any]]
        check(applications.contains { $0["name"] as? String == "Exited" }, "History analysis must include applications that have exited")
        check(all.payload["historical_app_count"] as? Int == 3, "A live app must not erase other persisted apps in the same minute")
        let systemCPU = (all.payload["history"] as! [String: Any])["cpu_percent"] as! [String: Any]
        check(systemCPU["avg"] as? Double == 45 && systemCPU["peak"] as? Double == 99,
              "System history must retain the mean and raw peak across disconnected record buckets")
        check(systemCPU["recorded_bucket_seconds"] as? Int == 20,
              "Sampling gaps must not count as recorded time or zero utilization")
        let single = PerformanceAIHistory.load(store: store, period: period, appKey: selected.appKey, system: false)
        let singleApps = single.payload["historical_apps"] as! [[String: Any]]
        check(singleApps.count == 1 && singleApps[0]["name"] as? String == "Selected", "Single-app history must retain only the selected identity")
        let cpu = singleApps[0]["cpu_percent"] as! [String: Any]
        let memory = singleApps[0]["memory_gb"] as! [String: Any]
        check(cpu["latest"] as? Double == 20 && memory["latest"] as? Double == 3,
              "Unflushed samples must replace the same persisted application's minute without double counting")
        check(memory["avg"] as? Double == 2, "Application means must use the recorded minutes")
        let short = PerformanceAIHistory.load(store: store, period: PerformanceAnalysisPeriod(seconds: 600, end: 14460), system: false)
        check(!(short.payload["historical_apps"] as! [[String: Any]]).contains { $0["name"] as? String == "Exited" },
              "Changing the selected period must exclude older applications")
        let snapshot = single.merging(ApplicationAISnapshot.single(sample, appKey: selected.appKey, name: "Selected"))
        let serialized = String(data: try! JSONSerialization.data(withJSONObject: snapshot), encoding: .utf8)!
        check(!serialized.contains("/Applications/") && !serialized.contains("Exited"), "Single-app payloads must omit paths and other applications")
        let card = ApplicationAICard(context: PerformanceContext())
        card.showResult(["summary": "正常"], period: period)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let notice = descendants(card).compactMap { $0 as? Label }.first { $0.stringValue.contains("时间范围已更改") }!
        check(notice.isHidden, "An analysis matching the selected range must not appear stale")
        let context = PerformanceContext()
        context.range = 10800
        let stale = ApplicationAICard(context: context)
        stale.showResult(["summary": "正常"], period: period)
        check(descendants(stale).compactMap { $0 as? Label }.contains { $0.stringValue.contains("时间范围已更改") && !$0.isHidden },
              "A result from a different selected range must request a new analysis")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 560), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = BoxView(fill: Theme.page)
        window.contentView = root
        let content = VStack(spacing: 14)
        let historyView = ApplicationHistoryView(context, appKey: selected.appKey, appName: "Selected")
        content.add(historyView).add(PerformanceHistoryResultView([
            "summary": "CPU 以短时峰值为主，内存从 1 GB 增至 3 GB。", "recommendation": "继续观察空闲后的内存变化。",
            "resources": [["resource": "CPU", "assessment": "短时升高", "evidence": "平均 12.5%，峰值 20%"],
                          ["resource": "内存", "assessment": "有所增长", "evidence": "记录从 1 GB 增至 3 GB"]],
        ], period: single.period))
        root.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
        ])
        for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            for _ in 0..<3 { root.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            let button = descendants(historyView).compactMap { $0 as? NSButton }.first { $0.title == "分析此应用" }!
            let point = root.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), from: button)
            check(root.hitTest(point) === button, "Single-application analysis must remain clickable in a narrow window")
            check(descendants(historyView).filter { $0 is TimeRangeSelect }.count == 1,
                  "Application history and analysis must share one time selector")
            if let folder = ProcessInfo.processInfo.environment["MACPULSE_LAYOUT_SCREENSHOT_DIR"],
               let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) {
                root.cacheDisplay(in: root.bounds, to: bitmap)
                try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: folder + "/application-history-\(theme).png"))
            }
        }
        window.close()
    }

    static func checkCompactAISummaries() {
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let response: [String: Any] = ["ok": true, "model": "Fixture", "result": [
            "level": "fair", "headline": "当前主要是内存占用偏高", "summary": "应用仍有可用内存，最近的压力主要来自编辑器和浏览器。",
            "recommendation": "先关闭暂时不用的标签页，保存工作后再处理持续占用较高的应用。",
            "bottlenecks": [["resource": "内存", "severity": "medium", "score": "55"]],
            "hotspots": [["name": "Editor", "reading": "1 GB", "reason": "当前内存占用较高"]],
            "actions": [["title": "关闭闲置标签页", "detail": "先保存工作，再关闭暂时不用的标签页。", "priority": "medium"]],
        ]]
        for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 1080), styleMask: .borderless,
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            let root = BoxView(fill: Theme.page)
            window.contentView = root
            let context = PerformanceContext()
            let resource = PerformanceAICard(context: context)
            resource.render(PerformanceAIResult(response, sample: Sample(t: 100))!)
            let application = ApplicationAICard(context: context)
            application.showResult(response["result"] as! [String: Any])
            let folder = BrowseAdviceBox()
            folder.show(.done(AIAdvice(["what": "这里主要存放可重新下载的资源。", "how": "退出应用后清理缓存，下次打开时会重新下载。", "verdict": "safe"])), progress: "")
            let content = VStack(spacing: 12)
            content.add(resource).add(application).add(folder)
            root.addSubview(content)
            NSLayoutConstraint.activate([
                content.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
                content.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
                content.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            ])
            for _ in 0..<4 { root.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            let readings = descendants(resource).compactMap { $0 as? PerformanceAIReadingsView }.first!
            check(resource.bounds.height - readings.bounds.height < 260 && application.bounds.height < 180 && folder.bounds.height < 140,
                  "AI summaries must stay compact before opening detailed readings and actions")
            let labels = descendants(resource).compactMap { $0 as? Label }.map(\.stringValue)
            check(!labels.contains("最近 5 分钟读数") && !labels.contains("实时读数 · 最近 5 分钟"),
                  "Resource charts must omit the old five-minute disclosure and subtitle")
            check(descendants(resource).contains { $0 is TimeChartView && !$0.isHiddenOrHasHiddenAncestor },
                  "Resource charts must be visible when the analysis card is expanded")
            var sample = Sample(t: Date().timeIntervalSince1970 - 1)
            sample.memory = MemorySample(total: 16e9, used: 14e9, pressurePercent: 55)
            sample.systemPower = 22.3
            readings.update(sample, history: [], recent: [sample], range: 3600, force: true)
            let charts = descendants(readings).compactMap { $0 as? TimeChartView }
            for chart in charts {
                var ancestor: NSView? = chart
                while let view = ancestor, view !== readings {
                    check(view.toolTip == nil, "System help must never cover a chart's hover reading")
                    ancestor = view.superview
                }
            }
            let memory = charts.first { $0.series.first?.name == "内存压力" }!
            let power = charts.first { $0.series.first?.name == "整机功耗" }!
            check(memory.compactReading(memory.series[0].points[0])?.value == "55%",
                  "Memory hover must show pressure, not used memory")
            check(power.compactReading(power.series[0].points[0])?.value == "22.3 W",
                  "Power hover must retain tenths of a watt")
            check(power.compactReading(ChartPoint(t: sample.t, value: 22.3, peak: 22.31))?.value == "22.3 W",
                  "Rounded duplicate peaks must not repeat the reading")
            check(power.compactReading(ChartPoint(t: sample.t, value: 22.3, peak: 28.6), availableWidth: 78)?.value == "22.3 W",
                  "Narrow charts must prioritize the reading over a peak that would obscure the cursor")
            let older = power.compactReading(ChartPoint(t: sample.t - 86400, value: 22.3, peak: 28.6))
            check(older?.value == "22.3 W · 峰值 28.6 W" && older?.time.contains("/") == true,
                  "Earlier days and distinct peaks must stay identifiable")
            sample.memory?.pressurePercent = nil
            sample.memory?.pressure = 2
            sample.systemPower = nil
            readings.update(sample, history: [], recent: [sample], range: 3600, force: true)
            let fallback = descendants(readings).compactMap { ($0 as? Label)?.stringValue }
            check(fallback.contains("警告") && fallback.contains("暂时无法读取功率"),
                  "Tier-only memory and unavailable power must not imply numerical readings")
            let disclosure = descendants(resource).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "展开瓶颈、异常与处理建议" }!
            let height = resource.bounds.height
            disclosure.performClick(nil)
            for _ in 0..<4 { root.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            check(resource.bounds.height > height, "Resource details must remain available through their native disclosure")
            disclosure.performClick(nil)
            for _ in 0..<4 { root.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            for card: NSView in [resource, application, folder] {
                let collapse = descendants(card).compactMap { $0 as? AICollapseButton }.first!
                let fullHeight = card.bounds.height
                collapse.performClick(nil)
                for _ in 0..<4 { root.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
                check(card.bounds.height < fullHeight, "Each AI advice card must collapse to its heading")
                collapse.performClick(nil)
                for _ in 0..<4 { root.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
                check(abs(card.bounds.height - fullHeight) < 1, "Expanding AI advice must restore its full layout")
            }
            if let directory = ProcessInfo.processInfo.environment["MACPULSE_LAYOUT_SCREENSHOT_DIR"],
               let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) {
                root.cacheDisplay(in: root.bounds, to: bitmap)
                try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: directory + "/ai-summaries-\(theme).png"))
            }
            window.close()
        }
    }

    static func checkAIUsageLogs() {
        _ = NSApplication.shared
        let response: [String: Any] = ["ok": true, "stats": [["endpoint_name": "Fixture", "model": "fixture-model", "requests": 1]],
            "records": [["id": 7, "ts": 1800000000, "endpoint_id": "fixture", "endpoint_name": "Fixture",
                         "model": "fixture-model", "wire_api": "responses", "purpose": "growth", "success": 0,
                         "latency_ms": 180164, "error": "请求超时（180 秒）", "details": [
                            "request_url": "https://fixture.invalid/v1/responses", "timeout_seconds": 180,
                            "error_type": "timeout", "exception_type": "AIRequestError"]]]]
        let report = AIUsageReport(response: response)!
        let log = report.records[0].logText
        check(log.contains("180164 ms") && log.contains("请求超时（180 秒）") && log.contains("https://fixture.invalid/v1/responses"),
              "Call details must retain the complete failure and request diagnostics")
        let oldReport = AIUsageReport(response: ["ok": true, "records": [["success": 0, "error": "HTTP 500"]]])!
        check(oldReport.records[0].logText.contains("HTTP 500"), "Legacy call records must remain readable")
        check(Backend.aiFailureMessage(["ai", "growth-analyze"], result: ["ok": false, "error": "请求超时"])?.contains("请求超时") == true,
              "Analysis failures must produce a visible error message")
        check(Backend.aiFailureMessage(["ai", "explain-batch"], result: ["ok": true, "errors": ["fixture": "分析失败"]]) != nil,
              "Partial batch failures must also notify the user")
        check(Backend.aiFailureMessage(["ai", "explain"], result: ["ok": true, "fallback_errors": ["HTTP 500"]]) != nil,
              "Recovered provider failures must report that failover completed")
        check(Backend.aiFailureMessage(["ai", "test"], result: ["ok": false, "error": "已取消"]) == nil,
              "Cancellation must not appear as an AI failure")
        check(Backend.aiFailureMessage(["ai", "get-config"], result: ["ok": false]) == nil,
              "Settings reads must retain their own error presentation")
        let section = AIUsageSection(backend: { _, _, completion in completion(response) })
        section.load()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 1100, height: 400))
        host.addSubview(section.recordsTable)
        section.recordsTable.pin(to: host)
        host.layoutSubtreeIfNeeded()
        let table = descendants(section.recordsTable).compactMap { $0 as? NSTableView }.first!
        table.sizeToFit()
        check(table.tableColumns[1].width <= 180 && table.tableColumns[2].width >= 156,
              "Endpoint names must leave room for the operation and numeric columns")
        var opened: Int?
        section.recordsTable.onOpen = { opened = $0 }
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        _ = (table.target as? NSObject)?.perform(table.action, with: table)
        check(opened == 0, "Activating a call record must open its matching detail log")
    }

    static func checkPanelPresentation() {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let savedLayout = defaults.object(forKey: PanelLayout.defaultsKey)
        defaults.removeObject(forKey: PanelLayout.defaultsKey)
        defer {
            if let savedLayout { defaults.set(savedLayout, forKey: PanelLayout.defaultsKey) }
            else { defaults.removeObject(forKey: PanelLayout.defaultsKey) }
        }
        let fixtureHome = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"]!
        check(NSHomeDirectory() == fixtureHome, "Panel fixtures must use an isolated home")
        let trash = URL(fileURLWithPath: fixtureHome).appendingPathComponent(".Trash")
        try! FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try! Data(repeating: 0, count: 2_000_000).write(to: trash.appendingPathComponent("fixture.bin"))
        let controller = PanelViewController(expanded: ["battery", "disk", "net"])
        controller.loadView()
        controller.view.frame.size = NSSize(width: PanelViewController.width, height: 1600)
        controller.viewWillAppear()
        defer { controller.viewDidDisappear() }
        var sample = Sample(t: Date().timeIntervalSince1970)
        sample.cpu = CPUSample(total: 80)
        sample.memory = MemorySample(total: 16e9, used: 14e9, pressure: 2, pressurePercent: 80,
                                     swapUsed: 7e9, swapInRate: 6e6, swapOutRate: 5e6)
        sample.disk = DiskSample(free: 312e9, read: 5.01e6, write: 811e3)
        sample.network = NetworkSample(interface: "en0", rx: 98.8e3, tx: 916e3)
        sample.battery = BatterySample(present: true, percentage: 82)
        sample.systemPower = 25.3
        sample.thermalState = .fair
        AppCore.shared.samples.notify(sample)
        let deadline = Date().addingTimeInterval(30)
        while TrashUsage.bytes == nil && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        controller.view.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let views = descendants(controller.view)
        let labels = views.compactMap { $0 as? Label }
        check(labels.contains { $0.stringValue == "已用 \(formatBytes(14e9))" }, "Collapsed memory must show its used size")
        check(labels.contains { $0.stringValue.contains("重度 · 读写") }, "The swap module must show its pressure and read/write rate")
        let items = Dictionary(uniqueKeysWithValues: views.compactMap { $0 as? PanelItemView }.map { ($0.id, $0) })
        let power = descendants(items["power"]!).compactMap { $0 as? Label }.first { $0.stringValue == "25.3 W" }
        check(power != nil, "The power module must show whole-system power")
        check(power?.textColor == Theme.textColor(for: .caution), "Power must follow the shared system thermal severity color")
        check(labels.contains { $0.stringValue == "25.3 W" && $0.textColor == Theme.textColor(for: .caution) },
              "Expanded battery power must use the same severity color")
        for metric in [Metric.disk, .net] {
            let module = views.compactMap { $0 as? PanelModule }.first { $0.metric == metric }!
            let value = descendants(module).compactMap { $0 as? Label }.first { $0.stringValue.contains("\n") }!
            check(value.alignment == .left, "Disk and network summary lines must align left")
        }
        let clear = views.compactMap { $0 as? NSButton }.first { $0.title == "清空" }
        check(clear != nil, "The Trash action must use the concise clear label")
        let size = labels.first { $0.stringValue == formatBytes(TrashUsage.bytes!) }!
        check(size.alignment == .right, "Trash size must align to the right")
        let caption = labels.first { $0.stringValue == "废纸篓" }!
        check(size.convert(size.bounds, to: controller.view).minX > caption.convert(caption.bounds, to: controller.view).maxX,
              "Trash size must appear after the title, in the right column")
        var clearRequests = 0
        controller.onEmptyTrash = { clearRequests += 1 }
        clear?.performClick(nil)
        check(clearRequests == 1, "The renamed Trash button must still request its normal action")
        let visible = Set(items.keys)
        let layout = PanelLayout()
        check(layout.rows(visible: visible, expanded: []).suffix(4).map { $0 } == [["disk"], ["net"], ["self"], ["trash"]],
              "Disk and network must appear directly before MacPulse usage by default")
        check(items["mem"]?.superview === items["swap"]?.superview,
              "Memory pressure and swap must share a row")
        check(items["battery"]?.module.isExpanded == true && items["battery"]?.superview !== items["power"]?.superview,
              "Expanded modules must use the full row")
        let halfWidth = items["mem"]!.frame.width
        items["swap"]!.module.setExpanded(true)
        controller.view.layoutSubtreeIfNeeded()
        items["swap"]!.module.setExpanded(false)
        controller.view.layoutSubtreeIfNeeded()
        check(abs(items["mem"]!.frame.width - items["swap"]!.frame.width) < 1 && abs(items["mem"]!.frame.width - halfWidth) < 1,
              "Collapsing a half-width module must restore equal widths in its row")
        for id in ["cpu", "disk", "net", "trash"] {
            for label in descendants(items[id]!.module).compactMap({ $0 as? Label })
            where !label.isHiddenOrHasHiddenAncestor && !label.stringValue.isEmpty && label.maximumNumberOfLines == 1 && !label.stringValue.contains("\n") {
                check(label.cell!.cellSize.width <= label.bounds.width + 1, "Full-width module text must not be truncated: \(label.stringValue)")
            }
        }
        let edit = descendants(controller.view).compactMap { $0 as? NSButton }.first { $0.title == "编辑" }!
        edit.performClick(nil)
        controller.view.layoutSubtreeIfNeeded()
        check(controller.expandedModules.isEmpty, "Entering layout editing must collapse detail views and release their sampling demand")
        check(items["battery"]?.superview === items["power"]?.superview,
              "Collapsed battery and whole-system power must share a row")
        for item in items.values {
            let point = item.convert(NSPoint(x: item.bounds.midX, y: item.bounds.midY), to: item.superview)
            check(item.hitTest(point) === item, "Editing must receive clicks and drags across the module surface")
        }
        items["mem"]!.onSelect?()
        let right = descendants(controller.view).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "右移模块" }!
        right.performClick(nil)
        let moved = PanelLayout(saved: defaults.dictionary(forKey: PanelLayout.defaultsKey))
        check(moved.order.firstIndex(of: "swap")! < moved.order.firstIndex(of: "mem")!,
              "Moving a module right must persist its new order")
        let full = descendants(controller.view).compactMap { $0 as? NSButton }.first { $0.title == "整行" }!
        full.performClick(nil)
        let resized = PanelLayout(saved: defaults.dictionary(forKey: PanelLayout.defaultsKey))
        check(!resized.halfWidth.contains("mem"), "Changing module width must persist independently of order")
        items["power"]!.onDrop?("battery")
        let dropped = PanelLayout(saved: defaults.dictionary(forKey: PanelLayout.defaultsKey))
        check(dropped.order.firstIndex(of: "power")! < dropped.order.firstIndex(of: "battery")!,
              "Dropping a module must exchange and persist its position")
        edit.performClick(nil)
        items["mem"]!.module.setExpanded(true)
        check(controller.expandedModules.contains("mem"), "Module details must still update sampling demand after editing")
        let reopened = PanelViewController(expanded: [])
        reopened.loadView()
        let reopenedItems = descendants(reopened.view).compactMap { $0 as? PanelItemView }
        check(reopenedItems.first { $0.id == "mem" }!.superview !== reopenedItems.first { $0.id == "swap" }!.superview,
              "Reopening the panel must restore a saved full-width module")
        let sanitized = PanelLayout(saved: ["order": ["net", "net", "obsolete"], "halfWidth": ["mem", "obsolete"]])
        check(sanitized.order.first == "net" && sanitized.order.count == PanelLayout.defaultOrder.count && sanitized.halfWidth == ["mem"],
              "Saved layouts must discard unknown and duplicate modules and include new modules")
        check(layout.rows(visible: ["cpu", "swap", "power", "self"], expanded: []).flatMap { $0 } == ["cpu", "swap", "power", "self"],
              "Disabled modules must not occupy grid positions")
        let bar = StatusBarView(frame: NSRect(x: 0, y: 0, width: 300, height: 22))
        bar.apply(StatusModel(sample: sample, cards: ["cpu", "mem", "net"], alertFree: 0), dark: false)
        let text = bar.layer!.sublayers!.compactMap { $0 as? CATextLayer }
        check(text[1].foregroundColor == text[3].foregroundColor, "CPU and memory in the same severity must use the same color")
        check(text.suffix(2).allSatisfy { $0.alignmentMode == .left }, "Menu bar network rates must align left")
    }

    static func checkProcessExplanations(_ first: ProcessRow, _ helper: ProcessRow, snapshot: ProcessSnapshot) {
        var sample = Sample(t: 100)
        sample.processes = snapshot
        func response(_ text: String) -> [String: Any] {
            ["ok": true, "result": ["process_descriptions": [
                ["id": first.key, "description": text],
                ["id": "unknown", "description": "错误进程"],
            ]]]
        }
        let explanations = ProcessAIExplanations()
        explanations.apply(response("用于编辑文档，当前占用正常。"), sample: sample)
        check(explanations.tip(for: first)?.contains("用于编辑文档") == true, "Descriptions must resolve by sampled process identity")
        check(explanations.tip(for: helper) == nil, "Helpers must not inherit another process's description")
        var reused = first
        reused.start = "200:1"
        check(explanations.tip(for: reused) == nil, "Reused PIDs must not inherit old descriptions")
        var older = sample
        older.t = 90
        explanations.apply(response("旧结果"), sample: older)
        check(explanations.tip(for: first)?.contains("用于编辑文档") == true, "Late responses from older samples must not replace newer descriptions")
        explanations.apply(["ok": false], sample: sample)
        check(explanations.tip(for: first)?.contains("用于编辑文档") == true, "Failed analysis must preserve the last successful description")
        var newer = sample
        newer.t = 110
        explanations.apply(response("当前 CPU 占用较高。"), sample: newer)
        check(explanations.tip(for: first)?.contains("当前 CPU 占用较高") == true, "Repeated analysis must replace the previous description")

        let table = ProcessTableView(columns: [])
        var system = first
        system.system = true
        table.setRows([system])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 150),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView!.addSubview(table)
        table.pin(to: window.contentView!)
        window.contentView!.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let nativeTable = descendants(table).compactMap { $0 as? NSTableView }.first!
        let cell = nativeTable.view(atColumn: 0, row: 0, makeIfNecessary: true)!
        ProcessAIExplanations.shared.apply(response("负责窗口绘制。"), sample: sample)
        check(cell.toolTip?.contains("负责窗口绘制") == true, "Visible tooltips must update immediately after analysis")
        check(table.toolTip(for: system).contains("无法在此结束"), "AI text must preserve locally determined process restrictions")
        table.setRows([system])
        check(table.toolTip(for: system).contains("负责窗口绘制"), "Regular process refreshes must retain AI descriptions")
        check(!table.toolTip(for: reused).contains("负责窗口绘制"), "Replacement processes must use their own tooltip")
    }

    static func checkProcessPromptSettings() {
        var perf: [String: Any] = ["system": "系统要求", "user": "分析 {context}", "process": "默认进程说明", "send": ["trend": true]]
        var saved: [String: Any]?
        let section = AIPerfPromptSection { arguments, payload, completion in
            check(arguments == ["ai", "save-perf-prompt"], "Prompt storage must use the existing settings endpoint")
            saved = payload
            for key in ["system", "user", "process"] {
                if let text = payload?[key] as? String { perf[key] = text.isEmpty ? "默认进程说明" : text }
            }
            perf["custom_process"] = (payload?["process"] as? String)?.isEmpty == false
            completion(["ok": true, "perf": perf])
        }
        section.apply(AIPerfPromptState(response: ["ok": true, "perf": perf])!, force: true)
        section.processText.text = "解释进程用途，最多两句。"
        section.processText.onChange?(section.processText.text)
        check(section.isDirty, "Changing only the process prompt must enable storage")
        section.apply(AIPerfPromptState(response: ["ok": true, "perf": perf])!, force: false)
        check(section.processText.text == "解释进程用途，最多两句。", "Settings reloads must retain unsaved process prompt edits")
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let save = descendants(section).compactMap { $0 as? NSButton }.first { $0.title == "存储" }!
        save.performClick(nil)
        check(saved?["process"] as? String == "解释进程用途，最多两句。" && !section.isDirty,
              "The normal save button must persist the process prompt and accept the saved state")
        let reopened = AIPerfPromptSection { _, _, _ in }
        reopened.apply(AIPerfPromptState(response: ["ok": true, "perf": perf])!, force: true)
        check(reopened.processText.text == "解释进程用途，最多两句。", "Reopening settings must display the stored process prompt")
        let reset = descendants(section).compactMap { $0 as? NSButton }.first { $0.title == "恢复默认" }!
        reset.performClick(nil)
        reset.performClick(nil)
        check(saved?["process"] as? String == "" && section.processText.text == "默认进程说明",
              "Restoring defaults must also reset the process prompt")
    }

    static func checkMenuBarEditing() {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "mp-bar-settings-open")
        defaults.set(true, forKey: "mp-bar-settings-open")
        defer {
            if let previous { defaults.set(previous, forKey: "mp-bar-settings-open") }
            else { defaults.removeObject(forKey: "mp-bar-settings-open") }
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 320),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let editor = MenuBarSettingsView()
        window.contentView!.addSubview(editor)
        editor.pin(to: window.contentView!)
        window.contentView!.layoutSubtreeIfNeeded()
        window.contentView!.layoutSubtreeIfNeeded()
        let views = descendants(editor)
        let chips = views.filter { $0 is NSDraggingSource }
        check(chips.count == menuBarItems.count, "Every menu bar metric, including power, must have a draggable chip")
        for chip in chips {
            let name = descendants(chip).compactMap { $0 as? Label }.first!
            check(name.frame.width >= name.intrinsicContentSize.width - 0.5, "Metric names must remain visible inside draggable glass chips")
            for x in [CGFloat(6), chip.bounds.midX, chip.bounds.maxX - 6] {
                let point = chip.convert(NSPoint(x: x, y: chip.bounds.midY), to: chip.superview)
                check(chip.hitTest(point) === chip, "The chip must receive drags across its full surface, including glass and labels")
            }
            check(!descendants(chip).contains { $0 is NSButton }, "Menu bar chips must use direct dragging without move buttons")
        }
        check(!views.compactMap { $0 as? NSTextField }.contains { $0.isEditable }, "The performance menu bar editor must not contain a seconds field")
        let settings = SystemSettingsTab()
        settings.buildIfNeeded()
        check(descendants(settings.stack).compactMap { $0 as? NSTextField }.contains {
            $0.isEditable && $0.accessibilityLabel() == SystemSettingsText.cycleInterval
        }, "The rotation interval must be editable in system settings")
        let moved = PerfPreferences.arranged(["cpu", "mem", "power"], zones: ["cpu": .main, "mem": .main, "power": .hidden],
                                             moving: "power", to: .main, before: "mem")
        check(moved == ["cpu", "power", "mem"], "Moving power between zones must preserve the insertion order")
        window.close()
    }

    static func checkCompactMenuBar() {
        let cards = ["mem", "cpu", "power", "sensors"]
        let bar = StatusBarView(frame: NSRect(x: 0, y: 0, width: 120, height: StatusBarView.height))
        let reserved = StatusBarView.requiredWidth(StatusModel(sample: nil, cards: cards, alertFree: 0))
        var sample = Sample(t: 100)
        sample.memory = MemorySample(pressurePercent: 69)
        sample.systemPower = 34
        sample.sensors = SensorSample(cpu: 87)
        func checkFit(_ layers: [CATextLayer]) {
            for layer in layers {
                let value = layer.string as! NSString
                let font = layer.font as! NSFont
                check(value.size(withAttributes: [.font: font]).width <= layer.bounds.width,
                      "Menu bar text must fit its column: \(value)")
            }
        }
        var frames: [CGRect] = []
        for (cpu, expected) in [(9.0, "9%"), (99, "99%"), (99.5, "100%"), (100, "100%"), (99, "99%")] {
            sample.cpu = CPUSample(total: cpu)
            bar.apply(StatusModel(sample: sample, cards: cards, alertFree: 0), dark: true)
            let layers = bar.layer!.sublayers!.compactMap { $0 as? CATextLayer }
            check(layers.count == 8 && layers[3].string as? String == expected && layers[3].fontSize == 12,
                  "Full CPU readings must keep the percent sign and digit height")
            check(layers.allSatisfy { $0.alignmentMode == .center }, "Center each heading and reading in its column")
            checkFit(layers)
            if frames.isEmpty { frames = layers.map(\.frame) }
            check(layers.map(\.frame) == frames && bar.contentWidth == reserved,
                  "Reading changes must leave all menu bar columns in place")
        }
        sample.disk = DiskSample(read: 444.4e9, write: 0)
        sample.network = NetworkSample(rx: 999.9e6, tx: 44.4e9)
        let rates = StatusModel(sample: sample, cards: ["disk", "net"], alertFree: 0)
        bar.apply(rates, dark: false)
        checkFit(bar.layer!.sublayers!.compactMap { $0 as? CATextLayer })
        check(bar.contentWidth == StatusBarView.requiredWidth(rates) && max(reserved, bar.contentWidth) <= 96,
              "Keep both rotating groups compact, including the disk and network rates")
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
            check(severity(sample, "sensors") == .normal, "A 60°C reading must use the numeric temperature tier")
        }
        for (temperature, expected): (Double, StatusModel.Severity) in [
            (69.9, .normal), (70, .caution), (79.9, .caution), (80, .warning), (89.9, .warning), (90, .critical)
        ] {
            sample.sensors = SensorSample(cpu: temperature)
            check(severity(sample, "sensors") == expected, "Temperature color must change at 70°C, 80°C and 90°C")
            check(Theme.temperature(temperature) == (expected == .normal ? Theme.good : Theme.textColor(for: expected)),
                  "Panel temperature colors must match the menu bar tiers")
        }
        for (percent, expected): (Double, StatusModel.Severity) in [
            (39.9, .normal), (40, .normal), (64.9, .normal), (65, .caution),
            (79.9, .caution), (80, .warning), (89.9, .warning), (90, .critical)
        ] {
            sample.memory = MemorySample(pressure: 4, pressurePercent: percent)
            check(severity(sample, "mem") == expected, "Memory colors must follow percentages even when kernel pressure differs")
        }
        check(MemoryPressureTier.of(level: 2, percent: nil) == .warning, "Legacy memory samples must retain their kernel tier")
        check(MemoryPressureTier.of(level: 4, percent: .nan) == .critical, "Invalid percentages must fall back to the kernel tier")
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
