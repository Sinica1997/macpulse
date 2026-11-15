// 文件变更回放：把上次记录的事件序号之后、系统已经记下的文件变更汇总成“内容有变化的目录”，输出后立即退出。
//
// macOS 自己持续记录文件系统事件（FSEvents），不需要 MacPulse 常驻监听。定时任务每次运行时回放一遍即可：
//
//   mpwatch --current                    只输出当前的事件序号（完整扫描开始前记下）
//   mpwatch --since <序号> -- 根目录…    回放该序号之后的变更
//
// 输出：第一行是 JSON（cursor、uuid、reset、events、dirs、deep），随后是以 NUL 结尾的路径：
// 先是 dirs 个“直接内容有变化的目录”，再是 deep 个“需要整棵重扫的目录”（系统合并了事件，细节已丢失）。
// 这里不扫描磁盘，也不读写 MacPulse 的数据。
import CoreServices
import Darwin
import Foundation

func fail(_ message: String, _ code: Int32) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(code)
}

/// 事件日志的标识：换了磁盘或日志被重建后，旧的序号不再有意义。
func volumeUUID() -> String {
    var info = stat()
    let path = FileManager.default.fileExists(atPath: "/System/Volumes/Data") ? "/System/Volumes/Data" : "/"
    guard stat(path, &info) == 0, let uuid = FSEventsCopyUUIDForDevice(info.st_dev) else { return "" }
    return CFUUIDCreateString(nil, uuid) as String? ?? ""
}

func emit(_ header: [String: Any], _ paths: [String]) {
    var out = (try? JSONSerialization.data(withJSONObject: header)) ?? Data("{}".utf8)
    out.append(0x0a)
    for path in paths {
        out.append(contentsOf: path.utf8)
        out.append(0)
    }
    FileHandle.standardOutput.write(out)
}

let arguments = Array(CommandLine.arguments.dropFirst())
var since: FSEventStreamEventId?
var roots: [String] = []
var currentOnly = false
var index = 0
while index < arguments.count {
    let argument = arguments[index]
    if argument == "--since", index + 1 < arguments.count { since = UInt64(arguments[index + 1]); index += 2 }
    else if argument == "--current" { currentOnly = true; index += 1 }
    else if argument == "--replay" { index += 1 }      // 兼容旧写法：现在只有回放一种模式
    else if argument == "--" { roots = Array(arguments.dropFirst(index + 1)); break }
    else { roots.append(argument); index += 1 }
}

let current = FSEventsGetCurrentEventId()
if currentOnly {
    emit(["cursor": String(current), "uuid": volumeUUID(), "reset": false, "events": 0, "dirs": 0, "deep": 0], [])
    exit(0)
}
guard !roots.isEmpty else { fail("mpwatch: 没有指定目录", 2) }
guard let start = since, start <= current else {
    // 没有可用的起点（首次运行，或序号比系统当前的还大）：需要一次完整扫描来建立基线
    emit(["cursor": String(current), "uuid": volumeUUID(), "reset": true, "events": 0, "dirs": 0, "deep": 0], [])
    exit(0)
}

final class Replay {
    var changed = Set<String>()
    var deep = Set<String>()
    var events = 0
    var last: FSEventStreamEventId = 0
    var reset = false
    var done = false
}
let replay = Replay()

// 会改变占用的事件：创建、删除、改名、内容修改、克隆。只改属性、权限、扩展属性的事件不影响大小，忽略。
let sizeFlags = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed
    | kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemCloned)
let deepFlags = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped)
let resetFlags = UInt32(kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged
    | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)

func finish() -> Never {
    let header: [String: Any] = [
        "cursor": String(max(current, replay.last)), "uuid": volumeUUID(), "reset": replay.reset,
        "events": replay.events, "dirs": replay.changed.count, "deep": replay.deep.count,
    ]
    emit(header, replay.changed.sorted() + replay.deep.sorted())
    exit(0)
}

let callback: FSEventStreamCallback = { _, _, count, rawPaths, flags, ids in
    let paths = rawPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
    for n in 0..<count {
        let flag = flags[n]
        if flag & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 { replay.done = true; continue }
        replay.last = max(replay.last, ids[n])
        if flag & resetFlags != 0 { replay.reset = true; continue }
        let path = String(cString: paths[n])
        if flag & deepFlags != 0 {
            replay.deep.insert(path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path)
            replay.events += 1
        } else if flag & sizeFlags != 0 {
            // 文件或子目录的增删改，改变的是它所在目录的内容
            replay.changed.insert((path as NSString).deletingLastPathComponent)
            replay.events += 1
        }
    }
    if replay.done { finish() }
}

let queue = DispatchQueue(label: "local.macpulse.fsevents", qos: .utility)
let streamFlags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
guard let stream = FSEventStreamCreate(kCFAllocatorDefault, callback, nil, roots as CFArray, start, 0.05, streamFlags) else {
    fail("mpwatch: 无法创建文件事件流", 3)
}
FSEventStreamSetDispatchQueue(stream, queue)
guard FSEventStreamStart(stream) else {
    FSEventStreamInvalidate(stream)
    FSEventStreamRelease(stream)
    fail("mpwatch: macOS 拒绝读取文件事件，请检查运行权限", 4)
}
// 正常情况下回放在几秒内结束；系统迟迟不给出“历史结束”标记时放弃，由调用方改做完整扫描。
queue.asyncAfter(deadline: .now() + 90) { fail("mpwatch: 回放文件事件超时", 5) }
dispatchMain()
