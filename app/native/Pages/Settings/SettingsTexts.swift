// 设置（系统设置、扫描、通知、异常事件）的界面文字，集中在这里方便统一调整措辞。
// 「存储与缓存」的文字在 SettingsStorageModel.swift 与 SettingsStorageRules.swift。
// 只依赖 Foundation；由状态拼出文字的函数也放在这里，可以单独测试。

import Foundation

enum SettingsCommonText {
    static func range(_ minimum: Double, _ maximum: Double) -> String {
        "取值范围为 \(formatSettingNumber(minimum))–\(formatSettingNumber(maximum))"
    }
}

// MARK: - 系统设置

enum SystemSettingsText {
    static let dockSection = "程序坞"
    static let dock = "在程序坞中显示"
    static let dockDetail = "关闭后 MacPulse 只在菜单栏中显示，打开主窗口时程序坞也不显示图标"
    static let startup = "启动"
    static let login = "登录时启动 MacPulse"
    static let loginNormal = "登录后启动菜单栏监控，后台扫描任务独立运行"
    static let loginLoading = "正在读取登录启动状态…"
    static let loginNeedsApproval = "请在 macOS「登录项」中允许 MacPulse"

    static let menubar = "菜单栏"
    static let menubarVisible = "在菜单栏显示 MacPulse"
    static let menubarVisibleDetail = "只控制菜单栏显示，已开启的监控继续运行"
    static let panelTransparency = "菜单栏面板透明度"
    static let panelTransparencyDetail = "数值越大，背景越透明；文字和图表保持清晰"
    static let refresh = "菜单栏刷新间隔"
    static let refreshDetail = "只显示菜单栏时读数的更新间隔；间隔越长越省电"
    /// 刷新间隔的预设（秒）。
    static let refreshPresets: [Double] = [1, 2, 3, 5, 10]
    static func refreshOption(_ seconds: Double) -> String { "\(formatSettingNumber(seconds)) 秒" }
    static func refreshCustomOption(_ seconds: Double) -> String { "\(formatSettingNumber(seconds)) 秒（当前）" }
    static let metrics = "配置显示指标"
    // 旧界面写的是“拖入显示区、轮播区或不显示区”；原生的性能监控页用选择框切换区域，没有拖拽
    static let metricsDetail = "勾选监控，选择显示区、轮播区或不显示区"
    static let metricsButton = "前往性能监控"
    static let lightweight = "轻量模式"
    static let lightweightDetail = "关闭主窗口后隐藏程序坞图标，并释放窗口占用的全部界面资源，只保留菜单栏"

    /// 登录启动一行的说明：出错时显示原因，其次是“需要批准”，否则是平常的说明。
    static func loginDescription(error: String?, requiresApproval: Bool, loading: Bool = false) -> String {
        if let error = error, !error.isEmpty { return error }
        if requiresApproval { return loginNeedsApproval }
        return loading ? loginLoading : loginNormal
    }
}

// MARK: - 扫描
// 后台“文件变化增量更新”的实现方式调整后，只需要改这里的措辞（设置项的键名不变）。

enum ScanSettingsText {
    static let section = "扫描"

    static let fullScan = "完整扫描校准"
    static let fullScanDetail = "与增量更新独立；首次或事件丢失时仍会完整扫描"
    static let fullScanOptions: [(value: Double, title: String)] = [
        (1, "每 1 小时"), (2, "每 2 小时"), (3, "每 3 小时"), (6, "每 6 小时"), (12, "每 12 小时"), (24, "每天"), (0, "关闭定期完整扫描"),
    ]
    static func fullScanCustomOption(_ hours: Double) -> String { "每 \(formatSettingNumber(hours)) 小时" }

    static let incremental = "文件变化增量更新"
    static let incrementalDetail = "通过 macOS 系统事件发现变化，按设定间隔更新受影响目录"

    static let incrementalInterval = "文件变化更新间隔"
    static let incrementalIntervalDetail = "按系统文件事件合并更新；最短 1 小时，没有变化不扫描"
    static let incrementalIntervalTip = """
        macOS 的 FSEvents 系统通知负责发现文件新增、修改和删除，MacPulse 先记录变化路径，到此间隔后再集中重算受影响目录。没有变化时不会因此遍历目录。
        例如设为 3 小时，期间的变化合并处理，不会每隔几秒扫描文件。监听本身仍有少量事件接收和记录开销。
        此间隔与完整扫描校准独立；首次建立统计、事件丢失或扫描范围变化时可能需要完整扫描。
        """
    static let incrementalIntervalOptions: [(value: Double, title: String)] = [
        (3600, "1 小时"), (10800, "3 小时"), (21600, "6 小时"), (43200, "12 小时"), (86400, "1 天"), (172800, "2 天"), (259200, "3 天"),
        (604800, "1 周"), (2592000, "1 个月（30 天）"),
    ]
    static func incrementalIntervalCustomOption(_ seconds: Double) -> String { "\(formatSettingNumber(seconds / 3600)) 小时（当前）" }

    static let workers = "并发数"
    static let workersDetail = "并发越高，扫描时资源开销通常越大；速度取决于磁盘与目录结构"
    static let workerOptions: [(value: Double, title: String)] = [(1, "1"), (2, "2"), (3, "3（推荐）"), (4, "4")]
    static func workersCustomOption(_ count: Double) -> String { "\(formatSettingNumber(count))（当前）" }

    // 「扫描」分组的脚注
    static let scanDataLoading = "正在读取扫描记录…"
    static let noScanYet = "暂无扫描记录，下次扫描将建立新的统计基线。"
    static func fullScanSchedule(last: String, next: String) -> String { "上次完整扫描 \(last) · 预计下次 \(next) 之后" }
    static let fullScanOff = "已关闭定期完整扫描；增量更新独立设置，可用空间仍每小时记录"

