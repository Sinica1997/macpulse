import AppKit

struct PerformanceAnalysisPeriod {
    let seconds: Double
    let end: Double
    var recordedFrom: Double?
    var recordedTo: Double?
    var start: Double { end - seconds }
    var title: String { TimeRangeSelect.presets.first { $0.seconds == seconds }?.title ?? formatDuration(seconds) }
    var text: String { "分析时段 · 最近 \(title) · \(formatDateTime(start)) – \(formatDateTime(end))" }
    var coverageText: String {
        guard let from = recordedFrom, let to = recordedTo else { return "所选时段暂无历史记录" }
        return "记录覆盖 · \(formatDateTime(from)) – \(formatDateTime(to))"
    }
    var payload: [String: Any] {
        ["seconds": seconds, "from": formatDateTime(start), "to": formatDateTime(end),
         "recorded_from": recordedFrom.map { formatDateTime($0) as Any } ?? NSNull(),
         "recorded_to": recordedTo.map { formatDateTime($0) as Any } ?? NSNull()]
    }
    mutating func include(from: Double, to: Double) {
        let lower = max(start, from), upper = min(end, to)
        guard upper > lower else { return }
        recordedFrom = min(recordedFrom ?? lower, lower)
        recordedTo = max(recordedTo ?? upper, upper)
    }
}

/// 统计按实际记录桶的时长加权，间断不会当作零占用。观察点保留各桶峰值。
struct PerformanceHistoryMetric {
    private struct Observation {
        var from: Double, to: Double, sum: Double, seconds: Double, peak: Double
    }
    private var observations: [Int: Observation] = [:]
    private var sum = 0.0, weight = 0.0
    private var firstTime = Double.infinity, lastTime = -Double.infinity
    private var first = 0.0, latest = 0.0
    private var peakFrom = 0.0, peakTo = 0.0
    private(set) var peak: Double?
    private var elevatedSeconds = 0.0
    var average: Double { weight > 0 ? sum / weight : 0 }
    var growth: Double { weight > 0 ? latest - first : 0 }

    mutating func add(value: Double?, peak extreme: Double?, from: Double, to: Double,
                      period: PerformanceAnalysisPeriod, minimum: Bool = false, threshold: Double? = nil) {
        guard let value, value.isFinite else { return }
        let lower = max(period.start, from), upper = min(period.end, to)
        guard upper > lower else { return }
        let seconds = upper - lower
        let extreme = extreme.flatMap { $0.isFinite ? $0 : nil } ?? value
        sum += value * seconds
        weight += seconds
        if lower < firstTime { firstTime = lower; first = value }
        if upper >= lastTime { lastTime = upper; latest = value }
        if peak == nil || (minimum ? extreme < peak! : extreme > peak!) {
            peak = extreme; peakFrom = lower; peakTo = upper
        }
        if let threshold, value >= threshold { elevatedSeconds += seconds }
        let index = min(7, max(0, Int((lower - period.start) / period.seconds * 8)))
        if var point = observations[index] {
            point.from = min(point.from, lower); point.to = max(point.to, upper)
            point.sum += value * seconds; point.seconds += seconds
            point.peak = minimum ? min(point.peak, extreme) : max(point.peak, extreme)
            observations[index] = point
        } else {
            observations[index] = Observation(from: lower, to: upper, sum: value * seconds, seconds: seconds, peak: extreme)
        }
    }

    private func rounded(_ value: Double) -> Double { (value * 100).rounded() / 100 }
    func payload(scale: Double = 1, threshold: Double? = nil) -> [String: Any] {
        guard let peak else { return [:] }
        var result: [String: Any] = ["avg": rounded(average * scale), "peak": rounded(peak * scale),
            "first": rounded(first * scale), "latest": rounded(latest * scale),
            "peak_from": formatDateTime(peakFrom), "peak_to": formatDateTime(peakTo),
            "recorded_bucket_seconds": Int(weight),
            "observations": observations.keys.sorted().map { key -> [String: Any] in
                let point = observations[key]!
                return ["from": formatDateTime(point.from), "to": formatDateTime(point.to),
                        "avg": rounded(point.sum / point.seconds * scale), "peak": rounded(point.peak * scale),
                        "recorded_bucket_seconds": Int(point.seconds)]
            }]
        if let threshold {
            result["threshold"] = threshold * scale
            result["bucket_seconds_above_threshold"] = Int(elevatedSeconds)
        }
        return result
    }
}

