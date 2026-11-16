// 清理 MacPulse 自己存储的规则：允许清理的分类、确认框的文字、清理前的检查、结果的说明。
// 文字与判断由旧外壳 app/main.swift 的 requestStorageCleanup 和旧网页的 clean() 移植；
// 涉及报告与网页缓存的几条按新的存储方式改写（界面数据按需生成；界面不再使用 WebKit）。
// 只依赖 Foundation，可以单独测试；实际执行在 SettingsStorageCleanup.swift。

import Foundation

enum SettingsStorageRules {
    /// 各分类的确认框标题（同时是确认按钮的名称）与说明。清理只接受这里列出的分类，
    /// 确认内容由这里决定，不采用界面或后端传来的路径与说明。
    static let descriptions: [String: (title: String, detail: String)] = [
        "report": ("清理界面数据与导出报告", "界面数据会在下次打开主窗口时从已有历史重新生成，网页报告在下次导出时重新生成。"),
        "logs": ("清空运行日志", "已记录的日志将永久清空，后台任务会继续写入新的日志。"),
        "temporary": ("清理临时文件残留", "只清理超过 24 小时且没有存活创建进程的 MacPulse 临时文件。"),
        "build": ("清理本项目编译缓存", "下一次安装或构建会重新生成缓存，可能需要更长时间。"),
        "app-engine": ("清理应用卸载扫描程序", "删除应用卸载用来查找关联文件的扫描程序及旧版本留下的编译缓存。下次查找关联文件时会自动重新编译，需要多等一会儿。"),
        "build-manifest": ("清理更新构建缓存", "清除可再生的更新构建清单，下次更新会重新验证和构建。"),
        "bytecode": ("清理 Python 缓存", "只清理本项目及其测试目录的字节码缓存。"),
        "crashes": ("清理 MacPulse 崩溃报告", "只清理已通过程序路径确认属于本 App 的诊断文件。"),
        "database": ("清除较早扫描历史", "保留最新一次扫描和当前目录大小，永久删除更早的扫描与空间趋势；AI 分析记录保留。"),
        "ai-cache": ("清除 AI 分析记录", "已保存的 AI 分析结果将永久删除。下次分析会重新请求所配置的 AI 接口；第三方服务商可能按其规则计费，MacPulse 不收取费用。"),
        "preferences": ("重置界面偏好", "重置窗口、工具栏和页面偏好。重开 App 后恢复默认布局；扫描设置和 AI 接口保留。"),
        "web-data": ("清理网页界面遗留缓存", "删除旧版基于网页的界面留下的缓存与网络存储。新版界面不使用这些文件；已保存的界面偏好保留。"),
        "all-cache": ("清空所有缓存", "清理 MacPulse 的界面数据与导出报告、运行日志、网页界面遗留缓存、编译缓存、应用卸载扫描程序及可清理的临时残留。扫描、AI 分析、性能与异常事件历史全部保留；使用中的临时文件保留。"),
        "all-history": ("清除所有历史数据", "永久清除扫描和空间趋势、应用与整机性能、异常事件、MacPulse 自身占用历史、AI 分析及调用记录。设置、清理规则和 API Key 保留。"),
    ]

    /// 无法撤销的分类：确认框用警告样式，确认按钮标为破坏性操作。
    static let irreversible: Set<String> = ["database", "ai-cache", "preferences", "logs", "crashes", "all-history"]

    static let allHistory = "all-history"
    static let allCaches = "all-cache"
    /// 界面偏好由原生端自己重置，不经过后端。
    static let preferences = "preferences"

    enum Message {
        static let cancel = "取消"
        static let unsupported = "不支持清理此项目。"
        static let keepDays = "保留天数必须为 0 到 365 的整数。"
        static let analyzing = "AI 分析仍在进行，请完成后再清除记录。"
        static let busy = "正在扫描或执行维护，请稍后重试。"
        static let noWindow = "窗口不可用，无法确认清理"
        static let keepNothing = "\n\n保留 0 天：全部历史都会删除，无法撤销。清理后从当前时间重新记录，目录占用需要重新扫描。"
        static func keepRecent(_ days: Int) -> String { "\n\n保留最近 \(days) 天的数据，永久删除更早的历史。无法撤销。" }
        static let preferencesReset = "界面偏好已重置。重开 App 后恢复默认布局。"
        // 旧版这里清的是“资源历史”；新版对应的是内核里的性能历史（含 MacPulse 自身占用）
        static func performanceFailed(_ reason: String) -> String { "其他历史已清理，但性能历史清理失败：\(reason)" }
    }

