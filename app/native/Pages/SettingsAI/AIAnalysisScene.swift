import Foundation

enum AIAnalysisScene {
    struct Page {
        let id: String
        let title: String
        let scenes: [(String, String)]
    }

    // 与主窗口侧栏的页面顺序和名称保持一致。
    static let pages = [
        Page(id: "perf", title: "性能监控", scenes: [("perf", "性能分析")]),
        Page(id: "growth", title: "增长排行", scenes: [("growth", "增长分析")]),
        Page(id: "app-growth", title: "应用增长", scenes: [("app_growth", "应用增长分析")]),
        Page(id: "browse", title: "存储感知", scenes: [("storage", "文件与目录建议")]),
        Page(id: "cleanup", title: "缓存清理", scenes: [("cleanup", "AI 分析建议"), ("cleanup_rules", "AI 生成规则")]),
        Page(id: "ai-tools", title: "AI 工具管理", scenes: [("ai-tools-discovery", "发现工具"), ("ai-tools-analysis", "存储分析")]),
        Page(id: "applications", title: "应用卸载", scenes: [("applications", "关联文件建议")]),
        Page(id: "large-files", title: "大文件", scenes: [("files", "文件建议")]),
    ]
    static var pageChoices: [(String, String)] { pages.map { ($0.id, $0.title) } }

    static func page(for scope: String) -> Page {
        pages.first { $0.scenes.contains { $0.0 == scope } } ?? pages[3]
    }

    static let choices = [
        ("perf", "性能监控"), ("storage", "存储感知"), ("app_growth", "应用增长"), ("growth", "增长排行"),
        ("cleanup", "缓存清理 · AI 建议"), ("cleanup_rules", "缓存清理 · AI 规则"), ("files", "大文件"),
        ("applications", "应用管理"), ("ai-tools-discovery", "AI 工具 · 发现工具"), ("ai-tools-analysis", "AI 工具 · 存储分析"),
    ]
    static let pathScopes: Set<String> = ["storage", "growth", "cleanup", "files"]

    static func dataDescription(_ scope: String) -> String {
        switch scope {
        case "app_growth": return "当前列表或所选应用的名称、Bundle ID、已有占用快照、对比时段和关联目录，包含统计缺失与共享目录说明。"
        case "growth": return "所选时段的文件与目录名称、大小、增长量和增长速率，以及已有扫描的覆盖情况。单项建议还包含目录元数据。"
        case "cleanup_rules": return "已有清理规则、真实应用清单，以及扫描候选目录的路径、占用和增长数据。"
        case "applications": return "应用身份、关联文件元数据、本地归属证据、共享与保护状态。"
        case "ai-tools-discovery": return "本机应用清单、候选目录及模型请求查看的目录子项元数据。"
        case "ai-tools-analysis": return "工具名称、实际占用、目录子项、本地检查结果与清理限制。"
        default: return "路径与名称、类型、大小、近期变化、修改时间、最大的 20 个子项和命中的清理规则。主目录显示为 ~，不包含文件内容。"
        }
    }
}
