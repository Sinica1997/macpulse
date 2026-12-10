// 整机指标读取：CPU、内存、网络、磁盘读写、GPU、传感器与电池。
// 只读取系统统计信息，不需要额外权限；全部在采样队列上串行调用。

import Darwin
import DiskArbitration
import Foundation
import IOKit
import SystemConfiguration

func sysctlInt(_ name: String) -> Int64? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0 else { return nil }
    if size == 4 {
        var v: Int32 = 0
        return sysctlbyname(name, &v, &size, nil, 0) == 0 ? Int64(v) : nil
    }
    var v: Int64 = 0
    size = 8
    return sysctlbyname(name, &v, &size, nil, 0) == 0 ? v : nil
}

func sysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
    return String(cString: buf)
}

private func ioProperty(_ entry: io_registry_entry_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

private func forEachService(_ cls: String, _ body: (io_object_t) -> Void) {
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &iter) == KERN_SUCCESS else { return }
    defer { IOObjectRelease(iter) }
    while true {
        let s = IOIteratorNext(iter)
        if s == 0 { break }
        body(s)
        IOObjectRelease(s)
    }
}

private func cString<T>(_ tuple: T) -> String {
    withUnsafePointer(to: tuple) { $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) } }
}

/// 容量属于卷；IOKit 的读写计数属于承载卷的物理磁盘，不是卷本身。
struct DiskBacking {
    let stores: [String]
    let drivers: Set<UInt64>
}

/// 独立于 IOKit 的映射解析，便于用多物理存储和缺失字段的样例验证。
func physicalStores(_ info: [String: Any]) -> [String]? {
    if let stores = info["APFSPhysicalStores"] as? [[String: Any]] {
        let names = stores.compactMap { $0["APFSPhysicalStore"] as? String }
        guard names.count == stores.count, !names.isEmpty else { return nil }
        return Array(Set(names)).sorted()
    }
    if info["FilesystemType"] as? String == "apfs" || info["APFSContainerReference"] != nil { return nil }
    guard let device = info["DeviceIdentifier"] as? String, !device.isEmpty else { return nil }
    return [device]
}

/// APFS 卷所在容器的物理存储（与 diskutil info 的 APFSPhysicalStores 相同）：IORegistry 里从卷向上，
/// AppleAPFSContainerScheme 挂在哪个 IOMedia 分区上，那个分区就是物理存储。直接读注册表，不必为此启动 diskutil
/// （每次约 0.2 秒，轻量模式每次交接都要重新解析）；结构不符时返回 nil，由调用方回退到 diskutil。
func registryPhysicalStores(bsd: String) -> [String]? {
    let start = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsd))
    guard start != 0 else { return nil }
    var pending: [io_registry_entry_t] = [start], stores = Set<String>(), visited = 0
    defer { pending.forEach { IOObjectRelease($0) } }
    while !pending.isEmpty, visited < 32 {
        let entry = pending.removeFirst()
        visited += 1
        defer { IOObjectRelease(entry) }
        let scheme = IOObjectConformsTo(entry, "AppleAPFSContainerScheme") != 0
        var parents: io_iterator_t = 0
        guard IORegistryEntryGetParentIterator(entry, kIOServicePlane, &parents) == KERN_SUCCESS else { continue }
        defer { IOObjectRelease(parents) }
        while true {
            let parent = IOIteratorNext(parents)
            if parent == 0 { break }
            if scheme {
                if let name = IORegistryEntryCreateCFProperty(parent, "BSD Name" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String, !name.isEmpty { stores.insert(name) }
                IOObjectRelease(parent)
            } else if IOObjectConformsTo(parent, "IOBlockStorageDriver") != 0 {
                IOObjectRelease(parent)         // 已到物理磁盘却没经过 APFS 容器：这条路径不是 APFS
            } else {
                pending.append(parent)
            }
        }
    }
    return stores.isEmpty ? nil : stores.sorted()
}