struct PerformanceAIHistory {
    var period: PerformanceAnalysisPeriod
    var payload: [String: Any]

    private struct Application {
        var key: String, name: String
        var cpu = PerformanceHistoryMetric(), memory = PerformanceHistoryMetric()
        var from = Double.infinity, to = -Double.infinity
        var buckets = 0
        mutating func add(_ point: AppHistoryPoint, period: PerformanceAnalysisPeriod) {
            cpu.add(value: point.cpu, peak: point.cpuPeak, from: point.firstT, to: point.t, period: period, threshold: 50)
            memory.add(value: point.memory, peak: point.memoryPeak, from: point.firstT, to: point.t, period: period)
            guard point.cpu != nil || point.memory != nil else { return }
            from = min(from, max(period.start, point.firstT)); to = max(to, min(period.end, point.t)); buckets += 1
        }
        var payload: [String: Any] {
            ["name": String(name.prefix(80)), "cpu_percent": cpu.payload(threshold: 50), "memory_gb": memory.payload(scale: 1e-9),
             "recorded_minutes": buckets, "recorded_from": formatDateTime(from), "recorded_to": formatDateTime(to)]
        }
    }

    static func load(store: PerfStore?, period requested: PerformanceAnalysisPeriod, appKey: String? = nil,
                     system: Bool = true) -> PerformanceAIHistory {
        var period = requested
        guard let store else { return PerformanceAIHistory(period: period, payload: ["period": period.payload]) }
        var payload: [String: Any] = [:]
        if system {
            let points = store.history(seconds: period.seconds, maxPoints: 5000, now: period.end)
            payload["history"] = systemHistory(points, period: period)
            for point in points { period.include(from: point.firstT, to: point.t) }
        }
        var applications: [String: Application] = [:]
        store.forEachApplicationHistory(seconds: period.seconds, now: period.end, appKey: appKey) { key, name, point in
            guard point.firstT < period.end, point.t > period.start else { return }
            applications[key, default: Application(key: key, name: name)].add(point, period: period)
            if !system { period.include(from: point.firstT, to: point.t) }
        }
        let apps = Array(applications.values).filter { $0.buckets > 0 }
        var selected: [Application] = []
        var seen = Set<String>()
        let rankings = [apps.sorted { $0.cpu.average > $1.cpu.average }, apps.sorted { ($0.cpu.peak ?? 0) > ($1.cpu.peak ?? 0) },
                        apps.sorted { ($0.memory.peak ?? 0) > ($1.memory.peak ?? 0) }, apps.sorted { $0.memory.growth > $1.memory.growth }]
        for ranking in rankings {
            for app in ranking.prefix(2) where seen.insert(app.key).inserted { selected.append(app) }
        }
        payload["historical_apps"] = selected.map(\.payload)
        payload["historical_app_count"] = apps.count
        let events = store.events(seconds: period.seconds, now: period.end, appKey: appKey)
            .filter { event in
                event.ts <= period.end && (appKey.map { event.appKey == $0 } ?? true)
                    && (system || event.appKey != nil)
                    && ["cpu", "disk_free", "temperature", "memory", "memory_level", "swap_rate", "swap_used",
                        "application_cpu", "application_memory", "application_disk", "application_network"].contains(event.kind)
            }
        payload["events"] = events.prefix(16).map { event -> [String: Any] in
            let units = ["cpu": "%", "application_cpu": "%", "disk_free": "GB", "swap_used": "GB",
                         "swap_rate": "MB/s", "application_memory": "GB", "application_disk": "MB/s",
                         "application_network": "MB/s", "temperature": "°C", "memory": "macOS 压力等级 1/2/4",
                         "memory_level": "内存压力档位 1宽裕/2正常/3偏紧/4警告/5严重"]
            var item: [String: Any] = ["time": formatDateTime(event.ts), "kind": event.kind,
                                      "unit": units[event.kind] ?? "",
                                      "value": event.value.map { $0 as Any } ?? NSNull(),
                                      "threshold": event.threshold.map { $0 as Any } ?? NSNull()]
            if let key = event.appKey, let app = applications[key] { item["application"] = String(app.name.prefix(80)) }
            return item
        }
        payload["event_count"] = events.count
        payload["period"] = period.payload
        return PerformanceAIHistory(period: period, payload: payload)
    }

