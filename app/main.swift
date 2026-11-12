// MacPulse —— Mac 系统监控的图形界面（磁盘空间、性能监控）
//
// 同一个程序有两种运行方式：
//   1. 带参数运行（由 launchd 定时调用，如 `MacPulse scan --auto`）：只启动 Python 扫描脚本，不显示界面。
//      子进程会继承本程序的“责任进程”身份，所以只要给 MacPulse.app 授予完全磁盘访问权限即可。
//   2. 双击打开：显示报告窗口，并在菜单栏常驻显示性能数据（点按图标打开面板）。

import AppKit
import Foundation
import WebKit

// 脚本和 Python 的位置记录在 ~/.macpulse/app.json（由 macpulse install 写入），不写进 App 本身：
// 这样项目搬家或更换 Python 都不需要重新构建 App，完全磁盘访问权限也不会因此失效。
let bundleInfo = Bundle.main.infoDictionary ?? [:]
func loadPaths() -> (String, String, String) {
    let cfg = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".macpulse/app.json")
    if let data = try? Data(contentsOf: cfg),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let py = obj["python"] as? String, let script = obj["script"] as? String {
        let monitor = obj["monitor"] as? String ?? ((script as NSString).deletingLastPathComponent + "/bin/mpmon")
        return (py, script, monitor)
    }
    let script = bundleInfo["MacPulseScript"] as? String ?? NSHomeDirectory() + "/macpulse/macpulse.py"
    return (bundleInfo["MacPulsePython"] as? String ?? "/usr/bin/python3", script,
            (script as NSString).deletingLastPathComponent + "/bin/mpmon")
}
let (pythonPath, scriptPath, monitorPath) = loadPaths()

let cliArgs = Array(CommandLine.arguments.dropFirst())
if let first = cliArgs.first, !first.hasPrefix("-") {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: pythonPath)
    p.arguments = [scriptPath] + cliArgs
    do { try p.run() } catch {
        FileHandle.standardError.write("MacPulse: 无法启动 \(pythonPath): \(error)\n".data(using: .utf8)!)
        exit(1)
    }
    p.waitUntilExit()
    exit(p.terminationStatus)
}

let dataDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".macpulse")
let reportURL = dataDir.appendingPathComponent("report.html")
let fdaURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

func formatBytes(_ b: Double) -> String {
    let units: [(String, Double)] = [("TB", 1e12), ("GB", 1e9), ("MB", 1e6)]
    for (u, d) in units where b >= d {
        let v = b / d
        return (v >= 100 ? String(format: "%.0f", v) : String(format: "%.1f", v)) + " " + u
    }
    return String(format: "%.0f KB", b / 1e3)
}

/// 与 Python 端一致：数据卷的总容量与可用空间（不含可清除空间）
func diskSpace() -> (total: Double, free: Double)? {
    var s = statvfs()
    let path = FileManager.default.fileExists(atPath: "/System/Volumes/Data") ? "/System/Volumes/Data" : "/"
    guard statvfs(path, &s) == 0 else { return nil }
    return (Double(s.f_blocks) * Double(s.f_frsize), Double(s.f_bavail) * Double(s.f_frsize))
}

func readConfig() -> [String: Any] {
    guard let data = try? Data(contentsOf: dataDir.appendingPathComponent("config.json")),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
    return obj
}

/// 性能监控卡片（与监控组件的采集项同名），默认顺序
let perfCardIDs = ["cpu", "mem", "disk", "net", "gpu"]

/// 按设置中的顺序列出开启的项目（缺少的项目按默认顺序补在末尾）
func enabledItems(_ orderKey: String, _ offKey: String) -> [String] {
    let cfg = readConfig()
    var order: [String] = []
    for id in ((cfg[orderKey] as? [String]) ?? []) + perfCardIDs where perfCardIDs.contains(id) && !order.contains(id) {
        order.append(id)
    }
    let off = Set((cfg[offKey] as? [String]) ?? [])
    return order.filter { !off.contains($0) }
}
/// 性能监控页面上开启的卡片（面板按同样的顺序显示）
func loadPerfCards() -> [String] { enabledItems("perf_order", "perf_off") }
/// 菜单栏显示的项目（顺序与开关在性能监控页面顶部单独设置）
func loadMenubarItems() -> [String] { enabledItems("menubar_order", "menubar_off") }

/// 注入报告页面：卡片顺序与开关以设置文件为准（页面修改后不重新生成报告）
func perfConfigScript() -> String {
    let cfg = readConfig()
    let obj: [String: Any] = ["order": cfg["perf_order"] as? [String] ?? [], "off": cfg["perf_off"] as? [String] ?? [],
                              "barOrder": cfg["menubar_order"] as? [String] ?? [], "barOff": cfg["menubar_off"] as? [String] ?? []]
    guard let data = try? JSONSerialization.data(withJSONObject: obj), let json = String(data: data, encoding: .utf8) else { return "" }
    return "window.__mpPerfCfg = \(json);"
}

/// 菜单栏中的速率：位数固定，便于等宽对齐
func barRate(_ b: Double) -> String {
    if b < 1e6 { return String(format: "%.0f KB/s", b / 1e3) }
    if b < 1e9 { return String(format: b < 1e7 ? "%.1f MB/s" : "%.0f MB/s", b / 1e6) }
    return String(format: "%.1f GB/s", b / 1e9)
}

func alertFreeBytes() -> Double {
    let cfg = dataDir.appendingPathComponent("config.json")
    if let d = try? Data(contentsOf: cfg),
       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
       let gb = obj["alert_free_gb"] as? Double {
        return gb * 1e9
    }
    return 20e9
}

/// 是否已获得“完全磁盘访问权限”。这类位置不会弹窗询问，没有权限时读取会直接失败，所以可以安全地探测。
func hasFullDiskAccess() -> Bool {
    let home = NSHomeDirectory()
    let tccDB = home + "/Library/Application Support/com.apple.TCC/TCC.db"
    if let fh = FileHandle(forReadingAtPath: tccDB) {
        fh.closeFile()
        return true
    }
    for p in ["/Library/Safari", "/Library/Mail", "/Library/Messages"]
    where FileManager.default.fileExists(atPath: home + p) {
        return (try? FileManager.default.contentsOfDirectory(atPath: home + p)) != nil
    }
    return false
}

/// 统计 MacPulse 自身占用的 CPU 和内存，口径与“活动监视器”一致（CPU 100% = 占满一个核心，内存为实际占用 phys_footprint）。
/// 除主程序外，还包括由它负责的进程：网页界面的 WebKit 进程、性能监控组件、扫描用的 Python 和 du；
/// 以及 launchd 定时启动的另一个 MacPulse 实例（后台扫描）和它的子进程。
final class UsageSampler {
    struct Part { var cpu = 0.0, mem = 0.0 }
    struct Sample { var cpu: Double?; var mem: Double; var parts: [(String, Part)] }

    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    /// 系统私有函数：返回某个进程的“责任进程”（活动监视器也用它把 WebKit 进程归到对应的 App 下）。取不到时只统计主程序。
    private let responsible: ResponsibleFn? = dlsym(dlopen(nil, RTLD_NOW), "responsibility_get_pid_responsible_for_pid")
        .map { unsafeBitCast($0, to: ResponsibleFn.self) }
    private let me = getpid()
    private let exePath = Bundle.main.executableURL?.resolvingSymlinksInPath().path ?? ""
    private let monitorExe = URL(fileURLWithPath: monitorPath).resolvingSymlinksInPath().path
    private var prevCPU: [pid_t: UInt64] = [:]   // 上次采样时各进程累计的 CPU 时间（Mach 时钟单位）
    private var prevAbs: UInt64 = 0
    private var paths: [pid_t: String] = [:]

