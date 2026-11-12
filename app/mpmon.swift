// mpmon —— MacPulse 性能监控组件
//
// 每隔固定时间向标准输出写一行 JSON，内容包括 CPU、内存、网络、GPU、磁盘读写，以及其他已接入磁盘（volumes）的空间与读写。
// 由 MacPulse.app 在打开“性能监控”页面时启动，离开页面或父进程退出后自动结束。
// 只读取系统统计信息，不需要额外权限。
//
// 用法：mpmon [--interval 秒] [--once] [--no-top] [--metrics cpu,mem,net,gpu,disk]
//   --no-top   不统计进程排行（菜单栏模式，开销更低）
//   --metrics  只采集列出的项目（默认全部）；进程排行只在开启 cpu 或 mem 时统计，它是开销最大的一项

import Darwin
import DiskArbitration
import Foundation
import IOKit
import SystemConfiguration

setvbuf(stdout, nil, _IOLBF, 0)

var interval = 1.0
var once = false
var withTop = true
var metrics: Set<String> = ["cpu", "mem", "net", "gpu", "disk"]
var argIter = CommandLine.arguments.dropFirst().makeIterator()
while let a = argIter.next() {
    if a == "--interval", let v = argIter.next(), let d = Double(v) { interval = max(0.5, d) }
    if a == "--once" { once = true }
    if a == "--no-top" { withTop = false }
    if a == "--metrics", let v = argIter.next() { metrics = Set(v.split(separator: ",").map(String.init)) }
}
let parentPid = getppid()

// MARK: - sysctl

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

// MARK: - CPU

/// 每个核心的累计时钟计数：[user, system, idle, nice]
func cpuTicks() -> [[Double]] {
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
    for i in 0..<Int(cpuCount) {
        let b = Int(CPU_STATE_MAX) * i
        func tick(_ s: Int32) -> Double { Double(UInt32(bitPattern: info[b + Int(s)])) }
        out.append([tick(CPU_STATE_USER), tick(CPU_STATE_SYSTEM), tick(CPU_STATE_IDLE), tick(CPU_STATE_NICE)])
    }
    return out
}

// MARK: - 内存

func memoryInfo() -> [String: Any] {
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
    let kr = withUnsafeMutablePointer(to: &stats) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return [:] }
    let page = Double(vm_kernel_page_size)
    let total = Double(sysctlInt("hw.memsize") ?? 0)
    // 与“活动监视器”的口径一致：已用 = App 内存 + 联动内存 + 被压缩
    let app = max(0, Double(stats.internal_page_count) - Double(stats.purgeable_count)) * page
    let wired = Double(stats.wire_count) * page
    let compressed = Double(stats.compressor_page_count) * page
    let cached = (Double(stats.external_page_count) + Double(stats.purgeable_count)) * page
    let used = app + wired + compressed
    var swap = xsw_usage()
    var size = MemoryLayout<xsw_usage>.size
    sysctlbyname("vm.swapusage", &swap, &size, nil, 0)
    return ["total": total, "used": used, "app": app, "wired": wired, "compressed": compressed, "cached": cached,
            "free": max(0, total - used - cached), "pressure": sysctlInt("kern.memorystatus_vm_pressure_level") ?? 0,
            "swap_used": Double(swap.xsu_used), "swap_total": Double(swap.xsu_total)]
}

// MARK: - 网络

/// 各网络接口开机以来的收发字节数。
/// 通过接口 MIB（与 netstat 相同）读取 64 位计数器；NET_RT_IFLIST2 返回的计数器会在 4 GB 处回绕。
func interfaceBytes() -> [String: (UInt64, UInt64)] {
    var result: [String: (UInt64, UInt64)] = [:]
    guard let list = if_nameindex() else { return result }
    defer { if_freenameindex(list) }
    var p = list
    while p.pointee.if_index != 0, let cname = p.pointee.if_name {
        var mib: [Int32] = [CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, Int32(p.pointee.if_index), IFDATA_GENERAL]
        var d = ifmibdata()
        var len = MemoryLayout<ifmibdata>.size
        if sysctl(&mib, 6, &d, &len, nil, 0) == 0 {
            result[String(cString: cname)] = (d.ifmd_data.ifi_ibytes, d.ifmd_data.ifi_obytes)
        }
        p += 1
    }
    return result
}

/// 当前默认路由所在的接口（例如 en0）
func primaryInterface() -> String? {
    guard let store = SCDynamicStoreCreate(nil, "mpmon" as CFString, nil, nil),
          let dict = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
    else { return nil }
    return dict["PrimaryInterface"] as? String
}

func ipv4Address(of iface: String) -> String? {
    var ifap: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifap) == 0, let first = ifap else { return nil }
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
    return nil
}

