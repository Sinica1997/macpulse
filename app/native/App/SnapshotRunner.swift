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

    static func runIfRequested(delegate: AppDelegate) -> Bool {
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
            core.attention = Attention(panelOpen: true)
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
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                let controller = MainWindowController(delegate: delegate)
                guard let window = controller.window else { exit(2) }
                window.setContentSize(NSSize(width: width, height: height))
                let parts = target.split(separator: ":", maxSplits: 1).map(String.init)
                controller.showPage(parts[0])
                if parts.count > 1 { controller.snapshotSelect(parts[1]) }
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

    /// 截图时切换页面内的分栏（例如 perf:apps）。
    func snapshotSelect(_ tab: String) {
        (currentPageController as? SnapshotSelectable)?.snapshotSelect(tab)
    }
}

protocol SnapshotSelectable: AnyObject {
    func snapshotSelect(_ tab: String)
}