/// 逐驱动做差，再相加：驱动消失、热插拔或计数器重置时不生成伪速率。
func diskIORates(_ backing: DiskBacking?, current: [UInt64: (UInt64, UInt64)],
                 previous: [UInt64: (UInt64, UInt64)], dt: Double)
    -> (read: Double?, write: Double?, readTotal: Double?, writeTotal: Double?, available: Bool) {
    guard let backing = backing else { return (nil, nil, nil, nil, false) }
    var read = 0.0, write = 0.0, totalRead = 0.0, totalWrite = 0.0
    var baseline = true
    for id in backing.drivers {
        guard let cur = current[id] else { return (nil, nil, nil, nil, false) }
        totalRead += Double(cur.0); totalWrite += Double(cur.1)
        if let old = previous[id], cur.0 >= old.0, cur.1 >= old.1 {
            read += Double(cur.0 - old.0); write += Double(cur.1 - old.1)
        } else { baseline = false }
    }
    guard baseline, dt > 0 else { return (nil, nil, totalRead, totalWrite, false) }
    return (read / dt, write / dt, totalRead, totalWrite, true)
}

final class SystemProbe {
    let machine: MachineInfo
    let volumeName: String

    private var previousTicks: [[Double]] = []
    private var previousNet: [String: (UInt64, UInt64)] = [:]
    private var previousNetTime = 0.0
    private var previousDrivers: [UInt64: (UInt64, UInt64)] = [:]
    private var previousDiskTime = 0.0
    private var primaryInterfaceName: String?
    private var primaryAddress = ""
    private var primaryCheckedAt = 0.0
    private let dynamicStore = SCDynamicStoreCreate(nil, "MacPulse" as CFString, nil, nil)
    private let totalMemory = Double(sysctlInt("hw.memsize") ?? 0)

    private struct ExtraVolume { let mount: String; let name: String; let isInternal: Bool; let backing: DiskBacking? }
    private var volumeCache: [ExtraVolume] = []
    private var volumeCacheTime = 0.0
    private var mainBacking: DiskBacking?
    private var backingCache: [String: DiskBacking] = [:]
    private let daSession = DASessionCreate(kCFAllocatorDefault)

