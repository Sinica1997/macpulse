// 菜单栏弹窗的模块顺序与宽度，独立于监控开关和菜单栏指标顺序。

import Foundation

struct PanelLayout {
    static let defaultsKey = "mp-panel-layout"
    static let defaultOrder = ["cpu", "mem", "swap", "gpu", "sensors", "battery", "power", "disk", "net", "self", "trash"]
    static let defaultHalfWidth: Set<String> = ["mem", "swap", "gpu", "sensors", "battery", "power"]

    enum Direction: String, CaseIterable { case up, down, left, right }

    private(set) var order: [String]
    var halfWidth: Set<String>

    init(saved: [String: Any]? = nil) {
        let storedOrder = saved?["order"] as? [String] ?? []
        order = []
        for id in storedOrder + Self.defaultOrder where Self.defaultOrder.contains(id) && !order.contains(id) {
            order.append(id)
        }
        halfWidth = Set(saved?["halfWidth"] as? [String] ?? Array(Self.defaultHalfWidth)).intersection(Self.defaultOrder)
    }

    var saved: [String: Any] { ["order": order, "halfWidth": order.filter(halfWidth.contains)] }

    func rows(visible: Set<String>, expanded: Set<String>) -> [[String]] {
        var rows: [[String]] = []
        var pending: [String] = []
        for id in order where visible.contains(id) {
            if halfWidth.contains(id) && !expanded.contains(id) {
                pending.append(id)
                if pending.count == 2 { rows.append(pending); pending = [] }
            } else {
                if !pending.isEmpty { rows.append(pending); pending = [] }
                rows.append([id])
            }
        }
        if !pending.isEmpty { rows.append(pending) }
        return rows
    }

    func neighbor(of id: String, direction: Direction, visible: Set<String>, expanded: Set<String>) -> String? {
        let rows = rows(visible: visible, expanded: expanded)
        guard let row = rows.firstIndex(where: { $0.contains(id) }), let column = rows[row].firstIndex(of: id) else { return nil }
        switch direction {
        case .left: return column > 0 ? rows[row][column - 1] : nil
        case .right: return column + 1 < rows[row].count ? rows[row][column + 1] : nil
        case .up: return row > 0 ? rows[row - 1][min(column, rows[row - 1].count - 1)] : nil
        case .down: return row + 1 < rows.count ? rows[row + 1][min(column, rows[row + 1].count - 1)] : nil
        }
    }

    mutating func swap(_ first: String, _ second: String) {
        guard let a = order.firstIndex(of: first), let b = order.firstIndex(of: second) else { return }
        order.swapAt(a, b)
    }
}
