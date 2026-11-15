// 页面工厂：按标识创建页面。页面在首次显示时才创建。

import AppKit

enum PageFactory {
    /// 页面标识 → 页面类名。按名字查找，页面文件缺席时（例如只编译一部分页面的开发构建）退回占位页。
    static let classNames: [String: String] = [
        "overview": "OverviewPage", "perf": "PerformancePage", "growth": "GrowthPage", "browse": "BrowsePage",
        "cleanup": "CleanupPage", "applications": "ApplicationsPage", "large-files": "LargeFilesPage", "settings": "SettingsPage",
    ]

    static func make(_ id: String) -> PageViewController {
        if let name = classNames[id], let type = NSClassFromString("MacPulse." + name) as? PageViewController.Type {
            return type.init()
        }
        return PlaceholderPage(id)
    }
}

/// 尚未实现的页面占位。
final class PlaceholderPage: PageViewController {
    private let id: String

    init(_ id: String) {
        self.id = id
        super.init()
    }

    required init() {
        id = ""
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        super.loadView()
        let scroll = PageScrollView()
        view.addSubview(scroll)
        scroll.pin(to: view)
        scroll.stack.add(PageHeader(appPages.first { $0.id == id }?.title ?? id))
        scroll.stack.add(emptyState("此页面正在迁移到原生界面。"))
    }
}
