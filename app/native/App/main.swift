// MacPulse —— Mac 系统监控（原生 AppKit 界面）
//
// 同一个程序有两种运行方式：
//   1. 带子命令运行（由 launchd 定时调用，如 `MacPulse scan --auto`）：只启动 Python 扫描脚本，不加载界面。
//   2. 直接打开：菜单栏常驻显示性能数据；主窗口和面板按需创建，关闭即释放。

import AppKit

// 系统强调色（例如紫色）会染到焦点框、勾选框、开关和菜单高亮上，与界面配色不协调。
// 只在本程序自己的设置域里改成石墨色（-1）：中性、不抢眼，不影响系统和其他程序；要在读取任何颜色之前设置。
let graphiteHighlight = "0.847059 0.847059 0.862745 Graphite"
if UserDefaults.standard.object(forKey: "AppleAccentColor") == nil || UserDefaults.standard.integer(forKey: "AppleAccentColor") != -1 {
    UserDefaults.standard.set(-1, forKey: "AppleAccentColor")
}
if UserDefaults.standard.string(forKey: "AppleHighlightColor") != graphiteHighlight {
    UserDefaults.standard.set(graphiteHighlight, forKey: "AppleHighlightColor")
}

HomebrewAuthorization.runIfRequested()
runAsLauncherIfRequested()

let application = NSApplication.shared
let appDelegate = AppDelegate()
application.delegate = appDelegate
application.setActivationPolicy(.accessory)
application.run()
