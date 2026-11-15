// 窗口释放的回归检查：以 `--window-release` 运行测试程序时执行（需要图形登录会话，没有时跳过）。
//
// 不上屏地打开主窗口，把每个页面和分栏显示一遍再关闭；再把菜单栏面板展开全部模块、开关一轮。
// 关闭之后，本程序自己定义的视图、页面、窗口必须全部释放——只要有一个闭包强引用了页面自己，这里就会报出来。
// 用的是空的临时数据目录，不读取任何真实数据，也不启动采样和后端。

import AppKit

func runWindowReleaseCheck() -> Never {
    guard CGSessionCopyCurrentDictionary() != nil else {
        print("skipped: 没有图形登录会话，无法创建窗口")
        exit(0)
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let delegate = AppDelegate()
    var problems: [String] = []
    var finished = false

    func describe(_ title: String, _ result: ReleaseCheck.Result) {
        let system = result.leftoverSystemViews.values.reduce(0, +)
        print("\(title)：显示过 \(result.viewsSeen) 个视图，关闭后自己的视图剩 \(result.leftoverViews.values.reduce(0, +)) 个，"
              + "页面与窗口剩 \(result.leftoverObjects.count) 个（系统内部视图 \(system) 个，不计）")
        for (name, count) in result.leftoverViews.sorted(by: { $0.value > $1.value }) { problems.append("\(title)：\(name) × \(count) 没有释放") }
        for name in result.leftoverObjects { problems.append("\(title)：\(name) 没有释放") }
        if result.viewsSeen < 50 { problems.append("\(title)：只显示了 \(result.viewsSeen) 个视图，检查没有真正运行") }
    }

    DispatchQueue.main.async {
        ReleaseCheck.run(delegate: delegate, dwell: 0.25, settle: 1.5, draw: false) { window in
            describe("主窗口", window)
            ReleaseCheck.runPanel(rounds: 1, dwell: 0.3, settle: 1.0) { panel in
                describe("菜单栏面板", panel)
                finished = true
            }
        }
    }
    let deadline = Date().addingTimeInterval(120)
    while !finished && Date() < deadline {
        autoreleasepool {
            if let event = app.nextEvent(matching: .any, until: Date().addingTimeInterval(0.05), inMode: .default, dequeue: true) { app.sendEvent(event) }
        }
    }
    if !finished { problems.append("检查没有在 120 秒内完成") }
    if problems.isEmpty {
        print("窗口释放检查通过")
        exit(0)
    }
    print("\n\(problems.count) 处问题：")
    for problem in problems { print("  " + problem) }
    exit(1)
}
