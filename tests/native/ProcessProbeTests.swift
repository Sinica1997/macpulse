// 进程遍历里不依赖系统状态的部分：nettop 输出的解析、应用包路径、应用的本地化名称；
// 以及对真实遍历的一次冒烟测试（只读取进程信息，不改动任何进程）。
// GPU 时间与读写速率的换算在 ProbeLogicTests.swift 里。

import Foundation

/// 在临时目录里造一个应用包。strings / loctable 的内容写成二进制 plist，和编译后的应用一样。
private func makeApplication(_ directory: URL, _ name: String, info: [String: Any]? = nil,
                             strings: [String: [String: String]] = [:], loctable: [String: [String: String]]? = nil) throws -> String {
    let manager = FileManager.default
    let bundle = directory.appendingPathComponent(name + ".app")
    let resources = bundle.appendingPathComponent("Contents/Resources")
    try manager.createDirectory(at: resources, withIntermediateDirectories: true)
    func write(_ object: Any, _ url: URL) throws {
        try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0).write(to: url)
    }
    if let info = info { try write(info, bundle.appendingPathComponent("Contents/Info.plist")) }
    for (language, table) in strings {
        let folder = resources.appendingPathComponent(language + ".lproj")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try write(table, folder.appendingPathComponent("InfoPlist.strings"))
    }
    if let loctable = loctable { try write(loctable, resources.appendingPathComponent("InfoPlist.loctable")) }
    return bundle.path
}

/// 一个很快会自行退出的子进程：即使测试程序中途崩溃，也不会留下长期存在的进程。
private func spawnSleep(seconds: Int = 15) throws -> Process {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = [String(seconds)]
    child.standardOutput = FileHandle.nullDevice
    child.standardError = FileHandle.nullDevice
    try child.run()
    return child
}

private func stop(_ child: Process) {
    if child.isRunning { child.terminate() }
    child.waitUntilExit()
}

/// 忙等一段时间：这期间本进程大约占满一个核心。
@discardableResult
private func burn(seconds: Double) -> Double {
    let end = Date().addingTimeInterval(seconds)
    var value = 0.0
    while Date() < end { for index in 0..<2000 { value += Double(index).squareRoot() } }
    return value
}

