import AppKit

enum AIToolsManagementTests {
    static func run() throws {
        _ = NSApplication.shared
        let physical = realpath(FileManager.default.temporaryDirectory.path, nil)!
        let root = URL(fileURLWithPath: String(cString: physical)).appendingPathComponent("macpulse-ai-management-" + UUID().uuidString)
        free(physical)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home").path
        let base = home + "/Library/Application Support/NewAI"
        for path in [base + "/Cache/payload", base + "/models/weights.gguf", base + "/History/index.jsonl"] {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 8192).write(to: URL(fileURLWithPath: path))
        }
        for index in 1...12 {
            try Data(repeating: 2, count: 1024).write(to: URL(fileURLWithPath: base + "/metadata-\(index).json"))
        }
        let json: [String: Any] = ["id": "new-ai", "name": "NewAI", "roots": [base], "note": "模型识别的本地推理工具"]
        let tool = AIManagedTool(json: json, home: home)!
        precondition(AIManagedTool(json: ["id": "bad", "name": "bad", "roots": ["/System", home + "/.ssh/cache"]], home: home) == nil)
        var environment = AIToolCaches.Environment()
        environment.home = home
        environment.processes = []
        environment.globalPrefixes = []
        environment.managedTools = [tool]
        let directCache = AIToolCaches.targets(AIToolCaches.Root(path: base + "/Cache", layout: .managed), environment: environment)
        precondition(directCache.count == 1 && directCache[0].path == base + "/Cache" && directCache[0].category == .cache,
                     "An exact cache root selected during model inspection must remain a cleanable cache")
        let directModels = AIToolCaches.targets(AIToolCaches.Root(path: base + "/models", layout: .managed), environment: environment)
        precondition(directModels.count == 1 && directModels[0].category == .models)
        let reports = AIToolCaches.detect(environment)
        let report = reports.first { $0.id == tool.id }!
        let cache = report.groups.flatMap(\.items).first { $0.path == base + "/Cache" }!
        let model = report.groups.flatMap(\.items).first { $0.path == base + "/models" }!
        precondition(cache.cleanable, "A discovered ordinary cache must keep the native cleanup entry point")
        precondition(report.groups.first { $0.items.contains { $0.path == model.path } }!.category == .models)
        var assessments = [cache.path: AIStorageAssessment(json: ["category": "cache", "label": "推理缓存", "verdict": "clean", "reason": "可重建", "impact": "首次使用会重新编译", "action": "退出后清理"], item: cache),
                           model.path: AIStorageAssessment(json: ["category": "models", "label": "模型权重", "verdict": "keep", "reason": "已下载的模型"], item: model)]
        let history = report.groups.flatMap(\.items).first { $0.path == base + "/History" }!
        assessments[history.path] = AIStorageAssessment(json: ["category": "cache", "label": "错误的模型建议", "verdict": "clean", "reason": "模拟错误"], item: history)
        let entries = AIToolsModel.entries([report], assessments: assessments)
        precondition(entries.first { $0.item.path == cache.path }!.selectable)
        precondition(!entries.first { $0.item.path == history.path }!.selectable, "An AI label must never make native history cleanable")
        var cancelled = environment
        cancelled.scanControl = AIStorageScanControl()
        cancelled.scanControl?.cancel()
        precondition(AIToolCaches.detect(cancelled).isEmpty, "Cancelled directory scans must stop before measurement")
        precondition(AIToolsModel.groups(entries).contains { $0.title == "推理缓存" }, "Model-specific data categories must appear in the page")
        let changed = AIStorageItem(path: cache.path, bytes: cache.bytes + 1, complete: true, note: cache.note, identity: cache.identity, blockedReason: nil)
        var changedGroup = report.groups.first { $0.items.contains { $0.path == cache.path } }!
        changedGroup.items = [changed]
        let changedReport = AIToolReport(id: report.id, name: report.name, note: report.note, appPath: nil, running: false, groups: [changedGroup])
        precondition(AIToolsModel.entries([changedReport], assessments: assessments)[0].assessment == nil, "Changed measurements must invalidate stored advice")
        let store = AIToolsStore(url: root.appendingPathComponent("analysis.json"))
        assessments[history.path] = AIStorageAssessment(json: ["category": "history", "label": "对话索引", "verdict": "keep", "reason": "保存本地会话与历史索引", "impact": "删除会丢失本地对话记录", "action": "通过原应用管理历史记录"], item: history)
        var saved = AIToolsSavedState()
        saved.tools = [tool]
        saved.assessments = assessments
        saved.model = "fixture"
        try store.save(saved)
        precondition(store.load(home: home).tools == [tool], "Discovered tools must survive a restart")
        precondition(store.load(home: home).assessments.count == assessments.count)
        let payload = AIToolsModel.payload(entries)
        precondition(payload.items.count == entries.count)
        precondition(payload.json["items"] is [[String: Any]])

