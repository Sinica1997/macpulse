// 页面工厂：按标识创建页面。页面在首次显示时才创建。

import AppKit

enum PageFactory {
    static func make(_ id: String) -> PageViewController {
        switch id {
        case "perf": return PerformancePage()
        default: return PlaceholderPage(id)
        }
    }
}

/// 尚未实现的页面占位。
final class PlaceholderPage: PageViewController {
    private let id: String

    init(_ id: String) {
        self.id = id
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
