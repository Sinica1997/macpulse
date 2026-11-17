// MacPulse —— Mac 系统监控（原生 AppKit 界面）
//
// 同一个程序有两种运行方式：
//   1. 带子命令运行（由 launchd 定时调用，如 `MacPulse scan --auto`）：只启动 Python 扫描脚本，不加载界面。
//   2. 直接打开：菜单栏常驻显示性能数据；主窗口和面板按需创建，关闭即释放。

import AppKit

HomebrewAuthorization.runIfRequested()
runAsLauncherIfRequested()

let application = NSApplication.shared
let appDelegate = AppDelegate()
application.delegate = appDelegate
application.setActivationPolicy(.accessory)
application.run()
