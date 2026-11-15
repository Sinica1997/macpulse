// 窗口释放检查：关闭主窗口之后，界面对象是不是真的都交还给系统了。
//
// 不上屏地打开主窗口，把各页面和分栏都显示一遍，再走用户关闭窗口时的同一条路径；
// 全程记下出现过的每一个视图，最后报告关闭后还没有释放的视图和对象，以及关闭前后的内存占用。
// 两处使用：开发工具的 `--measure-release`（真实数据下的验收测量）和原生测试（空数据下的回归检查）。

import AppKit

enum ReleaseCheck {
    /// 依次显示的页面与分栏。
    static let targets = ["overview", "perf:monitor", "perf:apps", "perf:events", "growth", "browse", "cleanup", "applications", "large-files",
                          "settings:system", "settings:scan", "settings:notifications", "settings:alerts", "settings:rules", "settings:ai",
                          "settings:storage"]

    struct Result {
        var baselineMB = 0.0
        var openMB = 0.0
        /// 关闭后若干秒时的占用。
        var closedMB: [(seconds: Int, megabytes: Double)] = []
        /// 每显示一个页面之后的占用。
        var steps: [(target: String, megabytes: Double)] = []
        var viewsSeen = 0
        /// 关闭后仍然存活的、本程序自己定义的视图：类名 → 数量。应当为空。
        var leftoverViews: [String: Int] = [:]
        /// 关闭后仍然存活的系统内部视图（例如滚动视图的边缘效果）：不由本程序控制，只作记录。
        var leftoverSystemViews: [String: Int] = [:]
        /// 关闭后仍然存活的窗口、窗口控制器和页面。应当为空。
        var leftoverObjects: [String] = []

        var clean: Bool { leftoverViews.isEmpty && leftoverObjects.isEmpty }

        /// 把还活着的视图按“自己的 / 系统的”分开计数。
        mutating func count(_ views: [NSView]) {
            for view in views {
                let own = Bundle(for: type(of: view)) == Bundle.main
                let name = String(describing: type(of: view))
                if own { leftoverViews[name, default: 0] += 1 } else { leftoverSystemViews[name, default: 0] += 1 }
            }
        }
    }

    /// 本进程实际占用的内存（与“活动监视器”的内存一栏口径相同），单位 MB。
    static func footprintMB() -> Double {
        var info = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return ok == 0 ? Double(info.ri_phys_footprint) / 1e6 : 0
    }

