// 内存压力与交换内存的分档：界面、告警、通知设置和 AI 分析共用同一套档位与说明。
//
// 数据来源：
//   · 压力百分比 = 100 − kern.memorystatus_level（系统可用内存百分比，与终端 `memory_pressure` 命令同源）；
//   · 内核压力等级 kern.memorystatus_vm_pressure_level：1 正常、2 警告、4 严重（与“活动监视器”的绿/黄/红一致）；
//   · 交换：vm.swapusage 的用量，以及 vm_statistics64 的换入/换出计数换算出的速率。
// “警告”“严重”两档直接采用内核判定；内核认为正常时，再按压力百分比细分为宽裕、正常、偏紧。

import Foundation

enum MemoryPressureTier: Int, CaseIterable {
    case relaxed = 1, normal = 2, tight = 3, warning = 4, critical = 5

    /// 内核判定为正常时，压力百分比达到这些值进入“正常”“偏紧”。
    static let normalPercent = 40.0, tightPercent = 65.0

    var title: String {
        switch self {
        case .relaxed: return "宽裕"
        case .normal: return "正常"
        case .tight: return "偏紧"
        case .warning: return "警告"
        case .critical: return "严重"
        }
    }

    /// 档位的判定条件。
    var rule: String {
        switch self {
        case .relaxed: return "压力低于 \(Int(Self.normalPercent))%"
        case .normal: return "压力 \(Int(Self.normalPercent))%–\(Int(Self.tightPercent))%"
        case .tight: return "压力达到 \(Int(Self.tightPercent))%，但 macOS 尚未告警"
        case .warning: return "macOS 判定为警告（活动监视器显示黄色）"
        case .critical: return "macOS 判定为严重（活动监视器显示红色）"
        }
    }

    /// 这一档对使用体验意味着什么。
    var meaning: String {
        switch self {
        case .relaxed: return "内存充足，还有大量空间留给新打开的 App。"
        case .normal: return "内存被充分利用，系统运转流畅，无需处理。"
        case .tight: return "可用内存不多，系统开始更多地压缩内存；再打开大型 App 可能变慢。"
        case .warning: return "系统正在积极压缩内存并写入交换，切换 App 可能卡顿。建议关闭不用的 App 或网页。"
        case .critical: return "物理内存严重不足，频繁读写交换，会明显卡顿甚至提示内存不足。请尽快关闭占用大的程序。"
        }
    }

    static func of(level: Int, percent: Double?) -> MemoryPressureTier? {
        if level >= 4 { return .critical }
        if level == 2 { return .warning }
        if let p = percent, p.isFinite {
            return p >= tightPercent ? .tight : p >= normalPercent ? .normal : .relaxed
        }
        return level == 1 ? .normal : nil
    }

    /// 告警设置“内存压力达到”的档位：新键 alert_memory_level（0 关闭，3 偏紧，4 警告，5 严重）；
    /// 没有新键时沿用旧键 alert_memory_pressure（内核等级：0 关闭，2 警告，4 严重）。
    static func alertLevel(_ cfg: [String: Any]) -> Double {
        if let value = (cfg["alert_memory_level"] as? NSNumber)?.doubleValue, value.isFinite { return value }
        let legacy = (cfg["alert_memory_pressure"] as? NSNumber)?.doubleValue ?? 2
        return legacy <= 0 ? 0 : legacy >= 4 ? 5 : 4
    }

    static let help = """
    内存压力表示“物理内存还够不够用”，比“已用多少”更能说明是否需要处理：macOS 会把空闲内存拿来做缓存，已用比例高并不代表内存不足。
    压力百分比 = 100% − 系统可用内存百分比（与终端 memory_pressure 命令相同）。“警告”“严重”两档直接采用 macOS 内核的判定，与活动监视器的黄色、红色一致。
    """

    static var tierHelp: String {
        allCases.map { "· \($0.title)：\($0.rule)。\($0.meaning)" }.joined(separator: "\n")
    }
}

enum SwapTier: Int, CaseIterable {
    case idle = 1, light = 2, moderate = 3, heavy = 4

    /// 换入 + 换出速率（字节/秒）达到这些值视为频繁、剧烈。
    static let activeRate = 1e6, heavyRate = 10e6
    /// 交换用量达到物理内存的这个比例，即使当前不活跃也视为中度。
    static let largeFraction = 0.5
    static let minimumUsed = 64e6

    var title: String {
        switch self {
        case .idle: return "未使用"
        case .light: return "轻度"
        case .moderate: return "中度"
        case .heavy: return "重度"
        }
    }

    var rule: String {
        switch self {
        case .idle: return "几乎没有使用交换"
        case .light: return "有交换用量，但读写很少"
        case .moderate: return "换入换出达到 1 MB/s，或用量超过物理内存的一半"
        case .heavy: return "换入换出达到 10 MB/s"
        }
    }

    var meaning: String {
        switch self {
        case .idle: return "物理内存足够，没有把内存写到磁盘。"
        case .light: return "之前写出的不常用内存仍留在磁盘上，当前几乎不读写，不影响速度。"
        case .moderate: return "系统在把内存搬到磁盘或搬回来，切换到很久没用的 App 时可能稍慢。"
        case .heavy: return "正在频繁读写交换文件，会明显卡顿并增加 SSD 写入，应关闭占用大的程序。"
        }
    }

    static func of(used: Double, physical: Double, rate: Double?) -> SwapTier {
        if let rate = rate, rate >= heavyRate { return .heavy }
        if let rate = rate, rate >= activeRate { return .moderate }
        if physical > 0, used >= physical * largeFraction { return .moderate }
        return used >= minimumUsed || (rate ?? 0) > 0 ? .light : .idle
    }

    static let help = """
    交换（Swap）是物理内存不够时，系统把暂时不用的内存写到 SSD 上的交换文件，需要时再读回来。
    真正影响速度的是“换入/换出速率”：持续读写交换说明内存正在不够用。交换用量只是累计结果，读写很少时不影响速度，关闭相关 App 或重启后会释放。
    """

    static var tierHelp: String {
        allCases.map { "· \($0.title)：\($0.rule)。\($0.meaning)" }.joined(separator: "\n")
    }
}
