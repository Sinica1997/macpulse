import AppKit

enum CleanupRegressionTests {
    static func run() {
        func check(_ condition: Bool, _ message: String) {
            if !condition { fatalError(message) }
        }
        let owner: [String: Any] = ["name": "聊天", "path": "/Applications/Chat.app", "bundle_id": "com.example.chat"]
        let hints: [[Any]] = [
            ["/fixture/chat/cache", 20_000, "网页缓存", "退出后清理", "应用", owner, false],
            ["/fixture/chat/cache/files", 12_000, "资源缓存", "", "开发工具", owner, false],
            ["/fixture/chat/log", 10_000, "运行日志", "", "其他", owner, false],
            ["/private/var/log/system.log", 15_000, "系统日志", "", "系统缓存与日志", [:], true],
            ["/fixture/legacy", 11_000, "旧规则", "", "其他"],
        ]
        let data = ReportData(json: ["nodes": [], "latest": [:], "hints": hints])!
        check(data.hints.count == 5 && data.hints.last?.appName == "", "Legacy hint rows must still load")
        check(data.hints[3].isFile, "Detected log files must keep file actions and icons")
        let groups = CleanupModel.groups(data.hints)
        let application = groups.first { $0.key == "app:com.example.chat" }!
        check(application.title == "聊天" && application.appPath == "/Applications/Chat.app", "App groups need confirmed names and icon paths")
        check(application.hints.count == 3, "Existing app rules from different categories must share one application group")
        check(CleanupModel.remaining(application.hints).bytes == 30_000 * 1024, "Parent and child caches must not inflate the app total")
        let remaining = CleanupModel.remaining(application.hints, deleted: [data.hints[1]])
        check(remaining.bytes == 18_000 * 1024, "Deleting a child must reduce the containing cache total")
        check(groups.count == 3, "Unknown ownership and system logs must keep their own groups")
        let categories = CleanupModel.categories(data.hints)
        check(categories.count == 3 && categories.first?.title == "应用", "Application entries must sit inside their category")
        check(categories.first?.applications.first?.key == application.key,
              "Each application must remain a single nested entry across rule categories")
        let codeData = ReportData(json: ["nodes": [], "latest": [:], "hints": [
            ["/fixture/code/cache", 20_000, "缓存", "", "应用",
             ["name": "Code", "path": "/Applications/Visual Studio Code.app", "bundle_id": "com.microsoft.VSCode"], false],
            ["/fixture/code/old-extension", 10_000, "旧插件", "", "开发工具",
             ["name": "Code", "path": "/Applications/Visual Studio Code.app", "bundle_id": "com.microsoft.VSCode"], false],
        ]])!
        let developer = CleanupModel.categories(codeData.hints)
        check(developer.count == 1 && developer[0].title == "开发工具" && developer[0].applications.count == 1,
              "Historical Code caches and new extension candidates must share one developer application entry")
        check(developer[0].applications[0].hints.count == 2, "Code entries must retain both measured locations")
        check(CleanupModel.minimumMB() == 10, "The cleanup fallback must match the lower backend default")
        let rule = CleanupRule(json: ["path": "~/Library/Caches/Chat", "name": "缓存", "source": "ai",
                                      "app_name": "聊天", "app_bundle_id": "com.example.chat"])
        check(CleanupRule(json: rule.json) == rule, "Editing and saving a rule must preserve application ownership")
        var form = RuleForm()
        form.rules = [rule]
        var movedRule = rule
        movedRule.path = "~/Library/Caches/Other"
        form.replace(at: 0, with: movedRule)
        check(form.rules[0].appBundleID.isEmpty && form.rules[0].appName.isEmpty,
              "Changing a rule path must clear its previous application ownership")
        let reason = FileActions.protectedReason("/private/var/log/system.log", own: [])
        check(reason != nil, "System log detection must preserve the native deletion guard")
        checkUnassignedDisclosure()
        checkBatchSelection()
        checkBatchDeletion()
        checkTextHover()
        print("Cleanup regression checks passed.")
    }

