// 页面工厂：按标识创建页面。页面在首次显示时才创建。

import AppKit

enum PageFactory {
    static func make(_ id: String) -> PageViewController {
        let page = create(id)
        page.title = appPages.first { $0.id == id }?.title      // 清理历史里记录“从哪个页面删除的”
        return page
    }

    private static func create(_ id: String) -> PageViewController {
        switch id {
        case "perf": return PerformancePage()
        case "growth": return GrowthPage()
        case "app-growth": return AppGrowthPage()
        case "scan-history": return ScanHistoryPage()
        case "browse": return BrowsePage()
        case "cleanup": return CleanupPage()
        case "ai-tools": return AIToolsPage()
        case "applications": return ApplicationsPage()
        case "homebrew": return HomebrewPage()
        case "large-files": return LargeFilesPage()
        case "cleanup-history": return CleanupHistoryPage()
        case "settings": return SettingsPage()
        default: return OverviewPage()
        }
    }
}
