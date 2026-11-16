// 性能监控 · 应用分栏：磁盘读写、网络排行的汇总与说明文字。

import Foundation

private func process(_ name: String, pid: pid_t, app: String? = nil, read: Double? = nil, write: Double? = nil,
                     down: Double? = nil, up: Double? = nil) -> ProcessRow {
    ProcessRow(pid: pid, start: "\(pid):0", name: name, appPath: app, appName: app.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension },
               cpu: 1, memory: 1e6, diskRead: read, diskWrite: write, netIn: down, netOut: up)
}

func runPerformanceAppsTests() {
    test("菜单栏拖放：跨区插到指定卡片前面、拖到末尾、同区重排；结果按显示区 → 轮播区 → 不显示区分组") {
        typealias Z = PerfPreferences.Zone
        let order = ["mem", "cpu", "sensors", "net", "disk", "gpu", "battery"]
        let zones: [String: Z] = ["mem": .main, "cpu": .main, "sensors": .main, "net": .cycle, "disk": .cycle, "gpu": .hidden, "battery": .hidden]
        // 把 GPU 从不显示区拖到显示区，放在 CPU 前面
        expectEqual(PerfPreferences.arranged(order, zones: zones, moving: "gpu", to: .main, before: "cpu"),
                    ["mem", "gpu", "cpu", "sensors", "net", "disk", "battery"])
        // 拖到轮播区末尾（before 为 nil）
        expectEqual(PerfPreferences.arranged(order, zones: zones, moving: "mem", to: .cycle, before: nil),
                    ["cpu", "sensors", "net", "disk", "mem", "gpu", "battery"])
        // 同一区内重排：把温度挪到最前
        expectEqual(PerfPreferences.arranged(order, zones: zones, moving: "sensors", to: .main, before: "mem"),
                    ["sensors", "mem", "cpu", "net", "disk", "gpu", "battery"])
        // before 指向自己或别的区里的卡片：放到目标区末尾
        expectEqual(PerfPreferences.arranged(order, zones: zones, moving: "cpu", to: .main, before: "cpu"),
                    ["mem", "sensors", "cpu", "net", "disk", "gpu", "battery"])
        expectEqual(PerfPreferences.arranged(order, zones: zones, moving: "cpu", to: .hidden, before: "net"),
                    ["mem", "sensors", "net", "disk", "gpu", "battery", "cpu"])
        // 原来的顺序混在一起时也按区分组，各区内部保持原来的先后
        let mixed = ["net", "mem", "gpu", "cpu"]
        let mixedZones: [String: Z] = ["net": .cycle, "mem": .main, "gpu": .hidden, "cpu": .main]
        expectEqual(PerfPreferences.arranged(mixed, zones: mixedZones, moving: "gpu", to: .cycle, before: "net"), ["mem", "cpu", "gpu", "net"])
    }

    test("温度曲线选择：默认全部；点击切换单项；⌥ 点击只看一项；只剩一项时再点恢复全部") {
        let all = TemperatureSelection.all
        expectEqual(all, ["cpu", "gpu", "ssd", "battery"])
        expectEqual(TemperatureSelection.decode(nil), all)
        expectEqual(TemperatureSelection.decode("cpu"), ["cpu"])                 // 旧的单选值是 "cpu" 这种形式，也能读
        expectEqual(TemperatureSelection.decode("bogus,,"), all)
        var shown = TemperatureSelection.toggle(all, key: "gpu", solo: false)
        expectEqual(shown, ["cpu", "ssd", "battery"])
        shown = TemperatureSelection.toggle(shown, key: "gpu", solo: false)
        expectEqual(shown, all)
        shown = TemperatureSelection.toggle(all, key: "ssd", solo: true)
        expectEqual(shown, ["ssd"])
        expectEqual(TemperatureSelection.toggle(shown, key: "ssd", solo: false), all)
        expectEqual(TemperatureSelection.toggle(shown, key: "ssd", solo: true), all)
        expectEqual(TemperatureSelection.toggle(shown, key: "cpu", solo: false), ["ssd", "cpu"])
        expectEqual(TemperatureSelection.toggle(all, key: "unknown", solo: false), all)
        expectEqual(TemperatureSelection.encode(["battery", "cpu"]), "cpu,battery")
        expectEqual(TemperatureSelection.decode(TemperatureSelection.encode(["gpu", "ssd"])), ["gpu", "ssd"])
    }

    test("应用排行：同一 App 的辅助进程合并计入，按读写合计从大到小") {
        let rows = [
            process("Browser", pid: 10, app: "/Applications/Browser.app", read: 1_000, write: 2_000),
            process("Browser Helper", pid: 11, app: "/Applications/Browser.app", read: 500, write: 0),
            process("Editor", pid: 20, app: "/Applications/Editor.app", read: 5_000, write: 100),
            process("backupd", pid: 30, read: 0, write: 9_000),
        ]
        let entries = AppRanking.entries(rows, kind: .disk)
        expectEqual(entries.map(\.name), ["backupd", "Editor", "Browser"])
        expectEqual(entries.map(\.key), ["process:backupd", "/Applications/Editor.app", "/Applications/Browser.app"])
        let browser = try require(entries.last)
        expectEqual(browser.processes, 2)
        expectEqual(browser.measured, 2)
        expectClose(browser.first, 1_500)
        expectClose(browser.second, 2_000)
        expectClose(browser.total, 3_500)
    }

    test("应用排行：没有读数的进程不当成 0，整个应用都没有读数时排在最后") {
        let rows = [
            process("Quiet", pid: 1, app: "/Applications/Quiet.app"),                          // 没有读数
            process("Partial", pid: 2, app: "/Applications/Partial.app", read: 10),             // 只有读取
            process("Partial Helper", pid: 3, app: "/Applications/Partial.app"),                // 没有读数
            process("Zero", pid: 4, app: "/Applications/Zero.app", read: 0, write: 0),
            process("Broken", pid: 5, app: "/Applications/Broken.app", read: .nan, write: .infinity),
        ]
        let entries = AppRanking.entries(rows, kind: .disk)
        expectEqual(entries.map(\.name), ["Partial", "Zero", "Broken", "Quiet"], "有读数的在前；0 也是读数；非有限数当作没有读数")
        let partial = try require(entries.first)
        expectEqual(partial.processes, 2)
        expectEqual(partial.measured, 1)
        expectClose(partial.first, 10)
        expect(partial.second == nil, "写入没有任何读数时保持为空")
        expectClose(partial.total, 10)
        expect(entries[2].total == nil && entries[3].total == nil)
        expectEqual(entries[2].measured, 0)
    }

    test("应用排行：网络排行取下载与上传；合计相同时按名称排列") {
        let rows = [
            process("b", pid: 1, read: 9e9, down: 100, up: 50),
            process("a", pid: 2, down: 50, up: 100),
            process("c", pid: 3, down: 1, up: 1),
        ]
        let entries = AppRanking.entries(rows, kind: .network)
        expectEqual(entries.map(\.name), ["a", "b", "c"], "合计都是 150 时按名称；磁盘读数不影响网络排行")
        expectClose(entries[0].first, 50)
        expectClose(entries[0].second, 100)
        expect(AppRanking.entries([], kind: .network).isEmpty)
    }

    test("应用排行：说明文字区分“还没统计”和“读不到”") {
        func snapshot(disk: Bool = true, net: Bool, reason: String = "") -> ProcessSnapshot {
            ProcessSnapshot(sampledAt: 0, rows: [], diskSupported: disk, netSupported: net, gpuSupported: false, netReason: reason)
        }
        let measured = [AppRanking.Entry(key: "k", name: "n", appPath: nil, processes: 3, first: 1, second: 2, measured: 2)]
        let unmeasured = [AppRanking.Entry(key: "k", name: "n", appPath: nil, processes: 3, first: nil, second: nil, measured: 0)]
        expectEqual(PerformanceAppsView.rankingStatus(snapshot(net: false, reason: "未采集按进程网络流量"), kind: .network, entries: unmeasured, off: []),
                    "正在统计各应用的网络流量…", "切换过来之前的那一轮没有读网络")
        expectEqual(PerformanceAppsView.rankingStatus(snapshot(net: false, reason: "无法读取按进程网络计数，系统服务不可用或权限受限"), kind: .network,
                                                      entries: unmeasured, off: []),
                    "无法读取按进程网络计数，系统服务不可用或权限受限")
        expectEqual(PerformanceAppsView.rankingStatus(snapshot(net: true), kind: .network, entries: measured, off: []),
                    "1 个应用 · 2 个进程提供网络读数 · 按收发合计排序 · 每 3 秒更新")
        expectEqual(PerformanceAppsView.rankingStatus(snapshot(net: true), kind: .network, entries: measured, off: ["net"]), "开启网络监控后查看网络排行。")
        expectEqual(PerformanceAppsView.rankingStatus(snapshot(disk: false, net: true), kind: .disk, entries: measured, off: []), "当前权限无法读取进程磁盘统计。")
        expectEqual(PerformanceAppsView.rankingStatus(snapshot(net: true), kind: .disk, entries: unmeasured, off: []), "正在统计各应用的磁盘读写…")
        expectEqual(PerformanceAppsView.rankingStatus(snapshot(net: true), kind: .disk, entries: measured, off: ["disk"]), "开启磁盘监控后查看读写排行。")
        expectEqual(PerformanceAppsView.rankingStatus(snapshot(net: true), kind: .disk, entries: measured, off: []),
                    "1 个应用 · 2 个进程提供读写读数 · 按读写合计排序 · 每 3 秒更新")
    }

    test("应用排行：看网络排行时才按进程统计网络流量") {
        let preferences = MonitorPreferences([:])
        let lists = preferences.samplingDemand(for: Attention(livePage: true, processLists: true))
        let network = preferences.samplingDemand(for: Attention(livePage: true, processLists: true, networkProcesses: true))
        expectEqual(network.processInterval, 3)
        expectEqual(network.processNetworkInterval, 3, "网络排行可见：每 3 秒读一次")
        expect(lists.processNetworkInterval != 3, "其他视图不按页面节奏读取网络流量")
    }
}
