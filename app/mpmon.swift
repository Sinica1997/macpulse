// mpmon —— MacPulse 性能监控组件
//
// 每隔固定时间向标准输出写一行 JSON，内容包括 CPU、内存、网络、GPU、磁盘读写，以及其他已接入磁盘（volumes）的空间与读写。
// 由 MacPulse.app 合并页面、菜单栏和面板的需要启动；没有采集需求或父进程退出后结束。
// 只读取系统统计信息，不需要额外权限。
//
// 用法：mpmon [--interval 秒] [--once] [--no-top] [--metrics cpu,mem,net,gpu,disk,sensors,battery]
//   --no-top   不统计进程排行（菜单栏模式，开销更低）
//   --metrics  只采集列出的项目（默认全部）；进程排行在开启 cpu、mem 或 gpu 时统计；--apps 附带应用页所需的完整进程快照，它是开销最大的一项

import Darwin
import DiskArbitration
import Foundation
import IOKit
import SystemConfiguration

setvbuf(stdout, nil, _IOLBF, 0)

var interval = 1.0
var once = false
var withTop = true
var withApps = false
var metrics: Set<String> = ["cpu", "mem", "net", "gpu", "disk", "sensors", "battery"]
var argIter = CommandLine.arguments.dropFirst().makeIterator()
while let a = argIter.next() {
    if a == "--interval", let v = argIter.next(), let d = Double(v) { interval = max(0.5, d) }
    if a == "--once" { once = true }
    if a == "--no-top" { withTop = false }
    if a == "--apps" { withApps = true }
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
let dataVolumePath = FileManager.default.fileExists(atPath: "/System/Volumes/Data") ? "/System/Volumes/Data" : "/"
func volumeSpace() -> (total: Double, free: Double)? {
    var s = statvfs()
    guard statvfs(dataVolumePath, &s) == 0 else { return nil }
    return (Double(s.f_blocks) * Double(s.f_frsize), Double(s.f_bavail) * Double(s.f_frsize))
}

let volumeName = (try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey]).volumeName ?? "") ?? ""

// MARK: - 其他磁盘（第二块内置磁盘、外接磁盘）

/// 容量属于卷；IOKit 的读写计数属于承载卷的物理磁盘，不是卷本身。
struct DiskBacking {
    let stores: [String]
    let drivers: Set<UInt64>
}
struct ExtraVolume { let mount: String; let name: String; let isInternal: Bool; let backing: DiskBacking? }
var volCache: [ExtraVolume] = []
var volCacheTime = Date.distantPast
var mainBacking: DiskBacking?
var backingCache: [String: DiskBacking] = [:]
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

