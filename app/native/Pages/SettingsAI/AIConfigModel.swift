// AI 接口、提示词与调用记录的数据和编辑逻辑（不涉及界面）。
// 接口由后端读写（ai get-config / save-config）。API Key 只存在钥匙串里，后端不会把它交给界面：
// 界面只知道“是否已配置”，保存时留空表示保留现有的 Key。

import Foundation

struct AIEndpoint: Equatable {
    var id = ""
    var name = ""
    var baseURL = ""
    var model = ""
    /// 模型列表地址；留空时使用 Base URL + /models。
    var modelCatalogURL = ""
    /// 接口协议：responses 或 chat_completions。
    var wireAPI = "chat_completions"
    var httpHeaders: [String: String] = [:]
    var proxy = ""
    var enabled = true
    /// 钥匙串里已经存有这个接口的 Key。
    var hasKey = false
    /// 本次编辑中新填写的 Key；留空表示保留钥匙串里现有的。不会从后端读到。
    var apiKey = ""

    static let protocols: [(value: String, title: String)] = [("responses", "Responses"), ("chat_completions", "Chat Completions")]

    /// 新增接口时的初始内容。
    static var blank: AIEndpoint {
        var endpoint = AIEndpoint()
        endpoint.wireAPI = "responses"
        return endpoint
    }

    init() {}