    private static func checkUnassignedDisclosure() {
        _ = NSApplication.shared
        let data = ReportData(json: ["nodes": [], "latest": [:], "hints": [
            ["/fixture/chat/cache", 20_000, "缓存", "", "应用",
             ["name": "聊天", "bundle_id": "com.example.chat"], false],
            ["/fixture/unassigned", 10_000, "其他缓存", "", "应用"],
        ]])!
        let group = CleanupModel.categories(data.hints)[0]
        var expanded = Set<String>()
        let section = CleanupCategorySection(group: group, expanded: true, expandedApplications: { expanded },
                                             onApplicationToggle: { key, on in
            if on { expanded.insert(key) } else { expanded.remove(key) }
        }, makeTable: { FileTableView(columns: [.size()], maximumHeight: 424) })
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func tables() -> [FileTableView] { descendants(section).compactMap { $0 as? FileTableView } }
        func otherHeader() -> CleanupDisclosureHeader {
            descendants(section).compactMap { $0 as? CleanupDisclosureHeader }.first {
                $0.accessibilityLabel()?.hasPrefix("其他项目，") == true
            }!
        }
        section.setSummary(deleted: [])
        precondition(tables().isEmpty && !otherHeader().isExpanded,
                     "Unassigned cache folders must stay collapsed alongside application entries")
        _ = otherHeader().accessibilityPerformPress()
        precondition(tables().count == 1 && tables()[0].currentRows.map(\.path) == ["/fixture/unassigned"],
                     "Opening other items must reveal only the unassigned folders")
        section.setSummary(deleted: [data.hints[1]])
        precondition(otherHeader().accessibilityLabel()?.contains("0 项") == true,
                     "The unassigned subtotal must reflect deleted entries")
        section.setExpanded(false)
        precondition(tables().isEmpty, "Collapsing a category must release every nested file table")
        section.setExpanded(true)
        precondition(tables().count == 1 && otherHeader().isExpanded,
                     "Reopening a category must preserve the explicitly opened other-items group")
        section.setApplicationsExpanded(false)
        precondition(tables().isEmpty, "Collapse all must also close the unassigned group")
        section.setApplicationsExpanded(true)
        precondition(tables().count == 2 && tables().flatMap(\.currentRows).count == 2,
                     "Expand all must show each assigned and unassigned item exactly once")
        let assignedOnly = CleanupModel.categories([data.hints[0]])[0]
        section.setGroup(assignedOnly, sortKey: "size", ascending: false)
        precondition(tables().count == 1 && tables()[0].currentRows[0].path == "/fixture/chat/cache",
                     "Refreshing after unassigned items disappear must remove their disclosure and rows")
        let unassignedOnly = CleanupModel.categories([data.hints[1]])[0]
        section.setGroup(unassignedOnly, sortKey: "size", ascending: false)
        precondition(tables().count == 1 && tables()[0].currentRows[0].path == "/fixture/unassigned",
                     "Categories without application subgroups must show their contents when explicitly opened")
    }

