// 性能监控 · 应用分栏的磁盘读写（速率、累计读写量）、网络排行：同一 App 及其辅助进程合计，按两项之和从大到小排列。
// 只有计算，不涉及界面，可以单独测试。

import Foundation

enum AppRanking {
    /// `disk`：每秒读写速率；`diskVolume`：进程启动以来累计读写的字节；`network`：每秒收发速率。
    enum Kind: Equatable {
        case disk, diskVolume, network

        /// 应用分栏的视图名对应的排行；不是排行视图时为 nil。
        init?(mode: String) {
            switch mode {
            case "disk": self = .disk
            case "diskVolume": self = .diskVolume
            case "net": self = .network
            default: return nil
            }
        }
    }

    struct Entry: Equatable {
        /// 应用的标识（App 路径；无法确定归属的进程是 "process:名称"）。
        var key: String
        var name: String
        var appPath: String?
        /// 这个应用当前的进程数。
        var processes: Int
        /// 读取 / 下载，字节每秒（读写量排行为累计字节）；这个应用的进程都没有读数时为 nil（显示“—”，不当成 0）。
        var first: Double?
        /// 写入 / 上传。
        var second: Double?
        /// 提供了读数的进程数。
        var measured: Int

        /// 两项之和；都没有读数时为 nil。
        var total: Double? { first == nil && second == nil ? nil : (first ?? 0) + (second ?? 0) }
    }

    static func values(_ row: ProcessRow, _ kind: Kind) -> (first: Double?, second: Double?) {
        switch kind {
        case .disk: return (row.diskRead, row.diskWrite)
        case .diskVolume: return (row.diskReadBytes, row.diskWriteBytes)
        case .network: return (row.netIn, row.netOut)
        }
    }

    /// 把汇总结果写回一行，供表格按同样的列显示。
    static func assign(_ entry: Entry, to row: inout ProcessRow, _ kind: Kind) {
        switch kind {
        case .disk: row.diskRead = entry.first; row.diskWrite = entry.second
        case .diskVolume: row.diskReadBytes = entry.first; row.diskWriteBytes = entry.second
        case .network: row.netIn = entry.first; row.netOut = entry.second
        }
    }

    /// 两列的标题与显示：速率用“/s”，读写量用字节数。
    static func columns(_ kind: Kind) -> [(title: String, text: (ProcessRow) -> String)] {
        switch kind {
        case .disk: return [("读取", { formatRate($0.diskRead) }), ("写入", { formatRate($0.diskWrite) })]
        case .diskVolume: return [("已读取", { $0.diskReadBytes.map(formatBytes) ?? "—" }), ("已写入", { $0.diskWriteBytes.map(formatBytes) ?? "—" })]
        case .network: return [("下载", { formatRate($0.netIn) }), ("上传", { formatRate($0.netOut) })]
        }
    }

    /// 按应用汇总并排序：合计从大到小；没有读数的应用排在最后；合计相同时按名称。
    static func entries(_ rows: [ProcessRow], kind: Kind) -> [Entry] {
        var groups: [String: Entry] = [:]
        for row in rows {
            let key = row.appKey
            var entry = groups[key] ?? Entry(key: key, name: row.displayName, appPath: row.appPath, processes: 0,
                                             first: nil, second: nil, measured: 0)
            entry.processes += 1
            let (first, second) = values(row, kind)
            let a = first.flatMap { $0.isFinite ? $0 : nil }, b = second.flatMap { $0.isFinite ? $0 : nil }
            if a != nil || b != nil { entry.measured += 1 }
            if let a = a { entry.first = (entry.first ?? 0) + a }
            if let b = b { entry.second = (entry.second ?? 0) + b }
            groups[key] = entry
        }
        return groups.values.sorted { lhs, rhs in
            switch (lhs.total, rhs.total) {
            case let (x?, y?) where x != y: return x > y
            case (.some, .none): return true
            case (.none, .some): return false
            default:
                let order = lhs.name.localizedStandardCompare(rhs.name)
                return order == .orderedSame ? lhs.key < rhs.key : order == .orderedAscending
            }
        }
    }
}
