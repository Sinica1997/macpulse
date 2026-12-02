// CPU 核心簇：能效核心 / 性能核心的使用率与当前频率（仅 Apple 芯片）。
//
// 参考 Stats（https://github.com/exelban/stats）的 Kit/plugins/SystemKit.swift 与 Modules/CPU/readers.swift。
// 上游源文件版权：Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
// Stats 的 MIT 许可与出处保留在仓库根目录 THIRD_PARTY_NOTICES.txt，并随应用分发。
// 原始参考版本未记录；本实现对采样过程作了调整。参考做法：
//   · 哪些逻辑 CPU 属于能效核心、哪些属于性能核心：设备树 /cpus 下每个 cpuN 的 cluster-type（E / P）；
//   · 每档频率：电源管理节点 pmgr 的 voltage-states1-sram（能效）与 voltage-states5-sram（性能），每档是（频率, 电压）两个 UInt32；
//   · 当前频率：系统私有的 IOReport “CPU Stats / CPU Complex Performance States” 记录每个核心簇在各频率档的停留时间，
//     两次采样之差按停留时间加权，即为这段时间的平均工作频率（不计空闲档）。
// 与 Stats 不同，这里不额外睡眠多次取样，而是直接用两次 CPU 采样之间的差值，几乎不增加开销。

import Darwin
import Foundation
import IOKit

struct CoreClusterReading: Equatable {
    var count = 0
    /// 该类核心的平均使用率（%）。
    var usage: Double?
    /// 两次采样之间的平均工作频率（MHz），不计空闲时间。
    var frequency: Double?
    var maxFrequency: Double?
}

enum CPUTopology {
    /// 每个逻辑 CPU 的类型："E" 能效、"P" 性能；读不到时为空。
    static let clusterTypes: [String] = readClusterTypes()

    static var efficiencyIndices: [Int] { clusterTypes.indices.filter { clusterTypes[$0] == "E" } }
    static var performanceIndices: [Int] { clusterTypes.indices.filter { clusterTypes[$0] != "E" } }

    private static func readClusterTypes() -> [String] {
        var types: [Int: String] = [:]
        let cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        if cpus != 0 {
            defer { IOObjectRelease(cpus) }
            var iterator: io_iterator_t = 0
            if IORegistryEntryGetChildIterator(cpus, kIODeviceTreePlane, &iterator) == KERN_SUCCESS {
                defer { IOObjectRelease(iterator) }
                while case let child = IOIteratorNext(iterator), child != 0 {
                    defer { IOObjectRelease(child) }
                    func data(_ key: String) -> Data? {
                        IORegistryEntryCreateCFProperty(child, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Data
                    }
                    guard let raw = data("cluster-type"),
                          let type = String(data: raw, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\0 ")),
                          !type.isEmpty else { continue }
                    var index: Int?
                    if let id = data("logical-cpu-id") ?? data("cpu-id"), id.count >= 4 {
                        index = Int(id.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
                    } else {
                        var name = [CChar](repeating: 0, count: 128)
                        if IORegistryEntryGetName(child, &name) == KERN_SUCCESS {
                            index = Int(String(cString: name).dropFirst(3))
                        }
                    }
                    if let index = index { types[index] = type }
                }
            }
        }
        if !types.isEmpty, let last = types.keys.max(), types.count == last + 1 {
            return (0...last).map { types[$0] ?? "P" }
        }
        // 设备树读不到时：perflevel1 为能效核心，按惯例排在前面
        guard let efficiency = sysctlInt("hw.perflevel1.logicalcpu"), let performance = sysctlInt("hw.perflevel0.logicalcpu"),
              sysctlString("hw.perflevel1.name") == "Efficiency" else { return [] }
        return Array(repeating: "E", count: Int(efficiency)) + Array(repeating: "P", count: Int(performance))
    }

    /// (能效频率表, 性能频率表)，单位 MHz，从低到高。
    static let frequencyTables: (efficiency: [Double], performance: [Double]) = readFrequencyTables()

    /// voltage-states 数据：每档（频率, 电压）两个小端 UInt32。M1–M3 的频率单位为 Hz，较新的芯片为 kHz。
    static func decodeFrequencies(_ data: Data) -> [Double] {
        var out: [Double] = []
        let count = data.count / 8
        data.withUnsafeBytes { buffer in
            for index in 0..<count {
                let raw = Double(buffer.loadUnaligned(fromByteOffset: index * 8, as: UInt32.self))
                guard raw > 0 else { continue }
                out.append(raw > 1e8 ? raw / 1e6 : raw / 1e3)
            }
        }
        return out
    }

    private static func readFrequencyTables() -> ([Double], [Double]) {
        var efficiency: [Double] = [], performance: [Double] = []
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceNameMatching("pmgr"), &iterator) == KERN_SUCCESS else { return ([], []) }
        defer { IOObjectRelease(iterator) }
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            func data(_ key: String) -> Data? {
                IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Data
            }
            if efficiency.isEmpty, let raw = data("voltage-states1-sram") { efficiency = decodeFrequencies(raw) }
            if performance.isEmpty, let raw = data("voltage-states5-sram") { performance = decodeFrequencies(raw) }
        }
        return (efficiency, performance)
    }
}

/// IOReport（系统私有库）的最小封装：订阅 CPU 频率档的停留时间。所有函数都按名字动态查找，找不到时整体停用。
final class CPUFrequencyProbe {
    private typealias CopyChannels = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
    private typealias CreateSubscription = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> OpaquePointer?
    private typealias CreateSamples = @convention(c) (OpaquePointer, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias CreateDelta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias ChannelString = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias StateCount = @convention(c) (CFDictionary) -> Int32
    private typealias StateName = @convention(c) (CFDictionary, Int32) -> Unmanaged<CFString>?
    private typealias StateResidency = @convention(c) (CFDictionary, Int32) -> Int64

    private var createSamples: CreateSamples?
    private var createDelta: CreateDelta?
    private var channelGroup: ChannelString?
    private var channelName: ChannelString?
    private var stateCount: StateCount?
    private var stateName: StateName?
    private var stateResidency: StateResidency?
    private var subscription: OpaquePointer?
    private var subscribed: CFMutableDictionary?
    private var previous: CFDictionary?
    private let tables = CPUTopology.frequencyTables

    init() {
        guard !tables.efficiency.isEmpty || !tables.performance.isEmpty,
              let library = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return }
        func load<T>(_ name: String, _ type: T.Type) -> T? {
            dlsym(library, name).map { unsafeBitCast($0, to: type) }
        }
        guard let copyChannels = load("IOReportCopyChannelsInGroup", CopyChannels.self),
              let createSubscription = load("IOReportCreateSubscription", CreateSubscription.self) else { return }
        createSamples = load("IOReportCreateSamples", CreateSamples.self)
        createDelta = load("IOReportCreateSamplesDelta", CreateDelta.self)
        channelGroup = load("IOReportChannelGetSubGroup", ChannelString.self)
        channelName = load("IOReportChannelGetChannelName", ChannelString.self)
        stateCount = load("IOReportStateGetCount", StateCount.self)
        stateName = load("IOReportStateGetNameForIndex", StateName.self)
        stateResidency = load("IOReportStateGetResidency", StateResidency.self)
        guard createSamples != nil, createDelta != nil, channelName != nil, stateCount != nil, stateName != nil, stateResidency != nil,
              let channels = copyChannels("CPU Stats" as CFString, "CPU Complex Performance States" as CFString, 0, 0, 0)?.takeRetainedValue()
        else { return }
        var subscribedChannels: Unmanaged<CFMutableDictionary>?
        guard let sub = createSubscription(nil, channels, &subscribedChannels, 0, nil), let chosen = subscribedChannels?.takeRetainedValue() else { return }
        subscription = sub
        subscribed = chosen
    }