    init() {
        machine = MachineInfo(cpuName: sysctlString("machdep.cpu.brand_string") ?? "",
                              performanceCores: Int(sysctlInt("hw.perflevel0.logicalcpu") ?? 0),
                              efficiencyCores: Int(sysctlInt("hw.perflevel1.logicalcpu") ?? 0))
        volumeName = (try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey]).volumeName ?? "") ?? ""
    }

    // MARK: CPU

    /// 每个核心的累计时钟计数：[user, system, idle, nice]
    private func cpuTicks() -> [[Double]] {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &cpuCount, &info, &infoCount) == KERN_SUCCESS,
              let info = info else { return [] }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)),
                          vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }
        var out: [[Double]] = []
        out.reserveCapacity(Int(cpuCount))
        for i in 0..<Int(cpuCount) {
            let b = Int(CPU_STATE_MAX) * i
            func tick(_ s: Int32) -> Double { Double(UInt32(bitPattern: info[b + Int(s)])) }
            out.append([tick(CPU_STATE_USER), tick(CPU_STATE_SYSTEM), tick(CPU_STATE_IDLE), tick(CPU_STATE_NICE)])
        }
        return out
    }

    /// 两次调用之间各状态计数的增量；首次调用只建立基线。
    /// IOReport 频率读数：首次需要时才建立订阅。
    private lazy var frequencyProbe = CPUFrequencyProbe()
    static let frequencyInterval = 10.0
    private var frequencyReading: (at: Double, efficiency: Double?, performance: Double?)?

    /// `frequency` 为 true 时同时读取能效 / 性能核心的工作频率（约 3 毫秒，只在界面可见时需要）。
    func cpu(frequency: Bool = false) -> CPUSample? {
        let ticks = cpuTicks()
        defer { previousTicks = ticks }
        guard !previousTicks.isEmpty, previousTicks.count == ticks.count else { return nil }
        var sample = CPUSample()
        var tu = 0.0, ts = 0.0, ti = 0.0, tn = 0.0
        sample.cores.reserveCapacity(ticks.count)
        for (i, c) in ticks.enumerated() {
            let p = previousTicks[i]
            let du = max(0, c[0] - p[0]), ds = max(0, c[1] - p[1]), di = max(0, c[2] - p[2]), dn = max(0, c[3] - p[3])
            let busy = du + ds + dn, all = busy + di
            sample.cores.append(all > 0 ? Float(busy / all * 100) : 0)
            tu += du; ts += ds; ti += di; tn += dn
        }
        let all = tu + ts + ti + tn
        if all > 0 {
            sample.total = (tu + ts + tn) / all * 100
            sample.user = (tu + tn) / all * 100
            sample.system = ts / all * 100
        }
        var load = [Double](repeating: 0, count: 3)
        getloadavg(&load, 3)
        sample.load = load
        let types = CPUTopology.clusterTypes
        if types.count == sample.cores.count {
            for (kind, indices) in [("E", CPUTopology.efficiencyIndices), ("P", CPUTopology.performanceIndices)] where !indices.isEmpty {
                var cluster = CoreClusterReading()
                cluster.count = indices.count
                cluster.usage = indices.map { Double(sample.cores[$0]) }.reduce(0, +) / Double(indices.count)
                cluster.maxFrequency = (kind == "E" ? CPUTopology.frequencyTables.efficiency : CPUTopology.frequencyTables.performance).last
                if kind == "E" { sample.efficiency = cluster } else { sample.performance = cluster }
            }
            if frequency {
                // IOReport 每次读取约 3–4 毫秒（是普通 CPU 读数的几十倍），返回的是两次读取之间的平均频率：
                // 至少隔 10 秒读一次，期间沿用上一次的平均值。
                let now = ProcessInfo.processInfo.systemUptime
                if frequencyReading.map({ now - $0.at >= SystemProbe.frequencyInterval }) ?? true, let reading = frequencyProbe.sample() {
                    frequencyReading = (now, reading.efficiency, reading.performance)
                }
                if let reading = frequencyReading {
                    sample.efficiency.frequency = reading.efficiency
                    sample.performance.frequency = reading.performance
                }
            }
        }
        return sample
    }

    // MARK: 内存

    private var previousSwap: (t: Double, ins: UInt64, outs: UInt64)?

    /// `now` 为单调时钟（秒），用于换算换入/换出速率。
    func memory(at now: Double = ProcessInfo.processInfo.systemUptime) -> MemorySample? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let page = Double(vm_kernel_page_size)
        var m = MemorySample()
        m.total = totalMemory
        // 与“活动监视器”的口径一致：已用 = App 内存 + 联动内存 + 被压缩
        m.app = max(0, Double(stats.internal_page_count) - Double(stats.purgeable_count)) * page
        m.wired = Double(stats.wire_count) * page
        m.compressed = Double(stats.compressor_page_count) * page
        m.cached = (Double(stats.external_page_count) + Double(stats.purgeable_count)) * page
        m.used = m.app + m.wired + m.compressed
        m.free = max(0, m.total - m.used - m.cached)
        m.pressure = Int(sysctlInt("kern.memorystatus_vm_pressure_level") ?? 0)
        if let level = sysctlInt("kern.memorystatus_level"), (0...100).contains(level) { m.pressurePercent = Double(100 - level) }
        let ins = stats.swapins, outs = stats.swapouts
        if let last = previousSwap, now > last.t, ins >= last.ins, outs >= last.outs {
            m.swapInRate = Double(ins - last.ins) * page / (now - last.t)
            m.swapOutRate = Double(outs - last.outs) * page / (now - last.t)
        }
        previousSwap = (now, ins, outs)
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 {
            m.swapUsed = Double(swap.xsu_used); m.swapTotal = Double(swap.xsu_total)
        }
        return m
    }

    // MARK: 网络

    /// 通过接口 MIB（与 netstat 相同）读取 64 位计数器；NET_RT_IFLIST2 返回的计数器会在 4 GB 处回绕。
    private func interfaceBytes(_ name: String) -> (UInt64, UInt64)? {
        let index = if_nametoindex(name)
        guard index != 0 else { return nil }
        var mib: [Int32] = [CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, Int32(index), IFDATA_GENERAL]
        var d = ifmibdata()
        var len = MemoryLayout<ifmibdata>.size
        guard sysctl(&mib, 6, &d, &len, nil, 0) == 0 else { return nil }
        return (d.ifmd_data.ifi_ibytes, d.ifmd_data.ifi_obytes)
    }

    private func ipv4Address(of iface: String) -> String {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return "" }
        defer { freeifaddrs(ifap) }
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cur {
            let ifa = p.pointee
            if let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET), String(cString: ifa.ifa_name) == iface {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    return String(cString: host)
                }
            }
            cur = ifa.ifa_next
        }
        return ""
    }

    /// 只统计默认路由所在的接口，避免 VPN 等虚拟接口重复计算。默认路由每 10 秒重查一次。
    func network(at now: Double) -> NetworkSample {
        if now - primaryCheckedAt >= 10 || primaryInterfaceName == nil {
            primaryCheckedAt = now
            var name: String?
            if let store = dynamicStore,
               let dict = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any] {
                name = dict["PrimaryInterface"] as? String
            }
            if name != primaryInterfaceName {
                primaryInterfaceName = name
                previousNet = [:]
            }
            primaryAddress = name.map(ipv4Address) ?? ""
        }
        var sample = NetworkSample()
        guard let iface = primaryInterfaceName, let bytes = interfaceBytes(iface) else {
            previousNet = [:]
            return sample
        }
        sample.interface = iface
        sample.ip = primaryAddress
        sample.rxTotal = Double(bytes.0); sample.txTotal = Double(bytes.1)   // 该接口开机以来的总量
        let dt = now - previousNetTime
        if let p = previousNet[iface], dt > 0 {
            sample.rx = Double(bytes.0 >= p.0 ? bytes.0 - p.0 : 0) / dt
            sample.tx = Double(bytes.1 >= p.1 ? bytes.1 - p.1 : 0) / dt
        }
        previousNet = [iface: bytes]
        previousNetTime = now
        return sample
    }

    // MARK: 磁盘

    /// 卷所在的物理磁盘（IOBlockStorageDriver）的注册表 ID，用于取这块磁盘的读写统计
    private func blockDriverID(bsd: String) -> UInt64 {
        var entry = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsd))
        while entry != 0 {
            if IOObjectConformsTo(entry, "IOBlockStorageDriver") != 0 {
                var id: UInt64 = 0
                IORegistryEntryGetRegistryEntryID(entry, &id)
                IOObjectRelease(entry)
                return id
            }
            var parent: io_registry_entry_t = 0
            let kr = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
            IOObjectRelease(entry)
            entry = kr == KERN_SUCCESS ? parent : 0
        }
        return 0
    }

    /// APFS 的 diskNsM 是合成卷；必须先找到 Physical Stores，不能把其他磁盘的计数作为回退。
    /// 物理存储先从 IORegistry 直接读取（registryPhysicalStores）；读不出来时才调用 diskutil，正常采样完全通过 IOKit 读取。
    private func diskInfo(_ device: String) -> [String: Any]? {
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        task.arguments = ["info", "-plist", device]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3, execute: timeout)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        timeout.cancel()
        guard task.terminationStatus == 0 else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
    }

    private func diskBacking(bsd: String, isAPFS: Bool) -> DiskBacking? {
        if let cached = backingCache[bsd] { return cached }
        let stores: [String]
        if isAPFS {
            guard let resolved = registryPhysicalStores(bsd: bsd) ?? diskInfo(bsd).flatMap(physicalStores) else { return nil }
            stores = resolved
        } else {
            stores = [bsd]
        }
        let ids = stores.map { blockDriverID(bsd: $0) }
        guard !ids.isEmpty, !ids.contains(0) else { return nil } // 部分映射失败时也不能冒充完整统计
        let backing = DiskBacking(stores: stores, drivers: Set(ids))
        backingCache[bsd] = backing
        return backing
    }

    /// 每 30 秒重查挂载表；MNT_NOWAIT 不要求读取所有卷的最新容量。
    private func extraVolumes(at now: Double) -> [ExtraVolume] {
        if now - volumeCacheTime < 30 { return volumeCache }
        volumeCacheTime = now
        let n = getfsstat(nil, 0, MNT_NOWAIT)
        guard n > 0 else { volumeCache = []; mainBacking = nil; return [] }
        let buf = UnsafeMutablePointer<statfs>.allocate(capacity: Int(n))
        defer { buf.deallocate() }
        let got = Int(getfsstat(buf, Int32(MemoryLayout<statfs>.stride * Int(n)), MNT_NOWAIT))
        var out: [ExtraVolume] = [], liveBSD = Set<String>()
        mainBacking = nil
        for fs in UnsafeBufferPointer(start: buf, count: max(0, min(got, Int(n)))) {
            let mount = cString(fs.f_mntonname), from = cString(fs.f_mntfromname), type = cString(fs.f_fstypename)
            guard from.hasPrefix("/dev/") else { continue }
            let bsd = String(from.dropFirst(5))
            if mount == dataVolumePath {
                liveBSD.insert(bsd)
                mainBacking = diskBacking(bsd: bsd, isAPFS: type == "apfs")
                continue
            }
            guard mount.hasPrefix("/Volumes/"),
                  fs.f_flags & UInt32(MNT_LOCAL) != 0, fs.f_flags & UInt32(MNT_DONTBROWSE) == 0,
                  ["apfs", "hfs", "exfat", "msdos", "ntfs", "ufs"].contains(type) else { continue }
            var name = (mount as NSString).lastPathComponent, isInternal = false
            if let session = daSession, let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd),
               let desc = DADiskCopyDescription(disk) as? [String: Any] {
                if ((desc[kDADiskDescriptionDeviceModelKey as String] as? String) ?? "").contains("Disk Image") { continue }
                isInternal = (desc[kDADiskDescriptionDeviceInternalKey as String] as? Bool) ?? false
                name = (desc[kDADiskDescriptionVolumeNameKey as String] as? String) ?? name
            }
            liveBSD.insert(bsd)
            out.append(ExtraVolume(mount: mount, name: name, isInternal: isInternal,
                                   backing: diskBacking(bsd: bsd, isAPFS: type == "apfs")))
        }
        backingCache = backingCache.filter { liveBSD.contains($0.key) }
        volumeCache = out
        return out
    }

    /// 各物理磁盘开机以来的读写字节数：[注册表 ID: (读, 写)]
    private func driverBytes() -> [UInt64: (UInt64, UInt64)] {
        var out: [UInt64: (UInt64, UInt64)] = [:]
        forEachService("IOBlockStorageDriver") { s in
            var id: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(s, &id)
            if let st = ioProperty(s, "Statistics") as? [String: Any],
               let read = st["Bytes (Read)"] as? NSNumber, let write = st["Bytes (Write)"] as? NSNumber {
                out[id] = (read.uint64Value, write.uint64Value)
            }
        }
        return out
    }

    /// `withIO` 为 false 时只读容量（一次 statvfs），不查询 IOKit。
    func disk(at now: Double, withIO: Bool) -> (DiskSample, [VolumeSample]) {
        var sample = DiskSample()
        sample.volume = volumeName
        if let space = diskSpace() { sample.total = space.total; sample.free = space.free }
        guard withIO else { return (sample, []) }
        let volumes = extraVolumes(at: now), drivers = driverBytes()
        let dt = now - previousDiskTime
        let io = diskIORates(mainBacking, current: drivers, previous: previousDrivers, dt: previousDiskTime > 0 ? dt : 0)
        sample.read = io.read; sample.write = io.write
        sample.readTotal = io.readTotal; sample.writeTotal = io.writeTotal
        sample.ioAvailable = io.available
        sample.physicalStores = mainBacking?.stores ?? []
        sample.sharedWith = volumes.filter { v in
            guard let a = mainBacking, let b = v.backing else { return false }
            return !a.drivers.isDisjoint(with: b.drivers)
        }.map(\.name)
        // 其他磁盘：只有接入时才输出
        let extra: [VolumeSample] = volumes.map { v in
            var e = VolumeSample()
            e.name = v.name; e.mount = v.mount; e.isInternal = v.isInternal
            let rates = diskIORates(v.backing, current: drivers, previous: previousDrivers, dt: previousDiskTime > 0 ? dt : 0)
            e.read = rates.read; e.write = rates.write
            var st = statfs()
            if statfs(v.mount, &st) == 0 {
                e.total = Double(st.f_blocks) * Double(st.f_bsize); e.free = Double(st.f_bavail) * Double(st.f_bsize)
            }
            var shares = volumes.filter { other in
                guard other.mount != v.mount, let a = v.backing, let b = other.backing else { return false }
                return !a.drivers.isDisjoint(with: b.drivers)
            }.map(\.name)
            if let a = mainBacking, let b = v.backing, !a.drivers.isDisjoint(with: b.drivers) { shares.insert(volumeName, at: 0) }
            e.sharedWith = shares
            return e
        }
        // 被拔出的驱动不能继续命中缓存；下一次拓扑刷新会重新解析复用的 BSD 名称。
        backingCache = backingCache.filter { $0.value.drivers.allSatisfy { drivers[$0] != nil } }
        previousDrivers = drivers
        previousDiskTime = now
        return (sample, extra)
    }

    // MARK: GPU

    func gpu() -> GPUSample? {
        var result: GPUSample?
        forEachService("IOAccelerator") { s in
            guard result == nil, let perf = ioProperty(s, "PerformanceStatistics") as? [String: Any] else { return }
            func num(_ keys: [String]) -> Double? {
                for k in keys { if let n = perf[k] as? NSNumber { return n.doubleValue } }
                return nil
            }
            var g = GPUSample()
            if let m = ioProperty(s, "model") as? String { g.name = m }
            else if let d = ioProperty(s, "model") as? Data { g.name = String(decoding: d.filter { $0 != 0 }, as: UTF8.self) }
            g.cores = (ioProperty(s, "gpu-core-count") as? NSNumber)?.intValue
            g.utilization = num(["Device Utilization %", "GPU Activity(%)"])
            g.renderer = num(["Renderer Utilization %"])
            g.tiler = num(["Tiler Utilization %"])
            g.memory = num(["In use system memory", "vramUsedBytes"])
            result = g
        }
        return result
    }
}

