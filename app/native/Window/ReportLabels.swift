// 扫描数据的显示名称与空间去向分解（概览的“空间去向”与存储感知共用）。

import Foundation

extension ReportData {
    static let rootLabels: [String: String] = [
        "/Users": "用户", "/Applications": "应用程序", "/Library": "资源库", "/opt": "opt", "/usr/local": "usr/local",
        "/private": "private", "/private/var": "private/var", "/Users/Shared": "共享",
        "/System/Volumes/Data/System": "系统（下载的资源）",
    ]
    static let dataRootLabels: [String: String] = [
        ".Spotlight-V100": "Spotlight 索引", ".DocumentRevisions-V100": "文件版本记录", ".fseventsd": "文件变更日志",
        ".TemporaryItems": "系统临时项目", ".Trashes": "废纸篓", "MobileSoftwareUpdate": "系统更新文件", "cores": "崩溃转储",
        "usr": "系统支持文件", "sw": "软件支持文件", "pkg": "安装包与残留",
    ]
    private static let dataPrefix = "/System/Volumes/Data/"

    /// 与 Finder 中的名称一致。
    func rootLabel(_ path: String) -> String {
        if path == home { return "个人文件夹 ~" }
        if let label = ReportData.rootLabels[path] { return label }
        if path.hasPrefix(ReportData.dataPrefix) {
            let rest = String(path.dropFirst(ReportData.dataPrefix.count))
            return ReportData.dataRootLabels[rest] ?? rest
        }
        return path
    }

    func rootDescription(_ path: String) -> String {
        let descriptions: [String: String] = [
            "/Users": "各用户的个人文件、下载、照片，以及个人资源库中的应用数据和缓存。受保护且未读取的内容计入「未统计」。",
            "/Applications": "安装在系统「应用程序」文件夹中的 App 本体；各 App 的个人数据通常位于「用户」中。",
            "/Library": "所有用户共用的应用支持文件、字体、插件、缓存等资源。请通过对应应用管理。",
            "/opt": "Homebrew 等第三方工具、软件包及其依赖；建议使用相应包管理器卸载。",
            "/usr/local": "本地安装的命令行工具、开发库及 Intel 版 Homebrew 等软件。",
            "/private": "系统与应用的日志、缓存、临时文件及运行数据。部分内容需要管理员权限才能读取。",
            "/private/var": "系统与应用的日志、缓存、临时文件及运行数据。部分内容需要管理员权限才能读取。",
            "/Users/Shared": "各用户共用的文件和应用资源。",
            "/System/Volumes/Data/System": "macOS 下载的语音、词典及其他可更新资源，位于可写的数据卷中。",
        ]
        let dataDescriptions: [String: String] = [
            ".Spotlight-V100": "Spotlight 搜索索引，由 macOS 自动维护；仅计入当前权限可读取的部分。",
            ".DocumentRevisions-V100": "应用保存的历史文件版本，由 macOS 管理；仅计入当前权限可读取的部分。",
            ".fseventsd": "macOS 用于追踪文件变化的日志，由系统自动维护。",
            ".TemporaryItems": "系统和应用创建的临时项目，通常会由对应程序自动清理。",
            ".Trashes": "数据卷上的废纸篓内容，可通过 Finder 检查和清空。",
            "MobileSoftwareUpdate": "系统更新下载及安装过程中使用的文件，由 macOS 管理。",
            "cores": "程序崩溃时生成的内存转储，可能包含体积较大的诊断文件。",
            "usr": "可写数据卷上的系统支持文件；已单独统计的工具目录不会重复计入。",
            "pkg": "数据卷上的安装包及相关残留，请先确认来源再处理。",
        ]
        if let text = descriptions[path] { return text }
        if path.hasPrefix(ReportData.dataPrefix) {
            let rest = String(path.dropFirst(ReportData.dataPrefix.count))
            return dataDescriptions[rest] ?? "数据卷目录 \(rest) 中可读取的文件；已与其他分类去重。"
        }
        return "扫描目录 \(displayPath(path)) 中可读取的文件和子目录。"
    }

    /// 已用空间（最近一次扫描时）。
    var usedBytes: Double { latest.total - latest.free }

    /// 各扫描根目录的合计。
    var rootsBytes: Double { roots.reduce(0) { $0 + (node($1)?.bytes ?? 0) } }

    /// macOS 系统卷、虚拟内存等（来自 APFS 卷信息）；没有卷信息时为 nil。
    var systemBytes: Double? {
        guard let volumes = latest.volumes, volumes["Data"] != nil else { return nil }
        return volumes.filter { $0.key != "Data" }.reduce(0) { $0 + $1.value }
    }

    /// 磁盘占用与已统计目录之间的差额。
    var unscannedBytes: Double {
        if let volumes = latest.volumes, let data = volumes["Data"] { return max(0, data - rootsBytes) }
        return max(0, usedBytes - rootsBytes)
    }

    /// “系统 12 GB、虚拟内存 3 GB”这样的明细（不小于 100 MB 的卷）。
    var systemDetail: String {
        let names = ["System": "系统", "Preboot": "Preboot", "VM": "虚拟内存", "Recovery": "Recovery", "Update": "更新"]
        return (latest.volumes ?? [:]).filter { $0.key != "Data" && $0.value >= 1e8 }.sorted { $0.value > $1.value }
            .map { "\(names[$0.key] ?? $0.key) \(formatBytes($0.value))" }.joined(separator: "、")
    }

    /// 当前的磁盘读数：优先用每小时记录的最后一条。
    var diskNow: (ts: Double, total: Double, free: Double) {
        disk.last ?? (latest.ts, latest.total, latest.free)
    }
}
