// 设置各分栏共用的取值规则：数字的写法与校验、下拉选项、保存的排队。
// 只依赖 Foundation，可以脱离界面单独测试。

import Foundation

/// 设置值的写法：整数不带小数点，其余用最短的十进制写法（与旧界面输入框里的显示一致）。
func formatSettingNumber(_ value: Double) -> String {
    value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : String(value)
}

/// 数字设置项的取值规则，与旧界面输入框的 min / max / step 一致。
struct SettingNumberRule {
    let minimum: Double
    let maximum: Double
    /// 只接受整数（旧界面里 step 为 1 的输入框）。
    let integer: Bool

    init(_ minimum: Double, _ maximum: Double, integer: Bool = false) {
        self.minimum = minimum
        self.maximum = maximum
        self.integer = integer
    }

    /// 解析输入。空白、不是数字、超出范围、或应为整数而不是时返回 nil。
    /// 旧界面把空白当作 0 保存；这里视为不合法，避免清空输入框就悄悄关掉一条规则。
    func parse(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite, value >= minimum, value <= maximum else { return nil }
        if integer && value != value.rounded() { return nil }
        return value
    }

    var message: String { SettingsCommonText.range(minimum, maximum) }
}

/// 下拉选项。当前取值不在预设里时（例如用命令行设置过），在末尾补一项，免得显示成别的值。
struct SettingChoices {
    let presets: [(value: Double, title: String)]
    /// 预设以外的取值显示成什么。
    let custom: (Double) -> String

    func items(current: Double) -> [(value: String, title: String)] {
        var items = presets.map { (value: formatSettingNumber($0.value), title: $0.title) }
        if !presets.contains(where: { $0.value == current }) {
            items.append((value: formatSettingNumber(current), title: custom(current)))
        }
        return items
    }
}

/// 设置的保存排队执行。每次保存是一个独立的 Python 进程（读取、修改、写回整份设置），
/// 两个同时运行时，后写回的会盖掉前一个刚改的那一项。只在主线程使用。
final class SettingsSaveQueue {
    static let shared = SettingsSaveQueue()
    private var jobs: [(_ done: @escaping () -> Void) -> Void] = []
    private var running = false

    /// `job` 结束时必须调用一次 `done`，下一项才会开始。
    func enqueue(_ job: @escaping (_ done: @escaping () -> Void) -> Void) {
        jobs.append(job)
        runNext()
    }

    private func runNext() {
        guard !running, !jobs.isEmpty else { return }
        running = true
        let job = jobs.removeFirst()
        job {
            self.running = false
            self.runNext()
        }
    }
}
