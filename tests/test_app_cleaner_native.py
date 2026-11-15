"""Execute the native application-trash guard against real, disposable filesystem objects.

The guard lives in app/native/Pages/Applications/ApplicationTrash.swift and compiles without AppKit;
the harness injects its dependencies (validator, running processes, own locations, trash action).
Nothing is ever moved to the real Trash: the injected action moves fixtures into a fake trash directory.
"""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
GUARD = ROOT / 'app/native/Pages/Applications/ApplicationTrash.swift'
HARNESS = r'''
// ApplicationTrash 的测试程序：与 app/native/Pages/Applications/ApplicationTrash.swift 一起编译。
// 只操作命令行给出的夹具目录里的临时文件；“移到废纸篓”用注入的替身完成（移到夹具里的假废纸篓）。

import Darwin
import Foundation

PROCESS_PATHS

let fm = FileManager.default
let fixtureRoot = URL(fileURLWithPath: CommandLine.arguments[1])
precondition(fixtureRoot.path.contains("/tmp/apps/") || fixtureRoot.path.contains("/.build/"), "只在夹具目录里运行")
let fakeTrash = fixtureRoot.appendingPathComponent("fake-trash")
try fm.createDirectory(at: fakeTrash, withIntermediateDirectories: true)

var running: [String] = []
var validatorReply: (status: Int32, output: Data)? = (0, Data())
var validatorInputs: [Data] = []
var moved: [String] = []
var failMoves: Set<String> = []
var beforeMove: ((String) -> Void)?

let guarder = ApplicationTrash(
    home: fixtureRoot.appendingPathComponent("home").path,
    own: ApplicationTrash.OwnLocations(
        data: fixtureRoot.appendingPathComponent("own/data").path, cache: fixtureRoot.appendingPathComponent("own/cache").path,
        logs: fixtureRoot.appendingPathComponent("own/logs").path, temporary: fixtureRoot.appendingPathComponent("own/tmp/MacPulse").path,
        project: "/nonexistent-macpulse-native-fixture/source", bundle: fixtureRoot.appendingPathComponent("own/MacPulse.app").path),
    displayPath: { $0 }, formatBytes: { "\(Int($0)) B" },
    runValidator: { input in validatorInputs.append(input); return validatorReply },
    runningPaths: { running },
    moveToTrash: { path in
        beforeMove?(path)
        if failMoves.contains(path) { throw NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "没有权限"]) }
        try fm.moveItem(atPath: path, toPath: fakeTrash.appendingPathComponent(UUID().uuidString + "-" + (path as NSString).lastPathComponent).path)
        moved.append(path)
    })

func item(_ url: URL, id: String = "fixture", extra: [String: Any] = [:]) -> [String: Any] {
    var info = stat()
    precondition(lstat(url.path, &info) == 0)
    var out: [String: Any] = ["id": id, "path": url.path, "identity": [
        "dev": NSNumber(value: Int64(info.st_dev)), "ino": NSNumber(value: UInt64(info.st_ino)),
        "mode": NSNumber(value: UInt64(info.st_mode)),
        "mtime_ns": NSNumber(value: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec))]]
    for (key, value) in extra { out[key] = value }
    return out
}
func message(_ work: () throws -> Void) -> String? {
    do { try work(); return nil } catch { return error.localizedDescription }
}
func requireRejected(_ title: String, containing text: String, _ work: () throws -> Void) {
    guard let reason = message(work) else { fatalError("accepted unsafe operation: " + title) }
    precondition(reason.contains(text), "\(title): 提示文字不符 —— \(reason)")
    print("rejected " + title)
}
func expect(_ condition: @autoclosure () -> Bool, _ title: String) {
    precondition(condition(), "FAILED: " + title)
    print("ok " + title)
}
func reply(_ object: [String: Any], status: Int32 = 0) { validatorReply = (status, try! JSONSerialization.data(withJSONObject: object)) }

// ───── 逐项检查（与旧测试 tests/test_app_cleaner_native.py 的场景一一对应） ─────
let regular = fixtureRoot.appendingPathComponent("ordinary-file")
try Data("valid".utf8).write(to: regular)
let original = item(regular)
try guarder.checkItem(original, runningPaths: [])
print("accepted unchanged regular file")
try Data("changed file contents".utf8).write(to: regular)
requireRejected("changed identity", containing: "扫描后文件已变化，请重新扫描：") { try guarder.checkItem(original, runningPaths: []) }
let directory = fixtureRoot.appendingPathComponent("parent")
try fm.createDirectory(at: directory, withIntermediateDirectories: true)
let nested = directory.appendingPathComponent("nested")
try Data("nested".utf8).write(to: nested)
let nestedItem = item(nested)
let movedParent = fixtureRoot.appendingPathComponent("moved-parent")
try fm.moveItem(at: directory, to: movedParent)
try fm.createSymbolicLink(at: directory, withDestinationURL: movedParent)
requireRejected("symlink ancestor", containing: "路径包含符号链接，请重新扫描：") { try guarder.checkItem(nestedItem, runningPaths: []) }
let linked = fixtureRoot.appendingPathComponent("linked")
try fm.createSymbolicLink(at: linked, withDestinationURL: regular)
requireRejected("symlink leaf", containing: "路径包含符号链接，请重新扫描：") { try guarder.checkItem(item(linked), runningPaths: []) }
let app = fixtureRoot.appendingPathComponent("Fixture.app")
try fm.createDirectory(at: app, withIntermediateDirectories: true)
let workerURL = app.appendingPathComponent("Contents/MacOS/background-worker")
try fm.createDirectory(at: workerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try fm.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: workerURL)
let appItem = item(app)
let worker = Process()
worker.executableURL = workerURL
worker.arguments = ["15"]
try worker.run()
defer { if worker.isRunning { worker.terminate(); worker.waitUntilExit() } }
let processPaths = readableProcessExecutablePaths()
if processPaths.contains(workerURL.path) {
    requireRejected("background helper without a GUI application", containing: "应用仍在运行，请先退出后再清理其关联文件：") {
        try guarder.checkOwner(["app": ["path": app.path]], runningPaths: processPaths)
    }
    requireRejected("application bundle with a running helper", containing: "应用仍在运行，请先退出后重新操作：") {
        try guarder.checkItem(appItem, runningPaths: processPaths)
    }
    print("background helper detected")
} else {
    print("process enumeration restricted in test environment")
}
requireRejected("running owner when only related data selected", containing: "应用仍在运行，请先退出后再清理其关联文件：") {
    try guarder.checkOwner(["app": ["path": app.path]], runningPaths: [app.path])
}
try guarder.checkOwner(["app": ["path": app.path]], runningPaths: [app.path + "-other/Contents/MacOS/x"])
print("accepted owner with an unrelated running process")
requireRejected("running application", containing: "应用仍在运行，请先退出后重新操作：") { try guarder.checkItem(appItem, runningPaths: [app.path]) }
// 夹具根目录同时包含自身数据目录：自身文件的检查排在运行检查之前
requireRejected("running application nested in target", containing: "此项目包含 MacPulse 自身文件，不能清理。") {
    try guarder.checkItem(item(fixtureRoot), runningPaths: [app.path])
}
let suite = fixtureRoot.appendingPathComponent("suite")
try fm.createDirectory(at: suite.appendingPathComponent("Inner.app"), withIntermediateDirectories: true)
requireRejected("running application nested in a clean target", containing: "应用仍在运行，请先退出后重新操作：") {
    try guarder.checkItem(item(suite), runningPaths: [suite.path + "/Inner.app/Contents/MacOS/Inner"])
}
try guarder.checkItem(item(suite), runningPaths: [suite.path + "-other/Inner.app"])
print("accepted directory next to an unrelated running application")
requireRejected("target inside a running application", containing: "应用仍在运行") {
    try guarder.checkItem(item(regular), runningPaths: [fixtureRoot.path])
}
let own = fixtureRoot.appendingPathComponent("own")
try fm.createDirectory(at: own.appendingPathComponent("data"), withIntermediateDirectories: true)
requireRejected("ancestor of own data", containing: "此项目包含 MacPulse 自身文件，不能清理。") { try guarder.checkItem(item(own), runningPaths: []) }
let ownFile = own.appendingPathComponent("data/history.db")
try Data("db".utf8).write(to: ownFile)
requireRejected("own data file", containing: "MacPulse 自身的文件。") { try guarder.checkItem(item(ownFile), runningPaths: []) }
let missing = fixtureRoot.appendingPathComponent("disappeared")
try Data("missing".utf8).write(to: missing)
let disappeared = item(missing)
try fm.removeItem(at: missing)
requireRejected("disappeared file", containing: "文件已变化或无法访问，请重新扫描：") { try guarder.checkItem(disappeared, runningPaths: []) }
requireRejected("system directory", containing: "基础目录，不可删除。") { try guarder.checkItem(item(URL(fileURLWithPath: "/System")), runningPaths: []) }
requireRejected("system file", containing: "由 macOS 管理的系统目录，不可手动删除。\n/usr/bin/true") {
    try guarder.checkItem(item(URL(fileURLWithPath: "/usr/bin/true")), runningPaths: [])
}
let inside = app.appendingPathComponent("Contents/Info.plist")
try Data("plist".utf8).write(to: inside)
requireRejected("file inside an application bundle", containing: "应用内部文件。如需卸载，请删除整个应用。") { try guarder.checkItem(item(inside), runningPaths: []) }
let home = fixtureRoot.appendingPathComponent("home/Library/Caches")
try fm.createDirectory(at: home, withIntermediateDirectories: true)
requireRejected("home base directory", containing: "基础目录，不可删除。") { try guarder.checkItem(item(home), runningPaths: []) }
var relative = item(regular); relative["path"] = "ordinary-file"
requireRejected("relative path", containing: "清理文件身份无效，请重新扫描。") { try guarder.checkItem(relative, runningPaths: []) }
var dotted = item(regular); dotted["path"] = fixtureRoot.path + "/parent/../ordinary-file"
requireRejected("non-standardized path", containing: "清理文件身份无效，请重新扫描。") { try guarder.checkItem(dotted, runningPaths: []) }
var anonymous = item(regular); anonymous["identity"] = NSNull()
requireRejected("missing identity", containing: "清理文件身份无效，请重新扫描。") { try guarder.checkItem(anonymous, runningPaths: []) }
requireRejected("identity string without identity", containing: "清理快照缺少文件身份，请重新扫描。") { _ = try guarder.identity(anonymous) }
print("native guard checks passed")

// ───── 请求：只带快照与项目标识 ─────
expect(ApplicationTrash.request(scanID: "", selectedIDs: ["a"]) == nil, "empty scan id is refused")
expect(ApplicationTrash.request(scanID: "s", selectedIDs: []) == nil, "empty selection is refused")
expect(ApplicationTrash.request(scanID: "s", selectedIDs: ["a", "a"]) == nil, "duplicate ids are refused")
expect(ApplicationTrash.request(scanID: "s", selectedIDs: (0...2000).map(String.init)) == nil, "more than 2000 ids are refused")
expect(ApplicationTrash.request(scanID: "s", selectedIDs: [String(repeating: "x", count: 300_000)]) == nil, "oversized requests are refused")
let request = ApplicationTrash.request(scanID: "scan", selectedIDs: ["a", "b"])!
let decoded = try JSONSerialization.jsonObject(with: request) as! [String: Any]
expect(Set(decoded.keys) == ["scan_id", "selected_ids"] && decoded["scan_id"] as? String == "scan" && decoded["selected_ids"] as? [String] == ["a", "b"],
       "request carries only the snapshot id and item ids")

// ───── 校验器的答复 ─────
validatorReply = nil
requireRejected("validator cannot start", containing: "无法启动应用清理校验，请检查 Python 设置。") { _ = try guarder.validate(input: request) }
validatorReply = (0, Data("not json".utf8))
requireRejected("validator prints garbage", containing: "无法读取应用清理校验结果，请重新扫描。") { _ = try guarder.validate(input: request) }
reply(["ok": false, "error": "文件在扫描后发生变化，请重新扫描：/x"], status: 1)
requireRejected("validator refuses", containing: "文件在扫描后发生变化，请重新扫描：/x") { _ = try guarder.validate(input: request) }
reply(["ok": true, "items": [[String: Any]]()])
requireRejected("validator returns no items", containing: "没有可清理项目，请重新扫描并选择。") { _ = try guarder.validate(input: request) }
reply(["ok": true, "items": [original]], status: 1)
requireRejected("validator exits non-zero", containing: "没有可清理项目，请重新扫描并选择。") { _ = try guarder.validate(input: request) }
reply(["ok": true, "items": Array(repeating: original, count: 2001)])
requireRejected("validator returns too many items", containing: "没有可清理项目，请重新扫描并选择。") { _ = try guarder.validate(input: request) }
expect(validatorInputs.allSatisfy { $0 == request }, "validator always receives the sanitized request")

// ───── 确认与执行（假应用 + 假废纸篓） ─────
let work = fixtureRoot.appendingPathComponent("work")
let demo = work.appendingPathComponent("Demo.app")
let cache = work.appendingPathComponent("caches/org.example.Demo")
let prefs = work.appendingPathComponent("prefs/org.example.Demo.plist")
try fm.createDirectory(at: demo.appendingPathComponent("Contents"), withIntermediateDirectories: true)
try fm.createDirectory(at: cache, withIntermediateDirectories: true)
try fm.createDirectory(at: prefs.deletingLastPathComponent(), withIntermediateDirectories: true)
try Data("prefs".utf8).write(to: prefs)
func plan() -> [String: Any] {
    ["ok": true, "scan_id": "scan", "app": ["path": demo.path], "total_bytes": 4096,
     "items": [item(demo, id: "app"), item(cache, id: "cache", extra: ["size_partial": true]), item(prefs, id: "prefs")]]
}
var current = plan()
reply(current)
let approved = try guarder.itemsForConfirmation(current)
expect(approved.count == 3, "confirmation lists every validated item")
let text = guarder.confirmation(plan: current, items: approved)
expect(text.title == "将所选 3 项移到废纸篓？", "confirmation title")
expect(text.message == "所选项目至少 4096 B（部分目录大小未统计完）。应用数据和偏好设置也可能包含在内。\n移到废纸篓后可以恢复；清倒废纸篓后才会释放空间。",
       "confirmation message marks partial sizes")
expect(text.paths == [demo.path, cache.path, prefs.path].joined(separator: "\n"), "confirmation lists the paths to be moved")
var complete = current
complete["items"] = [item(prefs, id: "prefs")]
expect(guarder.confirmation(plan: complete, items: complete["items"] as! [[String: Any]]).message.hasPrefix("所选项目约 4096 B。"),
       "complete sizes are described as approximate")
requireRejected("plan without items", containing: "无效的清理快照。") { _ = try guarder.itemsForConfirmation(["ok": true]) }
running = [demo.path + "/Contents/MacOS/Demo"]
requireRejected("confirmation while the application runs", containing: "应用仍在运行，请先退出后再清理其关联文件：") {
    _ = try guarder.itemsForConfirmation(current)
}
// 确认期间应用启动：执行前被发现，什么都不移动
var result = guarder.perform(input: request, approvedItems: approved)
expect(result["ok"] as? Bool == false && (result["error"] as? String ?? "").contains("应用仍在运行") && moved.isEmpty
       && (result["removed"] as? [String])?.isEmpty == true, "an application launched during confirmation stops everything")
running = []
// 确认期间清单变化（多了一项）
var grown = current
grown["items"] = (current["items"] as! [[String: Any]]) + [item(regular, id: "extra")]
reply(grown)
result = guarder.perform(input: request, approvedItems: approved)
expect(result["error"] as? String == "确认期间文件清单已变化，请重新扫描。" && moved.isEmpty, "a changed plan is refused after confirmation")
// 确认期间某一项被修改（身份变化）
try Data("prefs changed".utf8).write(to: prefs)
reply(plan())
result = guarder.perform(input: request, approvedItems: approved)
expect(result["error"] as? String == "确认期间文件清单已变化，请重新扫描。" && moved.isEmpty, "a changed file identity is refused after confirmation")
// 校验器在确认之后拒绝
reply(["ok": false, "error": "另有应用可能共用这些数据，请重新扫描。"], status: 1)
result = guarder.perform(input: request, approvedItems: approved)
expect(result["error"] as? String == "另有应用可能共用这些数据，请重新扫描。" && moved.isEmpty, "a validator refusal after confirmation stops everything")
// 一项关联文件失败：应用本体保留，其余照常移动
current = plan()
reply(current)
var fresh = try guarder.itemsForConfirmation(current)
failMoves = [cache.path]
result = guarder.perform(input: request, approvedItems: fresh)
var errors = result["errors"] as? [[String: String]] ?? []
expect(result["ok"] as? Bool == false && result["removed"] as? [String] == [prefs.path] && moved == [prefs.path], "other files still move when one fails")
expect(errors.count == 2 && errors[0] == ["path": cache.path, "error": "没有权限"]
       && errors[1] == ["path": demo.path, "error": "部分关联文件未能移除，已保留应用。"], "the application is kept after a partial failure")
expect(result["message"] as? String == "部分项目未能移到废纸篓，请检查错误后重试。", "partial failure message")
expect(fm.fileExists(atPath: demo.path) && fm.fileExists(atPath: cache.path) && !fm.fileExists(atPath: prefs.path), "only the reported files were moved")
// 全部成功：关联文件在前，应用在最后
failMoves = []; moved = []
current = ["ok": true, "scan_id": "scan", "app": ["path": demo.path], "total_bytes": 0, "items": [item(demo, id: "app"), item(cache, id: "cache")]]
reply(current)
fresh = try guarder.itemsForConfirmation(current)
result = guarder.perform(input: request, approvedItems: fresh)
expect(result["ok"] as? Bool == true && moved == [cache.path, demo.path] && result["removed"] as? [String] == [cache.path, demo.path],
       "associated files move first and the application last")
expect(result["message"] as? String == "所选项目已移到废纸篓。" && (result["errors"] as? [[String: String]])?.isEmpty == true, "success message")
expect(!fm.fileExists(atPath: demo.path) && !fm.fileExists(atPath: cache.path), "moved items left their original location")
// 移除过程中应用启动：之后的每一项都被拦下
let second = work.appendingPathComponent("Second.app")
let secondCache = work.appendingPathComponent("caches/org.example.Second")
let secondLogs = work.appendingPathComponent("caches/org.example.Second.logs")
for url in [second, secondCache, secondLogs] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
current = ["ok": true, "scan_id": "scan", "app": ["path": second.path], "total_bytes": 0,
           "items": [item(second, id: "app"), item(secondCache, id: "cache"), item(secondLogs, id: "logs")]]
reply(current)
fresh = try guarder.itemsForConfirmation(current)
moved = []
beforeMove = { _ in running = [second.path] }          // 第一项移走的同时应用启动
result = guarder.perform(input: request, approvedItems: fresh)
beforeMove = nil
errors = result["errors"] as? [[String: String]] ?? []
expect(moved == [secondCache.path] && errors.count == 2 && errors[0]["path"] == secondLogs.path
       && (errors[0]["error"] ?? "").contains("应用仍在运行，请先退出后再清理其关联文件：")
       && errors[1] == ["path": second.path, "error": "部分关联文件未能移除，已保留应用。"],
       "an application launched mid-way stops the remaining items")
expect(fm.fileExists(atPath: second.path) && fm.fileExists(atPath: secondLogs.path), "remaining items stay in place")
// ───── 移除的先后顺序 ─────
func paths(_ list: [String]) -> [[String: Any]] { list.map { ["path": $0] } }
var order = ApplicationTrash.removalOrder(paths(["/a/X.app", "/b/c/d", "/b", "/e", "/b/c"]))
expect(order.map(\.path) == ["/b", "/b/c", "/b/c/d", "/e", "/a/X.app"], "directories come before the selected items inside them; the application stays last")
expect(order.map(\.holdsApplication) == [false, false, false, false, true], "only the application itself holds the application")
order = ApplicationTrash.removalOrder(paths(["/s/T.app", "/s", "/s/n", "/k", "/s/sub", "/s/sub/x"]))
expect(order.map(\.path) == ["/k", "/s", "/s/T.app", "/s/n", "/s/sub", "/s/sub/x"], "a directory holding the application moves after everything outside it")
expect(order.map(\.holdsApplication) == [false, true, true, false, false, false], "a directory holding the application counts as the application")
order = ApplicationTrash.removalOrder(paths(["/p/q", "/p/q", "/p"]))
expect(order.map(\.path) == ["/p", "/p/q", "/p/q"] && order.count == 3, "repeated paths are kept, after their directory")
expect(ApplicationTrash.removalOrder([]).isEmpty && ApplicationTrash.ancestors(of: "/a/b/c") == ["/a/b", "/a"] && ApplicationTrash.ancestors(of: "/a").isEmpty
       && ApplicationTrash.ancestors(of: "").isEmpty, "ancestors stop below the root")

// ───── 同时选中目录和它里面的项目：目录移走一次，里面的项目随它移走 ─────
let third = work.appendingPathComponent("Third.app")
let support = work.appendingPathComponent("support/org.example.Third")
let crashes = support.appendingPathComponent("Crashpad")                    // 直接子项
let deep = support.appendingPathComponent("Profiles/default/cache.db")      // 更深的子项
try fm.createDirectory(at: third, withIntermediateDirectories: true)
try fm.createDirectory(at: crashes, withIntermediateDirectories: true)
try fm.createDirectory(at: deep.deletingLastPathComponent(), withIntermediateDirectories: true)
try Data("cache".utf8).write(to: deep)
// 校验器给出的顺序里子项在前
current = ["ok": true, "scan_id": "scan", "app": ["path": third.path], "total_bytes": 0,
           "items": [item(third, id: "app"), item(crashes, id: "crashes"), item(deep, id: "deep"), item(support, id: "support")]]
reply(current)
fresh = try guarder.itemsForConfirmation(current)
moved = []
result = guarder.perform(input: request, approvedItems: fresh)
expect(result["ok"] as? Bool == true && moved == [support.path, third.path], "a selected directory moves once and takes the selected items inside it")
expect(result["removed"] as? [String] == [support.path, crashes.path, deep.path, third.path] && (result["errors"] as? [[String: String]])?.isEmpty == true,
       "items inside a moved directory are reported as removed")
expect(!fm.fileExists(atPath: support.path) && !fm.fileExists(atPath: third.path), "the directory and the application left their original location")

// 目录里的一项没通过检查：和以前一样，什么都不移动
let fifth = work.appendingPathComponent("Fifth.app")
let fifthSupport = work.appendingPathComponent("support/org.example.Fifth")
let fifthState = fifthSupport.appendingPathComponent("state.json")
try fm.createDirectory(at: fifth, withIntermediateDirectories: true)
try fm.createDirectory(at: fifthSupport, withIntermediateDirectories: true)
try Data("state".utf8).write(to: fifthState)
current = ["ok": true, "scan_id": "scan", "app": ["path": fifth.path], "total_bytes": 0,
           "items": [item(fifth, id: "app"), item(fifthSupport, id: "support"), item(fifthState, id: "state")]]
fresh = try guarder.itemsForConfirmation(current)
try Data("state changed after confirmation".utf8).write(to: fifthState)
var stale = current                                      // 校验器（替身）仍然给出确认时的清单
reply(stale)
moved = []
result = guarder.perform(input: request, approvedItems: fresh)
expect(result["ok"] as? Bool == false && (result["error"] as? String ?? "").contains("扫描后文件已变化，请重新扫描：") && moved.isEmpty
       && fm.fileExists(atPath: fifthSupport.path) && fm.fileExists(atPath: fifth.path),
       "a changed item inside a selected directory still stops everything before anything moves")

// 目录本身移不走：里面的所选项目照常单独处理，应用保留
let fourth = work.appendingPathComponent("Fourth.app")
let fourthSupport = work.appendingPathComponent("support/org.example.Fourth")
let fourthLogs = fourthSupport.appendingPathComponent("logs")
for url in [fourth, fourthLogs] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
current = ["ok": true, "scan_id": "scan", "app": ["path": fourth.path], "total_bytes": 0,
           "items": [item(fourth, id: "app"), item(fourthLogs, id: "logs"), item(fourthSupport, id: "support")]]
reply(current)
fresh = try guarder.itemsForConfirmation(current)
moved = []; failMoves = [fourthSupport.path]
result = guarder.perform(input: request, approvedItems: fresh)
failMoves = []
errors = result["errors"] as? [[String: String]] ?? []
expect(moved == [fourthLogs.path] && result["removed"] as? [String] == [fourthLogs.path] && errors.count == 2
       && errors[0] == ["path": fourthSupport.path, "error": "没有权限"]
       && errors[1] == ["path": fourth.path, "error": "部分关联文件未能移除，已保留应用。"],
       "when a directory cannot be moved the selected items inside it are still handled one by one")
expect(fm.fileExists(atPath: fourth.path) && fm.fileExists(atPath: fourthSupport.path) && !fm.fileExists(atPath: fourthLogs.path),
       "the directory and the application stay in place")

// 所选目录包含应用本体：它等同于应用本体，排在最后；前面有失败时连同应用一起保留
let suiteFolder = work.appendingPathComponent("Suite")
let suiteApp = suiteFolder.appendingPathComponent("Suite Tool.app")
let suiteNote = suiteFolder.appendingPathComponent("readme.txt")
let suiteCache = work.appendingPathComponent("caches/org.example.Suite")
try fm.createDirectory(at: suiteApp, withIntermediateDirectories: true)
try Data("note".utf8).write(to: suiteNote)
try fm.createDirectory(at: suiteCache, withIntermediateDirectories: true)
current = ["ok": true, "scan_id": "scan", "app": ["path": suiteApp.path], "total_bytes": 0,
           "items": [item(suiteFolder, id: "folder"), item(suiteApp, id: "app"), item(suiteNote, id: "note"), item(suiteCache, id: "cache")]]
reply(current)
fresh = try guarder.itemsForConfirmation(current)
moved = []; failMoves = [suiteCache.path]
result = guarder.perform(input: request, approvedItems: fresh)
failMoves = []
errors = result["errors"] as? [[String: String]] ?? []
expect(moved == [suiteNote.path] && errors.count == 3 && errors[0] == ["path": suiteCache.path, "error": "没有权限"]
       && errors[1] == ["path": suiteFolder.path, "error": "部分关联文件未能移除，已保留应用。"]
       && errors[2] == ["path": suiteApp.path, "error": "部分关联文件未能移除，已保留应用。"],
       "a directory holding the application is kept together with it after a failure")
expect(fm.fileExists(atPath: suiteApp.path) && fm.fileExists(atPath: suiteCache.path), "the application inside the kept directory is untouched")
current = ["ok": true, "scan_id": "scan", "app": ["path": suiteApp.path], "total_bytes": 0,
           "items": [item(suiteFolder, id: "folder"), item(suiteApp, id: "app"), item(suiteCache, id: "cache")]]
reply(current)
fresh = try guarder.itemsForConfirmation(current)
moved = []
result = guarder.perform(input: request, approvedItems: fresh)
expect(result["ok"] as? Bool == true && moved == [suiteCache.path, suiteFolder.path]
       && result["removed"] as? [String] == [suiteCache.path, suiteFolder.path, suiteApp.path],
       "the directory holding the application moves last and takes the application with it")
print("request, validation, confirmation and removal checks passed")
'''


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('swiftc'), 'requires the macOS Swift compiler')
class NativeApplicationCleanerTests(unittest.TestCase):
    def test_native_guard_rechecks_file_identity_links_running_apps_and_own_paths(self):
        environment = (ROOT / 'app/native/Core/Environment.swift').read_text()
        process_paths = environment[environment.index('func readableProcessExecutablePaths('):]
        process_paths = process_paths[:process_paths.index('\n}\n') + 3]
        self.assertNotIn('import AppKit', GUARD.read_text(), 'the guard must stay independent of the UI')
        (ROOT / '.build').mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='macpulse-native-compiler-') as compiler_dir, \
                tempfile.TemporaryDirectory(prefix='native-cleaner-fixture-', dir=ROOT / '.build') as fixture_dir:
            swift = Path(compiler_dir) / 'main.swift'
            swift.write_text(HARNESS.replace('PROCESS_PATHS', process_paths))
            binary = Path(compiler_dir) / 'guard'
            compile_result = subprocess.run(['swiftc', '-swift-version', '5', '-module-cache-path', str(ROOT / '.build/module-cache'),
                                             str(GUARD), str(swift), '-o', str(binary)], capture_output=True, text=True, timeout=180)
            self.assertEqual(compile_result.returncode, 0, compile_result.stderr)
            run_result = subprocess.run([str(binary), fixture_dir], capture_output=True, text=True, timeout=30)
            self.assertEqual(run_result.returncode, 0, run_result.stderr)
            self.assertIn('native guard checks passed', run_result.stdout)
            self.assertIn('background helper detected', run_result.stdout,
                          'the disposable helper must be detected without a GUI application')
            self.assertIn('request, validation, confirmation and removal checks passed', run_result.stdout)


if __name__ == '__main__':
    unittest.main()
