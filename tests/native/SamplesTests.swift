// 采样数据类型：按应用汇总、排行、GPU 汇总与温度取值。
// 历史记录、告警和界面都直接使用这些汇总结果，所以“没有读数”与“读数为 0”的区别要在这里守住。

import Foundation

private func row(_ pid: pid_t, _ name: String, app: String? = nil, appName: String? = nil, cpu: Double? = nil, memory: Double = 0,
                 disk: (read: Double?, write: Double?) = (nil, nil), net: (incoming: Double?, outgoing: Double?) = (nil, nil),
                 gpu: Double? = nil) -> ProcessRow {
    ProcessRow(pid: pid, start: "100:\(pid)", name: name, appPath: app, appName: appName, cpu: cpu, memory: memory,
               diskRead: disk.read, diskWrite: disk.write, netIn: net.incoming, netOut: net.outgoing, gpuMs: gpu)
}

private func snapshot(_ rows: [ProcessRow]) -> ProcessSnapshot {
    ProcessSnapshot(sampledAt: 1000, rows: rows, diskSupported: true, netSupported: true, gpuSupported: true, netReason: "")
}

func runSamplesTests() {
    test("Samples：同一应用的进程合并成一组，CPU、内存、磁盘、网络分别相加") {
        let safari = "/Applications/Safari.app"
        let groups = snapshot([
            row(10, "Safari", app: safari, appName: "Safari 浏览器", cpu: 10, memory: 500e6, disk: (1e6, 2e6), net: (3000, 4000)),
            row(11, "com.apple.WebKit.WebContent", app: safari, appName: "Safari 浏览器", cpu: 5.5, memory: 300e6, net: (1000, 0)),
            row(20, "python3", cpu: 1, memory: 50e6),
            row(21, "python3", cpu: 2, memory: 60e6),
        ]).groups
        expectEqual(groups.count, 2)

        let app = try require(groups[safari], "应用按应用包的路径分组")
        expectEqual(app.key, safari)
        expectEqual(app.appPath, safari)
        expectEqual(app.name, "Safari 浏览器")
        expectEqual(app.rows.map(\.pid), [10, 11])
        expectClose(app.cpu, 15.5)
        expectClose(app.memory, 800e6)
        expectClose(app.disk, 3e6, "只有一个进程有磁盘读数")
        expectClose(app.network, 8000)

        // 不属于任何应用的进程按名称归到一起
        let tool = try require(groups["process:python3"])
        expect(tool.appPath == nil)
        expectEqual(tool.name, "python3")
        expectEqual(tool.rows.count, 2)
        expectClose(tool.cpu, 3)
        expectClose(tool.memory, 110e6)
    }

    test("Samples：没有读数的指标保持为空，不当作 0") {
        let groups = snapshot([
            // 第一次遍历还没有 CPU 基线；磁盘只有读没有写（计数器重置）；网络完全没有采集
            row(30, "fresh", cpu: nil, memory: 10e6, disk: (5e6, nil)),
            row(31, "fresh", cpu: nil, memory: 0),
            // 负数不是有效读数，不能把合计拉低
            row(40, "odd", cpu: -5, memory: -1, disk: (-10, 1), net: (10, 20)),
            row(41, "odd", cpu: 7, memory: 3e6, disk: (2, 3), net: (-30, 5)),
        ]).groups
        let fresh = try require(groups["process:fresh"])
        expect(fresh.cpu == nil, "全部进程都没有 CPU 读数时，合计应为空而不是 0")
        expect(fresh.disk == nil, "读写缺一就没有合计")
        expect(fresh.network == nil)
        expectClose(fresh.memory, 10e6)

        let odd = try require(groups["process:odd"])
        expectClose(odd.cpu, 7)
        expectClose(odd.memory, 3e6)
        expectClose(odd.disk, 5)
        expectClose(odd.network, 30)
    }

    test("Samples：排行按数值从大到小，数值相同按 PID，不包含没有读数的进程") {
        let all = snapshot([
            row(5, "b", cpu: 10, memory: 1e6),
            row(3, "a", cpu: 10, memory: 9e6),
            row(9, "c", cpu: 50, memory: 5e6),
            row(1, "new", cpu: nil, memory: 7e6),
            row(2, "bad", cpu: .nan, memory: 2e6),
            row(7, "idle", cpu: 0, memory: 3e6),
        ])
        expectEqual(all.top({ $0.cpu }, limit: 10).map(\.pid), [9, 3, 5, 7])
        expectEqual(all.top({ $0.cpu }, limit: 2).map(\.pid), [9, 3])
        expectEqual(all.top({ $0.cpu }, limit: 0).map(\.pid), [])
        expectEqual(all.top({ $0.memory }, limit: 3).map(\.pid), [3, 1, 9])
        // 合计类的取值（读 + 写）在缺一项时为空，同样不参与排行
        let io = snapshot([row(1, "a", disk: (10, 5)), row(2, "b", disk: (100, nil)), row(3, "c", disk: (1, 30))])
        expectEqual(io.top({ $0.diskTotal }, limit: 6).map(\.pid), [3, 1])
        expect(snapshot([]).top({ $0.cpu }, limit: 6).isEmpty)
    }

    test("Samples：GPU 时间按应用汇总，没有所属应用的进程各自成组") {
        let apps = snapshot([
            row(1, "Editor", app: "/Applications/Editor.app", appName: "编辑器", gpu: 30),
            row(2, "Editor Helper (GPU)", app: "/Applications/Editor.app", appName: "编辑器", gpu: 12.5),
            row(3, "Player", app: "/Applications/Player.app", appName: "播放器", gpu: 80),
            row(77, "render-tool", gpu: 5),
            row(78, "render-tool", gpu: 1),
            row(4, "Idle", app: "/Applications/Idle.app", gpu: 0),         // 这一秒没有用 GPU：不列出
            row(5, "Unknown", app: "/Applications/Unknown.app", gpu: nil),  // 没有读数：不列出
        ]).gpuApps
        // 用量大的排在前面
        expectEqual(apps.map { $0.group.key }, ["/Applications/Player.app", "/Applications/Editor.app", "pid:77", "pid:78"])
        expectEqual(apps.map { $0.gpuMs }, [80, 42.5, 5, 1])
        expectEqual(apps.map { $0.processes }, [1, 2, 1, 1])
        guard apps.count == 4 else { return }
        expectEqual(apps[1].group.name, "编辑器")
        expectEqual(apps[1].group.rows.map(\.pid), [1, 2])
        expectEqual(apps[2].group.name, "render-tool")
        expect(apps[2].group.appPath == nil)
        expect(snapshot([row(1, "a", gpu: nil)]).gpuApps.isEmpty)
    }

    test("Samples：进程行的标识、所属应用与读写合计") {
        var helper = row(321, "Example Helper (Renderer)", app: "/Applications/Example.app", appName: "Example",
                         disk: (1500, 500), net: (10, 30))
        helper.start = "1700000000:123456"
        // PID 会被复用，加上启动时间才能唯一标识一个进程
        expectEqual(helper.key, "321:1700000000:123456")
        expectEqual(helper.appKey, "/Applications/Example.app")
        expectEqual(helper.displayName, "Example")
        expectClose(helper.diskTotal, 2000)
        expectClose(helper.netTotal, 40)

        let tool = row(9, "rsync", disk: (nil, 500), net: (10, nil))
        expectEqual(tool.appKey, "process:rsync")
        expectEqual(tool.displayName, "rsync")
        expect(tool.diskTotal == nil && tool.netTotal == nil)
    }

    test("Samples：某一组的温度优先用该组的均值，缺失时取组内最高读数") {
        var sensors = SensorSample()
        sensors.temperatures = [
            TemperatureReading(name: "CPU 1", group: "cpu", celsius: 70),
            TemperatureReading(name: "CPU 2", group: "cpu", celsius: 64),
            TemperatureReading(name: "GPU 1", group: "gpu", celsius: 52),
            TemperatureReading(name: "GPU 2", group: "gpu", celsius: 55),
            TemperatureReading(name: "NAND", group: "ssd", celsius: 41),
            TemperatureReading(name: "坏掉的探头", group: "ssd", celsius: .infinity),
        ]
        sensors.cpu = 61.5
        expectClose(sensors.value("cpu"), 61.5, "有均值时用均值，而不是组内最高的 70")
        expectClose(sensors.value("gpu"), 55)
        expectClose(sensors.value("ssd"), 41, "非有限的读数不参与")
        expect(sensors.value("battery") == nil)
        expect(sensors.value("fans") == nil)
        // 均值本身不是有限数时退回组内读数
        sensors.cpu = .nan
        expectClose(sensors.value("cpu"), 70)
        expectEqual(SensorSample.groups.map(\.key), ["cpu", "gpu", "ssd", "battery"])
    }

    test("Samples：最高温度取各组与全部传感器里的最大值") {
        var sensors = SensorSample()
        expect(sensors.hottest == nil, "没有任何读数时为空，告警据此判断“未知”而不是“正常”")
        sensors.cpu = 61.5
        sensors.battery = 33
        expectClose(sensors.hottest, 61.5)
        sensors.temperatures = [
            TemperatureReading(name: "CPU 1", group: "cpu", celsius: 70),
            TemperatureReading(name: "机身", group: "", celsius: 38),
            TemperatureReading(name: "坏掉的探头", group: "gpu", celsius: .nan),
        ]
        expectClose(sensors.hottest, 70, "单个传感器高于均值时以它为准")
        sensors.temperatures.append(TemperatureReading(name: "不属于任何一组", group: "other", celsius: 88))
        expectClose(sensors.hottest, 88)
    }

    test("Samples：内存与磁盘的占用百分比在总量未知时不给出误导的数值") {
        var memory = MemorySample()
        expectEqual(memory.usedPercent, 0)
        memory.total = 16e9; memory.used = 4e9
        expectClose(memory.usedPercent, 25)

        var disk = DiskSample()
        expect(disk.usedPercent == nil)
        disk.total = 500e9
        expect(disk.usedPercent == nil, "只知道总量时没有百分比")
        disk.free = 125e9
        expectClose(disk.usedPercent, 75)
        disk.total = 0
        expect(disk.usedPercent == nil)
    }

    test("Samples：监控项的编号、默认顺序与名称") {
        // 设置文件、菜单栏与采样需求都用这组编号；默认顺序也来自这里
        expectEqual(Metric.allCases.map(\.rawValue), ["cpu", "mem", "disk", "net", "gpu", "sensors", "battery"])
        expectEqual(Metric(rawValue: "sensors")?.title, "温度与风扇")
        expectEqual(Metric.battery.title, "电池健康")
        expectEqual(Metric.battery.panelTitle, "电池")
        expectEqual(Metric.mem.panelTitle, "内存")
        expect(Metric(rawValue: "invalid") == nil)
    }
}