    /// 原生界面无法执行的分类及原因；可以执行时返回 nil。目前所有列出的分类都能执行
    /// （旧版网页界面的遗留缓存由后端直接删除；自身占用历史已并入性能历史，不再单列）。
    static func unavailableReason(for category: String) -> String? { nil }

    /// 清理成功后，界面里保存的 AI 分析结果是否随之失效。
    static func clearsAnalysis(_ category: String) -> Bool { category == "ai-cache" || category == allHistory }

    /// 清理是否改变了扫描历史或其中的 AI 分析记录。改变了，窗口里已载入的扫描数据就要重新生成；
    /// 其余清理（缓存、日志等）不影响已载入的数据。
    static func changesScanData(_ category: String) -> Bool { category == "database" || clearsAnalysis(category) }

    // MARK: 清理前的检查

    struct Request: Equatable {
        let category: String
        /// 只对“清除所有历史数据”有意义：保留最近多少天，0 表示全部清除。
        let keepDays: Int
    }

    /// 程序当前在做什么（决定能否开始清理）。
    struct State {
        /// 有 AI 分析正在进行。
        var analyzing = false
        /// 另一项清理或删除正在进行（含等待确认）。
        var maintenance = false
        var scanning = false
        /// 扫描数据正在重新生成或载入。
        var loadingReport = false
    }

    enum Refusal: Error, Equatable {
        case unsupported, keepDays, analyzing, busy
        case unavailable(String)

        var message: String {
            switch self {
            case .unsupported: return Message.unsupported
            case .keepDays: return Message.keepDays
            case .analyzing: return Message.analyzing
            case .busy: return Message.busy
            case .unavailable(let reason): return reason
            }
        }
    }

    /// 保留天数必须是 0 到 365 的整数。
    static func validKeepDays(_ value: Double?) -> Int? {
        guard let value = value, value.isFinite, value == value.rounded(), value >= 0, value <= 365 else { return nil }
        return Int(value)
    }

    /// 输入框里的保留天数；空白或不是 0–365 的整数时返回 nil。
    /// （旧界面把空白当作 0，也就是清除全部；这里要求明确填写。）
    static func keepDays(from text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return validKeepDays(Double(trimmed))
    }

    /// 清理前的检查，顺序与旧外壳一致：分类是否认识 → 保留天数 → AI 分析是否在进行 → 是否正在扫描或维护。
    static func prepare(category: String, keepDays: Double?, state: State) -> Result<Request, Refusal> {
        guard descriptions[category] != nil else { return .failure(.unsupported) }
        var days = 0
        if category == allHistory {
            guard let valid = validKeepDays(keepDays) else { return .failure(.keepDays) }
            days = valid
        }
        if let reason = unavailableReason(for: category) { return .failure(.unavailable(reason)) }
        if clearsAnalysis(category) && state.analyzing { return .failure(.analyzing) }
        guard !state.maintenance, !state.scanning, !state.loadingReport else { return .failure(.busy) }
        return .success(Request(category: category, keepDays: days))
    }

    // MARK: 确认框

    struct Confirmation: Equatable {
        let title: String
        let message: String
        /// 确认按钮的名称；默认按钮始终是“取消”。
        let button: String
        let irreversible: Bool
    }

    static func confirmation(for request: Request) -> Confirmation? {
        guard let info = descriptions[request.category] else { return nil }
        var message = info.detail
        if request.category == allHistory {
            message += request.keepDays == 0 ? Message.keepNothing : Message.keepRecent(request.keepDays)
        }
        return Confirmation(title: info.title + "？", message: message, button: info.title, irreversible: irreversible.contains(request.category))
    }

    // MARK: 结果

    struct Feedback: Equatable {
        let ok: Bool
        let text: String
    }

    /// 把清理的回复换成界面上的一句话。回复与旧界面收到的同形：
    /// ["ok": true, "message": …]、["ok": false, "error": …] 或 ["ok": false, "cancelled": true]。
    static func feedback(for reply: [String: Any]) -> Feedback {
        func text(_ key: String) -> String? {
            guard let value = reply[key] as? String, !value.isEmpty else { return nil }
            return value
        }
        if reply["cancelled"] as? Bool == true { return Feedback(ok: true, text: StorageSettingsText.cancelled) }
        if reply["ok"] as? Bool == true { return Feedback(ok: true, text: text("message") ?? StorageSettingsText.cleaned) }
        // 原因自带句号时不重复
        var reason = text("error") ?? StorageSettingsText.failedFallback
        while reason.hasSuffix("。") { reason.removeLast() }
        return Feedback(ok: false, text: StorageSettingsText.failed(reason))
    }
}