    private static func checkBatchSelection() {
        _ = NSApplication.shared
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 760, height: 320),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let table = FileTableView(columns: [.size()], showsAI: false, maximumHeight: 230, widthsKey: "batch-selection-regression")
        window.contentView!.addSubview(table)
        table.frame = NSRect(x: 20, y: 20, width: 720, height: 230)
        table.setRows([
            FileRow(path: "/fixture/cache-a", kb: 2_048, isFile: false),
            FileRow(path: "/fixture/cache-b", kb: 1_024, isFile: false),
            FileRow(path: "/System/protected-cache", kb: 512, isFile: false),
            FileRow(path: "/fixture/informational", kb: 256, isFile: false, allowDelete: false),
        ])
        window.contentView!.layoutSubtreeIfNeeded()
        let native = descendants(table).compactMap { $0 as? NSTableView }.first!
        let selectionColumn = native.column(withIdentifier: NSUserInterfaceItemIdentifier("select"))
        precondition(selectionColumn >= 0 && !native.tableColumns[selectionColumn].isHidden,
                     "File lists with delete actions must show a leading selection column")
        func checkbox(_ row: Int) -> NSButton {
            let cell = native.view(atColumn: selectionColumn, row: row, makeIfNecessary: true)!
            return descendants(cell).compactMap { $0 as? NSButton }.first!
        }
        let first = checkbox(0)
        let second = checkbox(1)
        let blocked = checkbox(2)
        let informational = checkbox(3)
        precondition(first.isEnabled && second.isEnabled, "Deletable rows must be selectable")
        precondition(!blocked.isEnabled && blocked.toolTip?.contains("不能选择") == true,
                     "Protected rows must explain why their selection box is disabled")
        precondition(informational.isHidden, "Rows without delete actions must not expose a selection box")
        let selectAll = descendants(table).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "选择全部可删除项目" }!
        let delete = descendants(table).compactMap { $0 as? ActionButton }.first { $0.title == "移到废纸篓…" }!
        precondition(!delete.isEnabled && selectAll.state == .off, "Batch delete must start disabled with no selection")
        first.performClick(nil)
        precondition(selectAll.state == .mixed && selectAll.title.contains("已选 1 项") && delete.isEnabled,
                     "Selecting one row must show an indeterminate select-all state and enable batch delete")
        selectAll.performClick(nil)
        precondition(selectAll.state == .on && selectAll.title.contains("已选 2 项"),
                     "The select-all box must select every eligible row and skip protected rows")
        selectAll.performClick(nil)
        precondition(selectAll.state == .off && selectAll.title == "选择全部" && !delete.isEnabled,
                     "Clearing select-all must reset the batch action")
    }

    private static func checkBatchDeletion() {
        let root = TrashActions.store.root
        let item = root.appendingPathComponent("MacPulseBatchDelete-" + UUID().uuidString)
        try! FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)
        try! Data("fixture".utf8).write(to: item.appendingPathComponent("cache.bin"))
        let oldConfirmation = FileActions.presentBatchConfirmation
        defer {
            FileActions.presentBatchConfirmation = oldConfirmation
            try? FileManager.default.removeItem(at: item)
        }
        FileActions.presentBatchConfirmation = { content, _, finish in
            precondition(content.isDestructive && content.buttons.first == "取消" && content.buttons.last == "永久删除",
                         "Permanent batch deletion must use a destructive alert with Cancel as the default")
            precondition(content.message.contains("1") && content.detail.contains(item.lastPathComponent),
                         "The confirmation must identify the selected items before deletion")
            finish(.alertSecondButtonReturn)
        }
        var result: FileActions.BatchResult?
        FileActions.requestDeleteBatch([.init(path: item.path, bytes: 7, name: item.lastPathComponent)], in: nil) { result = $0 }
        let deadline = Date().addingTimeInterval(10)
        while result == nil, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        precondition(result?.deleted == [item.path] && !FileManager.default.fileExists(atPath: item.path),
                     "Confirmed batch deletion must remove every selected trash item and report completion")
    }

    private static func checkTextHover() {
        let text = "Siri、听写、字体、语言模型等，由 macOS 自动管理，不建议手动删除；关闭不用的 Siri / 听写功能可以减少后续下载。"
        let originalAppearance = NSApp.appearance
        defer { NSApp.appearance = originalAppearance }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            NSApp.appearance = NSAppearance(named: appearance)
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 620, height: 280),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            defer { HoverBubble.shared.hide(); window.close() }
            let host = window.contentView!
            let label = Label(text, size: 11.5, lines: 2)
            label.frame = NSRect(x: 20, y: 180, width: 250, height: 32)
            host.addSubview(label)
            label.updateTrackingAreas()
            precondition(label.trackingAreas.contains { $0.options.contains(.inVisibleRect) },
                         "Text hover tracking must follow the visible portion after scrolling and resizing")

            let entered = NSEvent.enterExitEvent(with: .mouseEntered, location: NSPoint(x: 30, y: 190),
                                                 modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
            func bubbleText() -> String? {
                window.childWindows?.compactMap { $0.contentView }.flatMap(descendants)
                    .compactMap { $0 as? NSTextField }.first?.stringValue
            }
            label.mouseEntered(with: entered)
            precondition(bubbleText() == text, "A two-line truncated description must show its complete text immediately")
            if let directory = ProcessInfo.processInfo.environment["MACPULSE_LAYOUT_SCREENSHOT_DIR"],
               let bubble = window.childWindows?.first?.contentView {
                bubble.layoutSubtreeIfNeeded()
                let bitmap = bubble.bitmapImageRepForCachingDisplay(in: bubble.bounds)!
                bubble.cacheDisplay(in: bubble.bounds, to: bitmap)
                let output = URL(fileURLWithPath: directory, isDirectory: true)
                try! FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                let name = appearance == .aqua ? "cleanup-hover-light.png" : "cleanup-hover-dark.png"
                try! bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name))
            }
            label.mouseExited(with: entered)
            precondition(bubbleText() == nil, "Moving off a description must dismiss its bubble")

            label.frame.size.height = 80
            label.mouseEntered(with: entered)
            precondition(bubbleText() == text, "Line limits must still expose full text when the label has spare vertical space")
            label.mouseExited(with: entered)
            label.frame.size = NSSize(width: 580, height: 80)
            label.mouseEntered(with: entered)
            precondition(bubbleText() == nil, "Descriptions that fit must not create an automatic bubble")
            label.toolTip = "自定义补充说明"
            label.mouseEntered(with: entered)
            precondition(bubbleText() == "自定义补充说明", "Explicit contextual help must retain priority over automatic full text")
            label.toolTip = "自定义补充说明"
            precondition(bubbleText() == "自定义补充说明", "Refreshing unchanged help must leave the visible bubble open")
            label.set("已更新")
            precondition(bubbleText() == nil, "Reusing a label must dismiss the previous row's text")
            label.toolTip = nil
            label.mouseEntered(with: entered)
            precondition(bubbleText() == nil, "Clearing contextual help must not leave stale text")

            label.set(text)
            label.frame.size = NSSize(width: 250, height: 32)
            label.mouseEntered(with: entered)
            label.isHidden = true
            precondition(bubbleText() == nil, "Hiding a description must dismiss its bubble")
            label.isHidden = false
            label.mouseEntered(with: entered)
            host.isHidden = true
            precondition(bubbleText() == nil, "Hiding a description's container must dismiss its bubble")
            host.isHidden = false
            label.mouseEntered(with: entered)
            label.removeFromSuperview()
            precondition(bubbleText() == nil, "Removing a description must release its bubble")

            let name = Label("很长的项目名称与完整路径 /Library/Application Support/Example/Cache")
            name.frame = NSRect(x: 20, y: 180, width: 180, height: 20)
            name.lineBreakMode = .byTruncatingMiddle
            host.addSubview(name)
            name.mouseEntered(with: entered)
            precondition(bubbleText() == name.stringValue, "Single-line truncated names and paths must show their complete text")
            name.attributedStringValue = NSAttributedString(string: "新的项目")
            precondition(bubbleText() == nil, "Attributed text updates must also dismiss stale content")
            name.removeFromSuperview()

            let table = FileTableView(columns: [
                .init(key: "note", title: "说明", width: 250, alignment: .left, sortable: false,
                      make: { Label("", size: 11.5, lines: 2) },
                      update: { view, row in
                    (view as! Label).set(row.texts["note"] ?? "")
                    view.toolTip = row.texts["note"]
                }),
                .init(key: "status", title: "状态", width: 80, text: { _ in "部分统计" }, tip: { _ in "目录权限不足，部分项目未统计。" }),
            ], showsAI: false, showsActions: false, widthsKey: "text-hover-regression")
            host.addSubview(table)
            table.frame = NSRect(x: 20, y: 20, width: 580, height: 100)
            table.setRows([FileRow(path: "/fixture/cache", kb: 1, isFile: false, texts: ["note": text])])
            host.layoutSubtreeIfNeeded()
            let native = descendants(table).compactMap { $0 as? NSTableView }.first!
            for (column, expected) in [(1, text), (2, "目录权限不足，部分项目未统计。")] {
                let cell = native.view(atColumn: column, row: 0, makeIfNecessary: true)!
                let content = descendants(cell).compactMap { $0 as? Label }.first!
                content.mouseEntered(with: entered)
                precondition(bubbleText() == expected, "Both custom descriptions and shared table values must expose their complete help")
                content.mouseExited(with: entered)
            }
        }
    }
}
