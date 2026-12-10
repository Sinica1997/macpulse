import AppKit

enum SelfPerformanceTests {
    static func check(_ value: Bool, _ message: String) {
        if !value { fatalError(message) }
    }

    static func run() {
        _ = NSApplication.shared
        let now = Date().timeIntervalSince1970
        var usage = SelfUsage(cpu: 20, memory: 400e6,
                              parts: [(SelfUsage.mainTask, 5, 100e6), (SelfUsage.pythonTask, 15, 300e6)])
        usage.sampledAt = now - 1
        usage.processes = [ProcessRow(pid: 123, start: "fixture", name: SelfUsage.pythonTask,
                                     appPath: "/private/Fixture.app", cpu: 15, memory: 300e6, diskWrite: 2e6)]
        var sample = Sample(t: now)
        sample.selfUsage = usage
        let job: [String: Any] = ["task": "app report-data", "pid": 123, "started_at": now - 3, "ended_at": now]
        let oldJob: [String: Any] = ["task": "ai explain", "pid": 123, "started_at": now - 10, "ended_at": now - 5]
        let snapshot = SelfPerformanceSnapshot.build(sample, recent: [sample, sample], config: [:],
                                                     diagnostics: ["backend_tasks": [job, oldJob]], at: now)!
        check((snapshot["last_5_minutes"] as! [[String: Any]]).count == 1, "Carried self readings must not inflate the sample count")
        let current = snapshot["current"] as! [String: Any]
        let parts = current["parts"] as! [[String: Any]]
        check(parts[0]["cpu_share_percent"] as? Double == 25 && parts[1]["memory_share_percent"] as? Double == 75,
              "Task shares must use MacPulse totals")
        let jobs = snapshot["backend_resources"] as! [[String: Any]]
        check(jobs[0]["samples"] as? Int == 1 && jobs[0]["memory_peak_mb"] as? Double == 300,
              "Backend measurements must match PID and lifecycle")
        check(jobs[1]["samples"] as? Int == 0 && jobs[1]["cpu_peak_percent"] is NSNull,
              "Reused PIDs outside a job's lifecycle must remain unknown")
        let encoded = try! JSONSerialization.data(withJSONObject: snapshot)
        check(!String(decoding: encoded, as: UTF8.self).contains("/private/Fixture.app"), "Self analysis must omit application paths")
        usage.cpu = nil
        sample.selfUsage = usage
        let unknown = SelfPerformanceSnapshot.build(sample, recent: [], config: [:], diagnostics: [:], at: now)!
        let unknownParts = (unknown["current"] as! [String: Any])["parts"] as! [[String: Any]]
        check(unknownParts[0]["cpu_percent"] is NSNull && unknownParts[0]["cpu_share_percent"] is NSNull,
              "A missing CPU baseline must not be reported as zero")
        usage.sampledAt = now - 61
        sample.selfUsage = usage
        check(SelfPerformanceSnapshot.build(sample, recent: [], config: [:], diagnostics: [:], at: now) == nil,
              "Stale self readings must not be presented as current")

        let log = SelfDiagnostics()
        log.measure("fixture task") { _ = (0..<1000).reduce(0, +) }
        let id = log.beginBackend(["ai", "explain", "/private/path", "--refresh"], pid: 123)
        let running = log.snapshot(at: Date().timeIntervalSince1970)
        check((running["backend_tasks"] as! [[String: Any]])[0]["running"] as? Bool == true,
              "An in-flight backend job must be visible")
        log.endBackend(id, status: 1)
        let finished = log.snapshot(at: Date().timeIntervalSince1970)
        let finishedJob = (finished["backend_tasks"] as! [[String: Any]])[0]
        check(finishedJob["running"] as? Bool == false && finishedJob["status"] as? Int32 == 1,
              "Backend failures must finish their lifecycle record")
        let logJSON = try! JSONSerialization.data(withJSONObject: finished)
        check(!String(decoding: logJSON, as: UTF8.self).contains("/private/path"), "Backend diagnostics must omit command arguments")

        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let context = PerformanceContext()
            usage.sampledAt = Date().timeIntervalSince1970
            sample.selfUsage = usage
            context.latest = sample
            let view = SelfPerformanceAnalysis(context: context)
            view.appearance = NSAppearance(named: appearance)
            var request: [String] = []
            view.backend = { args, payload, done in
                request = args
                check((payload?["snapshot"] as? [String: Any])?["scope"] as? String == "macpulse",
                      "The normal button must send a MacPulse snapshot")
                done(["ok": true, "result": ["summary": "资源主要用于扫描目录，当前内存占用以后台扫描任务为主。",
                    "recommendation": "等待本次扫描完成后观察占用是否回落。", "tasks": [["task": "定时任务", "activity": "扫描目录",
                    "resources": "内存 300 MB", "evidence": "近期扫描记录"]], "limitations": "短命进程可能未被采到。"]])
            }
            view.start()
            check(request == ["ai", "self-perf-analyze"], "Self analysis must use its dedicated backend entry point")
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 800), styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView!.addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: window.contentView!.topAnchor),
                view.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor),
            ])
            window.contentView!.layoutSubtreeIfNeeded()
            check(view.fittingSize.height > 80 && view.fittingSize.height < 400, "Self analysis must remain compact at narrow widths")
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            let disclosure = descendants(view).compactMap { $0 as? AIResultDisclosure }.first!
            let toggle = descendants(disclosure).compactMap { $0 as? NSButton }.first!
            let collapsedHeight = view.fittingSize.height
            toggle.performClick(nil)
            window.contentView!.layoutSubtreeIfNeeded()
            check(view.fittingSize.height > collapsedHeight, "Task evidence must expand through the result disclosure")
            if let directory = processEnvironment["MACPULSE_SELF_QA_DIR"],
               let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let data = bitmap.representation(using: .png, properties: [:])!
                try! data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("self-analysis-\(appearance.rawValue).png"))
            }
        }
    }
}