func runProcessProbeTests() {
    test("ProcessProbe：nettop 的输出按列名解析，PID 取首列最后一个点之后的部分") {
        // 真实输出的样子：首行以逗号开头，是列名
        let real = ",bytes_in,bytes_out,\napsd.131,5802,12715,\nmDNSResponder.208,35101708,12340775,\ncom.apple.WebKit.Networking.5021,77,88,\n"
        let parsed = try require(parseProcessNetworkCSV(real))
        expectEqual(parsed.count, 3)
        expectEqual(parsed[131]?.incoming, 5802)
        expectEqual(parsed[131]?.outgoing, 12715)
        expectEqual(parsed[208]?.incoming, 35_101_708)
        expectEqual(parsed[5021]?.outgoing, 88, "进程名里的点不影响取 PID")

        // 列按名称而不是位置取；带引号的名称里可以有逗号；计数是 64 位的
        let csv = ",bytes_out,bytes_in,\n\"Example, Helper.42\",200,5000000000,\ncom.example.Tool.43,10,20,\nmalformed,1,2,\nTool.44,-1,3,\nkernel_task.0,9,9,\n"
        let network = try require(parseProcessNetworkCSV(csv))
        expectEqual(network.count, 2, "没有 PID、计数为负或 PID 为 0 的行都跳过")
        expectEqual(network[42]?.incoming, 5_000_000_000)
        expectEqual(network[42]?.outgoing, 200)
        expectEqual(network[43]?.incoming, 20)
        expectEqual(network[43]?.outgoing, 10)
    }

    test("ProcessProbe：nettop 没有给出列名时视为读取失败，而不是“没有流量”") {
        expect(parseProcessNetworkCSV("nettop: unavailable") == nil)
        expect(parseProcessNetworkCSV("") == nil)
        expect(parseProcessNetworkCSV(",bytes_in,\nTool.44,1,\n") == nil, "缺少其中一列")
        // 只有列名、没有任何进程：读取成功，结果为空
        let empty = try require(parseProcessNetworkCSV(",bytes_in,bytes_out,\n"))
        expect(empty.isEmpty)
        // 列名之前的行无法解读，跳过
        let late = try require(parseProcessNetworkCSV("Tool.44,1,2,\n,bytes_in,bytes_out,\nTool.45,3,4,\r\nTool.46,5,6,"))
        expectEqual(late.keys.sorted(), [45, 46])
        expectEqual(late[46]?.outgoing, 6)
    }

    test("ProcessProbe：CSV 字段里的引号、逗号与空字段") {
        expectEqual(processCSVFields("a,b,c"), ["a", "b", "c"])
        expectEqual(processCSVFields("\"a,b\",c,\"d\"\"e\""), ["a,b", "c", "d\"e"])
        expectEqual(processCSVFields(",bytes_in,bytes_out,"), ["", "bytes_in", "bytes_out", ""])
        expectEqual(processCSVFields(""), [""])
        expectEqual(processCSVFields("名称 带空格.12,1"), ["名称 带空格.12", "1"])
    }

    test("ProcessProbe：从可执行文件的路径得到所属的应用包，嵌套的辅助程序归到最外层的应用") {
        expectEqual(applicationBundlePath("/Applications/Example.app/Contents/MacOS/Example"), "/Applications/Example.app")
        expectEqual(applicationBundlePath("/Applications/Example.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"), "/Applications/Example.app")
        expectEqual(applicationBundlePath("/Applications/工具/示例 应用.app/Contents/MacOS/示例"), "/Applications/工具/示例 应用.app")
        expect(applicationBundlePath("/usr/bin/python3") == nil)
        expect(applicationBundlePath("/Applications/Example.app") == nil, "应用包本身不是可执行文件的路径")
        expect(applicationBundlePath("/opt/my.apps/bin/tool") == nil)
        expect(applicationBundlePath("") == nil)
        // 系统的 XPC 服务不在任何应用包里：遍历时改用责任进程的应用
        expect(applicationBundlePath("/System/Library/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent") == nil)
    }

    test("ProcessProbe：应用名称按首选语言读取包内的本地化名称") {
        try withTemporaryDirectory { directory in
            let app = try makeApplication(directory, "Fake", info: ["CFBundleName": "Fake", "CFBundleDisplayName": "Fake Display"],
                                          strings: ["zh-Hans": ["CFBundleDisplayName": "假应用", "CFBundleName": "假"],
                                                    "ja": ["CFBundleName": "フェイク"]])
            expectEqual(ApplicationName.localized(forApp: app, languages: ["zh-Hans-CN", "zh_Hans_CN", "zh-Hans", "zh_CN", "zh"]), "假应用")
            expectEqual(ApplicationName.localized(forApp: app, languages: ["ja"]), "フェイク", "没有显示名称时用包名称")
            // 按顺序尝试：第一种语言没有，就看下一种
            expectEqual(ApplicationName.localized(forApp: app, languages: ["fr", "ja", "zh-Hans"]), "フェイク")
            // 一种都没有时用包里的默认名称
            expectEqual(ApplicationName.localized(forApp: app, languages: ["fr", "de"]), "Fake Display")
            expectEqual(ApplicationName.localized(forApp: app, languages: []), "Fake Display")

            // 文本格式的 .strings（没有经过编译的应用）同样能读
            let plain = try makeApplication(directory, "Plain", info: ["CFBundleName": "Plain"])
            let folder = URL(fileURLWithPath: plain).appendingPathComponent("Contents/Resources/zh-Hans.lproj")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "/* 名称 */\n\"CFBundleDisplayName\" = \"纯文本应用\";\n".write(to: folder.appendingPathComponent("InfoPlist.strings"),
                                                                             atomically: true, encoding: .utf8)
            expectEqual(ApplicationName.localized(forApp: plain, languages: ["zh-Hans"]), "纯文本应用")
        }
    }

    test("ProcessProbe：首选语言轮到英文时不再往后找，直接用包内的默认名称") {
        try withTemporaryDirectory { directory in
            let app = try makeApplication(directory, "Fake", info: ["CFBundleName": "Fake"],
                                          strings: ["zh-Hans": ["CFBundleDisplayName": "假应用"]])
            // 用户的语言顺序是 英文 → 中文：不能因为包里只有中文名称就显示中文
            expectEqual(ApplicationName.localized(forApp: app, languages: ["en-US", "en_US", "en", "zh-Hans"]), "Fake")
            expectEqual(ApplicationName.localized(forApp: app, languages: ["zh-Hans", "en"]), "假应用")
            // 包里有英文的本地化名称、又正好轮到 en 时，用它而不是 Info.plist 里的内部名称
            let english = try makeApplication(directory, "English", info: ["CFBundleName": "internal-name"],
                                              strings: ["en": ["CFBundleDisplayName": "Proper Name"], "zh-Hans": ["CFBundleDisplayName": "中文名"]])
            expectEqual(ApplicationName.localized(forApp: english, languages: ["fr", "en", "zh-Hans"]), "Proper Name")
        }
    }

    test("ProcessProbe：系统应用把各语言的名称放在一张表里（InfoPlist.loctable）") {
        try withTemporaryDirectory { directory in
            let app = try makeApplication(directory, "Notes", info: ["CFBundleName": "Notes"],
                                          loctable: ["zh_CN": ["CFBundleDisplayName": "备忘录"], "en": ["CFBundleName": "Notes"],
                                                     "ja": ["CFBundleDisplayName": "メモ"]])
            expectEqual(ApplicationName.localized(forApp: app, languages: ["zh-Hans-CN", "zh-Hans", "zh_CN", "zh"]), "备忘录")
            expectEqual(ApplicationName.localized(forApp: app, languages: ["ja"]), "メモ")
            expectEqual(ApplicationName.localized(forApp: app, languages: ["en", "ja"]), "Notes")
            expectEqual(ApplicationName.localized(forApp: app, languages: ["ko"]), "Notes")
        }
    }

    test("ProcessProbe：应用包里没有任何名称信息时用包的文件名") {
        try withTemporaryDirectory { directory in
            let bare = try makeApplication(directory, "只有文件名")
            expectEqual(ApplicationName.localized(forApp: bare, languages: ["zh-Hans"]), "只有文件名")
            let empty = try makeApplication(directory, "Empty Names", info: ["CFBundleName": "", "CFBundleDisplayName": ""])
            expectEqual(ApplicationName.localized(forApp: empty, languages: ["zh-Hans"]), "Empty Names", "空字符串不算名称")
            // 已经被删除的应用（进程还在运行）
            expectEqual(ApplicationName.localized(forApp: directory.appendingPathComponent("Gone.app").path, languages: ["zh-Hans"]), "Gone")
        }
    }

    test("ProcessProbe：语言候选从系统的首选语言得出，不重复") {
        let languages = ApplicationName.languages
        expect(!languages.isEmpty)
        expectEqual(Set(languages).count, languages.count)
        expectEqual(languages.first, Locale.preferredLanguages.first)
        // 应用包里的目录既有 zh-Hans 也有 zh_CN 这样的写法：带地区的语言要同时给出下划线形式和不带地区的形式
        if let preferred = Locale.preferredLanguages.first, preferred.contains("-") {
            expect(languages.contains(preferred.replacingOccurrences(of: "-", with: "_")), "\(languages)")
            expect(languages.contains(String(preferred.prefix { $0 != "-" })), "\(languages)")
        }
    }

    test("ProcessProbe：遍历能列出本进程，内存大于 0，两次遍历之间标识稳定") {
        let probe = ProcessProbe()
        let me = getpid()
        let started = Date().timeIntervalSince1970
        let (first, firstUsage) = probe.walk(now: started, options: ProcessWalkOptions())
        let mine = try require(first.rows.first { $0.pid == me }, "遍历结果里应包含测试进程自己")
        expectEqual(first.sampledAt, started)
        expect(mine.memory > 0, "内存 \(mine.memory)")
        expect(!mine.name.isEmpty)
        expect(mine.cpu == nil, "第一次遍历没有基线：CPU 是未知，不是 0")
        expect(mine.diskRead == nil && mine.diskWrite == nil)
        expect(mine.netIn == nil && mine.netOut == nil && mine.gpuMs == nil)
        expect(first.diskSupported)
        expect(!first.netSupported && !first.gpuSupported)
        expectEqual(first.netReason, "未采集按进程网络流量")
        expectEqual(Set(first.rows.map(\.key)).count, first.rows.count, "每个进程的标识唯一")
        // 结束进程时用同样的方式取名称和启动时间来核对身份：两边必须一致
        expectEqual(mine.name, ProcessTerminator.processName(me))
        expectEqual(mine.start, ProcessTerminator.processStart(me) ?? "读不到启动时间")
        // 所属应用与显示名称成对出现：归到某个应用的进程带着那个应用的名称，其余进程两者都没有
        let unpaired = first.rows.filter { ($0.appPath == nil) != ($0.appName == nil) || $0.appName?.isEmpty == true }
        expect(unpaired.isEmpty, "应用路径与名称不成对：\(unpaired.prefix(3).map { "\($0.name) \($0.appPath ?? "-") \($0.appName ?? "-")" })")
        if let app = mine.appPath { expectEqual(mine.appName, ApplicationName.localized(forApp: app)) }
        expect(firstUsage.cpu == nil)
        expect(firstUsage.memory >= mine.memory, "自身占用至少包含本进程")
        expectEqual(firstUsage.parts.first?.name, "主程序")

        var spin = 0.0
        for index in 0..<200_000 { spin += Double(index).squareRoot() }      // 用掉一点 CPU 时间
        expect(spin > 0)
        let (second, secondUsage) = probe.walk(now: started + 0.5, options: ProcessWalkOptions())
        let again = try require(second.rows.first { $0.pid == me })
        expectEqual(again.key, mine.key)
        expectEqual(again.name, mine.name)
        expectEqual(again.appPath, mine.appPath)
        let cpu = try require(again.cpu, "第二次遍历应有 CPU 读数")
        expect(cpu >= 0 && cpu <= 100, "CPU \(cpu)")
        expect((again.diskRead ?? -1) >= 0 && (again.diskWrite ?? -1) >= 0, "第二次遍历应有磁盘读写速率")
        expect(again.memory > 0)
        expect((secondUsage.cpu ?? -1) >= 0)
        expect(secondUsage.memory > 0)
    }

    test("ProcessProbe：新启动的进程先出现在列表里，下一次遍历才有 CPU 读数；退出后不再列出") {
        let probe = ProcessProbe()
        let started = Date().timeIntervalSince1970
        _ = probe.walk(now: started, options: ProcessWalkOptions())
        let child = try spawnSleep()
        defer { stop(child) }
        let pid = child.processIdentifier
        let (first, _) = probe.walk(now: started + 1, options: ProcessWalkOptions())
        let fresh = try require(first.rows.first { $0.pid == pid }, "应列出刚启动的子进程")
        expectEqual(fresh.name, "sleep")
        expect(fresh.cpu == nil, "上一次遍历时还不存在的进程没有 CPU 基线")
        let (second, _) = probe.walk(now: started + 2, options: ProcessWalkOptions())
        let settled = try require(second.rows.first { $0.pid == pid })
        expectEqual(settled.key, fresh.key)
        expect((settled.cpu ?? -1) >= 0)
        stop(child)
        let (third, _) = probe.walk(now: started + 3, options: ProcessWalkOptions())
        expect(!third.rows.contains { $0.pid == pid }, "退出并回收后的进程不应再出现")
    }

    test("ProcessProbe：CPU 以整机全部核心为 100%，占满一个核心时读数约为 100% 除以核心数") {
        let probe = ProcessProbe()
        let me = getpid()
        let cores = Double(ProcessInfo.processInfo.activeProcessorCount)
        _ = probe.walk(now: Date().timeIntervalSince1970, options: ProcessWalkOptions())
        // 不遍历进程时用的轻量读数：第一次同样只建立基线
        let baseline = probe.selfUsage()
        expect(baseline.cpu == nil, "第一次没有基线")
        expect(baseline.memory > 0)
        burn(seconds: 0.15)
        let light = probe.selfUsage()
        let (snapshot, usage) = probe.walk(now: Date().timeIntervalSince1970, options: ProcessWalkOptions())
        let mine = try require(snapshot.rows.first { $0.pid == me })
        // 换算成“占一个核心的百分之几”。范围放得很宽：只为发现时间单位或核心数换算上的错误，不受机器忙闲的影响
        let walked = try require(mine.cpu, "第二次遍历应有 CPU 读数") * cores
        expect(walked > 10 && walked < 130, "遍历得到的读数相当于一个核心的 \(walked)%")
        let total = try require(usage.cpu) * cores
        expect(total > 10 && total < 130, "自身占用相当于一个核心的 \(total)%")
        let quick = try require(light.cpu, "第二次读取应有 CPU 读数") * cores
        expect(quick > 10 && quick < 130, "轻量读数相当于一个核心的 \(quick)%")
        expect(light.memory > 0)
    }

    test("ProcessProbe：两次遍历之间时间没有前进时，读数不能按极短的间隔折算") {
        let probe = ProcessProbe()
        let me = getpid()
        let cores = Double(ProcessInfo.processInfo.activeProcessorCount)
        let started = Date().timeIntervalSince1970
        _ = probe.walk(now: started, options: ProcessWalkOptions())
        burn(seconds: 0.05)
        // 时钟被调回了一分钟：这两次遍历之间到底隔了多久，已经无法从时间戳得知
        let (snapshot, _) = probe.walk(now: started - 60, options: ProcessWalkOptions())
        let mine = try require(snapshot.rows.first { $0.pid == me })
        // 曾经的缺陷：间隔不是正数时按 1 毫秒折算，这 0.05 秒里用掉的 CPU 时间被放大几十倍、再截到 100%，
        // 磁盘、网络与 GPU 的速率同样被放大。间隔不为正时应当像第一次遍历那样给出“未知”。
        expect(mine.cpu == nil, "间隔无法得知时 CPU 应为未知，却得到相当于一个核心的 \((mine.cpu ?? 0) * cores)%")
        // 采样器传入单调时钟的读数时，墙上时钟被调回也能得到真实的间隔
        burn(seconds: 0.05)
        let uptime = ProcessInfo.processInfo.systemUptime
        _ = probe.walk(now: started - 60, options: ProcessWalkOptions(), elapsed: uptime)
        burn(seconds: 0.05)
        let (steady, _) = probe.walk(now: started - 120, options: ProcessWalkOptions(), elapsed: ProcessInfo.processInfo.systemUptime)
        let share = try require(steady.rows.first { $0.pid == me }?.cpu) * cores
        expect(share > 20 && share < 130, "得到相当于一个核心的 \(share)%")
    }
}