// MARK: - IOKit：磁盘读写与 GPU

func ioProperty(_ entry: io_registry_entry_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

func forEachService(_ cls: String, _ body: (io_object_t) -> Void) {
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

/// 所有块存储设备的累计读写字节数
func diskBytes() -> (UInt64, UInt64) {
    var r: UInt64 = 0, w: UInt64 = 0
    forEachService("IOBlockStorageDriver") { s in
        if let st = ioProperty(s, "Statistics") as? [String: Any] {
            r += (st["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
            w += (st["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
        }
    }
    return (r, w)
}

func gpuInfo() -> [[String: Any]] {
    var out: [[String: Any]] = []
    forEachService("IOAccelerator") { s in
        guard let perf = ioProperty(s, "PerformanceStatistics") as? [String: Any] else { return }
        func num(_ keys: [String]) -> Double? {
            for k in keys { if let n = perf[k] as? NSNumber { return n.doubleValue } }
            return nil
        }
        var name = "GPU"
        if let m = ioProperty(s, "model") as? String { name = m }
        else if let d = ioProperty(s, "model") as? Data { name = String(decoding: d.filter { $0 != 0 }, as: UTF8.self) }
        var g: [String: Any] = ["name": name]
        if let c = ioProperty(s, "gpu-core-count") as? NSNumber { g["cores"] = c.intValue }
        if let u = num(["Device Utilization %", "GPU Activity(%)"]) { g["util"] = u }
        if let u = num(["Renderer Utilization %"]) { g["renderer"] = u }
        if let u = num(["Tiler Utilization %"]) { g["tiler"] = u }
        if let m = num(["In use system memory", "vramUsedBytes"]) { g["mem"] = m }
        out.append(g)
    }
    return out
}

// MARK: - 磁盘空间

/// 与 MacPulse 其他部分一致：数据卷的总容量与可用空间（不含可清除空间）
func volumeSpace() -> (total: Double, free: Double)? {
    var s = statvfs()
    let path = FileManager.default.fileExists(atPath: "/System/Volumes/Data") ? "/System/Volumes/Data" : "/"
    guard statvfs(path, &s) == 0 else { return nil }
    return (Double(s.f_blocks) * Double(s.f_frsize), Double(s.f_bavail) * Double(s.f_frsize))
}

let volumeName = (try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey]).volumeName ?? "") ?? ""

// MARK: - 其他磁盘（第二块内置磁盘、外接磁盘）

/// 挂载在 /Volumes 下的本地磁盘（不含磁盘映像、隐藏卷和系统卷）。列表每 30 秒刷新一次；
/// 用 MNT_NOWAIT 读取，不会唤醒休眠中的外接磁盘。
struct ExtraVolume { let mount: String; let name: String; let isInternal: Bool; let driver: UInt64 }
var volCache: [ExtraVolume] = []
var volCacheTime = Date.distantPast
let daSession = DASessionCreate(kCFAllocatorDefault)

func cString<T>(_ tuple: T) -> String {
    withUnsafePointer(to: tuple) { $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) } }
}

/// 卷所在的物理磁盘（IOBlockStorageDriver）的注册表 ID，用于取这块磁盘的读写统计
func blockDriverID(bsd: String) -> UInt64 {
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

func extraVolumes() -> [ExtraVolume] {
    if Date().timeIntervalSince(volCacheTime) < 30 { return volCache }
    volCacheTime = Date()
    let n = getfsstat(nil, 0, MNT_NOWAIT)
    guard n > 0 else { volCache = []; return [] }
    let buf = UnsafeMutablePointer<statfs>.allocate(capacity: Int(n))
    defer { buf.deallocate() }
    let got = Int(getfsstat(buf, Int32(MemoryLayout<statfs>.stride * Int(n)), MNT_NOWAIT))
    var out: [ExtraVolume] = []
    for fs in UnsafeBufferPointer(start: buf, count: max(0, min(got, Int(n)))) {
        let mount = cString(fs.f_mntonname), from = cString(fs.f_mntfromname), type = cString(fs.f_fstypename)
        guard mount.hasPrefix("/Volumes/"), from.hasPrefix("/dev/"),
              fs.f_flags & UInt32(MNT_LOCAL) != 0, fs.f_flags & UInt32(MNT_DONTBROWSE) == 0,
              ["apfs", "hfs", "exfat", "msdos", "ntfs", "ufs"].contains(type) else { continue }
        let bsd = String(from.dropFirst(5))
        var name = (mount as NSString).lastPathComponent, isInternal = false
        if let session = daSession, let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd),
           let desc = DADiskCopyDescription(disk) as? [String: Any] {
            if ((desc[kDADiskDescriptionDeviceModelKey as String] as? String) ?? "").contains("Disk Image") { continue }
            isInternal = (desc[kDADiskDescriptionDeviceInternalKey as String] as? Bool) ?? false
            name = (desc[kDADiskDescriptionVolumeNameKey as String] as? String) ?? name
        }
        out.append(ExtraVolume(mount: mount, name: name, isInternal: isInternal, driver: blockDriverID(bsd: bsd)))
    }
    volCache = out
    return out
}

/// 各物理磁盘开机以来的读写字节数：[注册表 ID: (读, 写)]
func driverBytes() -> [UInt64: (UInt64, UInt64)] {
    var out: [UInt64: (UInt64, UInt64)] = [:]
    forEachService("IOBlockStorageDriver") { s in
        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(s, &id)
        if let st = ioProperty(s, "Statistics") as? [String: Any] {
            out[id] = ((st["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0, (st["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0)
        }
    }
    return out
}
var prevDriver: [UInt64: (UInt64, UInt64)] = [:]

// MARK: - 进程排行

var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
/// rusage / taskinfo 里的 CPU 时间在 Apple 芯片上是 Mach 时钟单位，需要换算成纳秒
func machToNs(_ t: UInt64) -> Double { Double(t) * Double(timebase.numer) / Double(timebase.denom) }

var prevProcCPU: [pid_t: Double] = [:]
let cpuCount = Double(max(1, ProcessInfo.processInfo.activeProcessorCount))
var prevProcTime = Date()

/// 按 CPU 和内存各取占用最高的几个进程。
/// CPU：两次采样之间实际消耗的 CPU 时间（接近实时）；内存：与“活动监视器”一致的完整内存占用（含被压缩部分），
/// 读不到时（其他用户的进程）退回常驻内存。
func topProcesses(limit: Int = 6) -> ([[String: Any]], [[String: Any]]) {
    let count = proc_listallpids(nil, 0)
    guard count > 0 else { return ([], []) }
    var pids = [pid_t](repeating: 0, count: Int(count) + 64)
    let got = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
    let now = Date()
    let wallNs = max(1, now.timeIntervalSince(prevProcTime) * 1e9)
    prevProcTime = now
    var cur: [pid_t: Double] = [:]
    var rows: [(pid_t, Double, Double, String)] = []
    for pid in pids.prefix(max(0, got)) where pid > 0 {
        var ti = proc_taskinfo()
        let tiSize = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &ti, tiSize) == tiSize else { continue }
        let cpuNs = machToNs(ti.pti_total_user + ti.pti_total_system)
        cur[pid] = cpuNs
        let pct = prevProcCPU[pid].map { max(0, cpuNs - $0) / wallNs * 100 / cpuCount } ?? 0   // 与总使用率同一口径，最高 100%
        var mem = Double(ti.pti_resident_size)
        var ri = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &ri) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        if ok == 0 { mem = Double(ri.ri_phys_footprint) }
        var nameBuf = [CChar](repeating: 0, count: 256)
        proc_name(pid, &nameBuf, UInt32(nameBuf.count))
        var name = String(cString: nameBuf)
        if name.isEmpty || name.utf8.count >= 31 {   // proc_name 最多 32 字节，长名字会被截断
            var pathBuf = [CChar](repeating: 0, count: 4096)
            if proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count)) > 0 {
                let full = (String(cString: pathBuf) as NSString).lastPathComponent
                if full.count >= name.count { name = full }
            }
        }
        rows.append((pid, pct, mem, name.isEmpty ? "进程 \(pid)" : name))
    }
    let first = prevProcCPU.isEmpty
    prevProcCPU = cur
    func pack(_ r: (pid_t, Double, Double, String)) -> [String: Any] { ["pid": Int(r.0), "cpu": r.1, "mem": r.2, "name": r.3] }
    let byCPU = first ? [] : rows.sorted { $0.1 > $1.1 }.prefix(limit).map(pack)
    let byMem = rows.sorted { $0.2 > $1.2 }.prefix(limit).map(pack)
    return (byCPU, byMem)
}

