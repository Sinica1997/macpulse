// 「存储与缓存」分栏用到的视图：占用分布条、图例项、可展开的行。

import AppKit

/// 占用分布条：各分组按占用比例分段，点按一段展开对应分组。
final class SettingsStorageBar: NSView, NSViewToolTipOwner {
    struct Segment {
        let key: String
        let bytes: Double
        let color: NSColor
        let tip: String
    }

    var segments: [Segment] = [] { didSet { needsDisplay = true; needsLayout = true } }
    var onSelect: ((String) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 20).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(StorageSettingsText.distribution)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func rects() -> [NSRect] {
        SettingsStorageInventory.barLayout(segments.map(\.bytes), width: Double(bounds.width)).map {
            NSRect(x: $0.x, y: 0, width: $0.width, height: Double(bounds.height))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let outline = NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5)
        Theme.track.setFill()
        outline.fill()
        outline.addClip()
        for (segment, rect) in zip(segments, rects()) {
            segment.color.setFill()
            rect.fill()
        }
    }

    override func layout() {
        super.layout()
        removeAllToolTips()
        for rect in rects() { addToolTip(rect, owner: self, userData: nil) }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        segment(at: point)?.tip ?? ""
    }

    private func segment(at point: NSPoint) -> Segment? {
        for (segment, rect) in zip(segments, rects()) where rect.insetBy(dx: -1, dy: 0).contains(point) { return segment }
        return nil
    }

    // 接住按下的事件，松开时才算点按
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if let segment = segment(at: convert(event.locationInWindow, from: nil)) { onSelect?(segment.key) }
    }
}

/// 可点按的一块区域；对辅助功能表现为按钮。
class SettingsStoragePressable: NSView {
    var onPress: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(pressed)))
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func pressed() { onPress?() }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }
}

/// 图例里的一项：色点、分组名称与占用；点按展开对应分组。
final class SettingsStorageLegendItem: SettingsStoragePressable {
    private let value = Label("", size: 13, weight: .medium, digits: true)

    init(label: String, color: NSColor) {
        super.init(frame: .zero)
        let name = HStack(spacing: 8)
        name.add(BoxView(fill: color, radius: 4).constrain(width: 8, height: 8)).add(Label(label, size: 12.5, color: Theme.ink2))
        // 数值与名称左对齐（让出色点的宽度）
        let amount = HStack(insets: NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 0))
        amount.add(value)
        let column = VStack(spacing: 3)
        column.add(name, fill: false).add(amount, fill: false)
        addSubview(column)
        column.pin(to: self)
        setAccessibilityLabel(StorageSettingsText.expand(label))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(_ text: String) { value.set(text) }
}

/// 可展开的一行：点按标题行展开或收起下面的内容。内容在第一次展开时才创建。
final class SettingsStorageDisclosure: NSView {
    private let header = SettingsStoragePressable()
    private let chevron = NSImageView()
    private let body = VStack(spacing: 0)
    private var makeBody: (() -> NSView)?
    private(set) var isOpen = false
    /// 用户展开或收起时调用（程序设置状态时不调用）。
    var onToggle: ((Bool) -> Void)?

    init(content: NSView, insets: NSEdgeInsets, minimumHeight: CGFloat = 0, label: String, open: Bool, body makeBody: @escaping () -> NSView) {
        self.makeBody = makeBody
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        chevron.contentTintColor = Theme.ink2
        chevron.constrain(width: 12)        // 两种箭头宽度不同：固定宽度，展开时左边的内容不跳动
        let row = HStack(spacing: 10)
        row.add(content).add(chevron)
        header.addSubview(row)
        row.pin(to: header, insets: insets)
        if minimumHeight > 0 { header.heightAnchor.constraint(greaterThanOrEqualToConstant: minimumHeight).isActive = true }
        header.setAccessibilityLabel(label)
        header.onPress = { [weak self] in
            guard let self = self else { return }
            self.setOpen(!self.isOpen)
            self.onToggle?(self.isOpen)
        }
        let column = VStack(spacing: 0)
        column.add(header).add(body)
        addSubview(column)
        column.pin(to: self)
        setOpen(open)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setOpen(_ open: Bool) {
        isOpen = open
        if open, let make = makeBody {
            makeBody = nil
            body.add(make())
        }
        body.isHidden = !open
        chevron.image = .symbol(open ? "chevron.down" : "chevron.right", size: 10, weight: .semibold)
        header.setAccessibilityValue(open ? StorageSettingsText.expanded : StorageSettingsText.collapsed)
    }
}
