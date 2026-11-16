// 异常事件的系统通知：发不发、内容是什么、按授权状态怎么处理。
// 这里只有判断，不接触系统通知中心；调用通知中心的代码在 AppDelegate，按这里的结论执行。

import Foundation

enum EventNotification {
    /// 一条通知的内容。
    struct Content: Equatable {
        var identifier: String
        var title: String
        var body: String
        var eventID: Int64
        /// 点击通知后要打开的应用详情；空字符串表示只打开性能监控页。
        var appKey: String

        var userInfo: [String: Any] { ["event": eventID, "page": "perf", "app_key": appKey] }
    }

    /// 系统通知的授权状态（对应 UNAuthorizationStatus；这里不引入通知框架）。
    enum Permission { case notDetermined, allowed, denied }
    enum Action: Equatable { case deliver, askThenDeliver, drop }

    /// 这条事件要不要发系统通知。关闭通知只是不弹横幅，事件本身照常记入异常事件列表。
    static func wanted(_ event: PerfEvent, config: [String: Any]) -> Bool {
        guard config["notify"] as? Bool != false else { return false }
        if let key = NotificationCategory.forEvent(event.kind)?.notificationKey, config[key] as? Bool == false { return false }
        return true
    }

    static func content(for event: PerfEvent) -> Content {
        Content(identifier: "performance-\(event.id)",
                title: event.title.isEmpty ? "MacPulse 异常提醒" : event.title,
                body: event.message.isEmpty ? "打开性能监控查看事件与关联进程。" : event.message,
                eventID: event.id, appKey: event.appKey ?? "")
    }

    /// 还没问过用户时先请求授权，允许后再发；用户已拒绝时不发。
    static func action(for permission: Permission) -> Action {
        switch permission {
        case .allowed: return .deliver
        case .notDetermined: return .askThenDeliver
        case .denied: return .drop
        }
    }

    /// 点击通知后要打开的应用详情（从通知携带的信息里取）。
    static func appKey(from userInfo: [AnyHashable: Any]) -> String { userInfo["app_key"] as? String ?? "" }
}
