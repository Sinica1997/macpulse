// 异常告警：整机 CPU / 温度 / 内存压力档位 / 交换内存 / 磁盘空间，以及单个应用的持续高占用。
//
// 规则与原 Python 记录器一致：读数持续超过阈值达到设定时长才记为一次事件；
// 事件用本次异常的峰值及当时活跃的进程表示；恢复正常后结束，冷却期内不重复提醒；
// 未知读数和采集间断会中断持续计时，但不视为恢复。
// 正常状态下不访问数据库：告警状态在内存中缓存，只有出现异常读数时才查询或写入。

import Foundation

final class AlertEngine {
    private let store: PerfStore
    var config = AlertConfig() {
        didSet { if config != oldValue { configChanged = true } }
    }
    /// 进程遍历的间隔，用于判断应用读数是否连续。
    var processInterval = 10.0
    var networkInterval = 30.0
    var metricIntervals: [Metric: Double] = [:]
    private var lastSystemT: [String: Double] = [:]
    private var lastNetworkT: Double?

    private var conditions: [String: Double] = [:]
    private var systemPeaks: [String: (value: Double, stamp: Double, processes: [[String: Any]])] = [:]
    private var appPeaks: [String: (value: Double, stamp: Double, rows: [ProcessRow])] = [:]
    private var active: Set<String> = []
    private var activeLoadedAt = 0.0
    /// 活动事件已记录的峰值：读数没有创新高时不访问数据库。
    private var recordedPeaks: [String: (id: Int64, value: Double)] = [:]
    /// 冷却期内被拒绝的键：一分钟内不再尝试写入。
    private var retryAfter: [String: Double] = [:]
    private var lastSampleT: Double?
    private var lastAppsT: Double?
    private var configChanged = true

    init(store: PerfStore) { self.store = store }

    /// 历史被清除后丢掉内存里的告警状态（在采样队列上调用）：正在累计的持续时间、已记录的峰值和活动事件的缓存。
    func reset() {
        conditions.removeAll(); systemPeaks.removeAll(); appPeaks.removeAll()
        active.removeAll(); recordedPeaks.removeAll(); retryAfter.removeAll()
        activeLoadedAt = 0
        lastSystemT.removeAll()
        lastNetworkT = nil
    }

    private static func text(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        return String(format: "%.1f", rounded)
    }

    private static func thresholdText(_ value: Double) -> String { String(format: "%g", value) }

    /// 事件消息里的读数：内存压力用档位名称，其余用数值和单位。
    private static func reading(_ kind: String, _ value: Double, unit: String, threshold: Bool = false) -> String {
        if kind == "memory_level" { return "「\(MemoryPressureTier(rawValue: Int(value))?.title ?? thresholdText(value))」" }
        return (threshold ? thresholdText(value) : text(value)) + unit
    }

    private static func message(_ kind: String, _ title: String, peak: Double, threshold: Double, unit: String, seconds: Int?) -> String {
        "\(title)：峰值 \(reading(kind, peak, unit: unit))，阈值 \(reading(kind, threshold, unit: unit, threshold: true))"
            + (seconds.map { "，持续至少 \($0) 秒。" } ?? "。")
    }

    /// 事件里保存的进程读数。已关闭的监控项（`disabled` 是卡片标识）不写入；
    /// 非有限数也不写入——JSON 编码遇到 NaN 会直接抛出异常。
    static func processPayload(_ row: ProcessRow, disabled: Set<String> = []) -> [String: Any] {
        var item: [String: Any] = ["pid": Int(row.pid), "name": String(row.name.prefix(256)), "start": row.start]
        func put(_ key: String, _ value: Double?, card: String) {
            if let value = value, value.isFinite, !disabled.contains(card) { item[key] = value }
        }
        if let v = row.appName { item["app_name"] = v }
        if let v = row.appPath { item["app_path"] = v }
        put("mem", row.memory, card: "mem")
        put("cpu", row.cpu, card: "cpu")
        put("disk_read", row.diskRead, card: "disk")
        put("disk_write", row.diskWrite, card: "disk")
        put("net_in", row.netIn, card: "net")
        put("net_out", row.netOut, card: "net")
        return item
    }

