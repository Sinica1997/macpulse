// 界面主题：沿用原界面的配色与层次，颜色随系统深浅色外观自动切换。

import AppKit

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                  blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }

    static func dynamic(_ light: NSColor, _ dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }

    static func dynamic(_ light: UInt32, _ dark: UInt32) -> NSColor {
        dynamic(NSColor(hex: light), NSColor(hex: dark))
    }
}

enum Theme {
    /// 半透明的同色，仍然随深浅色外观变化。对动态颜色直接调用 withAlphaComponent 会固定成调用时的外观：
    /// 要保存起来以后用的颜色（底色、边框）用这个；在绘制时当场取色的不需要。
    /// 同一颜色、同一透明度返回同一个对象：每秒刷新的标签据此判断颜色没变、不必重画
    /// （动态颜色每次新建都互不相等，之前状态标签每次刷新都会整块重画）。缓存持有原颜色，对象标识不会被复用。
    static func alpha(_ color: NSColor, _ alpha: CGFloat) -> NSColor {
        let key = AlphaKey(color: ObjectIdentifier(color), alpha: alpha)
        alphaLock.lock()
        defer { alphaLock.unlock() }
        if let cached = alphaCache[key] { return cached.result }
        let made = NSColor(name: nil) { appearance in
            var resolved = color
            appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) ?? color }
            return resolved.withAlphaComponent(alpha)
        }
        if alphaCache.count >= 512 { alphaCache.removeAll() }
        alphaCache[key] = (color, made)
        return made
    }

    private struct AlphaKey: Hashable { let color: ObjectIdentifier; let alpha: CGFloat }
    private static var alphaCache: [AlphaKey: (source: NSColor, result: NSColor)] = [:]
    private static let alphaLock = NSLock()

    // 配色沿用重构为原生之前的网页界面（清爽浅色、柔和的蓝），不跟随系统强调色。
    static let page = NSColor.dynamic(0xf4f6fb, 0x101217)
    /// 毛玻璃窗口里内容区的底色：略透出窗口背后的模糊，卡片仍是实色，文字清晰。
    static let pageGlass = NSColor.dynamic(NSColor(hex: 0xf4f6fb, alpha: 0.84), NSColor(hex: 0x101217, alpha: 0.80))
    static let surface = NSColor.dynamic(0xffffff, 0x1a1d24)
    static let ink = NSColor.dynamic(0x1d2433, 0xeef1f6)
    static let ink2 = NSColor.dynamic(0x5b6475, 0xaab2c0)
    static let muted = NSColor.dynamic(0x8a93a5, 0x7d8697)
    static let grid = NSColor.dynamic(0xedf0f5, 0x262a33)
    static let axis = NSColor.dynamic(0xd5dae3, 0x343945)
    static let border = NSColor.dynamic(NSColor(hex: 0x141e3c, alpha: 0.08), NSColor(hex: 0xffffff, alpha: 0.07))
    static let hover = NSColor.dynamic(NSColor(hex: 0x3d7bfd, alpha: 0.06), NSColor(hex: 0x5b8dff, alpha: 0.08))
    static let track = NSColor.dynamic(0xe9edf4, 0x272b34)
    static let accent = NSColor.dynamic(0x3d7bfd, 0x5b8dff)
    /// 渐变的第二个颜色（网页的 --accent-2）。
    static let accent2 = NSColor(hex: 0x20c3a0)
    static let accentSoft = NSColor.dynamic(0xd8e5ff, 0x223a6b)
    static let highlight = NSColor.dynamic(NSColor(hex: 0x3d7bfd, alpha: 0.10), NSColor(hex: 0x5b8dff, alpha: 0.16))
    static let sidebar = NSColor.dynamic(0xffffff, 0x15171d)
    static let good = NSColor.dynamic(0x14a35a, 0x3fcf80)
    static let warning = NSColor.dynamic(0xd98300, 0xf2a93b)
    /// 警告色用作文字时的版本：原色在浅色底上对比度不足。
    static let warningText = NSColor.dynamic(0xa86400, 0xf2a93b)
    static let critical = NSColor.dynamic(0xd93b3b, 0xff6b6b)
    static let upText = NSColor.dynamic(0xc4302b, 0xf07a7a)
    static let downText = NSColor.dynamic(0x006300, 0x3fbf3f)
    static let free = NSColor.dynamic(0xe9edf4, 0x272b34)

    /// 菜单栏与面板共用的档位文字色。
    static func textColor(for severity: StatusModel.Severity) -> NSColor {
        switch severity {
        case .normal: return ink
        case .caution: return cautionText
        case .warning: return warningText
        case .critical: return critical
        }
    }

    /// 数据系列色（与原界面的 --s1 … --s7 一一对应）。
    static let series: [NSColor] = [
        .dynamic(0x2a78d6, 0x3987e5), .dynamic(0xeb6834, 0xd95926), .dynamic(0x1baf7a, 0x199e70), .dynamic(0xeda100, 0xc98500),
        .dynamic(0xe87ba4, 0xd55181), NSColor(hex: 0x008300), .dynamic(0x6250d6, 0x9085e9),
    ]
    static var s1: NSColor { series[0] }
    static var s2: NSColor { series[1] }
    static var s3: NSColor { series[2] }
    static var s4: NSColor { series[3] }
    static var s5: NSColor { series[4] }
    static var s7: NSColor { series[6] }

    static func color(for metric: Metric) -> NSColor {
        switch metric {
        case .cpu, .net: return s1
        case .mem: return s7
        case .disk: return s5
        case .gpu, .battery: return s3
        case .sensors: return s2
        }
    }
    /// 成对速率：下载 / 读取用 a，上传 / 写入用 b。
    static var rateA: NSColor { s1 }
    static var rateB: NSColor { s2 }

    static func temperature(_ celsius: Double?) -> NSColor {
        guard let c = celsius, c.isFinite, c >= 0 else { return muted }
        let severity = StatusModel.temperatureSeverity(c)
        return severity == .normal ? good : textColor(for: severity)
    }

    static func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { .systemFont(ofSize: size, weight: weight) }
    static func digits(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { .monospacedDigitSystemFont(ofSize: size, weight: weight) }

    static let cardRadius: CGFloat = 12
    static let pagePadding: CGFloat = 28
    static let contentMaxWidth: CGFloat = 1120
}

extension NSImage {
    /// 相同名称、字号、字重的系统图标只生成一份，界面各处共用：
    /// 每次新建图标都会让 AppKit 另存一份符号与位图，同一张卡片反复重建时累积成几 MB。
    private static let symbolCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        return cache
    }()

    /// SF Symbols 图标；系统没有该符号时退回一个空图。
    static func symbol(_ name: String, size: CGFloat = 13, weight: NSFont.Weight = .regular) -> NSImage {
        let key = "\(name)|\(size)|\(weight.rawValue)" as NSString
        if let cached = symbolCache.object(forKey: key) { return cached }
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) ?? NSImage(size: NSSize(width: size, height: size))
        symbolCache.setObject(image, forKey: key)
        return image
    }
}

extension Metric {
    var symbolName: String {
        switch self {
        case .cpu: return "cpu"
        case .mem: return "memorychip"
        case .disk: return "internaldrive"
        case .net: return "network"
        case .gpu: return "cube"
        case .sensors: return "thermometer.medium"
        case .battery: return "battery.75percent"
        }
    }
}