/// 传感器与电池：读取本身由 HardwareSensors.swift 完成，这里转成类型化的值。
final class HardwareProbe {
    private let metrics = HardwareMetrics()

    func sensors(at now: Date) -> SensorSample {
        let raw = metrics.sensors(at: now)
        var sample = SensorSample()
        for item in raw["temperatures"] as? [[String: Any]] ?? [] {
            guard let name = item["name"] as? String, let celsius = item["celsius"] as? Double, celsius.isFinite else { continue }
            sample.temperatures.append(TemperatureReading(name: name, group: item["group"] as? String ?? "", celsius: celsius))
        }
        for item in raw["fans"] as? [[String: Any]] ?? [] {
            guard let rpm = item["rpm"] as? Double else { continue }
            sample.fans.append(FanReading(name: item["name"] as? String ?? "风扇", rpm: rpm,
                                          minRpm: item["min_rpm"] as? Double, maxRpm: item["max_rpm"] as? Double))
        }
        sample.cpu = raw["cpu"] as? Double
        sample.gpu = raw["gpu"] as? Double
        sample.ssd = raw["ssd"] as? Double
        sample.battery = raw["battery"] as? Double
        sample.reason = raw["reason"] as? String
        return sample
    }

    /// 系统设置里显示的“最大容量”（Apple 自己的电池健康算法，注册表里没有这个值）。
    /// 由 system_profiler 提供（约 0.05 秒 CPU），健康度变化很慢，每 30 分钟在后台刷新一次。
    private let healthLock = NSLock()
    private var systemHealth: Double?
    /// 同一来源的电池状况（"Good" 等）；系统电源信息不提供时使用。
    private var systemCondition: String?
    private var systemHealthAt = -Double.infinity
    private var systemHealthRunning = false

