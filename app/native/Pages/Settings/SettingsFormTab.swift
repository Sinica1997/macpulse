// 表单式设置分栏的基类：控件创建时登记“如何从设置取值”，设置变化后统一同步。

import AppKit

enum SettingsLayout {
    /// 多行文字（说明、脚注、状态）的水平抗压优先级。
    /// Label 的默认值（750）高于“窗口保持大小”的优先级（500）：文字一长，窗口会被撑宽而不是换行。
    /// 降到 500 以下，宽度不够时文字才会换行；同时低于单行名称的优先级（250），名称不会先被截断。
    static let wrapPriority = NSLayoutConstraint.Priority(200)

    /// 宽度不够时换行的多行文字。
    static func note(_ text: String, size: CGFloat = 12, color: NSColor = Theme.ink2) -> Label {
        let label = Label(text, size: size, color: color, lines: 0)
        label.setContentCompressionResistancePriority(wrapPriority, for: .horizontal)
        return label
    }
}

class SettingsFormTab: SettingsTab {
    /// 本分栏的存储状态（“正在存储…”、取值范围或存储失败的说明）。
    let status: FormStatus = {
        let status = FormStatus()
        status.label.setContentCompressionResistancePriority(SettingsLayout.wrapPriority, for: .horizontal)
        return status
    }()
    private var syncs: [() -> Void] = []
    /// 正在保存的设置项：结果回来之前不让别的保存把它的控件改回旧值。
    private var saving: [String: Int] = [:]

    // MARK: 读取设置（缺少的项目用默认值，与 macpulse.py 的 DEFAULT_CONFIG 一致）

    func flag(_ key: String, _ fallback: Bool) -> Bool { config[key] as? Bool ?? fallback }

    func number(_ key: String, _ fallback: Double) -> Double {
        guard let value = config[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else { return fallback }
        return value.doubleValue
    }

    // MARK: 保存

    /// 保存一项设置（后端入口排队逐个执行）。成功后内核重新读取设置并通知各分栏；无论成败，最后都把控件同步到已保存的值。
    func store(_ key: String, _ value: Any, regenerate: Bool = false, completion: ((_ ok: Bool) -> Void)? = nil) {
        saving[key, default: 0] += 1
        // 闭包持有本分栏：窗口在保存途中关闭时，排在后面的保存仍会执行并把结果同步回来
        save(key, value, status: status, regenerate: regenerate) { ok, _ in
            self.saving[key] = max(0, (self.saving[key] ?? 1) - 1)
            self.syncControls()
            completion?(ok)
        }
    }

    private func isSaving(_ key: String) -> Bool { (saving[key] ?? 0) > 0 }

    /// 把控件同步到当前设置。正在输入、内容不合法或正在保存的控件保持原样。
    func syncControls() { syncs.forEach { $0() } }

    override func configChanged() { syncControls() }

    // MARK: 行与分组

    /// 一行设置：说明文字在宽度不够时换行。`tip` 是名称右侧说明图标里的文字。
    func formRow(_ title: String, description: String? = nil, tip: String? = nil, controls: [NSView] = []) -> FormRow {
        let row = FormRow(title, description: description, tip: tip, controls: controls)
        row.descriptionLabel.setContentCompressionResistancePriority(SettingsLayout.wrapPriority, for: .horizontal)
        return row
    }

    /// 一个分组：脚注在宽度不够时换行。
    func formSection(_ title: String? = nil, tip: String? = nil, rows: [NSView] = [], footer: String? = nil) -> FormSection {
        let section = FormSection(title, tip: tip, rows: rows, footer: footer)
        section.footerLabel.setContentCompressionResistancePriority(SettingsLayout.wrapPriority, for: .horizontal)
        return section
    }

    // MARK: 控件

    func toggle(_ key: String, _ fallback: Bool, label: String) -> ToggleSwitch {
        let control = ToggleSwitch(flag(key, fallback), label: label) { [weak self] on in self?.store(key, on) }
        syncs.append { [weak self, weak control] in
            guard let self = self, let control = control, !self.isSaving(key) else { return }
            control.isOn = self.flag(key, fallback)
        }
        return control
    }

    /// 整数滑块：拖动结束时提交，外部设置变化时同步。
    func slider(_ key: String, _ fallback: Double, range: ClosedRange<Double>, label: String,
                format: @escaping (Double) -> String) -> FormSlider {
        func normalized(_ value: Double) -> Double { min(range.upperBound, max(range.lowerBound, value)).rounded() }
        let control = FormSlider(normalized(number(key, fallback)), range: range, label: label, format: format)
        control.onCommit = { [weak self] value in self?.store(key, value) }
        syncs.append { [weak self, weak control] in
            guard let self = self, let control = control, !self.isSaving(key), !control.isTracking else { return }
            control.value = normalized(self.number(key, fallback))
        }
        return control
    }

    /// 下拉选择；`normalize` 把设置里的取值换算成显示用的取值（例如限制在允许范围内）。
    func choice(_ key: String, _ fallback: Double, _ choices: SettingChoices, label: String,
                normalize: @escaping (Double) -> Double = { $0 }) -> PopupSelect {
        let initial = normalize(number(key, fallback))
        let control = PopupSelect(choices.items(current: initial), selected: formatSettingNumber(initial)) { [weak self] selected in
            guard let value = Double(selected) else { return }
            self?.store(key, value)
        }
        control.setAccessibilityLabel(label)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)
        syncs.append { [weak self, weak control] in
            guard let self = self, let control = control, !self.isSaving(key) else { return }
            let value = normalize(self.number(key, fallback))
            let items = choices.items(current: value), selected = formatSettingNumber(value)
            // 内容没变就不重建菜单（菜单可能正开着）
            if control.selectedValue != selected || control.numberOfItems != items.count { control.setItems(items, selected: selected) }
        }
        return control
    }