    init(json: [String: Any]) {
        func text(_ key: String) -> String { json[key] as? String ?? "" }
        id = text("id")
        name = text("name")
        baseURL = text("base_url")
        model = text("model")
        modelCatalogURL = text("model_catalog_url")
        let wire = text("wire_api")
        wireAPI = wire.isEmpty ? "chat_completions" : wire
        httpHeaders = (json["http_headers"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
        proxy = text("proxy")
        enabled = json["enabled"] as? Bool ?? true
        hasKey = json["has_key"] as? Bool ?? false
    }

    /// 提交给后端的内容（保存、测试连接、获取模型列表共用）。`id` 必须原样带回：后端靠它找到钥匙串里的 Key。
    var payload: [String: Any] {
        ["id": id, "name": name, "base_url": baseURL, "model": model, "model_catalog_url": modelCatalogURL, "wire_api": wireAPI,
         "http_headers": httpHeaders, "proxy": proxy, "enabled": enabled, "has_key": hasKey, "api_key": apiKey]
    }

    /// 以内置的默认接口为模板的草稿（Key 仍需自己填写）。
    var asDraft: AIEndpoint {
        var endpoint = self
        endpoint.apiKey = ""
        return endpoint
    }

    /// 列表里显示的名称。
    func title(at index: Int) -> String { name.isEmpty ? "API \(index + 1)" : name }

    /// 地址里的主机（含非默认端口）；地址无法解析时原样返回。
    var host: String {
        guard let components = URLComponents(string: baseURL.trimmingCharacters(in: .whitespaces)), let host = components.host, !host.isEmpty else {
            return baseURL
        }
        let standard = ["http": 80, "https": 443][components.scheme?.lowercased() ?? ""]
        if let port = components.port, port != standard { return "\(host):\(port)" }
        return host
    }

    /// 列表里的摘要：模型 · 主机。
    var summary: String { [model, host].filter { !$0.isEmpty }.joined(separator: " · ") }

    var usesPlainHTTP: Bool { baseURL.lowercased().hasPrefix("http://") }
}

struct AIConfigForm: Equatable {
    static let strategies: [(value: String, title: String)] = [("round_robin", "轮询，均衡分配"), ("failover", "顺序，优先第一个")]

    /// 多个接口的调用顺序：round_robin 或 failover。
    var strategy = "round_robin"
    var endpoints: [AIEndpoint] = []
    /// 可以一键填入的默认接口。
    var builtin: AIEndpoint?

    init() {}

    /// 后端的回复（get-config、save-config、save-prompt 的格式相同）。
    init?(response: [String: Any]) {
        guard response["ok"] as? Bool == true else { return nil }
        strategy = response["strategy"] as? String ?? "round_robin"
        endpoints = (response["endpoints"] as? [[String: Any]] ?? []).map(AIEndpoint.init(json:))
        builtin = (response["builtin"] as? [String: Any]).map(AIEndpoint.init(json:))
    }

    var payload: [String: Any] { ["strategy": strategy, "endpoints": endpoints.map(\.payload)] }

    /// 至少有一个启用的接口：其他页面的 AI 按钮据此决定是否可用。
    var configured: Bool { endpoints.contains { $0.enabled } }

    /// 新增接口时是否提供“使用默认 API”：默认接口还没有被添加过。
    var offersBuiltin: Bool {
        guard let builtin = builtin else { return false }
        return !endpoints.contains { $0.id == builtin.id }
    }

    /// 启用的接口里有使用 HTTP 明文传输的，给出提醒。
    var plainHTTPWarning: String? {
        let plain = endpoints.filter { $0.enabled && $0.usesPlainHTTP }
        guard !plain.isEmpty else { return nil }
        return "“" + plain.map { $0.name.isEmpty ? $0.baseURL : $0.name }.joined(separator: "”“") + "”使用 HTTP，数据与 API Key 将以明文传输，建议改用 HTTPS。"
    }

    // 以下方法都返回修改后的副本：存储成功之前，界面上的内容保持不变。

    func settingStrategy(_ value: String) -> AIConfigForm {
        var next = self
        next.strategy = value
        return next
    }

    func settingEnabled(_ enabled: Bool, at index: Int) -> AIConfigForm {
        var next = self
        if next.endpoints.indices.contains(index) { next.endpoints[index].enabled = enabled }
        return next
    }

    func replacing(at index: Int, with endpoint: AIEndpoint) -> AIConfigForm {
        var next = self
        if next.endpoints.indices.contains(index) { next.endpoints[index] = endpoint }
        return next
    }

    func appending(_ endpoint: AIEndpoint) -> AIConfigForm {
        var next = self
        next.endpoints.append(endpoint)
        return next
    }

    func removing(at index: Int) -> AIConfigForm {
        var next = self
        if next.endpoints.indices.contains(index) { next.endpoints.remove(at: index) }
        return next
    }

    /// 调整顺序（顺序调用时排在前面的优先）。
    func moving(at index: Int, by offset: Int) -> AIConfigForm {
        var next = self
        if next.endpoints.indices.contains(index), next.endpoints.indices.contains(index + offset) { next.endpoints.swapAt(index, index + offset) }
        return next
    }
}

struct AIPromptState: Equatable {
    var system = ""
    var user = ""
    /// 提示词已被修改（与默认值不同）。
    var customSystem = false
    var customUser = false
    var defaultSystem = ""
    var defaultUser = ""
    /// 固定附加在提示词之后的输出格式要求。
    var format = ""

    init() {}

    init?(response: [String: Any], scope: String = "storage") {
        guard response["ok"] as? Bool == true else { return nil }
        let scenes = response["scenes"] as? [String: [String: Any]] ?? [:]
        let section = scenes[scope] ?? (scope == "storage" ? response : [:])
        guard let prompt = section["prompt"] as? [String: Any] else { return nil }
        system = prompt["system"] as? String ?? ""
        user = prompt["user"] as? String ?? ""
        customSystem = prompt["custom_system"] as? Bool ?? false
        customUser = prompt["custom_user"] as? Bool ?? false
        let defaults = section["defaults"] as? [String: Any] ?? [:]
        defaultSystem = defaults["system"] as? String ?? ""
        defaultUser = defaults["user"] as? String ?? ""
        format = section["format"] as? String ?? ""
    }

    var custom: Bool { customSystem || customUser }

    /// 预览的显示内容（ai preview 的回复）。
    static func previewText(_ result: [String: Any]) -> String {
        guard result["ok"] as? Bool == true else { return "错误：" + (result["error"] as? String ?? "生成失败") }
        return "【系统提示词】\n\(result["system"] as? String ?? "")\n\n【用户提示词】\n\(result["user"] as? String ?? "")"
    }
}

/// 一段时间内的 API 调用统计与记录（ai get-usage 的回复）。
struct AIUsageReport {
    struct Stat {
        var endpointName = ""
        var model = ""
        var requests = 0
        var successes = 0
        var averageMS = 0.0
        var inputTokens: Double?
        var outputTokens: Double?
        var totalTokens: Double?
        var cachedInputTokens: Double?
        /// 返回了 Token 用量的调用次数。
        var meteredRequests = 0

        var callsText: String { AIUsageReport.tokens(Double(requests)) }
        var resultText: String { "\(successes) / \(requests - successes)" }
        var latencyText: String { "\(Int(averageMS.rounded())) ms" }
        var throughputText: String { "\(AIUsageReport.tokens(inputTokens)) / \(AIUsageReport.tokens(outputTokens))" }
        var totalText: String { AIUsageReport.tokens(totalTokens) }
        var totalTip: String {
            "\(meteredRequests) / \(requests) 次调用返回用量" + (cachedInputTokens == nil ? "" : "，缓存输入 \(AIUsageReport.tokens(cachedInputTokens)) Token")
        }
    }

    struct Record {
        var id = 0
        var ts = 0.0
        var endpointName = ""
        var model = ""
        var endpointID = ""
        var wireAPI = ""
        var purpose = ""
        var success = false
        var latencyMS = 0
        var inputTokens: Double?
        var outputTokens: Double?
        var totalTokens: Double?
        var cachedInputTokens: Double?
        var error = ""
        var details: [String: Any] = [:]

        var purposeText: String {
            if purpose == "test" { return "连接测试" }
            if purpose == "performance" { return "性能监控" }
            return AIAnalysisScene.choices.first { $0.0 == purpose }?.1 ?? "AI 分析"
        }
        var resultText: String { success ? "成功" : "失败" }
        var latencyText: String { "\(latencyMS) ms" }
        var tokenText: String { AIUsageReport.tokens(totalTokens) }
        var tokenTip: String {
            "输入 \(AIUsageReport.tokens(inputTokens)) · 输出 \(AIUsageReport.tokens(outputTokens)) · 缓存输入 \(AIUsageReport.tokens(cachedInputTokens))"
        }

        var logText: String {
            let date = DateFormatter()
            date.dateFormat = "yyyy-MM-dd HH:mm:ss ZZZZ"
            let protocolName = ["responses": "Responses", "chat_completions": "Chat Completions"][wireAPI] ?? wireAPI
            var lines = [
                "记录编号　\(id > 0 ? String(id) : "—")",
                "调用时间　\(date.string(from: Date(timeIntervalSince1970: ts)))",
                "接口名称　\(endpointName)", "接口 ID　\(endpointID.isEmpty ? "—" : endpointID)",
                "模型　\(model)", "协议　\(protocolName.isEmpty ? "—" : protocolName)",
                "操作　\(purposeText)", "结果　\(resultText)", "耗时　\(latencyText)",
                "输入 Token　\(AIUsageReport.tokens(inputTokens))", "输出 Token　\(AIUsageReport.tokens(outputTokens))",
                "缓存输入 Token　\(AIUsageReport.tokens(cachedInputTokens))", "总 Token　\(tokenText)",
            ]
            if let url = details["request_url"] as? String { lines.append("请求地址　" + url) }
            if let timeout = details["timeout_seconds"] as? NSNumber { lines.append("超时设置　\(timeout) 秒") }
            if let status = details["http_status"] as? NSNumber { lines.append("HTTP 状态码　\(status)") }
            if let type = details["error_type"] as? String {
                let title = ["http": "HTTP 请求失败", "timeout": "请求超时", "connection": "网络连接失败",
                             "response": "响应内容无效", "unexpected": "请求处理异常"][type] ?? type
                lines.append("错误类别　" + title)
            }
            if let exception = details["exception_type"] as? String { lines.append("异常类型　" + exception) }
            if !error.isEmpty { lines.append("\n错误日志\n" + error) }
            if !success && error.isEmpty { lines.append("\n此历史记录未保存错误说明。") }
            return lines.joined(separator: "\n")
        }
    }

    static let ranges: [(value: String, title: String)] = [("1", "最近 1 天"), ("7", "最近 7 天"), ("30", "最近 30 天"), ("90", "最近 90 天")]

    var stats: [Stat] = []
    var records: [Record] = []
    /// 记录里出现过的接口（用于筛选）。
    var endpoints: [(id: String, name: String)] = []

    init?(response: [String: Any]) {
        guard response["ok"] as? Bool == true else { return nil }
        func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
        stats = (response["stats"] as? [[String: Any]] ?? []).map { item in
            Stat(endpointName: item["endpoint_name"] as? String ?? "", model: item["model"] as? String ?? "",
                 requests: Int(number(item["requests"]) ?? 0), successes: Int(number(item["successes"]) ?? 0),
                 averageMS: number(item["average_ms"]) ?? 0, inputTokens: number(item["input_tokens"]), outputTokens: number(item["output_tokens"]),
                 totalTokens: number(item["total_tokens"]), cachedInputTokens: number(item["cached_input_tokens"]),
                 meteredRequests: Int(number(item["metered_requests"]) ?? 0))
        }
        records = (response["records"] as? [[String: Any]] ?? []).map { row in
            Record(id: Int(number(row["id"]) ?? 0), ts: number(row["ts"]) ?? 0,
                   endpointName: row["endpoint_name"] as? String ?? "", model: row["model"] as? String ?? "",
                   endpointID: row["endpoint_id"] as? String ?? "", wireAPI: row["wire_api"] as? String ?? "",
                   purpose: row["purpose"] as? String ?? "", success: (number(row["success"]) ?? 0) != 0, latencyMS: Int(number(row["latency_ms"]) ?? 0),
                   inputTokens: number(row["input_tokens"]), outputTokens: number(row["output_tokens"]), totalTokens: number(row["total_tokens"]),
                   cachedInputTokens: number(row["cached_input_tokens"]), error: row["error"] as? String ?? "",
                   details: row["details"] as? [String: Any] ?? [:])
        }
        endpoints = (response["endpoints"] as? [[String: Any]] ?? []).compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            return (id: id, name: item["name"] as? String ?? id)
        }
    }

    /// 接口筛选的选项：第一项是“全部接口”。
    var endpointChoices: [(value: String, title: String)] {
        [(value: "", title: "全部接口")] + endpoints.map { (value: $0.id, title: $0.name) }
    }

    private static let grouping: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")      // 写法固定为 27,256，不随系统的地区设置变化
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = ","
        formatter.groupingSize = 3
        formatter.usesGroupingSeparator = true
        formatter.maximumFractionDigits = 0
        return formatter
    }()

    /// Token 数与调用次数的写法：带千位分隔符；接口没有返回用量时显示“—”。
    static func tokens(_ value: Double?) -> String {
        guard let value = value, value.isFinite else { return "—" }
        return grouping.string(from: NSNumber(value: value.rounded())) ?? String(Int(value.rounded()))
    }
}
