"""Exercise the native application-cleaner page logic with metadata fixtures and no filesystem/model writes.

The state and selection logic lives in app/native/Pages/Applications/ApplicationsModel.swift (Foundation only);
the scenarios follow the former web UI test (tests/test_app_cleaner_ui.js).
"""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
MODEL = ROOT / 'app/native/Pages/Applications/ApplicationsModel.swift'
HARNESS = r'''
// AppCleanerSession 的测试程序：与 app/native/Pages/Applications/ApplicationsModel.swift 一起编译。
// 场景沿用旧网页界面的 tests/test_app_cleaner_ui.js；只用内存里的夹具数据，不访问文件系统、后端或 AI。

import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ title: String) {
    precondition(condition(), "FAILED: " + title)
    print("ok " + title)
}

let fixtureApp: [String: Any] = ["path": "/Applications/Example.app", "name": "Example", "bundle_id": "org.example.Example", "version": "1.0"]
func file(_ id: String, _ extra: [String: Any] = [:]) -> [String: Any] {
    var out: [String: Any] = ["id": id, "path": "/fixture/" + id, "name": id, "kind": "缓存", "bytes": 4096, "confidence": "high",
                              "evidence": ["应用标识匹配"], "can_select": true, "default_selected": false]
    for (key, value) in extra { out[key] = value }
    return out
}
let revision = "7724df7111bff82ae243301cf701992ef05ecf19"
var scan: [String: Any] = [
    "ok": true, "scan_id": "fixture-scan", "app": fixtureApp,
    "engine": ["name": "Pearcleaner", "revision": revision, "sensitivity": "strict"],
    "items": [
        file("app", ["path": "/Applications/Example.app", "kind": "应用", "default_selected": true]),
        file("cache", ["path": "/fixture/cache", "default_selected": true, "size_partial": true]),
        file("nested", ["path": "/fixture/cache/child"]),
        file("shared", ["shared": true, "default_selected": true]),
        file("system", ["protected": true, "default_selected": true]),
        file("unknown", ["can_select": false, "default_selected": true]),
    ],
    "warnings": ["一个位置没有访问权限"], "truncated": true,
]
let list: [String: Any] = ["ok": true, "apps": [fixtureApp, ["path": "/System/Applications/Notes.app", "name": "备忘录",
                                                             "bundle_id": "com.apple.Notes", "protected": true]]]
/// 夹具数据经过一次 JSON 往返，取值的类型与后端回复完全一致。
func json(_ object: [String: Any]) -> [String: Any] {
    try! JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: object)) as! [String: Any]
}

let s = AppCleanerSession(formatBytes: { "\(Int($0)) B" }, displayPath: { $0 })

// ───── 应用清单 ─────
expect(s.needsInitialLoad && s.appListPlaceholder == "点击刷新重试读取应用列表。", "applications load lazily on first display")
expect(s.beginLoad(refresh: false) && s.loading && s.appListPlaceholder == "正在读取应用列表…", "loading state")
expect(!s.beginLoad(refresh: true), "loading is not re-entrant")
s.finishLoad(json(list))
expect(!s.needsInitialLoad && !s.beginLoad(refresh: false) && s.apps?.count == 2, "applications load once")
expect(s.appGroups.map(\.title) == ["我的应用", "系统应用"] && s.appGroups[0].apps[0].title == "Example"
       && s.appGroups[1].apps[0].isProtected, "application groups follow system paths")
let example = s.apps![0]
expect(example.subtitle == "版本 1.0" && s.apps![1].subtitle == "com.apple.Notes" && s.sizeText(for: example) == "", "application row texts")
s.search = "  ORG.example "
expect(s.appGroups.map(\.title) == ["我的应用"] && s.appGroups[0].apps.count == 1, "filter searches identifiers")
s.search = "没有这个应用"
expect(s.appGroups.isEmpty && s.appListPlaceholder == "未找到匹配的应用。", "empty filter result")
s.search = "org.example"

// ───── 匹配范围与扫描参数 ─────
expect(s.sensitivity == "strict" && AppCleanerSession.sensitivities.map(\.value) == ["strict", "enhanced", "deep"], "strict matching is the default")
func payload(_ object: [String: Any]?) -> String {
    object.map { String(data: try! JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]), encoding: .utf8)! } ?? "nil"
}
func rescan() -> String {
    let sent = payload(s.beginScan(example))
    expect(s.busy == .scan && s.scan == nil && s.beginScan(example) == nil, "scanning is not re-entrant")
    s.finishScan(json(scan), app: example)
    return sent
}
expect(rescan() == #"{"path":"\/Applications\/Example.app","search_text_content":false,"sensitivity":"strict"}"#, "strict scan payload")
expect(s.engineLine?.text == "Pearcleaner 规则 · 严格 · 7724df71" && s.engineLine?.tip == "Pearcleaner · " + revision,
       "scan results identify the rule engine and revision")
s.setSensitivity("enhanced")
expect(s.sensitivityNote == "增加名称的部分匹配，请核实文件归属。", "matching scope note")
s.setSearchTextContent(true)
expect(!s.searchTextContent && rescan().contains(#""sensitivity":"enhanced""#), "enhanced matching cannot enable content-index search")
s.setSensitivity("deep")
expect(!s.searchTextContent && rescan().contains(#""search_text_content":false,"sensitivity":"deep""#), "deep matching does not implicitly enable content-index search")
s.setSearchTextContent(true)
expect(rescan().contains(#""search_text_content":true,"sensitivity":"deep""#), "deep matching can enable content-index search")
s.setSensitivity("strict")
expect(!s.searchTextContent, "leaving deep mode clears content-index permission")
s.setSensitivity("bogus")
expect(s.sensitivity == "strict", "unknown matching scopes fall back to strict")
scan["engine"] = "Pearcleaner"; scan["engine_revision"] = revision; scan["sensitivity"] = "strict"
expect(rescan().contains(#""search_text_content":false"#) && s.engineLine?.text == "Pearcleaner 规则 · 严格 · 7724df71",
       "legacy engine strings and top-level revisions remain readable")

// ───── 默认选择、合计与说明 ─────
expect(s.appPath == example.path && s.sizeText(for: example) == "4096 B", "scanned application remembers its bundle size")
expect(s.selected == ["app", "cache"], "shared, protected and unselectable files never default-select")
let items = s.items
expect(items[1].sizeText(s.formatBytes) == "至少 4096 B" && items[0].sizeText(s.formatBytes) == "4096 B", "partial row sizes show a lower bound")
expect(s.selectionText == "已选 2 项 · 至少 8192 B", "selected totals preserve partial-size status")
expect(s.overview.found == "找到 6 项，至少 20480 B" && s.overview.shown == "按关联证据排列", "scan totals preserve partial-size status")
expect(s.notes.contains { $0.contains("仅为已统计到的下限") } && s.notes.contains("一个位置没有访问权限")
       && s.notes.contains { $0.contains("不是完整结果") } && s.notes.contains { $0.contains("仅查询本机 Spotlight 已有索引") }
       && s.notes.contains { $0.contains("不读取文档内容") }, "scan notes list scope, privacy, warnings and truncation")
expect(!items[3].isSelectable && !items[4].isSelectable && !items[5].isSelectable, "shared, protected and view-only rows cannot be selected")
expect(items[3].label == "共享项目 · 保留" && items[4].label == "受保护" && items[5].label == "仅供查看" && items[0].label == "", "row labels")
expect(items[0].confidenceText == "高", "confidence wording")
s.setSelected(items[3], true); s.setSelected(items[4], true); s.setSelected(items[5], true)
expect(s.selected == ["app", "cache"] && !s.isSelected(items[3]), "unselectable rows ignore selection requests")
s.fileSearch = "cache"
expect(s.search == "org.example" && s.visibleItems.map(\.id) == ["cache", "nested"], "file search filters names and paths")
expect(s.selected.count == 2 && s.overview.shown == "显示 2 / 6 项", "filtering does not change selection")
s.fileSearch = ""
expect(s.kinds == ["应用", "缓存"], "kinds are listed in order of appearance")
s.setCategory("缓存")
expect(s.visibleItems.count == 5, "kind filters scope the file list")
s.setCategory("不存在")
expect(s.category == "all" && s.visibleItems.count == 6, "unknown kinds fall back to all files")
expect(s.selectAll.state == .mixed && s.selectAll.enabled, "select-all is mixed when some rows are selected")
s.toggleSelectAll()
expect(s.selected == ["app", "cache", "nested"] && s.selectAll.state == .on, "select-all excludes protected and shared files")
expect(AppCleanerSession.selectionBytes(Array(items[0..<3])) == 8192, "parent/child size is not counted twice")
let complete = AppCleanerItem(file("complete"))!
expect(AppCleanerSession(formatBytes: s.formatBytes, displayPath: s.displayPath).sizeText([complete]) == "4096 B",
       "complete totals do not display a lower-bound marker")
expect(s.sizeText([AppCleanerItem(file("parent", ["path": "/fixture/parent"]))!,
                   AppCleanerItem(file("child", ["path": "/fixture/parent/child", "size_partial": true]))!]) == "4096 B",
       "a complete counted parent supersedes the uncounted partial child")
s.toggleSelectAll()
expect(s.selected.isEmpty && s.selectAll.state == .off && s.beginTrash() == nil, "select-all toggles off; nothing selected means nothing to trash")
s.toggleSelectAll()
s.setExpanded(items[1], true)
expect(s.expanded == ["cache"], "expanded rows are remembered")

// ───── AI 建议：分页、忽略未知标识、不改变选择 ─────
let before = s.selected
expect(s.aiButton.title == "AI 深度建议" && s.aiButton.enabled, "AI button is available after a scan")
expect(s.beginAI() && s.busy == .ai && s.aiButton.title == "停止 AI 分析" && s.aiButton.enabled, "AI analysis starts")
expect(!s.beginAI() && s.beginScan(example) == nil && s.beginTrash() == nil, "nothing else starts during AI analysis")
s.setSelected(items[0], false)
expect(s.selected == before, "selection is locked during AI analysis")
var offsets: [Int] = []
func respond(_ offset: Int) -> [String: Any] {
    json(["ok": true, "summary": "应用归属建议",
          "suggestions": [["id": offset == 0 ? "cache" : "app", "verdict": "keep", "reason": "请核实数据用途", "impact": "可能丢失设置"],
                          ["id": "invented", "verdict": "safe"]],
          "next_offset": offset == 0 ? 3 : NSNull(), "analyzed_count": 1, "total_count": 6, "model": "fixture"])
}
while let request = s.nextAIRequest {
    expect(request["scan_id"] as? String == "fixture-scan" && request["limit"] as? Int == 20, "AI requests carry the snapshot id and a page size")
    let offset = request["offset"] as! Int
    offsets.append(offset)
    expect(s.applyAI(respond(offset)), "AI page \(offset) accepted")
}
s.finishAI(completed: true)
expect(s.selected == before, "AI results never change selection")
expect(s.suggestions.count == 2 && offsets == [0, 3], "unknown IDs from the model are ignored")
expect(s.suggestions["cache"]?.label == "AI：建议保留" && s.suggestions["cache"]?.impact == "可能丢失设置", "AI verdict wording")
expect(s.busy == .none && s.aiOffset == nil && s.status.isEmpty && s.aiButton.title == "重新分析 AI 建议", "analysis completes")
expect(s.aiSummary?.title == "AI 建议 · 已分析 2 / 6 项" && s.aiSummary?.summary == "应用归属建议"
       && s.aiSummary?.footer == "fixture · 选择保持不变，请结合证据确认。", "AI summary")
// 停止：等正在进行的这一批返回并保留结果，之后可以从下一页继续
expect(s.beginAI() && s.suggestions.isEmpty && s.aiSummary == nil && s.nextAIRequest?["offset"] as? Int == 0, "re-analysis starts over")
s.stopAI()
expect(s.aiButton.title == "正在停止…" && !s.aiButton.enabled && s.nextAIRequest == nil, "stop waits for the request in flight")
expect(s.applyAI(json(["ok": true, "suggestions": [["id": "cache", "verdict": "safe"]], "next_offset": 3, "total_count": 6])), "in-flight page is kept")
s.finishAI(completed: true)
expect(s.aiOffset == 3 && s.suggestions.count == 1 && s.status == "AI 分析已停止，保留 1 项建议，可继续分析。"
       && s.aiButton.title == "继续 AI 深度建议", "stopped analysis can be continued")
expect(s.beginAI() && s.status.isEmpty && s.nextAIRequest?["offset"] as? Int == 3, "analysis continues from the next page")
expect(s.applyAI(json(["ok": true, "suggestions": [["id": "app", "verdict": "bogus"]], "next_offset": NSNull(), "total_count": 6])), "last page accepted")
s.finishAI(completed: true)
expect(s.aiOffset == nil && s.suggestions.count == 2 && s.suggestions["app"]?.label == "AI：需核实", "unknown verdicts read as caution")
// 出错与无效分页
expect(s.beginAI() && !s.applyAI(json(["ok": false, "error": "接口返回 401"])), "AI failure stops the analysis")
s.finishAI(completed: false)
expect(s.error == "接口返回 401" && s.busy == .none && s.status.isEmpty, "AI failure is reported")
for bad: Any in [0, 7, 1.5, "3", true] {
    expect(s.beginAI() && !s.applyAI(json(["ok": true, "suggestions": [[String: Any]](), "next_offset": bad])), "invalid next offset \(bad) refused")
    s.finishAI(completed: false)
    expect(s.error == "AI 分析分页无效，请重新扫描后重试。", "invalid paging is reported")
}

// ───── 移到废纸篓：只带标识；取消、部分成功 ─────
var request = s.beginTrash()
expect(request?.scanID == "fixture-scan" && request?.ids == ["app", "cache", "nested"] && s.busy == .trash && s.error.isEmpty,
       "trash requests contain snapshot IDs, not paths")
expect(s.beginTrash() == nil && s.beginScan(example) == nil && !s.beginAI(), "nothing else starts while trashing")
s.finishTrash(json(["ok": false, "cancelled": true, "removed": [String](), "errors": [String]()]))
expect(s.items.count == 6 && s.status == "已取消，文件保持原样。" && s.error.isEmpty && s.busy == .none, "cancel preserves results")
s.setCategory("缓存")
request = s.beginTrash()
s.finishTrash(json(["ok": false, "removed": ["/fixture/cache"], "errors": [["path": "/Applications/Example.app", "error": "应用正在运行"]]]))
expect(!s.items.contains { $0.id == "cache" || $0.id == "nested" } && s.items.count == 4, "partial success removes successful parent and nested rows")
expect(s.error == "/Applications/Example.app：应用正在运行" && s.status == "已将 1 项移到废纸篓。清倒废纸篓后才会释放空间。", "partial result texts")
expect(s.selected == ["app"] && s.suggestions["cache"] == nil && s.apps?.count == 2, "removed rows leave the selection and suggestions")
expect(s.aiButton.title == "重新扫描后分析 AI" && !s.aiButton.enabled && !s.beginAI(), "metadata analysis requires a fresh scan after files move")
expect(s.category == "缓存" && s.kinds == ["应用", "缓存"], "a kind that still has rows stays selected")
_ = s.beginTrash()
s.finishTrash(json(["ok": true, "removed": ["/Applications/Example.app"], "errors": [String](), "message": "所选项目已移到废纸篓。"]))
expect(s.apps?.map(\.path) == ["/System/Applications/Notes.app"] && s.error.isEmpty && s.items.count == 3, "a trashed application leaves the list")
_ = s.beginScan(example); s.finishScan(json(scan), app: example)
_ = s.beginTrash()
s.finishTrash(json(["ok": false]))
expect(s.error == "移到废纸篓失败，请重新扫描后重试。", "failures without details still explain what to do")
_ = s.beginTrash()
s.finishTrash(json(["ok": false, "error": "正在扫描或执行维护，请稍后重试。"]))
expect(s.error == "正在扫描或执行维护，请稍后重试。" && s.items.count == 6, "refusals keep the results")
scan["items"] = [file("only", ["default_selected": true])]
_ = s.beginScan(example); s.finishScan(json(scan), app: example)
expect(s.emptyResult.title == "未发现关联文件" || !s.items.isEmpty, "non-empty scan")
_ = s.beginTrash()
s.finishTrash(json(["ok": true, "removed": ["/fixture/only"], "errors": [String]()]))
expect(s.items.isEmpty && s.emptyResult.title == "所选项目已处理" && s.emptyResult.text == "文件已移到废纸篓，可从废纸篓恢复。", "emptied results explain where files went")

// ───── 扫描失败、取消与清单读取失败 ─────
_ = s.beginScan(example)
s.finishScan(json(["ok": false, "error": "请选择已安装应用列表中的应用。"]), app: example)
expect(s.scan == nil && s.error == "请选择已安装应用列表中的应用。" && s.busy == .none, "scan failure is reported")
_ = s.beginScan(example)
s.finishScan(json(["ok": false]), app: example)
expect(s.error == "扫描失败", "scan failure without details")
_ = s.beginScan(example)
s.cancelScan()
expect(s.busy == .none && s.scan == nil && s.appPath.isEmpty && s.status == "已取消扫描。" && s.error.isEmpty, "a cancelled scan returns to the idle state")
scan["items"] = [[String: Any]]()
_ = s.beginScan(example); s.finishScan(json(scan), app: example)
expect(s.items.isEmpty && s.emptyResult.title == "未发现关联文件" && s.overview.found == "找到 0 项，约 0 B" && !s.aiButton.enabled, "empty scan result")
expect(s.beginLoad(refresh: true), "refresh reloads the list")
s.finishLoad(json(["ok": false, "error": "列表读取失败"]))
expect(s.listError == "列表读取失败" && s.apps?.count == 1 && !s.needsInitialLoad, "list failure keeps the previous list and does not retry by itself")
expect(s.beginLoad(refresh: true), "refresh after a failure")
s.finishLoad(json(["ok": false]))
expect(s.listError == "读取应用列表失败", "list failure without details")
print("application search, matching modes, scan selection, AI paging, protected items and trash results passed")
'''


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('swiftc'), 'requires the macOS Swift compiler')
class NativeApplicationCleanerSessionTests(unittest.TestCase):
    def test_selection_totals_ai_paging_and_trash_results(self):
        self.assertNotIn('import AppKit', MODEL.read_text(), 'the page logic must stay independent of the UI')
        (ROOT / '.build').mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='macpulse-native-compiler-') as compiler_dir:
            swift = Path(compiler_dir) / 'main.swift'
            swift.write_text(HARNESS)
            binary = Path(compiler_dir) / 'session'
            compile_result = subprocess.run(['swiftc', '-swift-version', '5', '-module-cache-path', str(ROOT / '.build/module-cache'),
                                             str(MODEL), str(swift), '-o', str(binary)], capture_output=True, text=True, timeout=180)
            self.assertEqual(compile_result.returncode, 0, compile_result.stderr)
            run_result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
            self.assertEqual(run_result.returncode, 0, run_result.stderr)
            self.assertIn('protected items and trash results passed', run_result.stdout)


if __name__ == '__main__':
    unittest.main()