    static func systemHistory(_ points: [PerfPoint], period: PerformanceAnalysisPeriod) -> [String: Any] {
        let metrics: [(PerfMetric, String, Double, Double?)] = [
            (.cpuTotal, "cpu_percent", 1, 80), (.memUsed, "memory_used_gb", 1e-9, nil),
            (.memPressurePercent, "memory_pressure_percent", 1, 75), (.memPressure, "memory_pressure_level", 1, nil),
            (.memCompressed, "compressed_gb", 1e-9, nil), (.memSwapUsed, "swap_used_gb", 1e-9, nil),
            (.memSwapIn, "swap_in_mb_per_s", 1e-6, nil), (.memSwapOut, "swap_out_mb_per_s", 1e-6, nil),
            (.diskRead, "disk_read_mb_per_s", 1e-6, nil), (.diskWrite, "disk_write_mb_per_s", 1e-6, nil),
            (.diskFree, "disk_free_gb", 1e-9, nil), (.netRx, "download_mb_per_s", 1e-6, nil),
            (.netTx, "upload_mb_per_s", 1e-6, nil), (.gpuUtil, "gpu_percent", 1, 90),
            (.tempMax, "hottest_c", 1, 90), (.systemPower, "system_power_watts", 1, nil),
        ]
        var result: [String: Any] = [:]
        for (metric, key, scale, threshold) in metrics {
            var summary = PerformanceHistoryMetric()
            for point in points {
                summary.add(value: point.value(metric), peak: point.peakValue(metric), from: point.firstT, to: point.t,
                            period: period, minimum: metric.peakIsMinimum, threshold: threshold)
            }
            let values = summary.payload(scale: scale, threshold: threshold)
            if !values.isEmpty { result[key] = values }
        }
        result["sampling_gaps"] = points.dropFirst().filter(\.gap).count
        result["note"] = "统计覆盖已有记录桶，桶内可能只有部分采样。峰值时间为记录桶区间，超阈值时长按桶均值估算。磁盘可用空间的 peak 表示最低值。"
        return result
    }

    func merging(_ snapshot: [String: Any]) -> [String: Any] {
        // 历史分析使用所选周期，近期快照只提供当下读数。
        var result = snapshot
        result.removeValue(forKey: "last_5_minutes")
        if let apps = result["top_apps"] as? [[String: Any]] {
            result["top_apps"] = apps.map { app in app.filter { $0.key != "last_5_minutes" } }
        }
        for (key, value) in payload { result[key] = value }
        return result
    }
}

/// 热门应用与单应用共用周期、概括、建议和可展开的证据。
final class PerformanceHistoryResultView: NSView {
    init(_ result: [String: Any], period: PerformanceAnalysisPeriod?) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = VStack(spacing: 8)
        if let period {
            stack.add(Label(period.text, size: 11.5, color: Theme.ink2, lines: 2))
            stack.add(Label(period.coverageText, size: 11, color: Theme.muted, lines: 2))
            if result["history_enabled"] as? Bool == false {
                stack.add(Label("历史走势发送已关闭，本次仅分析当前读数。", size: 11.5, color: Theme.warning, lines: 2))
            }
        }
        let summary = result["summary"] as? String ?? result["headline"] as? String ?? "分析完成"
        stack.add(AIConclusionView(summary: summary, recommendation: result["recommendation"] as? String ?? ""))
        let details = VStack(spacing: 8)
        Self.addAnomalies(result, to: details)
        for row in result["resources"] as? [[String: String]] ?? [] {
            let text = [row["resource"], row["assessment"], row["evidence"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            details.add(Label(text, size: 12, color: Theme.ink2, lines: 0))
        }
        if !details.arrangedSubviews.isEmpty {
            stack.add(AIResultDisclosure(title: "瓶颈与异常", summary: "", detail: details))
        }
        addSubview(stack)
        stack.pin(to: self)
    }

    static func addAnomalies(_ result: [String: Any], to stack: VStack) {
        for row in result["anomalies"] as? [[String: String]] ?? [] {
            let text = [row["time"], row["title"], row["evidence"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            stack.add(Label(text, size: 12, color: Theme.ink2, lines: 0))
            if let confidence = ["high": "较高", "medium": "中等", "low": "有限"][row["confidence"] ?? ""] {
                stack.add(Label("可信程度 · \(confidence)", size: 11, color: Theme.muted))
            }
            if let verification = row["verification"], !verification.isEmpty {
                stack.add(Label("验证方法 · \(verification)", size: 12, color: Theme.ink2, lines: 0))
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