    /// 菜单栏面板：展开全部模块，打开再关闭 `rounds` 轮。`steps` 里是每一轮关闭后的占用。
    static func runPanel(rounds: Int, dwell: Double, settle: Double, completion: @escaping (Result) -> Void) {
        var result = Result()
        result.baselineMB = footprintMB()
        let core = AppCore.shared
        let modules = Set(Metric.allCases.map(\.rawValue) + ["self"])
        let views = NSHashTable<NSView>.weakObjects()
        var objects: [WeakObject] = []
        var round = 0
        func remember(_ view: NSView) {
            if !views.contains(view) {
                views.add(view)
                result.viewsSeen += 1
            }
            view.subviews.forEach(remember)
        }
        func finish() {
            DispatchQueue.main.asyncAfter(deadline: .now() + settle) {
                result.closedMB.append((Int(settle), footprintMB()))
                autoreleasepool {
                    result.count(views.allObjects)
                }
                result.leftoverObjects = objects.filter { $0.object != nil }.map(\.name)
                completion(result)
            }
        }
        func cycle() {
            guard round < rounds else { finish(); return }
            round += 1
            core.attention = Attention(panelOpen: true, panelModules: modules)
            var controller: PanelViewController? = PanelViewController(expanded: modules)
            var window: NSWindow? = NSWindow(contentRect: NSRect(x: 0, y: 0, width: PanelViewController.width, height: 480),
                                             styleMask: [.borderless], backing: .buffered, defer: false)
            window?.isReleasedWhenClosed = false
            window?.contentViewController = controller
            controller?.onResize = { [weak window] fitting in
                window?.setContentSize(NSSize(width: PanelViewController.width, height: min(4000, max(120, fitting))))
            }
            controller?.viewWillAppear()
            DispatchQueue.main.asyncAfter(deadline: .now() + dwell) {
                autoreleasepool {
                    if let view = window?.contentView {
                        view.layoutSubtreeIfNeeded()
                        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) { view.cacheDisplay(in: view.bounds, to: rep) }
                        remember(view)
                    }
                    result.openMB = max(result.openMB, footprintMB())
                    if let controller = controller { objects.append(WeakObject(controller)) }
                    if let window = window { objects.append(WeakObject(window)) }
                    controller?.viewDidDisappear()
                    window?.contentViewController = nil
                    window?.close()
                    controller = nil
                    window = nil
                }
                core.attention = Attention()
                (NSApp.delegate as? AppDelegate)?.releaseInterfaceMemory()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    result.steps.append(("第 \(round) 轮关闭后", footprintMB()))
                    cycle()
                }
            }
        }
        cycle()
    }

    private final class WeakObject {
        weak var object: AnyObject?
        let name: String
        init(_ object: AnyObject) { self.object = object; name = String(describing: type(of: object)) }
    }

    /// `dwell` 是每个页面停留的秒数，`settle` 是关闭后等待的秒数（期间在 `checkpoints` 指定的时刻各记一次占用），
    /// `draw` 为 true 时每个页面都完整画一遍（更接近真实显示时的开销）。在主线程调用；结果也在主线程送回。
    static func run(delegate: AppDelegate, targets: [String] = ReleaseCheck.targets, dwell: Double, settle: Double,
                    checkpoints: [Double] = [], draw: Bool, completion: @escaping (Result) -> Void) {
        var result = Result()
        result.baselineMB = footprintMB()
        // 这里的代码不能长期持有窗口或视图（只在用的时候临时取），否则量到的是检查本身造成的占用
        var controller: MainWindowController? = MainWindowController(delegate: delegate)
        controller?.window?.setContentSize(NSSize(width: 1180, height: 860))
        let views = NSHashTable<NSView>.weakObjects()
        var objects: [WeakObject] = []
        var index = 0

        func remember(_ view: NSView) {
            if !views.contains(view) {
                views.add(view)
                result.viewsSeen += 1
            }
            view.subviews.forEach(remember)
        }
        /// 记下此刻窗口里和各页面里的全部视图。每一步都记：有的分栏切走之后就不在视图层级里了。
        func snapshot() {
            autoreleasepool {
                if let content = controller?.window?.contentView { remember(content) }
                for page in controller?.loadedPages ?? [] where page.isViewLoaded { remember(page.view) }
            }
        }
        func finish() {
            result.openMB = footprintMB()
            autoreleasepool {
                snapshot()
                objects = (controller?.loadedPages ?? []).map(WeakObject.init)
                if let controller = controller { objects.append(WeakObject(controller)) }
                if let window = controller?.window { objects.append(WeakObject(window)) }
                controller?.onClose = { [weak delegate] in delegate?.windowClosed() }
                controller?.window?.close()
                controller = nil
            }
            for delay in checkpoints where delay < settle {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { result.closedMB.append((Int(delay), footprintMB())) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + settle) {
                result.closedMB.append((Int(settle), footprintMB()))
                autoreleasepool {
                    result.count(views.allObjects)
                }
                result.leftoverObjects = objects.filter { $0.object != nil }.map(\.name)
                completion(result)
            }
        }
        func visit() {
            guard index < targets.count else { finish(); return }
            let target = targets[index]
            index += 1
            let parts = target.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count > 1 { controller?.showPage(parts[0], route: parts[1]) } else { controller?.showPage(parts[0]) }
            DispatchQueue.main.asyncAfter(deadline: .now() + dwell) {
                autoreleasepool {
                    if let view = controller?.window?.contentView {
                        view.layoutSubtreeIfNeeded()
                        if draw, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) { view.cacheDisplay(in: view.bounds, to: rep) }
                    }
                }
                snapshot()
                result.steps.append((target, footprintMB()))
                visit()
            }
        }
        visit()
    }
}