    private func refreshSystemHealthIfNeeded(_ now: Double) {
        healthLock.lock()
        guard !systemHealthRunning, now - systemHealthAt >= 1800 else { healthLock.unlock(); return }
        systemHealthRunning = true
        systemHealthAt = now
        healthLock.unlock()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let value = HardwareProbe.systemBatteryHealth()
            guard let self = self else { return }
            self.healthLock.lock()
            self.systemHealthRunning = false
            if let health = value?.health { self.systemHealth = health }
            if let condition = value?.condition { self.systemCondition = condition }
            self.healthLock.unlock()
        }
    }

    /// `system_profiler SPPowerDataType -json` 里的 sppower_battery_health_maximum_capacity（例如 "91%"）
    /// 与 sppower_battery_health（例如 "Good"）。
    static func systemBatteryHealth() -> (health: Double?, condition: String?)? {
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        task.arguments = ["SPPowerDataType", "-json"]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return parseSystemBatteryHealth(data)
    }

    static func parseSystemBatteryHealth(_ data: Data) -> (health: Double?, condition: String?)? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["SPPowerDataType"] as? [[String: Any]] else { return nil }
        for item in items {
            guard let info = item["sppower_battery_health_info"] as? [String: Any] else { continue }
            var health: Double?
            if let text = info["sppower_battery_health_maximum_capacity"] as? String,
               let value = Double(text.filter { $0.isNumber || $0 == "." }), value > 0, value <= 150 { health = value }
            let condition = (info["sppower_battery_health"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if health != nil || condition != nil { return (health, condition) }
        }
        return nil
    }

    func battery(at now: Date) -> BatterySample {
        let raw = metrics.battery(at: now)
        var sample = BatterySample()
        sample.present = raw["present"] as? Bool ?? false
        sample.percentage = raw["percentage"] as? Double
        sample.health = raw["health"] as? Double
        if sample.present {
            refreshSystemHealthIfNeeded(ProcessInfo.processInfo.systemUptime)
            healthLock.lock()
            sample.officialHealth = systemHealth
            sample.condition = raw["condition"] as? String ?? systemCondition ?? ""
            healthLock.unlock()
        }
        sample.temperature = raw["temperature"] as? Double
        sample.cycles = raw["cycles"] as? Int
        sample.charging = raw["charging"] as? Bool ?? false
        sample.powerSource = raw["power_source"] as? String ?? ""
        sample.reason = raw["reason"] as? String
        sample.fullyCharged = raw["fully_charged"] as? Bool ?? false
        sample.chargePaused = raw["charge_paused"] as? Bool ?? false
        sample.externalConnected = raw["external_connected"] as? Bool
        sample.timeRemaining = raw["time_remaining"] as? Double
        sample.currentCapacity = raw["current_capacity"] as? Double
        sample.maxCapacity = raw["max_capacity"] as? Double
        sample.designCapacity = raw["design_capacity"] as? Double
        sample.voltage = raw["voltage"] as? Double
        sample.amperage = raw["amperage"] as? Double
        sample.adapterWatts = raw["adapter_watts"] as? Double
        if sample.present, sample.onAC {
            // 适配器输入：SMC 是实时值；读不到时用电池注册表里约半分钟更新一次的遥测值
            let live = metrics.adapterInput()
            sample.adapterPower = live.power ?? raw["input_power"] as? Double
            sample.adapterVoltage = live.voltage ?? raw["input_voltage"] as? Double
            sample.adapterCurrent = live.current ?? raw["input_current"] as? Double
        }
        return sample
    }

    /// 整机功耗（瓦），每次实时读取 SMC（一次内核调用）。
    func systemPower() -> Double? { metrics.systemPower() }
}