    func reset() { prevCPU = [:]; prevAbs = 0 }

    private func path(_ pid: pid_t) -> String {
        if let p = paths[pid] { return p }
        var buf = [CChar](repeating: 0, count: 4096)
        let p = proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
        paths[pid] = p
        return p
    }

    private func category(_ pid: pid_t) -> String {
        if pid == me { return "主程序" }
        let p = path(pid)
        if p == monitorExe { return "性能监控组件" }
        if p.contains("/WebKit.framework/") || p.contains("/XPCServices/") { return "网页界面" }
        return "扫描与后台任务"
    }

    func sample() -> Sample {
        var pids: [pid_t] = [me]
        if let responsible = responsible {
            let n = proc_listallpids(nil, 0)
            var all = [pid_t](repeating: 0, count: Int(max(0, n)) + 64)
            let got = Int(proc_listallpids(&all, Int32(all.count * MemoryLayout<pid_t>.size)))
            var owner: [pid_t: pid_t] = [:]
            var owners: Set<pid_t> = [me]
            for pid in all.prefix(max(0, got)) where pid > 0 {
                let r = responsible(pid)
                owner[pid] = r
                if r == pid && pid != me && path(pid) == exePath { owners.insert(pid) }
            }
            paths = paths.filter { owner[$0.key] != nil }   // 进程退出后清掉缓存，避免 pid 被复用时认错
            pids = owner.compactMap { pid, r in pid != me && owners.contains(r) ? pid : nil } + [me]
        }
        let nowAbs = mach_absolute_time()
        var cur: [pid_t: UInt64] = [:]
        var parts: [String: Part] = [:]
        var mem = 0.0, cpuTicks: UInt64 = 0
        for pid in pids {
            var ri = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &ri) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            guard ok == 0 else { continue }
            let t = ri.ri_user_time + ri.ri_system_time
            cur[pid] = t
            // 上次采样之后才启动的进程，全部 CPU 时间都算在这段时间里
            let d: UInt64 = prevCPU[pid].map { t > $0 ? t - $0 : 0 }
                ?? (prevAbs > 0 && ri.ri_proc_start_abstime >= prevAbs ? t : 0)
            cpuTicks += d
            mem += Double(ri.ri_phys_footprint)
            let c = category(pid)
            parts[c, default: Part()].mem += Double(ri.ri_phys_footprint)
            parts[c, default: Part()].cpu += Double(d)
        }
        // rusage 的 CPU 时间和 mach_absolute_time 用同一种时钟单位，直接相除即可
        let span = prevAbs > 0 && nowAbs > prevAbs ? Double(nowAbs - prevAbs) : 0
        prevCPU = cur
        prevAbs = nowAbs
        let order = ["主程序", "网页界面", "性能监控组件", "扫描与后台任务"]
        let list = order.compactMap { name in parts[name].map { p in
            (name, Part(cpu: span > 0 ? p.cpu / span * 100 : 0, mem: p.mem)) } }
        return Sample(cpu: span > 0 ? Double(cpuTicks) / span * 100 : nil, mem: mem, parts: list)
    }
}

/// 工具栏右上角的“当前程序占用”小卡片：标题在上，CPU 和内存在下。
/// macOS 26 上用系统玻璃材质，与工具栏按钮的底座一致；更早的系统用浅色圆角底。
final class UsageCard: NSView {
    let title = NSTextField(labelWithString: "当前程序占用")
    let value = NSTextField(labelWithString: "CPU –  内存 –")
    private let content = NSView()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 188, height: 36))
        title.font = .systemFont(ofSize: 10, weight: .medium)
        title.textColor = .secondaryLabelColor
        value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        value.textColor = .secondaryLabelColor
        value.lineBreakMode = .byClipping
        let stack = NSStackView(views: [title, value])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        content.autoresizingMask = [.width, .height]
        let host: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = 18
            glass.contentView = content
            host = glass
        } else {
            content.wantsLayer = true
            content.layer?.cornerRadius = 10
            host = content
        }
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor), host.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.topAnchor.constraint(equalTo: topAnchor), host.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: 188), heightAnchor.constraint(equalToConstant: 36),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if #available(macOS 26.0, *) { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            content.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.12).cgColor
        }
    }

    func show(cpu: String?, mem: String) {
        let dim: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.secondaryLabelColor, .font: value.font!]
        let strong: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.labelColor,
                                                     .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)]
        let text = NSMutableAttributedString(string: "CPU ", attributes: dim)
        text.append(NSAttributedString(string: cpu ?? "–", attributes: strong))
        text.append(NSAttributedString(string: "  内存 ", attributes: dim))
        text.append(NSAttributedString(string: mem, attributes: strong))
        value.attributedStringValue = text
    }
}

/// 可以直接拖进“系统设置 → 完全磁盘访问权限”列表的 App 图标
final class DragAppView: NSView, NSDraggingSource {
    let url: URL
    let icon: NSImage

