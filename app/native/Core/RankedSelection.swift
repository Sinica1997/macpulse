// 有界稳定排行：只保留前 K 项，避免为小榜单排序和保存全部候选。

struct RankedSelection<Element> {
    private struct Entry {
        let order: Int
        let value: Element
    }
    private let limit: Int
    private let precedes: (Element, Element) -> Bool
    private var heap: [Entry] = []
    private(set) var totalCount = 0

    /// limit 为 0 时保留全部；同值按输入次序排列。
    init(limit: Int, by precedes: @escaping (Element, Element) -> Bool) {
        self.limit = max(0, limit)
        self.precedes = precedes
    }

    private func ahead(_ a: Entry, _ b: Entry) -> Bool {
        if precedes(a.value, b.value) { return true }
        if precedes(b.value, a.value) { return false }
        return a.order < b.order
    }

    mutating func include(_ value: Element) {
        let entry = Entry(order: totalCount, value: value)
        totalCount += 1
        guard limit > 0 else { heap.append(entry); return }
        if heap.count < limit {
            heap.append(entry)
            var child = heap.count - 1
            while child > 0 {
                let parent = (child - 1) / 2
                guard ahead(heap[parent], heap[child]) else { break }
                heap.swapAt(parent, child)
                child = parent
            }
        } else if ahead(entry, heap[0]) {
            heap[0] = entry
            var parent = 0
            while parent * 2 + 1 < heap.count {
                var child = parent * 2 + 1
                if child + 1 < heap.count, ahead(heap[child], heap[child + 1]) { child += 1 }
                guard ahead(heap[parent], heap[child]) else { break }
                heap.swapAt(parent, child)
                parent = child
            }
        }
    }

    var items: [Element] { heap.sorted(by: ahead).map(\.value) }
}