        let sharedGroups = report.groups
        let openAIReports = [
            AIToolReport(id: "chatgpt", name: "ChatGPT · 桌面版", note: "", appPath: nil, running: false, groups: sharedGroups),
            AIToolReport(id: "codex-desktop", name: "Codex · 桌面版", note: "", appPath: nil, running: false, groups: sharedGroups),
            AIToolReport(id: "codex", name: "Codex · CLI", note: "", appPath: nil, running: false, groups: sharedGroups),
            AIToolReport(id: "vscode/openai.chatgpt", name: "VS Code · Codex", note: "", appPath: nil, running: false, groups: sharedGroups),
        ]
        let collections = AIToolsModel.collections(openAIReports)
        precondition(collections.count == 2 && collections.first?.title == "ChatGPT", "ChatGPT desktop and CLI must share one size-sorted tool row")
        precondition(collections.first?.reportIDs == Set(["chatgpt", "codex-desktop", "codex"]))
        precondition(collections.last?.title == "VS Code · AI 插件", "Editor AI extensions must have a dedicated tool row")

        let originalDetector = AIToolsManagementView.detectTools
        defer { AIToolsManagementView.detectTools = originalDetector }
        AIToolsManagementView.detectTools = { _ in [report] }
        let page = AIToolsPage()
        let view = AIToolsManagementView(page: page, store: store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 850), styleMask: .borderless, backing: .buffered, defer: false)
        let host = BoxView(fill: Theme.page)
        window.contentView = host
        host.addSubview(view)
        NSLayoutConstraint.activate([view.topAnchor.constraint(equalTo: host.topAnchor, constant: 20),
                                     view.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 20),
                                     view.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -20)])
        view.refresh()
        func descendants<T: NSView>(_ type: T.Type, of root: NSView) -> [T] {
            root.subviews.flatMap { child in (child as? T).map { [$0] } ?? [] } + root.subviews.flatMap { descendants(type, of: $0) }
        }
        let deadline = Date().addingTimeInterval(30)
        while descendants(CleanupDisclosureHeader.self, of: view).isEmpty && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        let header = descendants(CleanupDisclosureHeader.self, of: view).first!
        func snapshot(_ name: String) throws {
            guard let directory = ProcessInfo.processInfo.environment["MACPULSE_UI_PREVIEW_DIR"] else { return }
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            host.layoutSubtreeIfNeeded()
            let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: directory + "/" + name + ".png"))
        }
        precondition(!header.isExpanded, "Tools must be collapsed when the page first appears")
        precondition(!descendants(Label.self, of: view).contains { $0.stringValue == displayPath(cache.path) })
        try snapshot("collapsed")
        _ = header.accessibilityPerformPress()
        host.layoutSubtreeIfNeeded()
        let tables = descendants(FileTableView.self, of: view)
        precondition(tables.count == 1, "A tool must expand directly into its file table")
        precondition(tables[0].onOpen == nil && tables[0].onDoubleOpen != nil,
                     "AI tool folders must open Finder on double click without single-click navigation")
        precondition(tables[0].currentRows.contains { $0.path == cache.path })
        let orderedBytes = tables[0].currentRows.map(\.bytes)
        precondition(orderedBytes == orderedBytes.sorted(by: >), "Tool paths must default to descending size")
        precondition(tables[0].maximumHeight == 24 + FileTableView.rowHeight * 10 + 2, "Large tools must scroll after ten rows")
        precondition(tables[0].currentRows.count > 10, "The scrolling fixture must contain more than ten paths")
        precondition(descendants(ActionButton.self, of: view).contains { $0.toolTip == "AI 建议" }, "Every file row must expose AI advice")
        precondition(descendants(ActionButton.self, of: view).contains { $0.toolTip == "在 Finder 中显示" }, "Every file row must expose Finder reveal")
        try snapshot("expanded-light")
        window.setContentSize(NSSize(width: 620, height: 1100))
        window.appearance = NSAppearance(named: .darkAqua)
        host.layoutSubtreeIfNeeded()
        try snapshot("narrow-dark")
        precondition(!descendants(ActionButton.self, of: view).first { $0.title == "移到废纸篓…" }!.isEnabled,
                     "Opening details must not select files for deletion")
        let originalRequest = AIToolsManagementView.request
        let configured = AIAdvisor.shared.configured
        let originalActiveRequests = AIAdvisor.shared.activeRequests
        defer {
            AIToolsManagementView.request = originalRequest
            AIAdvisor.shared.setConfigured(configured)
        }
        AIAdvisor.shared.setConfigured(true)
        let activeTable = descendants(FileTableView.self, of: view).first!
        var pending: [String: (String, ([String: Any]) -> Void)] = [:]
        var submitted = 0
        AIToolsManagementView.request = { action, payload, _, _, finished in
            precondition(action == "tools-analyze")
            let item = (payload["items"] as! [[String: Any]])[0]
            pending[item["path"] as! String] = (item["id"] as! String, finished)
            submitted += 1
        }
        func aiButton(_ path: String) -> ActionButton {
            descendants(ActionButton.self, of: view).first { $0.accessibilityLabel() == "AI 建议 " + displayPath(path) }!
        }
        let firstPath = base + "/metadata-1.json", secondPath = base + "/metadata-10.json"
        aiButton(firstPath).performClick(nil)
        precondition(!aiButton(firstPath).isEnabled && aiButton(secondPath).isEnabled,
                     "Starting one folder analysis must leave other folders available")
        aiButton(secondPath).performClick(nil)
        precondition(submitted == 2 && pending.count == 2, "Both folders must submit independent requests")
        precondition(descendants(FileTableView.self, of: view).first === activeTable,
                     "Single-item progress must preserve the table and its scrolling state")
        page.pageDidHide()
        let second = pending.removeValue(forKey: secondPath)!
        second.1(["ok": false, "error": "fixture failure"])
        let first = pending.removeValue(forKey: firstPath)!
        first.1(["ok": true, "model": "fixture", "assessments": [["id": first.0, "category": "other", "verdict": "keep", "reason": "保留此项"]]])
        precondition(store.load(home: home).assessments[firstPath]?.reason == "保留此项",
                     "A successful hidden-page request must survive another folder's failure")
        precondition(aiButton(secondPath).isEnabled, "Only the failed folder must become available for retry")
        aiButton(secondPath).performClick(nil)
        precondition(submitted == 3 && pending.count == 1)
        let retry = pending.removeValue(forKey: secondPath)!
        retry.1(["ok": true, "model": "fixture", "assessments": [["id": retry.0, "category": "other", "verdict": "keep", "reason": "重试完成"]]])
        precondition(store.load(home: home).assessments[firstPath]?.reason == "保留此项"
                     && store.load(home: home).assessments[secondPath]?.reason == "重试完成",
                     "Out-of-order completions and retries must retain both folders' results")
        precondition(AIAdvisor.shared.activeRequests == originalActiveRequests,
                     "Each independent request must release its activity count once")
        var pageItems: [[String: Any]] = []
        var pageProgress: (([String: Any]) -> Void)?
        var pageCompletion: (([String: Any]) -> Void)?
        AIToolsManagementView.request = { action, payload, progress, _, finished in
            if action == "tools-discover" {
                finished(["ok": true, "tools": [], "warnings": []])
            } else {
                precondition(action == "tools-analyze")
                pageItems = payload["items"] as! [[String: Any]]
                pageProgress = progress
                pageCompletion = finished
            }
        }
        descendants(ActionButton.self, of: view).first { $0.title == "AI 识别与分析" }!.performClick(nil)
        let analysisDeadline = Date().addingTimeInterval(30)
        while pageCompletion == nil && Date() < analysisDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(pageCompletion != nil && pageItems.count == entries.count,
                     "Whole-page analysis must retain every detected item through discovery and classification")
        pageProgress?(["event": "progress", "stage": "generating", "received_characters": 120])
        precondition(descendants(NSTextField.self, of: view).contains { $0.stringValue == "AI 正在生成分析结果 · 已接收 120 字" },
                     "Stream progress must show that analysis is still generating")
        let answers = pageItems.map { ["id": $0["id"] as! String, "category": "other", "verdict": "keep", "reason": "整页分析完成"] }
        pageCompletion?(["ok": true, "model": "fixture", "assessments": answers, "total": answers.count, "analyzed": answers.count])
        precondition(store.load(home: home).assessments.count == pageItems.count,
                     "The completed stream must save results for every analyzed directory")
        precondition(descendants(ActionButton.self, of: view).contains { $0.title == "AI 识别与分析" && $0.isEnabled })
        precondition(AIAdvisor.shared.activeRequests == originalActiveRequests)
        precondition(PageFactory.make("ai-tools") is AIToolsPage)
        print("AI tools discovery, advice, storage and layout tests passed")
    }
}