// MARK: - 主循环

let staticInfo: [String: Any] = [
    "cpu_name": sysctlString("machdep.cpu.brand_string") ?? "",
    "p_cores": sysctlInt("hw.perflevel0.logicalcpu") ?? 0,
    "e_cores": sysctlInt("hw.perflevel1.logicalcpu") ?? 0,
]

let wantCPU = metrics.contains("cpu"), wantMem = metrics.contains("mem"), wantNet = metrics.contains("net")
let wantGPU = metrics.contains("gpu"), wantDisk = metrics.contains("disk")
let wantTop = withTop && (wantCPU || wantMem)

var prevCPU = wantCPU ? cpuTicks() : []
var prevNet = wantNet ? interfaceBytes() : [:]
var prevDisk: (UInt64, UInt64) = wantDisk ? diskBytes() : (0, 0)
var prevTime = Date()
var top: ([[String: Any]], [[String: Any]]) = wantTop ? topProcesses() : ([], [])   // 建立进程 CPU 时间基线
var tick = 1

repeat {
    Thread.sleep(forTimeInterval: interval)
    if !once && getppid() != parentPid { exit(0) }   // MacPulse 已退出
    let now = Date()
    let dt = max(0.001, now.timeIntervalSince(prevTime))
    prevTime = now
    var sample: [String: Any] = ["t": now.timeIntervalSince1970, "info": staticInfo]

    // CPU：两次采样之间各状态计数的增量
    if wantCPU {
        let cpu = cpuTicks()
        var cores: [Double] = []
        var tu = 0.0, ts = 0.0, ti = 0.0, tn = 0.0
        for (i, c) in cpu.enumerated() where i < prevCPU.count {
            let d = zip(c, prevCPU[i]).map { max(0, $0 - $1) }
            let busy = d[0] + d[1] + d[3], all = busy + d[2]
            cores.append(all > 0 ? busy / all * 100 : 0)
            tu += d[0]; ts += d[1]; ti += d[2]; tn += d[3]
        }
        prevCPU = cpu
        let allTicks = tu + ts + ti + tn
        var load = [Double](repeating: 0, count: 3)
        getloadavg(&load, 3)
        // 按全部核心归一化：所有核心占满为 100%
        sample["cpu"] = ["total": allTicks > 0 ? (tu + ts + tn) / allTicks * 100 : 0,
                         "user": allTicks > 0 ? (tu + tn) / allTicks * 100 : 0,
                         "system": allTicks > 0 ? ts / allTicks * 100 : 0, "cores": cores, "load": load]
    }

    if wantMem { sample["mem"] = memoryInfo() }

    // 网络：只统计默认路由所在的接口，避免 VPN 等虚拟接口重复计算
    if wantNet {
        let net = interfaceBytes()
        let iface = primaryInterface()
        var rx = 0.0, tx = 0.0, rxTotal = 0.0, txTotal = 0.0
        if let i = iface, let n = net[i] {
            rxTotal = Double(n.0); txTotal = Double(n.1)   // 系统计数器：该接口开机以来的总量
            if let p = prevNet[i] {
                rx = Double(n.0 >= p.0 ? n.0 - p.0 : 0) / dt; tx = Double(n.1 >= p.1 ? n.1 - p.1 : 0) / dt
            }
        }
        prevNet = net
        sample["net"] = ["iface": iface ?? "", "ip": iface.flatMap(ipv4Address) ?? "", "rx": rx, "tx": tx,
                         "rx_total": rxTotal, "tx_total": txTotal]
    }

    if wantGPU { sample["gpu"] = gpuInfo() }

    if wantDisk {
        let disk = diskBytes()
        let dr = disk.0 >= prevDisk.0 ? disk.0 - prevDisk.0 : 0, dw = disk.1 >= prevDisk.1 ? disk.1 - prevDisk.1 : 0
        prevDisk = disk
        var d: [String: Any] = ["read": Double(dr) / dt, "write": Double(dw) / dt,
                                "read_total": Double(disk.0), "write_total": Double(disk.1),   // 开机以来的总量
                                "volume": volumeName]
        if let sp = volumeSpace() { d["total"] = sp.total; d["free"] = sp.free }
        sample["disk"] = d
        // 其他磁盘：只有接入时才输出，每块只带少量字段
        let vols = extraVolumes()
        if !vols.isEmpty {
            let drv = driverBytes()
            sample["volumes"] = vols.map { v -> [String: Any] in
                var e: [String: Any] = ["name": v.name, "mount": v.mount, "internal": v.isInternal]
                var st = statfs.init()
                if statfs(v.mount, &st) == 0 {
                    e["total"] = Double(st.f_blocks) * Double(st.f_bsize); e["free"] = Double(st.f_bavail) * Double(st.f_bsize)
                }
                if let cur = drv[v.driver], let old = prevDriver[v.driver] {
                    e["read"] = Double(cur.0 >= old.0 ? cur.0 - old.0 : 0) / dt
                    e["write"] = Double(cur.1 >= old.1 ? cur.1 - old.1 : 0) / dt
                }
                return e
            }
            prevDriver = drv
        }
    }

    if wantTop {
        if tick % 3 == 0 || once { top = topProcesses() }   // 进程排行每 3 次采样刷新一次
        sample["top"] = ["cpu": wantCPU ? top.0 : [], "mem": wantMem ? top.1 : []]
    }
    tick += 1
    if let data = try? JSONSerialization.data(withJSONObject: sample), let line = String(data: data, encoding: .utf8) {
        print(line)
    }
} while !once