    /// 数字输入框：离开输入框或按回车时校验并立即保存。
    func numberField(_ key: String, _ fallback: Double, _ rule: SettingNumberRule, label: String, regenerate: Bool = false,
                     width: CGFloat = 76, saved: (() -> Void)? = nil) -> FormField {
        let field = FormField(formatSettingNumber(number(key, fallback)), width: width, alignment: .right)
        field.field.setAccessibilityLabel(label)
        field.setContentCompressionResistancePriority(.required, for: .horizontal)
        field.onCommit = { [weak self, weak field] text in
            guard let self = self, let field = field else { return }
            guard let value = rule.parse(text) else {
                field.invalid = true
                self.status.show(rule.message, error: true)
                return
            }
            field.invalid = false
            self.store(key, value, regenerate: regenerate) { [weak self, weak field] ok in
                guard let self = self else { return }
                if ok { saved?(); return }
                // 没存进去：输入框若还是刚才提交的内容，恢复成已保存的值
                if let field = field, field.text == text { field.text = formatSettingNumber(self.number(key, fallback)) }
            }
        }
        syncs.append { [weak self, weak field] in
            guard let self = self, let field = field, !self.isSaving(key), !field.invalid, field.field.currentEditor() == nil else { return }
            let text = formatSettingNumber(self.number(key, fallback))
            if field.text != text { field.text = text }
        }
        return field
    }

    /// 输入框后面的单位。`width` 是最小宽度：同一分栏里取相同的值，各行的输入框才能对齐。
    func unit(_ text: String, width: CGFloat? = nil) -> Label {
        let label = Label(text, size: 12.5, color: Theme.ink2)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        // 低于必需：有最小宽度时让位给它，其余情况仍贴紧文字
        label.setContentHuggingPriority(.init(900), for: .horizontal)
        if let width = width { label.widthAnchor.constraint(greaterThanOrEqualToConstant: width).isActive = true }
        return label
    }

    /// 把存储状态放在 `view` 下方（与分组的脚注同样缩进）。
    func addStatus(after view: NSView) {
        stack.setCustomSpacing(7, after: view)
        let row = HStack(insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4))
        row.add(status.label)
        stack.add(row)
    }
}