    init(url: URL) {
        self.url = url
        icon = NSWorkspace.shared.icon(forFile: url.path)
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: 108))
        toolTip = "把这个图标拖进系统设置的「完全磁盘访问权限」列表"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { NSSize(width: 220, height: 108) }
    private var iconRect: NSRect { NSRect(x: (bounds.width - 64) / 2, y: 32, width: 64, height: 64) }

    override func draw(_ dirtyRect: NSRect) {
        let box = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 12, yRadius: 12)
        NSColor.controlAccentColor.withAlphaComponent(0.07).setFill()
        box.fill()
        box.setLineDash([5, 4], count: 2, phase: 0)
        box.lineWidth = 1.5
        NSColor.controlAccentColor.withAlphaComponent(0.55).setStroke()
        box.stroke()
        icon.draw(in: iconRect)
        let label = "拖动我 · MacPulse" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .medium),
                                                    .foregroundColor: NSColor.secondaryLabelColor]
        let size = label.size(withAttributes: attrs)
        label.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: 11), withAttributes: attrs)
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    override func mouseDown(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(iconRect, contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

/// 授权引导窗口：打开系统设置、拖入图标，并自动检测授权是否生效
final class PermissionGuide: NSObject, NSWindowDelegate {
    let window: NSWindow
    let statusLabel = NSTextField(labelWithString: "")
    let spinner = NSProgressIndicator()
    let primary = NSButton(title: "打开系统设置", target: nil, action: nil)
    var timer: Timer?
    var granted = false
    let onScan: () -> Void

    init(onScan: @escaping () -> Void) {
        self.onScan = onScan
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 480),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "完全磁盘访问权限"
        window.isReleasedWhenClosed = false
        window.delegate = self

        let width: CGFloat = 472
        func wrapping(_ text: String, size: CGFloat = 13, color: NSColor = .labelColor) -> NSTextField {
            let f = NSTextField(wrappingLabelWithString: text)
            f.font = .systemFont(ofSize: size)
            f.textColor = color
            f.isSelectable = false
            f.preferredMaxLayoutWidth = width
            f.widthAnchor.constraint(equalToConstant: width).isActive = true
            return f
        }
        let title = NSTextField(labelWithString: "让 MacPulse 统计所有文件夹")
        title.font = .systemFont(ofSize: 18, weight: .semibold)
        let body = wrapping("邮件、信息、Safari、废纸篓等位置受 macOS 保护，需要「完全磁盘访问权限」才能统计它们占用的空间。"
                            + "MacPulse 只读取文件大小，不读取文件内容，也不会修改或删除任何文件。",
                            color: .secondaryLabelColor)
        let steps = wrapping("1. 点下面的「打开系统设置」\n"
                             + "2. 把下方的 MacPulse 图标拖进系统设置右侧的列表\n"
                             + "    （也可以点列表下方的 +，在「应用程序」里选择 MacPulse）\n"
                             + "3. 确认 MacPulse 旁边的开关已打开")
        let note = wrapping("如果列表里已经有 MacPulse，开关也开着，这里却一直没有变化：选中它点 − 删除，再重新拖入一次。",
                            size: 12, color: .tertiaryLabelColor)

        let drag = DragAppView(url: Bundle.main.bundleURL)
        let dragRow = NSStackView(views: [drag])
        dragRow.widthAnchor.constraint(equalToConstant: width).isActive = true
        dragRow.alignment = .centerY
        dragRow.distribution = .gravityAreas

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        statusLabel.font = .systemFont(ofSize: 13, weight: .medium)
        let statusRow = NSStackView(views: [spinner, statusLabel])
        statusRow.spacing = 8

        let later = NSButton(title: "稍后", target: self, action: #selector(closeWindow))
        later.keyEquivalent = "\u{1b}"
        primary.target = self
        primary.action = #selector(primaryClicked)
        primary.keyEquivalent = "\r"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [spacer, later, primary])
        buttons.widthAnchor.constraint(equalToConstant: width).isActive = true

        let stack = NSStackView(views: [title, body, steps, dragRow, note, statusRow, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.setCustomSpacing(6, after: title)
        stack.setCustomSpacing(18, after: note)
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 20, right: 24)
        window.contentView = stack
        window.center()
    }

    func show() {
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        timer?.invalidate()
        if !granted {
            timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.refresh() }
        }
    }

    func refresh() {
        granted = hasFullDiskAccess()
        if granted {
            timer?.invalidate()
            spinner.stopAnimation(nil)
            statusLabel.stringValue = "✅ 已获得完全磁盘访问权限，可以开始完整扫描了"
            statusLabel.textColor = .systemGreen
            primary.title = "立即扫描"
        } else {
            spinner.startAnimation(nil)
            statusLabel.stringValue = "正在等待授权…授权后这里会自动更新"
            statusLabel.textColor = .secondaryLabelColor
            primary.title = "打开系统设置"
        }
    }

    @objc func primaryClicked() {
        if granted {
            window.close()
            onScan()
        } else {
            NSWorkspace.shared.open(fdaURL)
        }
    }

    @objc func closeWindow() { window.close() }

    func windowWillClose(_ note: Notification) { timer?.invalidate() }
}

/// 菜单栏面板中的网页：本程序未激活时第一次点按也能直接响应
final class PanelWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSToolbarDelegate,
                         WKNavigationDelegate, WKScriptMessageHandler, NSMenuDelegate, NSPopoverDelegate {
    var window: NSWindow!
    var web: WKWebView!
    var statusItem: NSStatusItem!
    var busyText: String?                    // 临时状态（如“正在删除…”），优先显示在窗口副标题里
    let usageCard = UsageCard()
    let usage = UsageSampler()
    var usageTimer: Timer?
    var scanItem: NSToolbarItem?
    var scanProcess: Process?
    var scanStarted = Date()
    var lastReportMTime: Date?
    var tickTimer: Timer?
    var freeMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    var scanMenuItem = NSMenuItem(title: "立即扫描", action: #selector(startScan), keyEquivalent: "")
    var guide: PermissionGuide?
    var deletedPaths: [[String: Any]] = []  // 本次运行中删除过的项目，刷新报告后继续标记
    var perfProc: Process?                   // 性能监控组件
    var perfArgs: [String] = []              // 当前运行参数，参数变化时才重启组件
    var pageOn = false                       // “性能监控”页面是否可见
    var pageMetrics: [String] = []           // 页面上开启的卡片
    var barCards = loadMenubarItems()        // 菜单栏显示的项目
    var panelCards = loadPerfCards()         // 面板显示的模块：性能监控页面上开启的卡片
    var alertFree = alertFreeBytes()
    var latest: [String: Any] = [:]          // 最近一次性能采样
    var history: [String] = []               // 最近的采样（JSON），打开面板时用于绘制小图
    let contextMenu = NSMenu()               // 右键菜单
    var popover: NSPopover?                  // 点按菜单栏图标弹出的面板
    var panelWeb: PanelWebView?
    var panelReady = false
    var panelOpen = false
    var panelHeight: CGFloat = 480
    var panelMonitors: [Any] = []
    var panelRelease: Timer?
    var restoreScript = ""                   // 重新载入报告时恢复浏览位置

    // MARK: 启动

    func applicationDidFinishLaunching(_ note: Notification) {
        buildMainMenu()
        buildWindow()
        buildStatusItem()
        loadReport()
        lastReportMTime = reportMTime()
        updateStatusLine()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.tick() }
        usageTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.updateUsage() }
        usageTimer?.tolerance = 0.5
        showWindow()
        updateUsage()
        // 没有完全磁盘访问权限（或命令行要求）时，打开授权引导
        if CommandLine.arguments.contains("--permission") || !hasFullDiskAccess() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.openPermission() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow()
        return true
    }

    // MARK: 窗口

    func buildWindow() {
        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "macpulse")
        web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = self

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 860),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "MacPulse"
        window.subtitle = ""   // 显示报告更新时间、扫描进度（见 updateStatusLine）
        window.minSize = NSSize(width: 720, height: 520)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = web
        window.setFrameAutosaveName("MacPulseMain")
        if !window.setFrameUsingName("MacPulseMain") { window.center() }

        let toolbar = NSToolbar(identifier: "MacPulseToolbar")
        toolbar.delegate = self
        // 与 macOS 自带应用一致：只显示图标（悬停显示说明）；右键工具栏可以改成“图标和文本”，选择会被记住
        toolbar.displayMode = .iconOnly
        toolbar.autosavesConfiguration = true
        window.toolbar = toolbar
        window.toolbarStyle = .unified

    }

    @objc func showWindow() {
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ note: Notification) {
        // 关闭窗口后只留在菜单栏
        NSApp.setActivationPolicy(.accessory)
        stopPerf()
    }

    func applicationWillTerminate(_ note: Notification) { killMonitor() }

    // MARK: 工具栏

    let scanID = NSToolbarItem.Identifier("scan")
    let usageID = NSToolbarItem.Identifier("usage")
    let refreshID = NSToolbarItem.Identifier("refresh")
    let browserID = NSToolbarItem.Identifier("browser")
    let folderID = NSToolbarItem.Identifier("folder")

    func toolbarDefaultItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] {
        // 左侧是窗口标题和副标题（报告更新时间），按钮集中在右侧，最右上角是本程序的资源占用
        [.flexibleSpace, scanID, refreshID, folderID, browserID, .space, usageID]
    }

    func toolbarAllowedItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(t) + [.space]
    }

    func toolbar(_ t: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        func button(_ label: String, _ symbol: String, _ action: Selector, _ tip: String) {
            item.label = label
            item.paletteLabel = label
            item.toolTip = tip
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            item.target = self
            item.action = action
            item.isBordered = true
        }
        switch id {
        case scanID:
            button("立即扫描", "arrow.triangle.2.circlepath", #selector(startScan), "重新统计各目录的大小（需要几分钟）")
            scanItem = item
        case refreshID:
            button("刷新", "arrow.clockwise", #selector(refreshReport), "重新载入报告")
        case folderID:
            button("数据目录", "folder", #selector(openDataFolder), "在 Finder 中打开 ~/.macpulse")
        case browserID:
            button("浏览器", "safari", #selector(openInBrowser), "在浏览器中打开报告")
        case usageID:
            item.view = usageCard
            item.label = ""
            item.paletteLabel = "当前程序占用"
        default:
            return nil
        }
        return item
    }

    // MARK: 菜单栏常驻

    func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem.button else { return }
        button.imagePosition = .imageOnly
        button.target = self
        button.action = #selector(statusClicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        // 点按打开面板；右键（或按住 Control 点按）显示菜单
        contextMenu.delegate = self
        freeMenuItem.isEnabled = false
        contextMenu.addItem(freeMenuItem)
        contextMenu.addItem(.separator())
        contextMenu.addItem(withTitle: "打开 MacPulse 窗口", action: #selector(showWindow), keyEquivalent: "").target = self
        contextMenu.addItem(withTitle: "打开性能监控", action: #selector(openPerfPage), keyEquivalent: "").target = self
        scanMenuItem.target = self
        contextMenu.addItem(scanMenuItem)
        contextMenu.addItem(.separator())
        contextMenu.addItem(withTitle: "退出 MacPulse", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        updateFreeSpace()
        refreshMonitor()
    }

    @objc func statusClicked(_ sender: NSStatusBarButton) {
        let e = NSApp.currentEvent
        if e?.type == .rightMouseUp || e?.modifierFlags.contains(.control) == true {
            popover?.performClose(nil)
            updateFreeSpace()
            statusItem.menu = contextMenu
            sender.performClick(nil)
            statusItem.menu = nil
        } else {
            togglePanel()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === contextMenu { statusItem.menu = nil }
    }

    @objc func openPerfPage() {
        showWindow()
        web.evaluateJavaScript("window.mpShowPage && window.mpShowPage('perf')")
    }

    func updateFreeSpace() {
        guard let d = diskSpace() else { return }
        let low = d.free < alertFree
        let pct = Int(((d.total - d.free) / d.total * 100).rounded())
        freeMenuItem.title = "可用 \(formatBytes(d.free))，共 \(formatBytes(d.total))（已用 \(pct)%）" + (low ? " · 空间不足" : "")
        statusItem.button?.toolTip = "MacPulse：可用 \(formatBytes(d.free))"
        updateStatusTitle()
    }

    /// 菜单栏：小标题在上、数值在下；网络为上传 / 下载两行。
    /// 小标题与上行速率、数值与下行速率分别共用同一条基线；每项按最大可能宽度固定占位，数值变化时不会左右移动。
    func updateStatusTitle() {
        guard let button = statusItem.button else { return }
        if barCards.isEmpty {
            let img = NSImage(systemSymbolName: "internaldrive", accessibilityDescription: "MacPulse")
            img?.isTemplate = true
            button.image = img
            return
        }
        let dark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let ink: NSColor = dark ? .white : .black
        let capAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 7, weight: .regular), .foregroundColor: ink]
        let valAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                                                       .foregroundColor: ink]
        let rateAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular),
                                                        .foregroundColor: ink]
        let upColor = NSColor(srgbRed: 0.92, green: 0.41, blue: 0.20, alpha: 1)    // 与页面中“上传”同色
        let downColor = NSColor(srgbRed: 0.16, green: 0.47, blue: 0.84, alpha: 1)  // 与页面中“下载”同色
        // 各行文字的基线与圆点位置：下行速率与数值同一基线，圆点与所在行的文字垂直居中
        let capBase: CGFloat = 14, valBase: CGFloat = 3, rateHigh: CGFloat = 12, rateLow: CGFloat = 3
        let dotHigh: CGFloat = 12.7, dotLow: CGFloat = 3.7
        func num(_ g: String, _ k: String) -> Double? { (latest[g] as? [String: Any])?[k] as? Double }
        func pct(_ v: Double?) -> String { v.map { String(format: "%.0f%%", min(100, max(0, $0))) } ?? "--" }
        enum Seg { case stat(String, String, Bool), rates(Double?, Double?) }
        var segs: [Seg] = []
        for id in barCards {
            switch id {
            case "cpu": segs.append(.stat("CPU", pct(num("cpu", "total")), false))
            case "mem":
                let u = num("mem", "used"), t = num("mem", "total") ?? 0
                segs.append(.stat("RAM", pct(u.map { t > 0 ? $0 / t * 100 : 0 }), false))
            case "disk":
                let d = diskSpace()
                segs.append(.stat("SSD", pct(d.map { ($0.total - $0.free) / $0.total * 100 }), d.map { $0.free < alertFree } ?? false))
            case "net": segs.append(.rates(num("net", "tx"), num("net", "rx")))
            case "gpu": segs.append(.stat("GPU", pct((latest["gpu"] as? [[String: Any]])?.first?["util"] as? Double), false))
            default: break
            }
        }
        func width(_ s: String, _ a: [NSAttributedString.Key: Any]) -> CGFloat { ceil((s as NSString).size(withAttributes: a).width) }
        let dot: CGFloat = 5, dotGap: CGFloat = 4, gap: CGFloat = 10, height: CGFloat = 22
        // 按两位数占位（与 Stats 相同的紧凑间距），出现 100% 时才加宽
        let pctW = width("99%", valAttrs), rateW = width("999 MB/s", rateAttrs)
        let widths: [CGFloat] = segs.map {
            switch $0 {
            case let .stat(cap, val, _): return max(width(cap, capAttrs), pctW, width(val, valAttrs))
            case .rates: return dot + dotGap + rateW
            }
        }
        let total = widths.reduce(0, +) + gap * CGFloat(max(0, segs.count - 1))
        let image = NSImage(size: NSSize(width: total, height: height), flipped: false) { _ in
            var x: CGFloat = 0
            for (i, seg) in segs.enumerated() {
                switch seg {
                case let .stat(cap, val, alert):
                    // 不带 .usesLineFragmentOrigin 时，矩形原点即文字基线
                    (cap as NSString).draw(with: NSRect(x: x, y: capBase, width: widths[i], height: 9), options: [], attributes: capAttrs)
                    var a = valAttrs
                    if alert { a[.foregroundColor] = NSColor.systemRed }
                    (val as NSString).draw(with: NSRect(x: x, y: valBase, width: widths[i], height: 13), options: [], attributes: a)
                case let .rates(up, down):
                    for (base, dy, item) in [(rateHigh, dotHigh, (up, upColor)), (rateLow, dotLow, (down, downColor))] {
                        ((item.0 ?? 0) >= 1000 ? item.1 : ink.withAlphaComponent(0.35)).setFill()
                        NSBezierPath(ovalIn: NSRect(x: x, y: dy, width: dot, height: dot)).fill()
                        let t = item.0.map(barRate) ?? "--"
                        let tw = width(t, rateAttrs)
                        (t as NSString).draw(with: NSRect(x: x + widths[i] - tw, y: base, width: tw, height: 11), options: [], attributes: rateAttrs)
                    }
                }
                x += widths[i] + gap
            }
            return true
        }
        image.isTemplate = false
        button.image = image
    }

    // MARK: 菜单栏面板

    var panelURL: URL {
        URL(fileURLWithPath: (scriptPath as NSString).deletingLastPathComponent).appendingPathComponent("app/panel.html")
    }

    func togglePanel() {
        if let p = popover, p.isShown { p.performClose(nil); return }
        guard let button = statusItem.button else { return }
        panelRelease?.invalidate()
        panelRelease = nil
        if popover == nil {
            let config = WKWebViewConfiguration()
            config.userContentController.add(self, name: "macpulse")
            let w = PanelWebView(frame: NSRect(x: 0, y: 0, width: 300, height: panelHeight), configuration: config)
            w.setValue(false, forKey: "drawsBackground")
            let vc = NSViewController()
            vc.view = w
            let p = NSPopover()
            p.contentViewController = vc
            p.contentSize = NSSize(width: 300, height: panelHeight)
            p.behavior = .applicationDefined
            p.animates = true
            p.delegate = self
            popover = p
            panelWeb = w
            panelReady = false
            w.loadFileURL(panelURL, allowingReadAccessTo: panelURL.deletingLastPathComponent())
        }
        panelOpen = true
        refreshMonitor()
        popover?.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if panelReady { sendPanelInit() }
        // 点按面板以外的位置时关闭（不激活本程序，以免把主窗口带到最前）
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            self?.popover?.performClose(nil)
        }) { panelMonitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] e in
            guard let self = self else { return e }
            if e.window !== self.popover?.contentViewController?.view.window && e.window !== self.statusItem.button?.window {
                self.popover?.performClose(nil)
            }
            return e
        }) { panelMonitors.append(l) }
    }

    func popoverDidClose(_ note: Notification) {
        panelOpen = false
        panelMonitors.forEach { NSEvent.removeMonitor($0) }
        panelMonitors = []
        refreshMonitor()
        // 一分钟内没有再次打开就释放面板的网页进程，节省内存
        panelRelease = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in
            guard let self = self, !self.panelOpen else { return }
            self.popover = nil
            self.panelWeb = nil
            self.panelReady = false
        }
    }

    func sendPanelInit() {
        let cfg: [String: Any] = ["cards": panelCards, "alertFree": alertFree]
        guard let w = panelWeb, let data = try? JSONSerialization.data(withJSONObject: cfg),
              let json = String(data: data, encoding: .utf8) else { return }
        w.evaluateJavaScript("window.mpPanelInit && window.mpPanelInit(\(json), [\(history.joined(separator: ","))])")
    }

    func resizePanel(_ h: Double) {
        guard let p = popover else { return }
        let maxH = ((statusItem.button?.window?.screen ?? NSScreen.main)?.visibleFrame.height ?? 800) - 24
        panelHeight = min(max(120, CGFloat(h)), maxH)
        if abs(p.contentSize.height - panelHeight) > 0.5 { p.contentSize = NSSize(width: 300, height: panelHeight) }
    }

    // MARK: 结束进程

    /// 与性能监控组件相同的取名方式（proc_name 最长 32 字节，过长时用可执行文件名）
    func processName(_ pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: 256)
        proc_name(pid, &buf, UInt32(buf.count))
        var name = String(cString: buf)
        if name.isEmpty || name.utf8.count >= 31 {
            var path = [CChar](repeating: 0, count: 4096)
            if proc_pidpath(pid, &path, UInt32(path.count)) > 0 {
                let full = (String(cString: path) as NSString).lastPathComponent
                if full.count >= name.count { name = full }
            }
        }
        return name
    }

    func requestKill(pid: pid_t, name: String) {
        let critical: Set<String> = ["kernel_task", "launchd", "WindowServer", "loginwindow", "logd", "opendirectoryd",
                                     "configd", "securityd", "coreservicesd", "notifyd", "UserEventAgent", "powerd", "syslogd"]
        if pid <= 1 || pid == getpid() || critical.contains(name) {
            showAlert("不能结束「\(name)」", pid == getpid() ? "这是 MacPulse 本身。" : "这是 macOS 的核心进程，结束后可能导致系统异常或注销。")
            return
        }
        let current = processName(pid)
        guard !current.isEmpty, current == name || name.hasPrefix(current) || current.hasPrefix(name) else {
            sendJS("mpKillResult", [name, true, ""])   // 进程已退出（或 PID 已被其他进程使用）
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "结束进程「\(name)」？"
        alert.informativeText = "PID \(pid)。该进程中未保存的内容将会丢失。"
        let ok = alert.addButton(withTitle: "结束进程")
        ok.hasDestructiveAction = true
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .alertFirstButtonReturn else { return }
            self?.sendSignal(pid: pid, name: current, label: name, sig: SIGTERM)
        }
    }

    func sendSignal(pid: pid_t, name: String, label: String, sig: Int32) {
        if kill(pid, sig) != 0 {
            let err = errno
            if err == ESRCH { sendJS("mpKillResult", [label, true, ""]); return }
            showAlert("无法结束「\(label)」", err == EPERM ? "该进程属于系统或其他用户，没有权限结束。" : String(cString: strerror(err)))
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self = self else { return }
            let alive = kill(pid, 0) == 0 && self.processName(pid) == name
            guard alive && sig == SIGTERM else {
                self.sendJS("mpKillResult", [label, !alive, alive ? "未能结束「\(label)」" : ""])
                return
            }
            let a = NSAlert()
            a.alertStyle = .warning
            a.messageText = "「\(label)」未响应"
            a.informativeText = "是否强制结束？进程将立即终止。"
            let force = a.addButton(withTitle: "强制结束")
            force.hasDestructiveAction = true
            a.addButton(withTitle: "取消")
            a.beginSheetModal(for: self.window) { resp in
                if resp == .alertFirstButtonReturn { self.sendSignal(pid: pid, name: name, label: label, sig: SIGKILL) }
            }
        }
    }

    // MARK: 主菜单

    func buildMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 MacPulse", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 MacPulse", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 MacPulse", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let fileItem = NSMenuItem()
        main.addItem(fileItem)
        let fileMenu = NSMenu(title: "文件")
        fileMenu.addItem(withTitle: "立即扫描", action: #selector(startScan), keyEquivalent: "r").target = self
        fileMenu.addItem(withTitle: "刷新报告", action: #selector(refreshReport), keyEquivalent: "R").target = self
        fileMenu.addItem(withTitle: "在浏览器中打开报告", action: #selector(openInBrowser), keyEquivalent: "").target = self
        fileMenu.addItem(withTitle: "授予完全磁盘访问权限…", action: #selector(openPermission), keyEquivalent: "").target = self
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        // 标准编辑菜单：没有这些菜单项时，⌘V 等快捷键不会传给网页中的输入框
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        let plain = editMenu.addItem(withTitle: "粘贴并匹配样式", action: #selector(NSTextView.pasteAsPlainText(_:)), keyEquivalent: "V")
        plain.keyEquivalentModifierMask = [.command, .option, .shift]
        editMenu.addItem(withTitle: "删除", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        let winItem = NSMenuItem()
        main.addItem(winItem)
        let winMenu = NSMenu(title: "窗口")
        winMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: "显示主窗口", action: #selector(showWindow), keyEquivalent: "1").target = self
        winItem.submenu = winMenu
        NSApp.mainMenu = main
    }

    // MARK: 报告

    func reportMTime() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: reportURL.path))?[.modificationDate] as? Date
    }

    func loadReport() {
        let ucc = web.configuration.userContentController
        ucc.removeAllUserScripts()
        ucc.addUserScript(WKUserScript(source: perfConfigScript() + restoreScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if FileManager.default.fileExists(atPath: reportURL.path) {
            web.loadFileURL(reportURL, allowingReadAccessTo: dataDir)
        } else {
            web.loadHTMLString("""
            <html><body style="font:15px -apple-system,'PingFang SC',sans-serif;color:#52514e;display:flex;
            align-items:center;justify-content:center;height:90vh;text-align:center">
            <div><h2 style="color:#0b0b0b;font-weight:600">还没有扫描数据</h2>
            <p>点击窗口左上角的「立即扫描」，几分钟后就能看到各目录的占用情况。</p></div></body></html>
            """, baseURL: nil)
        }
    }

    /// 重新载入报告，同时保留当前浏览位置（滚动位置、正在查看的目录）
    @objc func refreshReport() {
        web.evaluateJavaScript("window.mpGetState ? window.mpGetState() : null") { [weak self] result, _ in
            guard let self = self else { return }
            var source = ""
            if let json = result as? String { source += "window.__mpRestore = \(json);" }
            if let data = try? JSONSerialization.data(withJSONObject: self.deletedPaths),
               let json = String(data: data, encoding: .utf8) {
                source += "window.__mpDeletedList = \(json);"
            }
            self.restoreScript = source
            self.loadReport()
        }
    }

    func tick() {
        updateStatusLine()
        if Int(Date().timeIntervalSince1970) % 60 < 3 { updateFreeSpace() }
        let m = reportMTime()
        if scanProcess == nil, m != nil, m != lastReportMTime {
            lastReportMTime = m
            refreshReport()  // 后台任务更新了报告
        }
    }

    func updateStatusLine() {
        var text = "还没有扫描数据"
        if let busy = busyText {
            text = busy
        } else if scanProcess != nil {
            text = "正在扫描…（已进行 \(Int(Date().timeIntervalSince(scanStarted))) 秒）"
        } else if let m = reportMTime() {
            let f = DateFormatter()
            f.dateFormat = Calendar.current.isDateInToday(m) ? "今天 HH:mm" : "M月d日 HH:mm"
            text = "报告更新于 " + f.string(from: m)
        }
        if window.subtitle != text { window.subtitle = text }
    }

    // MARK: 本程序占用（工具栏右上角）

    func updateUsage() {
        // 窗口不可见时不采样，省电；重新可见后先建立基线，下一次再显示 CPU
        guard window.isVisible, window.occlusionState.contains(.visible) else { usage.reset(); return }
        let s = usage.sample()
        let cores = Double(max(1, ProcessInfo.processInfo.activeProcessorCount))
        func pct(_ v: Double) -> String { let x = v / cores; return x < 9.95 ? String(format: "%.1f%%", x) : String(format: "%.0f%%", x) }
        usageCard.show(cpu: s.cpu.map(pct), mem: formatBytes(s.mem))
        var tip = ["MacPulse 当前占用"]
        for (name, p) in s.parts {
            tip.append("\(name)：" + (s.cpu == nil ? "" : "CPU \(pct(p.cpu)) · ") + "内存 \(formatBytes(p.mem))")
        }
        usageCard.toolTip = tip.joined(separator: "\n")
    }

    // MARK: 扫描

    @objc func startScan() {
        guard scanProcess == nil else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: pythonPath)
        p.arguments = [scriptPath, "scan"]
        var env = ProcessInfo.processInfo.environment
        env["PYTHONIOENCODING"] = "utf-8"
        env["PYTHONUNBUFFERED"] = "1"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        var output = ""
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if let s = String(data: d, encoding: .utf8), !s.isEmpty {
                DispatchQueue.main.async { output += s }
            }
        }
        p.terminationHandler = { proc in
            DispatchQueue.main.async {
                pipe.fileHandleForReading.readabilityHandler = nil
                self.scanFinished(status: proc.terminationStatus, output: output)
            }
        }
        do {
            try p.run()
        } catch {
            showAlert("无法开始扫描", "\(error.localizedDescription)\n\nPython：\(pythonPath)\n脚本：\(scriptPath)")
            return
        }
        scanProcess = p
        scanStarted = Date()
        scanItem?.isEnabled = false
        scanMenuItem.isEnabled = false
        scanMenuItem.title = "正在扫描…"
        updateStatusLine()
    }

    func scanFinished(status: Int32, output: String) {
        scanProcess = nil
        scanItem?.isEnabled = true
        scanMenuItem.isEnabled = true
        scanMenuItem.title = "立即扫描"
        lastReportMTime = reportMTime()
        updateStatusLine()
        updateFreeSpace()
        if status != 0 {
            showAlert("扫描没有完成", String(output.suffix(1500)))
            return
        }
        refreshReport()
    }

    func showAlert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.alertStyle = .warning
        a.runModal()
    }

    // MARK: 其他操作

    @objc func openInBrowser() {
        if FileManager.default.fileExists(atPath: reportURL.path) { NSWorkspace.shared.open(reportURL) }
    }

    @objc func openDataFolder() {
        NSWorkspace.shared.open(dataDir)
    }

    @objc func openPermission() {
        if guide == nil {
            guide = PermissionGuide(onScan: { [weak self] in self?.startScan() })
        }
        guide?.show()
    }

    // 报告页面发来的请求：在 Finder 中显示、拷贝路径、扫描、授权
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let action = body["action"] as? String else { return }
        let path = body["path"] as? String ?? ""
        switch action {
        case "reveal":
            var url = URL(fileURLWithPath: path)
            // 路径可能已被删除：退而求其次显示还存在的上级目录
            while !FileManager.default.fileExists(atPath: url.path) && url.path != "/" {
                url.deleteLastPathComponent()
            }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case "copy":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
        case "scan":
            if message.webView === panelWeb { popover?.performClose(nil) }
            startScan()
        case "permission":
            openPermission()
        case "delete":
            requestDelete(path: path, size: (body["size"] as? Double) ?? 0)
        case "saveConfig":
            saveConfig(body["settings"] as? [String: Any] ?? [:])
        case "list":
            listDirectory(path, known: Set(body["known"] as? [String] ?? []))
        case "perf":
            if body["on"] as? Bool == true { startPerf(metrics: body["metrics"] as? String ?? "") } else { stopPerf() }
        case "reloadConfig":
            barCards = loadMenubarItems()
            panelCards = loadPerfCards()
            alertFree = alertFreeBytes()
            refreshMonitor()
            updateFreeSpace()
            if panelOpen && panelReady { sendPanelInit() }
        case "killProcess":
            requestKill(pid: pid_t((body["pid"] as? Int) ?? 0), name: body["name"] as? String ?? "")
        case "panelReady":
            panelReady = true
            if panelOpen { sendPanelInit() }
        case "panelSize":
            resizePanel((body["h"] as? Double) ?? 480)
        case "openWindow":
            popover?.performClose(nil)
            showWindow()
        case "openPerf":
            popover?.performClose(nil)
            openPerfPage()
        case "closePanel":
            popover?.performClose(nil)
        case "quit":
            NSApp.terminate(nil)
        case "cli":
            runCli(id: body["id"] as? String ?? "", args: body["args"] as? [String] ?? [],
                   input: body["input"] as? String ?? "")
        default:
            break
        }
    }

    // MARK: 删除

    func displayPath(_ p: String) -> String {
        let home = NSHomeDirectory()
        return p == home ? "~" : p.hasPrefix(home + "/") ? "~" + p.dropFirst(home.count) : p
    }

    /// 不允许删除的位置（与报告页面的规则一致；这里是最终把关，不依赖页面）
    func protectedReason(_ path: String) -> String? {
        let home = NSHomeDirectory()
        let p = (path as NSString).standardizingPath
        var exact: Set<String> = ["/", home, "/Users", "/Applications", "/Library", "/System", "/private", "/opt", "/usr",
                                  "/usr/local", "/Users/Shared", "/opt/homebrew"]
        for sub in ["/Library", "/Library/Containers", "/Library/Group Containers", "/Library/Application Support",
                    "/Library/Caches", "/Library/Preferences", "/Documents", "/Desktop", "/Downloads", "/Pictures",
                    "/Movies", "/Music", "/Applications", "/.Trash"] {
            exact.insert(home + sub)
        }
        if exact.contains(p) { return "基础目录，不可删除。可删除其中的具体子项。" }
        for prefix in ["/System/", "/private/", "/usr/", "/bin/", "/sbin/"] where p.hasPrefix(prefix) && !p.hasPrefix("/usr/local/") {
            return "由 macOS 管理的系统目录，不可手动删除。"
        }
        if p.hasPrefix("/opt/homebrew/") { return "由 Homebrew 管理，请使用 brew cleanup 或 brew uninstall。" }
        if p.contains(".app/") { return "应用内部文件。如需卸载，请删除整个应用。" }
        if p.hasPrefix(home + "/.Trash/") { return "已在废纸篓中，清倒废纸篓即可释放。" }
        let own = [dataDir.path, (scriptPath as NSString).deletingLastPathComponent, Bundle.main.bundlePath]
        if own.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) { return "MacPulse 自身的文件。" }
        return nil
    }

    func requestDelete(path: String, size: Double) {
        guard !path.isEmpty else { return }
        if let reason = protectedReason(path) {
            showAlert("不能删除这个项目", reason + "\n\n" + displayPath(path))
            return
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
            markDeleted(path, mode: "missing")
            return
        }
        let url = URL(fileURLWithPath: path)
        let kind = path.hasSuffix(".app") ? "应用" : (isDir.boolValue ? "文件夹" : "文件")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "删除\(kind)「\(url.lastPathComponent)」？"
        alert.informativeText = "\(displayPath(path))\n大小约 \(formatBytes(size))\n\n"
            + "移到废纸篓后还可以恢复；清倒废纸篓后才会真正释放空间。"
        alert.addButton(withTitle: "移到废纸篓")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        let forever = alert.addButton(withTitle: "永久删除…")
        forever.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            switch response {
            case .alertFirstButtonReturn:
                do {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    self.markDeleted(path, mode: "trash")
                } catch {
                    self.showAlert("移到废纸篓失败", error.localizedDescription)
                }
            case .alertThirdButtonReturn:
                self.confirmPermanentDelete(url, size: size)
            default:
                break
            }
        }
    }

    func confirmPermanentDelete(_ url: URL, size: Double) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "永久删除「\(url.lastPathComponent)」？"
        alert.informativeText = "此操作无法撤销，不会经过废纸篓。\n\(displayPath(url.path))\n大小约 \(formatBytes(size))"
        let cancel = alert.addButton(withTitle: "取消")        // 默认按钮是“取消”，防止误按回车
        cancel.keyEquivalent = "\r"
        let del = alert.addButton(withTitle: "永久删除")
        del.hasDestructiveAction = true
        del.keyEquivalent = ""
        alert.beginSheetModal(for: window) { response in
            guard response == .alertSecondButtonReturn else { return }
            self.busyText = "正在删除 \(url.lastPathComponent)…"
            self.updateStatusLine()
            DispatchQueue.global(qos: .userInitiated).async {
                var failure: Error?
                do { try FileManager.default.removeItem(at: url) } catch { failure = error }
                DispatchQueue.main.async {
                    self.busyText = nil
                    self.updateStatusLine()
                    if let e = failure {
                        // 可能删掉了一部分：如果已不存在也标记出来
                        if !FileManager.default.fileExists(atPath: url.path) { self.markDeleted(url.path, mode: "deleted") }
                        self.showAlert("删除没有全部完成", e.localizedDescription)
                    } else {
                        self.markDeleted(url.path, mode: "deleted")
                    }
                }
            }
        }
    }

    func markDeleted(_ path: String, mode: String) {
        let item: [String: Any] = ["path": path, "mode": mode, "time": Date().timeIntervalSince1970]
        deletedPaths.append(item)
        if let data = try? JSONSerialization.data(withJSONObject: item), let json = String(data: data, encoding: .utf8) {
            web.evaluateJavaScript("window.mpDeleted && window.mpDeleted(\(json))")
        }
        updateFreeSpace()
    }

    // MARK: 性能监控

    /// 页面打开（或切换开启的卡片）
    func startPerf(metrics: String) {
        let known: Set<String> = ["cpu", "mem", "net", "gpu", "disk"]
        pageMetrics = metrics.split(separator: ",").map(String.init).filter { known.contains($0) }
        pageOn = true
        refreshMonitor()
    }

    /// 页面关闭或不可见；菜单栏仍需要数据时组件继续运行
    func stopPerf() {
        pageOn = false
        refreshMonitor()
    }

    /// 合并“性能监控页面、菜单栏、面板”的需求，决定监控组件的运行参数：
    /// 页面或面板可见时每秒采样，仅菜单栏显示时每 2 秒采样；进程排行只在页面可见时统计。
    func refreshMonitor() {
        var metrics = Set<String>()
        if pageOn { metrics.formUnion(pageMetrics) }
        metrics.formUnion(barCards)   // 项目与采集项同名
        if panelOpen { metrics.formUnion(panelCards) }
        var args: [String] = []
        if !metrics.isEmpty {
            args = ["--interval", (pageOn || panelOpen) ? "1" : "2", "--metrics", metrics.sorted().joined(separator: ",")]
            if !pageOn { args.append("--no-top") }
        }
        if args == perfArgs && (perfProc != nil || args.isEmpty) { return }
        killMonitor()
        perfArgs = args
        if !args.isEmpty { startMonitor(args) }
    }

    func startMonitor(_ args: [String]) {
        guard FileManager.default.isExecutableFile(atPath: monitorPath) else {
            sendJS("mpPerfError", ["未找到性能监控组件（\(monitorPath)），请重新运行 macpulse install。"])
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: monitorPath)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        var buffer = Data()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            if chunk.isEmpty { h.readabilityHandler = nil; return }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 10) {
                let line = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                guard let json = String(data: line, encoding: .utf8), json.hasPrefix("{"),
                      let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                DispatchQueue.main.async { self?.handleSample(obj, json: json) }
            }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { if self?.perfProc === proc { self?.perfProc = nil } }
        }
        do { try p.run(); perfProc = p } catch {
            sendJS("mpPerfError", ["无法启动性能监控组件：\(error.localizedDescription)"])
        }
    }

    func handleSample(_ obj: [String: Any], json: String) {
        latest = obj
        history.append(json)
        if history.count > 90 { history.removeFirst(history.count - 90) }
        if pageOn { web.evaluateJavaScript("window.mpPerf && window.mpPerf(\(json))") }
        updateStatusTitle()
        if panelOpen && panelReady { panelWeb?.evaluateJavaScript("window.mpPanelSample && window.mpPanelSample(\(json))") }
    }

    func killMonitor() {
        perfProc?.terminate()
        perfProc = nil
        perfArgs = []
    }

    // MARK: 通用通道

    /// 网页通过它调用 macpulse.py 的部分子命令（只允许白名单里的），返回命令输出的 JSON。
    /// 以后新增这类功能只需改 Python 和网页，不必改 App 本身——改 App 会让完全磁盘访问权限失效。
    func runCli(id: String, args: [String], input: String) {
        // “app” 是图形界面专用的通用入口，以后新增的后台功能都放在它下面，不必再改这里
        let allowed: Set<String> = ["app", "ai", "config", "status", "growth", "top"]
        guard let sub = args.first, allowed.contains(sub) else {
            sendJS("mpCliResult", [id, 2, "{\"ok\":false,\"error\":\"不支持的操作\"}"])
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: pythonPath)
            p.arguments = [scriptPath] + args
            var env = ProcessInfo.processInfo.environment
            env["PYTHONIOENCODING"] = "utf-8"
            p.environment = env
            let inPipe = Pipe(), outPipe = Pipe()
            p.standardInput = inPipe
            p.standardOutput = outPipe
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch {
                self.sendJS("mpCliResult", [id, 1, "{\"ok\":false,\"error\":\"无法启动 Python\"}"])
                return
            }
            if let data = input.data(using: .utf8), !data.isEmpty { inPipe.fileHandleForWriting.write(data) }
            try? inPipe.fileHandleForWriting.close()
            let out = outPipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            self.sendJS("mpCliResult", [id, Int(p.terminationStatus), String(data: out, encoding: .utf8) ?? ""])
        }
    }

    // MARK: 现场读取文件夹内容

    func sendJS(_ function: String, _ args: [Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: args),
              let json = String(data: data, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            self.web.evaluateJavaScript("window.\(function) && window.\(function)(...\(json))")
        }
    }

    /// 列出文件夹里的所有项目。文件直接给出占用空间；扫描记录里没有的子文件夹在后台计算大小。
    func listDirectory(_ path: String, known: Set<String>) {
        DispatchQueue.global(qos: .userInitiated).async {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
            var entries: [[String: Any]] = []
            var pending: [URL] = []
            do {
                let items = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys)
                for item in items {
                    let v = try? item.resourceValues(forKeys: Set(keys))
                    let isLink = v?.isSymbolicLink ?? false
                    let isDir = (v?.isDirectory ?? false) && !isLink
                    var e: [String: Any] = ["name": item.lastPathComponent, "dir": isDir, "link": isLink]
                    if !isDir {
                        e["size"] = Double(v?.totalFileAllocatedSize ?? v?.fileAllocatedSize ?? 0)
                    } else if !known.contains(item.lastPathComponent) {
                        pending.append(item)
                    }
                    entries.append(e)
                }
            } catch {
                self.sendJS("mpListed", [path, [], error.localizedDescription])
                return
            }
            self.sendJS("mpListed", [path, entries, NSNull()])
            // 小文件夹通常很快；单个文件夹最多算 8 秒，超时就显示“≥ 已统计到的大小”
            for dir in pending {
                let (bytes, complete) = self.directorySize(dir, deadline: Date().addingTimeInterval(8))
                self.sendJS("mpListSize", [path, dir.lastPathComponent, bytes, complete])
            }
        }
    }

    func directorySize(_ url: URL, deadline: Date) -> (Double, Bool) {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [],
                                                          errorHandler: { _, _ in true }) else { return (0, false) }
        var total = 0.0
        var count = 0
        for case let file as URL in walker {
            if let v = try? file.resourceValues(forKeys: Set(keys)) {
                total += Double(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? 0)
            }
            count += 1
            if count % 400 == 0 && Date() > deadline { return (total, false) }
        }
        return (total, true)
    }

    // MARK: 设置

    func saveConfig(_ settings: [String: Any]) {
        let allowed = ["scan_interval_hours", "alert_free_gb", "alert_growth_gb", "min_growth_mb", "notify"]
        var args = [scriptPath, "config"]
        for key in allowed {
            guard let v = settings[key] else { continue }
            args.append("\(key)=\(v)")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: pythonPath)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PYTHONIOENCODING"] = "utf-8"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.terminationHandler = { proc in
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                let ok = proc.terminationStatus == 0
                let msg = out.split(separator: "\n").last.map(String.init) ?? ""
                if let data = try? JSONSerialization.data(withJSONObject: [msg]), let json = String(data: data, encoding: .utf8) {
                    self.web.evaluateJavaScript("window.mpConfigSaved && window.mpConfigSaved(\(ok), \(json)[0])")
                }
            }
        }
        do { try p.run() } catch {
            web.evaluateJavaScript("window.mpConfigSaved && window.mpConfigSaved(false, '无法启动 Python')")
        }
    }

    // 报告里的外部链接用默认浏览器打开
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.navigationType == .linkActivated, let url = action.request.url, !url.isFileURL {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