/// APFS 的 diskNsM 是合成卷；必须先找到 Physical Stores，不能把其他磁盘的计数作为回退。
/// diskutil 只在首次发现设备或映射失效时调用，正常的每秒采样完全通过 IOKit 读取。
func diskInfo(_ device: String) -> [String: Any]? {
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

func diskBacking(bsd: String, isAPFS: Bool) -> DiskBacking? {
    if let cached = backingCache[bsd] { return cached }
    let stores: [String]
    if isAPFS {
        guard let info = diskInfo(bsd), let resolved = physicalStores(info) else { return nil }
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
func extraVolumes() -> [ExtraVolume] {
    if Date().timeIntervalSince(volCacheTime) < 30 { return volCache }
    volCacheTime = Date()
    let n = getfsstat(nil, 0, MNT_NOWAIT)
    guard n > 0 else { volCache = []; mainBacking = nil; return [] }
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
    volCache = out
    return out
}

/// 各物理磁盘开机以来的读写字节数：[注册表 ID: (读, 写)]
func driverBytes() -> [UInt64: (UInt64, UInt64)] {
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
var prevDriver: [UInt64: (UInt64, UInt64)] = [:]

/// 逐驱动做差，再相加：驱动消失、热插拔或计数器重置时不生成伪速率。
func diskIO(_ backing: DiskBacking?, current: [UInt64: (UInt64, UInt64)],
            previous: [UInt64: (UInt64, UInt64)], dt: Double) -> [String: Any] {
    var result: [String: Any] = ["io_scope": "physical_disk", "io_available": false]
    guard let backing = backing else { return result }
    result["physical_stores"] = backing.stores
    var read: Double = 0, write: Double = 0, totalRead: Double = 0, totalWrite: Double = 0
    var baseline = true
    for id in backing.drivers {
        guard let cur = current[id] else { return result }
        totalRead += Double(cur.0); totalWrite += Double(cur.1)
        if let old = previous[id], cur.0 >= old.0, cur.1 >= old.1 {
            read += Double(cur.0 - old.0); write += Double(cur.1 - old.1)
        } else { baseline = false }
    }
    result["read_total"] = totalRead; result["write_total"] = totalWrite
    if baseline {
        result["read"] = read / dt; result["write"] = write / dt; result["io_available"] = true
    }
    return result
}

// MARK: - 进程排行

var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
/// rusage / taskinfo 里的 CPU 时间在 Apple 芯片上是 Mach 时钟单位，需要换算成纳秒
func machToNs(_ t: UInt64) -> Double { Double(t) * Double(timebase.numer) / Double(timebase.denom) }

struct ProcessBaseline { let start: String; let cpu: Double }
var prevProcCPU: [pid_t: ProcessBaseline] = [:]
struct ProcessByteCounters { let incoming: UInt64; let outgoing: UInt64 }
struct ProcessIOBaseline { let start: String; let disk: ProcessByteCounters?; let network: ProcessByteCounters? }
var prevProcIO: [pid_t: ProcessIOBaseline] = [:]

/// 累计计数只在同一进程的两个有效样本间作差；首次、权限缺失、计数器重置均不冒充零速率。
func processByteRates(_ current: ProcessByteCounters?, previous: ProcessByteCounters?, seconds: Double) -> (Double?, Double?) {
    guard let current = current, let previous = previous, seconds > 0, seconds.isFinite else { return (nil, nil) }
    let incoming = current.incoming >= previous.incoming ? Double(current.incoming - previous.incoming) / seconds : nil
    let outgoing = current.outgoing >= previous.outgoing ? Double(current.outgoing - previous.outgoing) / seconds : nil
    return (incoming, outgoing)
}

func processCSVFields(_ line: String) -> [String] {
    var fields: [String] = [], field = "", quoted = false
    let chars = Array(line); var index = 0
    while index < chars.count {
        let char = chars[index]
        if char == "\"" {
            if quoted && index + 1 < chars.count && chars[index + 1] == "\"" { field.append("\""); index += 1 }
            else { quoted.toggle() }
        } else if char == "," && !quoted { fields.append(field); field = "" }
        else { field.append(char) }
        index += 1
    }
    fields.append(field)
    return fields
}

/// nettop 的 -P 汇总同一 PID 的 TCP/UDP；进程名可能含点、逗号，PID 始终取首列最后的点后缀。
func parseProcessNetworkCSV(_ csv: String) -> [pid_t: ProcessByteCounters]? {
    var incomingIndex: Int?, outgoingIndex: Int?, result: [pid_t: ProcessByteCounters] = [:]
    for line in csv.split(whereSeparator: \.isNewline) {
        let fields = processCSVFields(String(line))
        if fields.first == "" {
            incomingIndex = fields.firstIndex(of: "bytes_in"); outgoingIndex = fields.firstIndex(of: "bytes_out")
            continue
        }
        guard let incomingIndex = incomingIndex, let outgoingIndex = outgoingIndex,
              fields.count > max(incomingIndex, outgoingIndex), let label = fields.first,
              let suffix = label.split(separator: ".").last, let pid = pid_t(suffix), pid > 0,
              let incoming = UInt64(fields[incomingIndex]), let outgoing = UInt64(fields[outgoingIndex]) else { continue }
        result[pid] = ProcessByteCounters(incoming: incoming, outgoing: outgoing)
    }
    return incomingIndex != nil && outgoingIndex != nil ? result : nil
}

func processNetworkCounters() -> [pid_t: ProcessByteCounters]? {
    let task = Process(), pipe = Pipe()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
    task.arguments = ["-P", "-L", "1", "-n", "-x", "-J", "bytes_in,bytes_out"]
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    guard (try? task.run()) != nil else { return nil }
    let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1, execute: timeout)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    timeout.cancel()
    guard task.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return nil }
    return parseProcessNetworkCSV(text)
}

let cpuCount = Double(max(1, ProcessInfo.processInfo.activeProcessorCount))
var prevProcTime = Date()
typealias ResponsibleProcess = @convention(c) (pid_t) -> pid_t
let responsibleProcess: ResponsibleProcess? = dlsym(dlopen(nil, RTLD_NOW), "responsibility_get_pid_responsible_for_pid")
    .map { unsafeBitCast($0, to: ResponsibleProcess.self) }
var processMetadata: [pid_t: (start: String, value: [String: Any])] = [:]
var appMetadata: [String: [String: Any]] = [:]

func executablePath(_ pid: pid_t) -> String {
    var buffer = [CChar](repeating: 0, count: 4096)
    return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
}
func applicationPath(_ path: String) -> String? {
    guard let end = path.range(of: ".app/")?.upperBound else { return nil }
    return String(path[..<path.index(before: end)])
}
func processApplicationPath(_ executable: String, responsibleExecutable: @autoclosure () -> String) -> String? {
    // 启动者可能是另一个 App；只有共享系统服务等无直接归属的进程才继承责任进程。
    return applicationPath(executable) ?? applicationPath(responsibleExecutable())
}
func metadataForProcess(_ pid: pid_t, start: String) -> [String: Any] {
    if let cached = processMetadata[pid], cached.start == start { return cached.value }
    let path = executablePath(pid)
    var buffer = [CChar](repeating: 0, count: 256)
    proc_name(pid, &buffer, UInt32(buffer.count))
    var name = String(cString: buffer)
    if name.isEmpty || name.utf8.count >= 31 {
        let full = (path as NSString).lastPathComponent
        if full.count >= name.count { name = full }
    }
    var row: [String: Any] = ["name": name.isEmpty ? "进程 \(pid)" : name]
    let owner = responsibleProcess?(pid) ?? 0
    let app = processApplicationPath(path, responsibleExecutable: owner > 0 ? executablePath(owner) : "")
    if let app = app {
        if appMetadata[app] == nil {
            let bundle = Bundle(path: app)
            let info = bundle?.localizedInfoDictionary ?? bundle?.infoDictionary ?? [:]
            appMetadata[app] = ["app_path": app,
                "app_name": info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String
                    ?? URL(fileURLWithPath: app).deletingPathExtension().lastPathComponent]
        }
        row.merge(appMetadata[app]!) { _, new in new }
    }
    processMetadata[pid] = (start, row)
    return row
}

/// AppUsage 的 accumulatedGPUTime 为纳秒。按独立 client 的注册表 ID 作差，避免队列退出或重建产生尖峰。
struct GPUClientCounter { let pid: pid_t; let time: Double }
func gpuClientCounters() -> (counters: [UInt64: GPUClientCounter], supported: Bool) {
    var counters: [UInt64: GPUClientCounter] = [:], supported = false
    forEachService("IOAccelerator") { service in
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(service, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        while true {
            let client = IOIteratorNext(iterator)
            if client == 0 { break }
            defer { IOObjectRelease(client) }
            guard let usage = ioProperty(client, "AppUsage") as? [[String: Any]],
                  let creator = ioProperty(client, "IOUserClientCreator") as? String,
                  let token = creator.split(separator: " ").dropFirst().first,
                  let pid = pid_t(token.trimmingCharacters(in: CharacterSet(charactersIn: ","))), pid > 0 else { continue }
            supported = true
            let values = usage.compactMap { ($0["accumulatedGPUTime"] as? NSNumber)?.doubleValue }
            guard !values.isEmpty else { continue }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(client, &id) == KERN_SUCCESS else { continue }
            counters[id] = GPUClientCounter(pid: pid, time: values.reduce(0, +))
        }
    }
    return (counters, supported)
}
func gpuRates(current: [UInt64: GPUClientCounter], previous: [UInt64: GPUClientCounter], seconds: Double) -> [pid_t: Double] {
    var rates: [pid_t: Double] = [:]
    for (id, value) in current {
        guard let old = previous[id], old.pid == value.pid, value.time >= old.time else { continue }
        // 毫秒 / 秒：并行队列可重叠，不能当作整块 GPU 的使用百分比。
        rates[value.pid, default: 0] += (value.time - old.time) / 1e6 / max(0.001, seconds)
    }
    return rates
}
var previousGPU: [UInt64: GPUClientCounter] = [:]

/// CPU、内存排行与应用页共用同一次枚举；start 区分 PID 复用。
func topProcesses(gpu: Bool = false, disk: Bool = false, net: Bool = false, limit: Int = 6) -> [String: Any] {
    let count = proc_listallpids(nil, 0)
    guard count > 0 else { return [:] }
    var pids = [pid_t](repeating: 0, count: Int(count) + 64)
    let got = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
    let network = net ? processNetworkCounters() : nil
    let now = Date(), seconds = max(0.001, now.timeIntervalSince(prevProcTime))
    prevProcTime = now
    let counters = gpu ? gpuClientCounters() : (counters: [:], supported: false)
    let rates = gpuRates(current: counters.counters, previous: previousGPU, seconds: seconds)
    previousGPU = counters.counters
    var current: [pid_t: ProcessBaseline] = [:], currentIO: [pid_t: ProcessIOBaseline] = [:], rows: [[String: Any]] = []
    var diskSupported = false
    for pid in pids.prefix(max(0, got)) where pid > 0 {
        var ti = proc_taskinfo(), bsd = proc_bsdinfo()
        let tiSize = Int32(MemoryLayout<proc_taskinfo>.size), bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &ti, tiSize) == tiSize,
              proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize) == bsdSize else { continue }
        let start = "\(bsd.pbi_start_tvsec):\(bsd.pbi_start_tvusec)"
        let cpuNs = machToNs(ti.pti_total_user + ti.pti_total_system)
        current[pid] = ProcessBaseline(start: start, cpu: cpuNs)
        let old = prevProcCPU[pid]
        let cpu: Double? = old?.start == start ? min(100, max(0, cpuNs - old!.cpu) / (seconds * 1e9) * 100 / cpuCount) : nil
        var mem = Double(ti.pti_resident_size)
        var ri = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &ri) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        if ok == 0 { mem = Double(ri.ri_phys_footprint) }
        let diskBytes = disk && ok == 0 ? ProcessByteCounters(incoming: ri.ri_diskio_bytesread, outgoing: ri.ri_diskio_byteswritten) : nil
        diskSupported = diskSupported || diskBytes != nil
        let networkBytes = network?[pid]
        let previous = prevProcIO[pid].flatMap { $0.start == start ? $0 : nil }
        let diskRates = processByteRates(diskBytes, previous: previous?.disk, seconds: seconds)
        let networkRates = processByteRates(networkBytes, previous: previous?.network, seconds: seconds)
        currentIO[pid] = ProcessIOBaseline(start: start, disk: diskBytes, network: networkBytes)
        var row = metadataForProcess(pid, start: start)
        row.merge(["pid": Int(pid), "start": start, "cpu": cpu.map { $0 as Any } ?? NSNull(), "mem": mem,
            "disk_read": diskRates.0.map { $0 as Any } ?? NSNull(), "disk_write": diskRates.1.map { $0 as Any } ?? NSNull(),
            "net_in": networkRates.0.map { $0 as Any } ?? NSNull(), "net_out": networkRates.1.map { $0 as Any } ?? NSNull()]) { _, new in new }
        if let rate = rates[pid] { row["gpu_ms"] = rate }
        rows.append(row)
    }
    prevProcCPU = current
    prevProcIO = currentIO
    processMetadata = processMetadata.filter { current[$0.key] != nil }
    let activeApps = Set(processMetadata.values.compactMap { $0.value["app_path"] as? String })
    appMetadata = appMetadata.filter { activeApps.contains($0.key) }
    func ranked(_ key: String) -> [[String: Any]] {
        Array(rows.filter { $0[key] is Double }.sorted { ($0[key] as! Double) > ($1[key] as! Double) }.prefix(limit))
    }
    func rankedPair(_ incoming: String, _ outgoing: String) -> [[String: Any]] {
        let available = rows.filter { $0[incoming] is Double && $0[outgoing] is Double }
        return Array(available.sorted {
            let a = ($0[incoming] as! Double) + ($0[outgoing] as! Double)
            let b = ($1[incoming] as! Double) + ($1[outgoing] as! Double)
            return a == b ? ($0["pid"] as! Int) < ($1["pid"] as! Int) : a > b
        }.prefix(limit))
    }
    var gpuApps: [String: [String: Any]] = [:]
    for row in rows where (row["gpu_ms"] as? Double ?? 0) > 0 {
        let key = row["app_path"] as? String ?? "pid:\(row["pid"]!)"
        var app = gpuApps[key] ?? row.merging(["gpu_ms": 0.0, "gpu_process_count": 0]) { _, new in new }
        app["gpu_ms"] = (app["gpu_ms"] as? Double ?? 0) + (row["gpu_ms"] as? Double ?? 0)
        app["gpu_process_count"] = (app["gpu_process_count"] as? Int ?? 0) + 1
        gpuApps[key] = app
    }
    let gpuRanking = Array(gpuApps.values.sorted { ($0["gpu_ms"] as! Double) > ($1["gpu_ms"] as! Double) }.prefix(limit))
    var result: [String: Any] = ["cpu": ranked("cpu"), "mem": ranked("mem"), "gpu": gpuRanking,
        "disk": rankedPair("disk_read", "disk_write"), "net": rankedPair("net_in", "net_out"),
        "disk_supported": diskSupported, "net_supported": network != nil,
        "disk_reason": diskSupported ? "" : (disk ? "当前权限无法读取进程磁盘统计" : "已关闭磁盘监控"),
        "net_reason": network != nil ? "" : (net ? "无法读取按进程网络计数，系统服务不可用或权限受限" : "已关闭网络监控"),
        "gpu_supported": counters.supported, "sampled_at": now.timeIntervalSince1970]
    if withApps { result["processes"] = rows }
    return result
}

