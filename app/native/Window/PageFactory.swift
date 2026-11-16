// 页面工厂：按标识创建页面。页面在首次显示时才创建。

import AppKit

enum PageFactory {
    static func make(_ id: String) -> PageViewController {
        switch id {
        case "perf": return PerformancePage()
        case "growth": return GrowthPage()
        case "browse": return BrowsePage()
        case "cleanup": return CleanupPage()
        case "applications": return ApplicationsPage()
        case "large-files": return LargeFilesPage()
        case "settings": return SettingsPage()
        default: return OverviewPage()
        }
    }
}