    /// 异常发生时同时活跃的进程：先按相关指标取前 6 个，再补 CPU、内存排行，最多 10 个。
    private func activeProcesses(_ sample: Sample, kind: String) -> [[String: Any]] {
        guard let snapshot = sample.processes else { return [] }
        let byCPU = snapshot.top({ $0.cpu }, limit: 6), byMemory = snapshot.top({ $0.memory }, limit: 6)
        var seen = Set<pid_t>(), out: [[String: Any]] = []
        for row in (kind == "memory_level" || kind.hasPrefix("swap_") ? byMemory + byCPU : byCPU + byMemory) where !seen.contains(row.pid) {
            seen.insert(row.pid)
            out.append(AlertEngine.processPayload(row, disabled: config.disabledCards))
            if out.count == 10 { break }
        }
        return out
    }

    private func refreshActive(_ now: Double, force: Bool = false) {
        // 扫描端也会改写磁盘空间的告警状态；偶尔重新读取即可。
        guard force || now - activeLoadedAt >= 300 else { return }
        activeLoadedAt = now
        active = Set(store.alertStates(prefix: "").filter { $0.value.active }.keys)
        recordedPeaks = recordedPeaks.filter { active.contains($0.key) }
        retryAfter = retryAfter.filter { $0.value > now }
    }

    /// 活动事件的已记录峰值（首次需要时读一次数据库）。
    private func recordedPeak(_ key: String, kind: String, appKey: String?) -> (id: Int64, value: Double)? {
        if let cached = recordedPeaks[key] { return cached }
        guard let event = store.latestEvent(kind: kind, appKey: appKey), let value = event.value else { return nil }
        recordedPeaks[key] = (event.id, value)
        return recordedPeaks[key]
    }

    /// 采样队列上调用。返回本次新产生的事件。
    func evaluate(_ sample: Sample) -> [PerfEvent] {
        let stamp = sample.t
        refreshActive(stamp, force: activeLoadedAt == 0)
        let allowedGap = max(15, max(metricIntervals.values.max() ?? 10, processInterval) * 2.5)
        let gap = lastSampleT == nil || stamp - lastSampleT! > allowedGap || stamp <= lastSampleT!
        lastSampleT = stamp
        if gap { conditions.removeAll(); systemPeaks.removeAll(); appPeaks.removeAll() }
        if configChanged {
            configChanged = false
            if !config.enabled {
                conditions.removeAll(); systemPeaks.removeAll(); appPeaks.removeAll()
                if !active.isEmpty { store.deactivateAlerts(matching: "%"); active.removeAll() }
            } else if !config.applicationsEnabled {
                resetApplicationConditions()
                if active.contains(where: { $0.hasPrefix("application_") }) {
                    store.deactivateAlerts(matching: "application_%")
                    active = active.filter { !$0.hasPrefix("application_") }
                }
            }
        }
        guard config.enabled else { return [] }
        var events = evaluateSystem(sample)
        if config.applicationsEnabled, sample.processesFresh, let snapshot = sample.processes {
            events += evaluateApplications(snapshot, gap: gap)
        }
        return events
    }

