// 面板按需读取的图表数据。历史只用于绘图，绝不回灌采样器或告警。
import Foundation

enum PanelHistory {
    static let seconds = 600.0

    static func samples(_ points: [PerfPoint], now: Double) -> [Sample] {
        var out: [Sample] = []
        for point in points where point.t >= now - seconds && point.firstT <= now {
            let t = min(now, point.t)
            if point.gap { out.append(Sample(t: t - 0.001)) }
            var sample = Sample(t: t)
            if let v = point.value(.cpuTotal) { sample.cpu = CPUSample(total: v) }
            sample.systemPower = point.value(.systemPower)
            if let v = point.value(.memUsed) { sample.memory = MemorySample(used: v, pressurePercent: point.value(.memPressurePercent)) }
            let rx = point.value(.netRx), tx = point.value(.netTx)
            if rx != nil || tx != nil { sample.network = NetworkSample(rx: rx ?? .nan, tx: tx ?? .nan) }
            sample.disk = DiskSample(read: point.value(.diskRead), write: point.value(.diskWrite))
            sample.gpu = GPUSample(utilization: point.value(.gpuUtil))
            sample.sensors = SensorSample(cpu: point.value(.tempCPU), gpu: point.value(.tempGPU),
                                          ssd: point.value(.tempSSD), battery: point.value(.tempBattery))
            sample.battery = BatterySample(present: true, percentage: point.value(.batteryPercent))
            sample.selfUsage = SelfUsage(cpu: point.value(.selfCPU), memory: point.value(.selfMemory) ?? .nan)
            out.append(sample)
        }
        return out
    }

    static func merge(history: [Sample], live: [Sample], now: Double) -> [Sample] {
        // 数据库时间桶覆盖到结束时间；与本进程的真实样本重叠时优先用真实样本。
        let cutoff = live.first?.t ?? now
        return history.filter { $0.t >= now - seconds && $0.t < cutoff } + live.filter { $0.t >= now - seconds && $0.t <= now }
    }
}
