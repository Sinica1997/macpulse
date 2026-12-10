// 编辑时接收模块选择、方向键和本弹窗内的拖放。

import AppKit

final class PanelItemView: BoxView, NSDraggingSource {
    private static let pasteboardType = NSPasteboard.PasteboardType("com.macpulse.panel.module")
    let id: String
    let module: PanelModule
    private let owner: UUID
    var editing = false { didSet { updateSelection() } }
    var selected = false { didSet { updateSelection() } }
    var onSelect: (() -> Void)?
    var onMove: ((PanelLayout.Direction) -> Void)?
    var onDrop: ((String) -> Void)?

    init(id: String, module: PanelModule, owner: UUID) {
        self.id = id
        self.module = module
        self.owner = owner
        super.init(frame: .zero)
        radius = 10
        addSubview(module)
        module.pin(to: self, insets: NSEdgeInsets(top: 1, left: 1, bottom: 1, right: 1))
        registerForDraggedTypes([Self.pasteboardType])
        setAccessibilityLabel(module.accessibilityLabel())
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var acceptsFirstResponder: Bool { editing }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return editing && hit != nil ? self : hit
    }

    override func mouseDown(with event: NSEvent) {
        guard editing else { super.mouseDown(with: event); return }
        window?.makeFirstResponder(self)
        onSelect?()
    }

    override func keyDown(with event: NSEvent) {
        let directions: [UInt16: PanelLayout.Direction] = [123: .left, 124: .right, 125: .down, 126: .up]
        guard editing, let direction = directions[event.keyCode] else { super.keyDown(with: event); return }
        onSelect?()
        onMove?(direction)
    }

    override func mouseDragged(with event: NSEvent) {
        guard editing, let bitmap = bitmapImageRepForCachingDisplay(in: bounds) else { return }
        cacheDisplay(in: bounds, to: bitmap)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(bitmap)
        let pasteboard = NSPasteboardItem()
        pasteboard.setString(id, forType: Self.pasteboardType)
        let item = NSDraggingItem(pasteboardWriter: pasteboard)
        item.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        editing && context == .withinApplication ? .move : []
    }

    private func accepts(_ sender: NSDraggingInfo) -> Bool {
        guard editing, let source = sender.draggingSource as? PanelItemView else { return false }
        return source.owner == owner && source.id != id
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard accepts(sender) else { return [] }
        stroke = Theme.accent
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { updateSelection() }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard accepts(sender), let source = sender.draggingSource as? PanelItemView else { return false }
        onDrop?(source.id)
        updateSelection()
        return true
    }

    private func updateSelection() {
        stroke = editing && selected ? Theme.accent : nil
        module.fill = editing && selected ? Theme.alpha(Theme.accent, 0.08) : nil
        module.setEditing(editing)
    }
}