    private func evaluateSystem(_ sample: Sample) -> [PerfEvent] {
        let stamp = sample.t
        let specs: [(kind: String, value: Double?, threshold: Double, duration: Double, title: String, unit: String)] = [
            ("cpu", sample.cpu?.total, config.cpuPercent, config.cpuSeconds, "CPU 持续高负载", "%"),
            ("disk_free", sample.disk?.free.map { $0 / 1e9 }, config.freeGB, 0, "磁盘空间不足", "GB"),
            ("temperature", sample.sensors?.hottest, config.temperatureC, config.temperatureSeconds, "温度持续过高", "°C"),
            ("memory_level", sample.memory?.pressureTier.map { Double($0.rawValue) }, config.memoryLevel, config.memorySeconds, "内存压力持续偏高", ""),
            ("swap_rate", sample.memory?.swapRate.map { $0 / 1e6 }, config.swapMbps, config.swapSeconds, "交换内存读写持续频繁", " MB/s"),
            ("swap_used", sample.memory.map { $0.swapUsed / 1e9 }, config.swapGB, config.swapSeconds, "交换内存用量过高", " GB"),
        ]
        // 旧版本按内核等级记录的 "memory" 告警已由档位规则取代：结束它，避免一直显示为进行中。
        if active.contains("memory") {
            store.deactivateAlert("memory")
            active.remove("memory")
            recordedPeaks.removeValue(forKey: "memory")
        }
        var result: [PerfEvent] = []
        for spec in specs {
            let kind = spec.kind
            let metric: Metric = kind == "cpu" ? .cpu : kind == "memory_level" || kind.hasPrefix("swap_") ? .mem : kind == "temperature" ? .sensors : .disk
            let ruleEnabled = spec.threshold.isFinite && spec.threshold > 0 && !config.disabledCards.contains(metric.rawValue)
            if ruleEnabled, let fresh = sample.freshMetrics, !fresh.contains(metric) { continue }
            if let last = lastSystemT[kind], stamp <= last || stamp - last > max(15, (metricIntervals[metric] ?? 10) * 2.5) {
                conditions.removeValue(forKey: kind)
                systemPeaks.removeValue(forKey: kind)
            }
            lastSystemT[kind] = stamp
            let lower = kind == "disk_free"
            let enabled = ruleEnabled
            let known = spec.value != nil && spec.value!.isFinite
            let abnormal = known && (lower ? spec.value! < spec.threshold : spec.value! >= spec.threshold)
            if !enabled || !abnormal {
                conditions.removeValue(forKey: kind)
                systemPeaks.removeValue(forKey: kind)
                // 未知读数中断连续性，但不宣告恢复。
                if active.contains(kind), !enabled || (known && !abnormal) {
                    store.deactivateAlert(kind)
                    active.remove(kind)
                    recordedPeaks.removeValue(forKey: kind)
                }
                continue
            }
            let value = spec.value!
            let since = conditions[kind] ?? stamp
            conditions[kind] = since
            let duration = min(3600, max(0, spec.duration))
            if systemPeaks[kind] == nil || (lower ? value < systemPeaks[kind]!.value : value > systemPeaks[kind]!.value) {
                systemPeaks[kind] = (value, stamp, activeProcesses(sample, kind: kind))
            }
            if active.contains(kind) {
                // 一次异常用它的峰值表示，而不是首次越过阈值的读数。
                if let recorded = recordedPeak(kind, kind: kind, appKey: nil), lower ? value < recorded.value : value > recorded.value {
                    let message = AlertEngine.message(kind, spec.title, peak: value, threshold: spec.threshold, unit: spec.unit, seconds: nil)
                    store.updateEvent(id: recorded.id, ts: stamp, value: value, message: message, processes: activeProcesses(sample, kind: kind))
                    recordedPeaks[kind] = (recorded.id, value)
                }
                continue
            }
            if stamp - since < duration || (retryAfter[kind] ?? 0) > stamp { continue }
            let peak = systemPeaks[kind]!
            let message = AlertEngine.message(kind, spec.title, peak: peak.value, threshold: spec.threshold, unit: spec.unit, seconds: Int(duration))
            if let event = store.recordEvent(key: kind, ts: peak.stamp, now: stamp, cooldown: min(1440, max(0, config.cooldownMinutes)) * 60,
                                             kind: kind, title: spec.title, message: message, value: peak.value, threshold: spec.threshold,
                                             processes: peak.processes, path: nil, appKey: nil, active: true) {
                active.insert(kind)
                recordedPeaks[kind] = (event.id, peak.value)
                result.append(event)
            } else {
                // 冷却期内，或另一个进程刚记录过：稍后再试，期间不反复开事务
                retryAfter[kind] = stamp + 60
                if store.alertState(kind)?.active == true { active.insert(kind) }
            }
        }
        return result
    }

    private func resetApplicationConditions() {
        conditions = conditions.filter { !$0.key.hasPrefix("application_") }
        appPeaks.removeAll()
    }

