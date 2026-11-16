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
    static func alpha(_ color: NSColor, _ alpha: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            var resolved = color
            appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) ?? color }
            return resolved.withAlphaComponent(alpha)
        }
    }

    static let page = NSColor.dynamic(0xf9f9f7, 0x0d0d0d)
    static let surface = NSColor.dynamic(0xfcfcfb, 0x1a1a19)
    static let ink = NSColor.dynamic(0x0b0b0b, 0xf0efec)
    static let ink2 = NSColor.dynamic(0x52514e, 0xc3c2b7)
    static let muted = NSColor(hex: 0x898781)
    static let grid = NSColor.dynamic(0xe1e0d9, 0x2c2c2a)
    static let axis = NSColor.dynamic(0xc3c2b7, 0x383835)
    static let border = NSColor.dynamic(NSColor(hex: 0x0b0b0b, alpha: 0.10), NSColor(hex: 0xffffff, alpha: 0.10))
    static let hover = NSColor.dynamic(NSColor(hex: 0x0b0b0b, alpha: 0.04), NSColor(hex: 0xffffff, alpha: 0.05))
    static let track = NSColor.dynamic(NSColor(hex: 0x0b0b0b, alpha: 0.07), NSColor(hex: 0xffffff, alpha: 0.09))
    static let accent = NSColor.dynamic(0x2a78d6, 0x3987e5)
    static let accentSoft = NSColor.dynamic(0xcde2fb, 0x184f95)
    static let highlight = NSColor.dynamic(NSColor(hex: 0x2a78d6, alpha: 0.12), NSColor(hex: 0x3987e5, alpha: 0.18))
    static let sidebar = NSColor.dynamic(0xf2f1ed, 0x141413)
    static let good = NSColor(hex: 0x0ca30c)
    static let warning = NSColor(hex: 0xfab219)
    /// 警告色用作文字时的版本：原色在浅色底上对比度不足。
    static let warningText = NSColor.dynamic(0x9a6700, 0xfab219)
    static let critical = NSColor(hex: 0xd03b3b)
    static let upText = NSColor.dynamic(0xc4302b, 0xf07a7a)
    static let downText = NSColor.dynamic(0x006300, 0x3fbf3f)
    static let free = NSColor.dynamic(0xe1e0d9, 0x2c2c2a)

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
        guard let c = celsius else { return muted }
        return c >= 90 ? critical : c >= 75 ? warning : good
    }

    static func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { .systemFont(ofSize: size, weight: weight) }
    static func digits(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { .monospacedDigitSystemFont(ofSize: size, weight: weight) }

    static let cardRadius: CGFloat = 12
    static let pagePadding: CGFloat = 28
    static let contentMaxWidth: CGFloat = 1120
}

extension NSImage {
    /// SF Symbols 图标；系统没有该符号时退回一个空图。
    static func symbol(_ name: String, size: CGFloat = 13, weight: NSFont.Weight = .regular) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) ?? NSImage(size: NSSize(width: size, height: size))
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
