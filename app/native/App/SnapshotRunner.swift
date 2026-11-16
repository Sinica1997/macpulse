// 调试入口：把面板或某个页面离屏渲染成 PNG，便于在不操作界面（甚至锁屏）的情况下核对布局。
//
//   MacPulse --snapshot panel --out /tmp/panel.png [--expand cpu,mem,self] [--dark] [--wait 3]
//   MacPulse --snapshot overview --out /tmp/overview.png [--width 1180] [--height 860] [--full] [--dark]
//
// 渲染完成后程序退出；不显示菜单栏项以外的任何界面。

import AppKit

enum SnapshotRunner {
    private static func value(_ flag: String) -> String? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
        return args[index + 1]
    }

    /// 占用测量：`--measure <页面[:分栏]> [--seconds N] [--no-redraw]`。
    /// 打开主窗口但不上屏，按页面可见时的节奏采样和刷新；每秒强制把整个窗口重画一遍
    /// （真实显示时只重画变化的部分，所以这是绘制开销的上限），到时间后退出。锁屏时也能测。
    private static func measureIfRequested(delegate: AppDelegate) -> Bool {
        guard let target = value("--measure") else { return false }
        let seconds = Double(value("--seconds") ?? "") ?? 60
        let redraw = !CommandLine.arguments.contains("--no-redraw")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            let controller = MainWindowController(delegate: delegate)
            guard let window = controller.window, let view = window.contentView else { exit(2) }
            window.setContentSize(NSSize(width: 1180, height: 860))
            let parts = target.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count > 1 { controller.showPage(parts[0], route: parts[1]) } else { controller.showPage(parts[0]) }
            var rep: NSBitmapImageRep?
            let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                view.layoutSubtreeIfNeeded()
                guard redraw else { return }
                if rep == nil { rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) }
                if let rep = rep { view.cacheDisplay(in: view.bounds, to: rep) }
            }
            measuring = [controller, timer]
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                timer.invalidate()
                AppCore.shared.shutdown()
                exit(0)
            }
        }
        return true
    }
    private static var measuring: [AnyObject] = []

    /// 窗口释放测量：`--measure-release [--seconds N] [--targets overview,perf:monitor] [--verbose]`；加 `--panel` 改测菜单栏面板。
    /// 先记下只有菜单栏时的内存占用，然后（不上屏）打开主窗口、把每个页面和分栏都显示并画一遍，
    /// 再走用户关闭窗口时的同一条路径释放它，报告关闭后 2 秒、10 秒和 N 秒（默认 30）时的占用，
    /// 以及还有哪些视图和对象没有被释放（应为 0）。用来确认关闭窗口后界面占用的内存确实交还给了系统。
    private static func releaseIfRequested(delegate: AppDelegate) -> Bool {
        guard CommandLine.arguments.contains("--measure-release") else { return false }
        let settle = max(12, Double(value("--seconds") ?? "") ?? 30)
        let verbose = CommandLine.arguments.contains("--verbose")
        let chosen = (value("--targets") ?? "").split(separator: ",").map(String.init)
        func report(_ result: ReleaseCheck.Result, opened: String) {
            print(String(format: "baseline %.1f MB", result.baselineMB))
            if verbose || opened == "panel-open" { for step in result.steps { print(String(format: "  %@ %.1f MB", step.target, step.megabytes)) } }
            print(String(format: "%@ %.1f MB", opened, result.openMB))
            for item in result.closedMB { print(String(format: "closed+%ds %.1f MB", item.seconds, item.megabytes)) }
            print("objects-alive \(result.leftoverObjects.count)" + (result.leftoverObjects.isEmpty ? "" : "：" + result.leftoverObjects.joined(separator: "、")))
            print("views-alive \(result.leftoverViews.values.reduce(0, +)) of \(result.viewsSeen)")
            for (name, count) in result.leftoverViews.sorted(by: { $0.value > $1.value }).prefix(verbose ? 60 : 12) { print("  \(name) × \(count)") }
            let system = result.leftoverSystemViews.values.reduce(0, +)
            if system > 0 {
                print("system-views-alive \(system)（系统内部的视图，不由本程序控制）")
                if verbose { for (name, count) in result.leftoverSystemViews.sorted(by: { $0.value > $1.value }).prefix(20) { print("  \(name) × \(count)") } }
            }
            AppCore.shared.shutdown()
            exit(result.clean ? 0 : 1)
        }
        if CommandLine.arguments.contains("--panel") {
            // 菜单栏面板：展开全部模块，开关三轮
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                ReleaseCheck.runPanel(rounds: 3, dwell: 4, settle: settle, modules: panelModules()) { report($0, opened: "panel-open") }
            }
            return true
        }
        // 先让内核运行几秒，量到的“只有菜单栏”才是稳定值
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            ReleaseCheck.run(delegate: delegate, targets: chosen.isEmpty ? ReleaseCheck.targets : chosen, dwell: 2, settle: settle,
                             checkpoints: [2, 10], draw: true) { report($0, opened: "window-open") }
        }
        return true
    }

    /// 交接自检：`--background --handover-test [panel]`。按正常的后台方式启动，几秒后不上屏地打开主窗口、看两个页面再关闭；
    /// 加 `panel` 时改为只开关菜单栏面板（可配合 `--modules`）。
    /// 轻量模式下随后应当由一个新进程接手、本进程以状态 0 退出；30 秒内没有发生交接则以状态 3 退出。
    /// `--modules cpu,mem`（或 none、all）：面板测量时展开哪些模块，默认全部。
    private static func panelModules() -> Set<String> {
        guard let text = value("--modules"), text != "all" else { return ReleaseCheck.allPanelModules }
        return text == "none" ? [] : Set(text.split(separator: ",").map(String.init))
    }

    static func handoverTestIfRequested(delegate: AppDelegate) {
        guard CommandLine.arguments.contains("--handover-test") else { return }
        print("handover-test pid \(getpid()) lightweight \(AppCore.shared.preferences.lightweightMode)")
        fflush(stdout)
        if value("--handover-test") == "panel" {
            // 只用面板：等记下只有菜单栏时的占用之后，开关面板三轮，再按用户关闭面板时的同一条路径决定要不要交接
            DispatchQueue.main.asyncAfter(deadline: .now() + 17) {
                ReleaseCheck.runPanel(rounds: 3, dwell: 2, settle: 0.5, modules: panelModules()) { result in
                    print(String(format: "panel used, footprint now %.1f MB", ReleaseCheck.footprintMB()))
                    fflush(stdout)
                    delegate.panelClosedForCheck()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
                        print(String(format: "no-handover closed+30s %.1f MB", ReleaseCheck.footprintMB()))
                        fflush(stdout)
                        AppCore.shared.shutdown()
                        exit(3)
                    }
                }
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            ReleaseCheck.run(delegate: delegate, targets: ["overview", "perf:monitor"], dwell: 1, settle: 30, draw: true) { result in
                print(String(format: "no-handover open %.1f MB closed+30s %.1f MB", result.openMB, result.closedMB.last?.megabytes ?? 0))
                fflush(stdout)
                AppCore.shared.shutdown()
                exit(3)
            }
        }
    }

    static func runIfRequested(delegate: AppDelegate) -> Bool {
        if measureIfRequested(delegate: delegate) { return true }
        if releaseIfRequested(delegate: delegate) { return true }
        guard let target = value("--snapshot"), let out = value("--out") else { return false }
        let dark = CommandLine.arguments.contains("--dark")
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let wait = Double(value("--wait") ?? "") ?? 3
        let width = CGFloat(Double(value("--width") ?? "") ?? 1180), height = CGFloat(Double(value("--height") ?? "") ?? 860)
        let full = CommandLine.arguments.contains("--full")
        let expand = Set((value("--expand") ?? "").split(separator: ",").map(String.init))
        let core = AppCore.shared
        var keep: [AnyObject] = []
        if target == "panel" {
            core.attention = Attention(panelOpen: true, panelModules: expand)
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                let controller = PanelViewController(expanded: expand)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: PanelViewController.width, height: 480),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.backgroundColor = Theme.page
                window.contentViewController = controller
                controller.onResize = { fitting in window.setContentSize(NSSize(width: PanelViewController.width, height: min(4000, max(120, fitting)))) }
                controller.viewWillAppear()
                keep += [controller, window]
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { render(window.contentView!, to: out) }
            }
        } else if target.hasPrefix("sheet:") {
            // 对话框内容：sheet:ai（分析结果）、sheet:ai-loading、sheet:ai-error；
            // sheet:rules（AI 生成的规则）、sheet:rules-loading、sheet:rules-setup、sheet:rules-error
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                let kind = String(target.dropFirst("sheet:".count))
                if kind.hasPrefix("rules") {
                    let home = NSHomeDirectory()
                    let suggestions: [[String: Any]] = [
                        ["path": "~/Library/Caches/com.example.editor", "name": "示例编辑器缓存", "category": "应用", "note": "退出应用后删除，下次启动会重新生成",
                         "reason": "只保存可以重新下载的扩展与缩略图。", "source": "ai", "hits": 1, "kb": 1_850_000,
                         "examples": [home + "/Library/Caches/com.example.editor"]],
                        ["path": "*/build/intermediates", "name": "构建中间产物", "category": "开发工具", "note": "运行一次清理构建即可恢复",
                         "reason": "编译过程中生成，可随时重新构建。", "source": "ai", "hits": 3, "kb": 920_000,
                         "examples": [home + "/project-a/build/intermediates", home + "/project-b/build/intermediates"]],
                    ]
                    let state: CleanupRuleSuggestSheet.Preview
                    switch kind {
                    case "rules-loading": state = .loading
                    case "rules-setup": state = .setup
                    case "rules-error": state = .result(["ok": false, "error": "接口返回 401：密钥无效"])
                    default: state = .result(["ok": true, "suggestions": suggestions, "candidates": 14, "min_mb": 100, "endpoint": "示例接口", "seconds": 12.4])
                    }
                    let view = CleanupRuleSuggestSheet.preview(state)
                    keep.append(view)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { render(view, to: out) }
                    return
                }
                let sample: [String: Any] = [
                    "ok": true, "cached": true, "ts": Date().timeIntervalSince1970 - 3600, "endpoint": "示例接口", "model": "example-model",
                    "context": "路径：~/Library/Caches/com.example.app\n大小：1.2 GB\n类型：文件夹",
                    "result": ["verdict": "safe", "what": "示例应用的缓存目录，可以随时重新生成。", "detail": "保存缩略图与下载的临时数据，删除后应用会在需要时重新创建。",
                               "owner": "示例应用", "impact": "下次启动会稍慢，已登录状态不受影响。", "how": "rm -rf ~/Library/Caches/com.example.app", "confidence": "high"],
                ]
                let result: [String: Any]? = kind == "ai-loading" ? nil : kind == "ai-error" ? ["ok": false, "error": "接口返回 401：密钥无效"] : sample
                let view = AIAdviceSheet.preview(path: NSHomeDirectory() + "/Library/Caches/com.example.app", kb: 1_200_000, context: FileContext(), result: result)
                keep.append(view)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { render(view, to: out) }
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                let controller = MainWindowController(delegate: delegate)
                guard let window = controller.window else { exit(2) }
                window.setContentSize(NSSize(width: width, height: height))
                let parts = target.split(separator: ":", maxSplits: 1).map(String.init)
                if parts.count > 1 { controller.showPage(parts[0], route: parts[1]) } else { controller.showPage(parts[0]) }
                keep += [controller]
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                    if full, let content = window.contentView {
                        content.layoutSubtreeIfNeeded()
                        let needed = controller.snapshotContentHeight()
                        if needed > height { window.setContentSize(NSSize(width: width, height: min(9000, needed))) }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { render(window.contentView!, to: out) }
                }
            }
        }
        _ = keep
        return true
    }

    private static func render(_ view: NSView, to path: String) {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(3) }
        // 视图本身不画窗口底色：先铺上页面底色，再把内容画上去
        if let context = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                Theme.page.setFill()
                NSRect(origin: .zero, size: view.bounds.size).fill()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { exit(4) }
        do { try png.write(to: URL(fileURLWithPath: path)) } catch { exit(5) }
        print("snapshot \(Int(view.bounds.width))x\(Int(view.bounds.height)) -> \(path)")
        AppCore.shared.shutdown()
        exit(0)
    }
}

extension MainWindowController {
    /// 当前页面内容的完整高度（用于整页截图）。
    func snapshotContentHeight() -> CGFloat {
        guard let content = window?.contentView else { return 0 }
        var tallest: CGFloat = 0
        func visit(_ view: NSView) {
            if let scroll = view as? PageScrollView, let document = scroll.documentView {
                // 布局完成后的实际高度（按当前窗口宽度排版）
                tallest = max(tallest, document.frame.height + 8)
                return      // 页面内的表格有自己的滚动区，不计入页面高度
            }
            for sub in view.subviews { visit(sub) }
        }
        visit(content)
        return tallest
    }
}