    static let growth = "增长排行"
    static let minGrowth = "仅显示变化不低于"
    static let minGrowthDetail = "增加或减少都算；增长排行和概览按这个大小筛选"
    static let megabytes = "MB"

    /// 与旧界面一致的时间写法（始终带日期）。
    static func time(_ timestamp: Double) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: timestamp))
    }

    /// 「扫描」分组的脚注：上次与预计下次完整扫描的时间。
    /// `scanCount` 为 nil 表示扫描数据还在读取；`fullTs` 为 0（旧数据没有记录）时用最近一次扫描的时间。
    static func nextScan(scanCount: Int?, fullTs: Double, latestTs: Double, hours: Double) -> String {
        guard let count = scanCount else { return scanDataLoading }
        if count == 0 { return noScanYet }
        guard hours > 0 else { return fullScanOff }
        let last = fullTs > 0 ? fullTs : latestTs
        return fullScanSchedule(last: time(last), next: time(last + hours * 3600))
    }
}

// MARK: - 通知

enum NotificationSettingsText {
    static let section = "通知"
    static let sectionTip = "关闭通知仍会保留异常事件。点击应用异常通知，可查看对应应用的占用历史。"
    static let notify = "系统通知"
    static let notifyDetail = "控制所有类型的系统通知；关闭后仍可记录异常"
    static let appAlerts = "应用异常横幅"
    static let appAlertsDetail = "通过 macOS 系统通知提醒；轻量模式下继续监控，需开启系统通知"
    static let permission = "通知权限"
    static let permissionDetail = "请允许 MacPulse 发送通知，并在 macOS 通知设置中选择横幅"
    static let permissionButton = "检查通知权限"
    static let permissionChecking = "正在检查通知权限…"
    static let permissionGranted = "已允许系统通知"
    static let permissionDenied = "系统通知未获允许，请在 macOS 系统设置中开启"

    /// 权限检查结果的说明：系统报错时显示错误原因。
    static func permissionDescription(granted: Bool, error: String?) -> String {
        if let error = error, !error.isEmpty { return error }
        return granted ? permissionGranted : permissionDenied
    }
}

// MARK: - 异常事件

enum AlertSettingsText {
    static let record = "异常记录"
    static let recordEvents = "记录异常事件"
    static let recordEventsDetail = "保存异常发生时活跃的相关进程"
    static let cooldown = "再次提醒间隔"
    static let cooldownDetail = "同一应用、同类异常恢复后再次发生时使用"

    static let applications = "应用异常"
    static let applicationsTip = "阈值依赖对应监控项开启；缺失读数不计为零。"
    static let appMonitor = "监控应用持续高占用"
    static let appMonitorDetail = "汇总同一应用及其辅助进程；后台继续监控"
    static let appCPU = "应用 CPU 超过"
    static let appCPUDetail = "占整机全部核心的百分比；0 关闭"
    static let appMemory = "应用内存超过"
    static let appMemoryDetail = "实际内存占用；0 关闭"
    static let appDisk = "应用磁盘读写超过"
    static let appDiskDetail = "读取与写入速率合计；0 关闭"
    static let appNetwork = "应用网络收发超过"
    static let appNetworkDetail = "下载与上传速率合计；0 关闭"
    static let appSeconds = "持续时间"
    static let appSecondsDetail = "连续达到阈值才记录并提醒；采集间断重新计时"

    static let cpu = "CPU"
    static let cpuPercent = "CPU 使用率超过"
    static let cpuPercentDetail = "设为 0 关闭此规则"
    static let cpuSeconds = "CPU 持续时间"

    static let temperature = "温度"
    static let temperatureLimit = "温度超过"
    static let temperatureLimitDetail = "任一可读取温度；设为 0 关闭"
    static let temperatureSeconds = "高温持续时间"

    static let memory = "内存"
    static let memoryLevel = "内存压力达到"
    static let memoryLevelDetail = "达到所选档位或更高时提醒；档位含义见标题旁的说明"
    static let memoryLevelOptions: [(value: Double, title: String)] = [(0, "关闭")]
        + [MemoryPressureTier.tight, .warning, .critical].map { (Double($0.rawValue), $0.title) }
    static func memoryLevelCustomOption(_ level: Double) -> String {
        "\(MemoryPressureTier(rawValue: Int(level))?.title ?? "档位 \(formatSettingNumber(level))")（当前）"
    }
    static let memorySeconds = "内存压力持续时间"

    static let swap = "交换内存"
    static let swapRate = "换入换出速率超过"
    static let swapRateDetail = "换入与换出合计；持续读写交换说明内存不够用，会明显卡顿。0 关闭"
    static let swapUsed = "交换用量超过"
    static let swapUsedDetail = "交换文件累计占用；读写很少时不影响速度。0 关闭"
    static let swapSeconds = "交换持续时间"
    static let swapSecondsDetail = "连续达到阈值才记录并提醒；两条规则共用"

    static let storage = "存储空间"
    static let storageTip = "CPU 使用率按整机全部核心归一化。相关进程表示异常时同时活跃的进程，不代表已确定故障原因。"
    static let freeSpace = "可用磁盘空间低于"
    static let freeSpaceDetail = "设为 0 关闭；用于实时监控与定时扫描"
    static let growth = "目录 24 小时增长超过"
    static let growthDetail = "设为 0 关闭；扫描后检查"

    static let minutes = "分钟", seconds = "秒", percent = "%", gigabytes = "GB", megabytesPerSecond = "MB/s", celsius = "°C"
}
