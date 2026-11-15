// 缓存清理页的纯逻辑：清理项的分组、排序与合计（含删除之后的口径）、“已删除但仍占用”的数据、AI 规则建议的解析与文字。

import Foundation

private func hint(_ path: String, _ kb: Double, _ title: String = "", category: String = "") -> ReportHint {
    ReportHint(path: path, kb: kb, title: title.isEmpty ? (path as NSString).lastPathComponent : title, advice: "", category: category)
}

func runCleanupTests() {
    test("缓存清理：按分类分组，顺序同设置里的规则分组") {
        let hints = [
            hint("/a/x", 300, category: "包管理器"), hint("/a/y", 200, category: "系统与个人"), hint("/a/z", 100, category: ""),
            hint("/a/w", 90, category: "新分类"), hint("/a/v", 80, category: "包管理器"), hint("/a/u", 70, category: "Xcode"),
        ]
        let groups = CleanupModel.groups(hints)
        expectEqual(groups.map(\.category), ["系统与个人", "包管理器", "Xcode", "新分类", "其他"], "没见过的分类排在“其他”之前，空分类归入“其他”")
        expectEqual(groups[1].hints.map(\.path), ["/a/x", "/a/v"], "组内保持原顺序")
        expectEqual(groups.reduce(0) { $0 + $1.hints.count }, hints.count, "每一项都分到了组里")
        expectEqual(CleanupModel.groups([]).count, 0)
    }

    test("缓存清理：组内按名称或大小排序") {
        let items = [hint("/s/b", 10, "beta"), hint("/s/a", 30, "alpha"), hint("/s/c", 20, "node_modules"), hint("/s/d", 20, "node_modules")]
        expectEqual(CleanupModel.sorted(items, by: "size", ascending: false).map(\.path), ["/s/a", "/s/c", "/s/d", "/s/b"], "大小相同的按路径")
        expectEqual(CleanupModel.sorted(items, by: "size", ascending: true).map(\.path), ["/s/b", "/s/c", "/s/d", "/s/a"])
        expectEqual(CleanupModel.sorted(items, by: "name", ascending: true).map(\.path), ["/s/a", "/s/b", "/s/c", "/s/d"], "同名的按路径")
        expectEqual(CleanupModel.sorted(items, by: "name", ascending: false).map(\.path), ["/s/c", "/s/d", "/s/b", "/s/a"])
    }

    test("缓存清理：合计去重，口径与扫描数据一致") {
        let caches = hint("/u/Library/Caches", 3000), brew = hint("/u/Library/Caches/Homebrew", 2000)
        let downloads = hint("/u/Library/Caches/Homebrew/downloads", 500), npm = hint("/u/.npm", 100)
        let nested = [caches, brew, downloads, npm]
        expectEqual(CleanupModel.remaining(nested).bytes, 3100 * 1024, "嵌套的只计最外层")
        expectEqual(CleanupModel.remaining(nested).bytes, ReportData.totalBytes(nested.map { ($0.path, $0.kb) }))
        expectEqual(CleanupModel.remaining(nested).count, 4)
        expectEqual(CleanupModel.remaining([brew, brew]).bytes, 2000 * 1024, "同一路径只计一次")
        expectEqual(CleanupModel.remaining([hint("/u/ab", 100), hint("/u/a", 50)]).bytes, 150 * 1024, "名字有相同前缀的兄弟目录不算嵌套")
        expectEqual(CleanupModel.remaining([]).count, 0)
    }

    test("缓存清理：删除之后的项目数与合计") {
        let caches = hint("/u/Library/Caches", 3000), brew = hint("/u/Library/Caches/Homebrew", 2000)
        let downloads = hint("/u/Library/Caches/Homebrew/downloads", 500), npm = hint("/u/.npm", 100)
        let nested = [caches, brew, downloads, npm]
        var result = CleanupModel.remaining(nested, deleted: [brew, downloads])
        expectEqual(result.count, 2)
        expectEqual(result.bytes, (3000 - 2000 + 100) * 1024, "删除子目录（连同里面的项目）：从包含它的项目里扣除一次")
        result = CleanupModel.remaining(nested, deleted: [downloads])
        expectEqual(result.count, 3)
        expectEqual(result.bytes, (3000 - 500 + 100) * 1024, "只删最里层")
        result = CleanupModel.remaining(nested, deleted: [caches, brew, downloads])
        expectEqual(result.count, 1)
        expectEqual(result.bytes, 100 * 1024, "删除最外层")
        expectEqual(CleanupModel.remaining([caches], deleted: [brew]).bytes, 1000 * 1024, "分类小计：别的分类里被删除的子目录也要扣除")
        expectEqual(CleanupModel.remaining([brew, downloads, npm], deleted: [brew, downloads]).bytes, 100 * 1024, "分类小计：本分类里删除的不再计入")
        expectEqual(CleanupModel.remaining([hint("/u/a", 100)], deleted: [hint("/u/a/b", 500)]).bytes, 0, "扣除后不会变成负数")
        expectEqual(CleanupModel.remaining([hint("/u/a", 100)], deleted: [hint("/u/ab", 50)]).bytes, 100 * 1024, "删除名字有相同前缀的兄弟目录不扣除")
    }

    test("缓存清理：数量说明、空状态与门槛") {
        expectEqual(CleanupModel.caption(count: 9, bytes: 18.47e9, minimumMB: 100), "9 项 · 约 18.5 GB · 不小于 100 MB")
        expectEqual(CleanupModel.caption(count: 0, bytes: 0, minimumMB: 62.5), "0 项 · 不小于 62.5 MB")
        expectEqual(CleanupModel.groupSummary(count: 4, bytes: 15.85e9), "4 项 · 约 15.8 GB")
        expectEqual(CleanupModel.groupSummary(count: 0, bytes: 0), "0 项")
        expectEqual(CleanupModel.emptyText(minimumMB: 100), "未发现大于 100 MB 的常见可清理项")
        expectEqual(CleanupModel.minimumMB(["cleanup_min_mb": 250], ["cleanup_min_mb": 100]), 250, "先取生成数据时的设置")
        expectEqual(CleanupModel.minimumMB([:], ["cleanup_min_mb": 80.5]), 80.5)
        expectEqual(CleanupModel.minimumMB([:], ["cleanup_min_mb": 0]), 100)
        expect(CleanupModel.tip(rules: 32).hasPrefix("按 32 条清理规则识别常见应用和开发工具的缓存位置，规则在本地匹配，不联网，可在「设置 → 清理规则」中修改。能否删除请看「AI 建议」。"))
        expect(CleanupModel.tip(rules: 0).hasPrefix("按清理规则识别"), "规则数未知时不留空格")
    }

    test("缓存清理：公共保护规则漏掉的系统目录由页面补上") {
        expect(CleanupModel.isSystemManaged("/private/var/folders"))
        expect(CleanupModel.isSystemManaged("/System/Volumes/Data/System/Library/AssetsV2"))
        expect(!CleanupModel.isSystemManaged("/usr/local/Cellar"))
        expect(!CleanupModel.isSystemManaged("/Users/x/Library/Caches"))
        let hints = [hint("/private/var/folders", 1), hint("/Users/x/.npm", 1), hint("/System/Library/Foo", 1)]
        expectEqual(CleanupModel.unguardedSystemPaths(hints) { $0.hasPrefix("/System/") }, ["/var/folders"], "只补漏掉的，路径按标准化后的写法")
        expectEqual(CleanupModel.unguardedSystemPaths(hints) { _ in true }, [], "公共规则已经拦住时不重复处理")
    }

    test("缓存清理：已删除但仍占用的数据") {
        var apps: [[String: Any]] = [
            ["name": "Helper", "system": true, "size": 79_693_637, "files": 9, "shared": 11_257_669],
            ["name": "Weather", "system": false, "size": 33_430_808, "files": 4, "shared": 22_600_984],
            ["name": "NeteaseMusic", "system": false, "size": 15_564_304, "files": 3, "shared": 72_984],
            ["name": "Tiny", "system": false, "size": 900_000, "files": 1, "shared": 0],
        ]
        for index in 0..<14 { apps.append(["name": "App\(index)", "system": false, "size": 2_000_000 - index, "files": 1, "shared": 0]) }
        let parsed = try require(OpenDeleted(["ts": 1_794_770_279, "total": 315_965_512, "count": 198, "apps": apps]))
        expectEqual(parsed.count, 198)
        expectEqual(parsed.listed.count, 12, "列表最多 12 个")
        expect(!parsed.listed.contains { $0.name == "Tiny" }, "不足 1 MB 的程序不列出")
        expectEqual(parsed.apps[0].release, "重启或注销后释放")
        expectEqual(parsed.apps[1].release, "多个程序共用，重启电脑后释放")
        expectEqual(parsed.apps[2].release, "重新打开 NeteaseMusic")
        expect(!parsed.isNegligible)
        expect(parsed.caption.hasPrefix("198 个文件 · 约 316 MB · 统计于 "), parsed.caption)
        let none: [[String: Any]] = []
        expectEqual(OpenDeleted(["ts": 1, "total": 999_999, "count": 2, "apps": none])?.isNegligible, true, "不足 1 MB 视为没有")
        expect(OpenDeleted(nil) == nil)
        let older = OpenDeleted(["ts": 100, "total": 1, "count": 1, "apps": none]), newer = OpenDeleted(["ts": 200, "total": 2, "count": 2, "apps": none])
        expectEqual(OpenDeleted.newer(older, newer)?.ts, 200)
        expectEqual(OpenDeleted.newer(newer, older)?.ts, 200)
        expectEqual(OpenDeleted.newer(nil, older)?.ts, 100)
        expect(OpenDeleted.newer(nil, nil) == nil)
    }

    test("缓存清理：AI 规则建议的解析与文字") {
        let suggested: [[String: Any]] = [
            ["path": "~/Library/Caches/foo", "name": "Foo 缓存", "category": "应用", "note": "退出后删除", "reason": "可重建", "source": "ai",
             "hits": 2, "kb": 1_500_000, "examples": ["/Users/x/Library/Caches/foo"]],
            ["path": "", "name": "无路径"], ["name": "缺路径"], ["path": "*/dist", "name": "构建产物"],
        ]
        let list = RuleSuggestion.list(["ok": true, "candidates": 23, "suggestions": suggested])
        expectEqual(list.count, 2, "缺路径或名称的建议被丢弃")
        expectEqual(list[0].matchText, "新增规则 · 识别 2 个文件夹")
        expectEqual(list[1].category, "其他", "没有分类时归入“其他”")
        expectEqual(list[0].payload["source"] as? String, "ai", "原始内容原样保留，交回后端")
        expectEqual(RuleSuggestText.selection(picked: 0, total: 5), "请勾选要保留的规则。")
        expectEqual(RuleSuggestText.selection(picked: 2, total: 5), "将新增 2 条规则，跳过 3 条。")
        expectEqual(RuleSuggestText.applyTitle(picked: 2), "保留并应用 2 条规则")
        expectEqual(RuleSuggestText.applied(added: 2, skipped: 3), "已新增 2 条清理规则，跳过 3 条；存储清理正在更新")
        expectEqual(RuleSuggestText.applyFailed(nil), "应用失败：请重试")
        expectEqual(RuleSuggestText.applyFailed("规则最多 300 条"), "应用失败：规则最多 300 条")
        expectEqual(RuleSuggestText.emptyDetail(candidates: 0), "没有未被规则覆盖的较大项目。")
        expectEqual(RuleSuggestText.emptyDetail(candidates: 7), "已检查 7 个较大的项目，均不适合生成清理规则。")
        expectEqual(RuleSuggestText.subtitle(minimumMB: 100), "根据上一次扫描，分析不小于 100 MB、尚未被规则覆盖的项目")
    }
}