// MARK: - 主循环

let staticInfo: [String: Any] = [
    "cpu_name": sysctlString("machdep.cpu.brand_string") ?? "",
    "p_cores": sysctlInt("hw.perflevel0.logicalcpu") ?? 0,
    "e_cores": sysctlInt("hw.perflevel1.logicalcpu") ?? 0,
]

let wantCPU = metrics.contains("cpu"), wantMem = metrics.contains("mem"), wantNet = metrics.contains("net")
let wantGPU = metrics.contains("gpu"), wantDisk = metrics.contains("disk")
let wantTop = withTop && (wantCPU || wantMem || wantGPU || wantDisk || wantNet)
let wantSensors = metrics.contains("sensors"), wantBattery = metrics.contains("battery")
let hardware = HardwareMetrics()

var prevCPU = wantCPU ? cpuTicks() : []
var prevNet = wantNet ? interfaceBytes() : [:]
if wantDisk { _ = extraVolumes(); prevDriver = driverBytes() }
var prevTime = Date()
var top: [String: Any] = wantTop ? topProcesses(gpu: wantGPU, disk: wantDisk, net: wantNet) : [:]   // 建立进程速率基线
var tick = 1

repeat {
    // 这个循环不在运行循环里，系统调用产生的临时对象没有机会自动释放；每轮自己排空，否则常驻运行时内存会一直涨。
    autoreleasepool {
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
    if wantSensors { sample["sensors"] = hardware.sensors(at: now) }
    if wantBattery { sample["battery"] = hardware.battery(at: now) }

    if wantDisk {
        let vols = extraVolumes(), drv = driverBytes()
        var d = diskIO(mainBacking, current: drv, previous: prevDriver, dt: dt)
        d["volume"] = volumeName
        let mainShares = vols.filter { v in
            guard let a = mainBacking, let b = v.backing else { return false }
            return !a.drivers.isDisjoint(with: b.drivers)
        }.map { $0.name }
        d["io_shared"] = !mainShares.isEmpty
        d["io_shared_with"] = mainShares
        if let sp = volumeSpace() { d["total"] = sp.total; d["free"] = sp.free }
        sample["disk"] = d
        // 其他磁盘：只有接入时才输出，每块只带少量字段
        if !vols.isEmpty {
            sample["volumes"] = vols.map { v -> [String: Any] in
                var e = diskIO(v.backing, current: drv, previous: prevDriver, dt: dt)
                e["name"] = v.name; e["mount"] = v.mount; e["internal"] = v.isInternal
                var st = statfs.init()
                if statfs(v.mount, &st) == 0 {
                    e["total"] = Double(st.f_blocks) * Double(st.f_bsize); e["free"] = Double(st.f_bavail) * Double(st.f_bsize)
                }
                var shares = vols.filter { other in
                    guard other.mount != v.mount, let a = v.backing, let b = other.backing else { return false }
                    return !a.drivers.isDisjoint(with: b.drivers)
                }.map { $0.name }
                if let a = mainBacking, let b = v.backing, !a.drivers.isDisjoint(with: b.drivers) { shares.insert(volumeName, at: 0) }
                e["io_shared"] = !shares.isEmpty; e["io_shared_with"] = shares
                return e
            }
        }
        // 被拔出的驱动不能继续命中缓存；下一次拓扑刷新会重新解析复用的 BSD 名称。
        backingCache = backingCache.filter { $0.value.drivers.allSatisfy { drv[$0] != nil } }
        prevDriver = drv
    }

    if wantTop {
        if tick % 3 == 0 || once { top = topProcesses(gpu: wantGPU, disk: wantDisk, net: wantNet) }   // 进程排行每 3 次采样刷新一次
        sample["top"] = top
    }
    tick += 1
    if let data = try? JSONSerialization.data(withJSONObject: sample), let line = String(data: data, encoding: .utf8) {
        print(line)
    }
    }
} while !once
