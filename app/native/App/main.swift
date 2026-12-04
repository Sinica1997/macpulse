// MacPulse —— 存储增长监控与清理（原生 AppKit 界面）
//
// 同一个程序有两种运行方式：
//   1. 带子命令运行（由 launchd 定时调用，如 `MacPulse scan --auto`）：只启动 Python 扫描脚本，不加载界面。
//   2. 直接打开：菜单栏常驻显示性能数据；主窗口和面板按需创建，关闭即释放。

import AppKit

// Command-line launcher and Homebrew authorization must not initialize GUI
// preferences or leave UI state behind for read-only backend commands.
UpdateInstaller.runIfRequested()
HomebrewAuthorization.runIfRequested()
runAsLauncherIfRequested()

// 系统强调色（例如紫色）会染到焦点框、勾选框、开关和菜单高亮上，与界面配色不协调。
// 只在本程序自己的设置域里改成蓝色（4），不影响系统和其他程序；要在读取任何颜色之前设置。
if UserDefaults.standard.integer(forKey: "AppleAccentColor") != 4 || UserDefaults.standard.object(forKey: "AppleAccentColor") == nil {
    UserDefaults.standard.set(4, forKey: "AppleAccentColor")
}
let blueHighlight = "0.698039 0.843137 1.000000 Blue"
if UserDefaults.standard.string(forKey: "AppleHighlightColor") != blueHighlight {     // 也覆盖以前版本写入的石墨色
    UserDefaults.standard.set(blueHighlight, forKey: "AppleHighlightColor")
}

let application = NSApplication.shared
let appDelegate = AppDelegate()
application.delegate = appDelegate
application.setActivationPolicy(.accessory)
application.run()
