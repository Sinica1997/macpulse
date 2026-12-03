import Foundation

/// 后台生成一次快照对应的筛选、汇总和排行，主线程只负责填充单元格。
struct PerformanceAppPresentation {
    var status: String
    var counts: [String: Int] = [:]
    var rankedRows: [ProcessRow] = []
    var memoryRows: [ProcessRow] = []
    var cpuRows: [ProcessRow] = []
    var groupRows: [ProcessRow] = []
    var detailRows: [ProcessRow] = []
    var detailSummary = ""

    init(snapshot: ProcessSnapshot, query: String, mode: String, sort: String, selected: String?, off: Set<String>) {
        let visible = query.isEmpty ? snapshot.rows : snapshot.rows.filter { row in
            row.name.lowercased().contains(query) || (row.appName?.lowercased().contains(query) ?? false)
                || String(row.pid).contains(query)
        }
        status = "当前共有 \(visible.count) 个进程。"
        let kind: AppRanking.Kind? = mode == "disk" ? .disk : mode == "net" ? .network : nil
        if let kind {
            let entries = AppRanking.entries(visible, kind: kind)
            counts = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0.processes) })
            rankedRows = entries.map { entry in
                var row = ProcessRow(pid: 0, start: entry.key, name: entry.name, appPath: entry.appPath, appName: entry.name, cpu: nil, memory: 0)
                if kind == .disk { row.diskRead = entry.first; row.diskWrite = entry.second }
                else { row.netIn = entry.first; row.netOut = entry.second }
                return row
            }
            status = PerformanceAppsView.rankingStatus(snapshot, kind: kind, entries: entries, off: off)
        } else if mode == "hot" {
            var memory = RankedSelection<ProcessRow>(limit: 10) { $0.memory > $1.memory }
            var cpu = RankedSelection<ProcessRow>(limit: 10) { ($0.cpu ?? -1) > ($1.cpu ?? -1) }
            for row in visible { memory.include(row); cpu.include(row) }
            memoryRows = memory.items
            cpuRows = cpu.items
        } else {
            // 在自己的字典里汇总，避免多个队列同时首次访问 ProcessSnapshot 的 lazy 属性。
            var groups: [String: AppGroup] = [:]
            for row in visible {
                groups[row.appKey, default: AppGroup(key: row.appKey, name: row.displayName, appPath: row.appPath, rows: [])].include(row)
            }
            let order = mode == "memory" ? "mem" : sort
            let ordered = groups.values.sorted { a, b in
                switch order {
                case "name": return a.name.localizedCompare(b.name) == .orderedAscending
                case "cpu": return (a.cpu ?? 0, b.name) > (b.cpu ?? 0, a.name)
                default: return (a.memory ?? 0, b.name) > (b.memory ?? 0, a.name)
                }
            }
            counts = groups.mapValues { $0.rows.count }
            groupRows = ordered.map { group in
                ProcessRow(pid: 0, start: group.key, name: group.name, appPath: group.appPath, appName: group.name,
                           cpu: group.cpu, memory: group.memory ?? 0)
            }
        }
        guard let selected else { return }
        let mine = snapshot.rows.filter { $0.appKey == selected }
        if let kind {
            let total: (ProcessRow) -> Double = { row in
                let (first, second) = AppRanking.values(row, kind)
                return first == nil && second == nil ? -1 : (first ?? 0) + (second ?? 0)
            }
            detailRows = mine.sorted { (total($0), $1.pid) > (total($1), $0.pid) }
            let entry = AppRanking.entries(detailRows, kind: kind).first
            let names = kind == .disk ? ("读取", "写入") : ("下载", "上传")
            detailSummary = mine.isEmpty ? "当前未运行"
                : "\(mine.count) 个进程，\(names.0) \(formatRate(entry?.first))，\(names.1) \(formatRate(entry?.second))"
        } else {
            detailRows = mine.sorted { $0.memory > $1.memory }
            let cpu = mine.compactMap(\.cpu).reduce(0, +), memory = mine.map(\.memory).reduce(0, +)
            detailSummary = mine.isEmpty ? "当前未运行"
                : "\(mine.count) 个进程，CPU \(String(format: "%.1f%%", cpu))，内存 \(formatBytes(memory))"
        }
    }
}
