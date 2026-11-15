// FSEvents bridge: persist/replay event IDs in the Python controller, never scan here.
import CoreServices
import Foundation
import Darwin

setvbuf(stdout, nil, _IOLBF, 0)
let parent = getppid()
func emit(_ value: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: value), let line = String(data: data, encoding: .utf8) {
        print(line)
    }
}
let args = Array(CommandLine.arguments.dropFirst())
var since: FSEventStreamEventId?
var roots: [String] = []
var i = 0
while i < args.count {
    if args[i] == "--since", i + 1 < args.count { since = UInt64(args[i + 1]); i += 2 }
    else if args[i] == "--" { roots = Array(args.dropFirst(i + 1)); break }
    else { roots.append(args[i]); i += 1 }
}
guard !roots.isEmpty else { fputs("mpwatch: no roots\n", stderr); exit(2) }
let current = FSEventsGetCurrentEventId()
let reset = since.map { $0 > current } ?? false
let start = reset ? current : (since ?? current)
let callback: FSEventStreamCallback = { _, _, count, rawPaths, flags, ids in
    guard count > 0 else { return }
    let paths = rawPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
    let events: [[String: Any]] = (0..<count).map { n in
        ["path": String(cString: paths[n]), "flags": flags[n], "id": String(ids[n])]
    }
    emit(["events": events, "cursor": String(ids[count - 1])])
}
let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer)
guard let stream = FSEventStreamCreate(kCFAllocatorDefault, callback, nil, roots as CFArray, start, 3, flags) else {
    fputs("mpwatch: 无法创建 FSEvents 监听流\n", stderr); exit(3)
}
FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "local.macpulse.fsevents", qos: .utility))
guard FSEventStreamStart(stream) else {
    fputs("mpwatch: macOS 拒绝启动文件事件监听，请检查运行权限和日志\n", stderr)
    FSEventStreamInvalidate(stream); FSEventStreamRelease(stream); exit(4)
}
emit(["ready": true, "cursor": String(start), "reset": reset])
// The app launcher exits if launchd stops it. Also stop if the Python controller disappears.
if getppid() != parent { exit(0) }
let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
timer.schedule(deadline: .now() + 5, repeating: 5)
timer.setEventHandler { if getppid() != parent { exit(0) } }
timer.resume()
dispatchMain()
