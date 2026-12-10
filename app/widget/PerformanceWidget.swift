import SwiftUI
import WidgetKit

struct PerformanceEntry: TimelineEntry {
    var date: Date
    var snapshot: WidgetSnapshot?
}

struct PerformanceProvider: TimelineProvider {
    func placeholder(in context: Context) -> PerformanceEntry {
        PerformanceEntry(date: Date(), snapshot: WidgetSnapshot(sampledAt: Date(), cpu: 24, memoryPressure: 42,
            memoryTier: 2, memoryUsed: 12e9, memoryTotal: 24e9, diskRead: 2.4e6, diskWrite: 0.8e6,
            networkIn: 6.8e6, networkOut: 0.3e6))
    }

    func getSnapshot(in context: Context, completion: @escaping (PerformanceEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : current())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PerformanceEntry>) -> Void) {
        let entry = current()
        var entries = [entry]
        if let snapshot = entry.snapshot, !snapshot.isStale(at: entry.date) {
            // Expire the displayed readings even if the host has stopped producing samples.
            entries.append(PerformanceEntry(date: snapshot.sampledAt.addingTimeInterval(WidgetSnapshot.freshness + 1), snapshot: snapshot))
        }
        completion(Timeline(entries: entries, policy: .after(entry.date.addingTimeInterval(WidgetSnapshot.refreshInterval))))
    }

    private func current() -> PerformanceEntry {
        PerformanceEntry(date: Date(), snapshot: WidgetSnapshot.read(from: WidgetSnapshot.fileURL()))
    }
}

struct PerformanceWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: PerformanceEntry
    private var snapshot: WidgetSnapshot? { entry.snapshot }
    private var stale: Bool { snapshot?.isStale(at: entry.date) ?? true }
    private let accent = Color(red: 0.18, green: 0.68, blue: 0.68)

    var body: some View {
        if #available(macOS 14.0, *) {
            content.containerBackground(for: .widget) { background }
        } else {
            content.padding(14).background(background)
        }
    }

    private var background: some View {
        LinearGradient(colors: [Color(red: 0.06, green: 0.16, blue: 0.22), Color(red: 0.04, green: 0.09, blue: 0.15)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "waveform.path.ecg").foregroundStyle(accent)
                Text("MacPulse").fontWeight(.semibold)
                Spacer(minLength: 0)
                if family == .systemMedium { Text("性能监控").foregroundStyle(.secondary) }
            }
            .font(.caption)
            if let snapshot {
                HStack(alignment: .top, spacing: 16) {
                    gauge("CPU", value: snapshot.cpu, color: cpuColor(snapshot.cpu))
                    gauge("内存压力", value: snapshot.memoryPressure, color: memoryColor(snapshot.memoryTier))
                }
                .opacity(stale ? 0.45 : 1)
                if family == .systemMedium {
                    HStack(spacing: 18) {
                        rates("磁盘", first: "读", second: "写", values: (snapshot.diskRead, snapshot.diskWrite))
                        rates("网络", first: "↓", second: "↑", values: (snapshot.networkIn, snapshot.networkOut))
                    }
                    .opacity(stale ? 0.45 : 1)
                }
                Spacer(minLength: 0)
                HStack(spacing: 3) {
                    Text(stale ? "数据已过期" : "采样于")
                    Text(snapshot.sampledAt, style: .time)
                    if !snapshot.running && family == .systemMedium { Text("· 打开 MacPulse 更新") }
                }
                .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            } else {
                Spacer(minLength: 0)
                Text("打开 MacPulse\n开始性能监控").font(.subheadline).lineSpacing(4)
                Spacer(minLength: 0)
                Text("点击打开").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .foregroundStyle(.white)
        .widgetURL(WidgetSnapshot.performanceURL)
        .accessibilityElement(children: .combine)
    }

    private func gauge(_ title: String, value: Double?, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
            Text(value.map { String(format: "%.0f%%", $0) } ?? "—")
                .font(.system(size: family == .systemSmall ? 24 : 28, weight: .semibold, design: .rounded))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            GeometryReader { geometry in
                Capsule().fill(.white.opacity(0.12))
                    .overlay(alignment: .leading) {
                        Capsule().fill(color).frame(width: geometry.size.width * min(100, max(0, value ?? 0)) / 100)
                    }
            }
            .frame(height: 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rates(_ title: String, first: String, second: String, values: (Double?, Double?)) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).foregroundStyle(.secondary)
            Text("\(first) \(rate(values.0))  \(second) \(rate(values.1))").monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .font(.system(size: 10))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rate(_ value: Double?) -> String {
        guard let value = WidgetSnapshot.valid(value) else { return "—" }
        for (unit, scale) in [("GB/s", 1e9), ("MB/s", 1e6), ("KB/s", 1e3)] where value >= scale {
            return String(format: "%.1f %@", value / scale, unit)
        }
        return String(format: "%.0f B/s", value)
    }

    private func cpuColor(_ value: Double?) -> Color {
        guard let value else { return accent }
        if value >= 90 { return .red }
        if value >= 75 { return .orange }
        if value >= 50 { return .yellow }
        return accent
    }

    private func memoryColor(_ tier: Int?) -> Color {
        switch tier {
        case 5: return .red
        case 4: return .orange
        case 3: return .yellow
        default: return accent
        }
    }
}

@main
struct MacPulsePerformanceWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSnapshot.kind, provider: PerformanceProvider()) { entry in
            PerformanceWidgetView(entry: entry)
        }
        .configurationDisplayName("性能监控")
        .description("查看 CPU、内存压力、磁盘与网络的最近采样。保持 MacPulse 运行以更新数据。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