    private func evaluateApplications(_ snapshot: ProcessSnapshot, gap: Bool) -> [PerfEvent] {
        let stamp = snapshot.sampledAt
        if let last = lastAppsT, stamp <= last {
            // 同一份快照被多个样本共享时只判断一次；但时钟被往回调（gap）不是重复快照，要按新的时间继续判断
            if !gap { return [] }
            lastAppsT = nil
        }
        let appGap = gap || lastAppsT == nil || stamp - lastAppsT! > max(15, processInterval * 2.5)
        lastAppsT = stamp
        if appGap { resetApplicationConditions() }
        let specs: [(metric: String, threshold: Double, scale: Double, unit: String, label: String, card: String)] = [
            ("cpu", config.appCPUPercent, 1, "%", "CPU", "cpu"),
            ("memory", config.appMemoryGB, 1e9, " GB", "内存", "mem"),
            ("disk", config.appDiskMbps, 1e6, " MB/s", "磁盘读写", "disk"),
            ("network", config.appNetworkMbps, 1e6, " MB/s", "网络收发", "net"),
        ]
        let duration = min(3600, max(0, config.appSeconds))
        if snapshot.networkSampled {
            if lastNetworkT == nil || stamp <= lastNetworkT! || stamp - lastNetworkT! > max(15, networkInterval * 2.5) {
                conditions = conditions.filter { !$0.key.hasPrefix("application_network:") }
                appPeaks = appPeaks.filter { !$0.key.hasPrefix("application_network:") }
            }
            lastNetworkT = stamp
        }
        let cooldown = min(1440, max(0, config.cooldownMinutes)) * 60
        var observed = Set<String>(), events: [PerfEvent] = []
        for (appKey, group) in snapshot.groups {
            for spec in specs {
                let kind = "application_" + spec.metric
                let key = kind + ":" + appKey
                let enabled = !config.disabledCards.contains(spec.card) && spec.threshold.isFinite && spec.threshold > 0
                // 两次网络采集之间的普通进程快照不应中断网络异常的持续计时。
                if spec.metric == "network", !snapshot.networkSampled, enabled {
                    observed.insert(key)
                    continue
                }
                let raw: Double?
                switch spec.metric {
                case "cpu": raw = group.cpu
                case "memory": raw = group.memory
                case "disk": raw = group.disk
                default: raw = group.network
                }
                let value = raw.flatMap { $0.isFinite ? $0 / spec.scale : nil }
                let abnormal = enabled && value != nil && value! >= spec.threshold
                // 只有出现过异常读数的键才需要跟踪；正常读数不产生任何状态。
                guard abnormal || conditions[key] != nil || active.contains(key) else { continue }
                observed.insert(key)
                if !abnormal {
                    conditions.removeValue(forKey: key)
                    appPeaks.removeValue(forKey: key)
                    if active.contains(key), !enabled || value != nil {
                        store.deactivateAlert(key)
                        active.remove(key)
                        recordedPeaks.removeValue(forKey: key)
                    }
                    continue
                }
                let current = value!
                let since = conditions[key] ?? stamp
                conditions[key] = since
                if appPeaks[key] == nil || current > appPeaks[key]!.value {
                    appPeaks[key] = (current, stamp, Array(group.rows.prefix(10)))
                }
                let title = "\(group.name) \(spec.label)持续占用过高"
                let threshold = AlertEngine.thresholdText(spec.threshold)
                if active.contains(key) {
                    if let recorded = recordedPeak(key, kind: kind, appKey: appKey), current > recorded.value {
                        store.updateEvent(id: recorded.id, ts: stamp, value: current,
                                          message: "\(title)：峰值 \(AlertEngine.text(current))\(spec.unit)，阈值 \(threshold)\(spec.unit)。",
                                          processes: group.rows.prefix(10).map { AlertEngine.processPayload($0, disabled: config.disabledCards) })
                        recordedPeaks[key] = (recorded.id, current)
                    }
                    continue
                }
                if stamp - since < duration || (retryAfter[key] ?? 0) > stamp { continue }
                let peak = appPeaks[key]!
                let message = "\(title)：峰值 \(AlertEngine.text(peak.value))\(spec.unit)，阈值 \(threshold)\(spec.unit)，持续至少 \(Int(duration)) 秒。"
                if let event = store.recordEvent(key: key, ts: peak.stamp, now: stamp, cooldown: cooldown, kind: kind, title: title,
                                                 message: message, value: peak.value, threshold: spec.threshold,
                                                 processes: peak.rows.map { AlertEngine.processPayload($0, disabled: config.disabledCards) }, path: group.appPath,
                                                 appKey: appKey, active: true) {
                    active.insert(key)
                    recordedPeaks[key] = (event.id, peak.value)
                    events.append(event)
                } else {
                    retryAfter[key] = stamp + 60
                    if store.alertState(key)?.active == true { active.insert(key) }
                }
            }
        }
        // 进程或应用消失会中断它的异常；重新出现仍遵守已保存的冷却期，并重新开始持续计时。
        for key in conditions.keys where key.hasPrefix("application_") && !observed.contains(key) {
            conditions.removeValue(forKey: key)
            appPeaks.removeValue(forKey: key)
        }
        for key in active where key.hasPrefix("application_") && !observed.contains(key) {
            store.deactivateAlert(key)
            active.remove(key)
            recordedPeaks.removeValue(forKey: key)
        }
        return events
    }
}
