// 采样里不依赖系统状态的换算：磁盘读写的归属、GPU 时间增量、进程读写速率，以及按名称查找已安装应用。

import Foundation

func runProbeLogicTests() {
    test("SystemProbe：APFS 卷解析到实际的物理存储，缺少映射时不猜测") {
        let apfs: [String: Any] = ["FilesystemType": "apfs", "APFSPhysicalStores": [
            ["APFSPhysicalStore": "disk0s2"], ["APFSPhysicalStore": "disk2s2"], ["APFSPhysicalStore": "disk0s2"]]]
        expectEqual(physicalStores(apfs), ["disk0s2", "disk2s2"])
        expect(physicalStores(["FilesystemType": "apfs", "DeviceIdentifier": "disk3s1"]) == nil, "APFS 合成卷不能把自己当成物理盘")
        expect(physicalStores(["APFSPhysicalStores": [["WrongKey": "disk0s2"]]]) == nil)
        expect(physicalStores(["APFSContainerReference": "disk3", "DeviceIdentifier": "disk3s5"]) == nil)
        expectEqual(physicalStores(["FilesystemType": "hfs", "DeviceIdentifier": "disk4s1"]), ["disk4s1"])
        expect(physicalStores([:]) == nil)
    }

    test("SystemProbe：读写速率只统计承载该卷的物理盘，每个驱动只计一次") {
        let previous: [UInt64: (UInt64, UInt64)] = [10: (100, 200), 20: (1000, 2000), 30: (5000, 6000)]
        let current: [UInt64: (UInt64, UInt64)] = [10: (120, 240), 20: (1100, 2200), 30: (9000, 12000)]
        let main = DiskBacking(stores: ["disk0s2"], drivers: [10])
        let single = diskIORates(main, current: current, previous: previous, dt: 2)
        expectEqual(single.read, 10)                 // 无关设备（30）的大量读写不计入
        expectEqual(single.write, 20)
        expectEqual(single.readTotal, 120)
        expectEqual(single.writeTotal, 240)
        expect(single.available)
        let fusion = DiskBacking(stores: ["disk0s2", "disk2s2"], drivers: [10, 20])
        let combined = diskIORates(fusion, current: current, previous: previous, dt: 2)
        expectEqual(combined.read, 60)
        expectEqual(combined.write, 120)
    }

    test("SystemProbe：驱动消失、首次出现或计数器重置时不生成伪速率") {
        let previous: [UInt64: (UInt64, UInt64)] = [10: (100, 200), 20: (1000, 2000)]
        let current: [UInt64: (UInt64, UInt64)] = [10: (120, 240), 20: (1100, 2200)]
        let main = DiskBacking(stores: ["disk0s2"], drivers: [10])
        let fusion = DiskBacking(stores: ["disk0s2", "disk2s2"], drivers: [10, 20])
        let disappeared = diskIORates(fusion, current: [10: (120, 240)], previous: previous, dt: 2)
        expect(!disappeared.available && disappeared.read == nil && disappeared.readTotal == nil)
        let fresh = diskIORates(main, current: current, previous: [:], dt: 2)
        expect(fresh.read == nil && !fresh.available)
        expectEqual(fresh.readTotal, 120, "累计量仍然可用")
        let reset = diskIORates(main, current: [10: (1, 1)], previous: previous, dt: 2)
        expect(reset.read == nil && !reset.available)
        let unknown = diskIORates(nil, current: current, previous: previous, dt: 2)
        expect(unknown.read == nil && unknown.readTotal == nil && !unknown.available)
        let idle = diskIORates(main, current: previous, previous: previous, dt: 2)
        expectEqual(idle.read, 0, "空闲是 0，不同于未知")
        expect(idle.available)
        expect(diskIORates(main, current: current, previous: previous, dt: 0).read == nil)
    }

    test("ProcessProbe：GPU 时间按渲染队列作差，重置、复用和新建的队列不产生尖峰") {
        let previous: [UInt64: GPUClientCounter] = [1: .init(pid: 100, time: 1e9), 2: .init(pid: 100, time: 2e9),
                                                    3: .init(pid: 200, time: 4e9), 4: .init(pid: 300, time: 1e9)]
        let current: [UInt64: GPUClientCounter] = [1: .init(pid: 100, time: 1.2e9), 2: .init(pid: 100, time: 2.3e9),
                                                   3: .init(pid: 200, time: 1e9), 4: .init(pid: 301, time: 2e9), 5: .init(pid: 400, time: 8e9)]
        let rates = gpuRates(current: current, previous: previous, seconds: 2)
        expectEqual(rates[100], 250)                 // 两个队列合计，纳秒 → 毫秒/秒
        expect(rates[200] == nil && rates[301] == nil && rates[400] == nil)
        expectEqual(gpuRates(current: previous, previous: previous, seconds: 2)[100], 0)
        expect(gpuRates(current: current, previous: [:], seconds: 2).isEmpty)
    }

    test("ProcessProbe：进程读写速率在首次、缺失和计数器重置时为未知") {
        let bytes = ProcessByteCounters(incoming: 500, outgoing: 900)
        let rates = processByteRates(bytes, previous: .init(incoming: 100, outgoing: 300), seconds: 2)
        expectEqual(rates.0, 200)
        expectEqual(rates.1, 300)
        let first = processByteRates(bytes, previous: nil, seconds: 2)
        expect(first.0 == nil && first.1 == nil)
        let missing = processByteRates(nil, previous: bytes, seconds: 2)
        expect(missing.0 == nil && missing.1 == nil)
        let reset = processByteRates(.init(incoming: 1, outgoing: 900), previous: bytes, seconds: 2)
        expect(reset.0 == nil, "计数器变小：未知，而不是负数或 0")
        expectEqual(reset.1, 0)
        expect(processByteRates(bytes, previous: bytes, seconds: 0).0 == nil)
    }

    test("ProcessApplicationIndex：按明确的别名和辅助进程命名找应用，有歧义时不猜") {
        try withTemporaryDirectory { directory in
            // 临时目录在 /var 下，实际位置是 /private/var：用真实路径，与目录枚举返回的一致
            let root = URL(fileURLWithPath: String(cString: realpath(directory.path, nil)))
            let manager = FileManager.default
            @discardableResult func app(_ name: String, _ info: [String: Any]) throws -> URL {
                let bundle = root.appendingPathComponent(name)
                let contents = bundle.appendingPathComponent("Contents")
                try manager.createDirectory(at: contents, withIntermediateDirectories: true)
                try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
                return bundle
            }
            try app("ChatGPT.app", ["CFBundleName": "ChatGPT"])
            let lark = try app("Vendor/Lark.app", ["CFBundleDisplayName": "飞书", "CFBundleName": "Feishu", "CFBundleExecutable": "Lark"])
            try app("Visual Studio Code.app", ["CFBundleName": "Code"])
            try app("Microsoft Edge.app", ["CFBundleName": "Microsoft Edge"])
            try app("Code Helper.app", ["CFBundleName": "Code Helper"])
            try app("Other One.app", ["CFBundleName": "Duplicate"])
            try app("Other Two.app", ["CFBundleName": "Duplicate"])
            // 内嵌的辅助程序使用外层应用的图标，即使名称不同
            let nested = lark.appendingPathComponent("Contents/Frameworks/Private Helper.app/Contents")
            try manager.createDirectory(at: nested, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleName": "Private Helper"], format: .xml, options: 0)
                .write(to: nested.appendingPathComponent("Info.plist"))
            // 真实的 framework 用符号链接暴露 Resources / Helpers；跳过链接时不能连带跳过下一个真实目录
            let framework = root.appendingPathComponent("ChatGPT.app/Contents/Frameworks/Codex Framework.framework")
            try manager.createDirectory(at: framework, withIntermediateDirectories: true)
            try manager.createSymbolicLink(atPath: framework.appendingPathComponent("Resources").path, withDestinationPath: "Versions/Current/Resources")
            let codex = framework.appendingPathComponent("Versions/123/Helpers/Codex (Renderer).app/Contents")
            try manager.createDirectory(at: codex, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleName": "Codex (Renderer)"], format: .xml, options: 0)
                .write(to: codex.appendingPathComponent("Info.plist"))
            try manager.createDirectory(at: framework.appendingPathComponent("Versions/123/Resources"), withIntermediateDirectories: true)
            try manager.createSymbolicLink(atPath: framework.appendingPathComponent("Versions/Current").path, withDestinationPath: "123")
            try manager.createSymbolicLink(atPath: framework.appendingPathComponent("Helpers").path, withDestinationPath: "Versions/Current/Helpers")

            let index = ProcessApplicationIndex(roots: [root])
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            func check(_ name: String, _ expected: String?, file: StaticString = #file, line: UInt = #line) {
                expectEqual(index.applicationPath(for: name, at: now), expected.map { root.appendingPathComponent($0).path }, name, file: file, line: line)
            }
            check("Codex (Renderer)", "ChatGPT.app")
            check("Lark Helper (Renderer)", "Vendor/Lark.app")
            check("Code Helper (Renderer)", "Visual Studio Code.app")
            check("Microsoft Edge Helper (Aperitif Renderer)", "Microsoft Edge.app")
            check("飞书", "Vendor/Lark.app")
            check("Feishu", "Vendor/Lark.app")
            check("  lArK  ", "Vendor/Lark.app")
            check("Visual Studio Code", "Visual Studio Code.app")
            check("Code Helper", "Code Helper.app")              // 完全匹配优先于去掉角色后缀
            check("Duplicate", nil)                              // 有歧义的别名不选任何一个
            check("Private Helper", "Vendor/Lark.app")
            check("VTDecoderXPCService", nil)
            check("LarkSomething", nil)                          // 不做任意前缀匹配
            check(String(repeating: "x", count: 257), nil)
            // 索引在刷新间隔内复用，过期后才重新扫描已安装应用
            index.refreshInterval = 60
            try app("Fresh.app", ["CFBundleName": "Fresh"])
            expect(index.applicationPath(for: "Fresh", at: now.addingTimeInterval(59)) == nil)
            expectEqual(index.applicationPath(for: "Fresh", at: now.addingTimeInterval(61)), root.appendingPathComponent("Fresh.app").path)
        }
    }
}
