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
}