    var available: Bool { subscription != nil }

    /// 自上次调用以来能效 / 性能核心簇的平均工作频率（MHz）。首次调用只建立基准，返回 nil。
    func sample() -> (efficiency: Double?, performance: Double?)? {
        guard let subscription = subscription, let subscribed = subscribed, let createSamples = createSamples, let createDelta = createDelta,
              let current = createSamples(subscription, subscribed, nil)?.takeRetainedValue() else { return nil }
        defer { previous = current }
        guard let previous = previous, let delta = createDelta(previous, current, nil)?.takeRetainedValue(),
              let channels = (delta as NSDictionary)["IOReportChannels"] as? [CFDictionary] else { return nil }
        var efficiency: [Double] = [], performance: [Double] = []
        for channel in channels {
            guard let name = channelName?(channel)?.takeUnretainedValue() as String? else { continue }
            if name.hasPrefix("ECPU"), let value = frequency(channel, tables.efficiency) { efficiency.append(value) }
            else if name.hasPrefix("PCPU"), let value = frequency(channel, tables.performance) { performance.append(value) }
        }
        func average(_ values: [Double]) -> Double? { values.isEmpty ? nil : values.reduce(0, +) / Double(values.count) }
        return (average(efficiency), average(performance))
    }

    /// 按停留时间加权的平均频率；空闲档（IDLE / DOWN / OFF）不计。档位数与频率表对不上时不猜。
    private func frequency(_ channel: CFDictionary, _ table: [Double]) -> Double? {
        guard !table.isEmpty, let stateCount = stateCount, let stateName = stateName, let stateResidency = stateResidency else { return nil }
        let count = Int(stateCount(channel))
        var states: [(name: String, residency: Double)] = []
        for index in 0..<count {
            let name = stateName(channel, Int32(index))?.takeUnretainedValue() as String? ?? ""
            states.append((name, Double(stateResidency(channel, Int32(index)))))
        }
        guard let offset = states.firstIndex(where: { !["IDLE", "DOWN", "OFF"].contains($0.name) }), states.count - offset == table.count else { return nil }
        let active = states[offset...].reduce(0) { $0 + $1.residency }
        guard active > 0 else { return table.first }
        var weighted = 0.0
        for (index, state) in states[offset...].enumerated() { weighted += state.residency / active * table[index] }
        return weighted
    }
}
