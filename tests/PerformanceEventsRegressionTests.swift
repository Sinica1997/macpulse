import AppKit

/// 展开后的事件保持完整高度，异步图标回调不能覆盖已复用的视图。
enum EventsRegressionTests {
    static func run() {
        checkDefaultAlerts()
        let event = PerfEvent(id: 1, ts: 1_700_000_000, kind: "cpu", title: "CPU 占用偏高",
            message: String(repeating: "这是一段用于验证事件说明完整换行的文字。", count: 12),
            value: 90, threshold: 80, processes: [], path: "/Applications/Example.app", appKey: "example")
        let row = EventRowView(event, open: false)
        let collapsed = row.preferredHeight(width: 440)
        row.setOpen(true)
        let expanded = row.preferredHeight(width: 440)
        let narrow = row.preferredHeight(width: 260)
        precondition(expanded > collapsed + 100, "展开事件应为完整说明分配高度")
        precondition(narrow >= expanded, "较窄的事件说明应继续换行")
        row.setOpen(false)
        precondition(abs(row.preferredHeight(width: 440) - collapsed) < 1, "收起事件应恢复标题行高度")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let store = try PerfStore(directory: directory.appendingPathComponent("history"))
            defer { store.close() }
            let initialVersion = store.eventsDataVersion()
            let recorded = store.recordEvent(key: "fixture", ts: 100, now: 100, cooldown: 0, kind: "cpu",
                title: "CPU", message: "Initial", value: 80, threshold: 70, processes: [], path: nil, appKey: nil, active: false)!
            let recordedVersion = store.eventsDataVersion()
            precondition(recordedVersion != initialVersion, "新增事件应使版本变化")
            store.updateEvent(id: recorded.id, ts: 101, value: 95, message: "Peak", processes: [])
            precondition(store.eventsDataVersion() != recordedVersion, "已有事件的峰值更新也应使版本变化")
            let unchanged = store.eventsDataVersion()
            precondition(unchanged == store.eventsDataVersion(), "未发生写入时应复用事件列表")
            func fixture(_ name: String, color: NSColor) throws -> String {
                let app = directory.appendingPathComponent(name + ".app")
                let resources = app.appendingPathComponent("Contents/Resources")
                try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
                let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIconFile": "Fixture.png"], format: .xml, options: 0)
                try info.write(to: app.appendingPathComponent("Contents/Info.plist"))
                let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8,
                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                // 明确写入 RGBA，避免 fixture 依赖 NSColor 到位图色彩空间的隐式转换。
                let rgb = color.usingColorSpace(.sRGB)!
                var pixel = [Int(rgb.redComponent * 255), Int(rgb.greenComponent * 255), Int(rgb.blueComponent * 255), 255]
                for x in 0..<4 { for y in 0..<4 { image.setPixel(&pixel, atX: x, y: y) } }
                try image.representation(using: .png, properties: [:])!.write(to: resources.appendingPathComponent("Fixture.png"))
                return app.path
            }
            let first = try fixture("First", color: .red)
            let second = try fixture("Second", color: .green)
            let cache = AppIconCache()
            let imageView = NSImageView()
            cache.load(into: imageView, forApp: first)
            cache.load(into: imageView, forApp: second)
            var firstLoaded = false, secondLoaded = false
            let firstImage = cache.icon(forApp: first) { _ in firstLoaded = true }
            let secondImage = cache.icon(forApp: second) { _ in secondLoaded = true }
            firstLoaded = firstLoaded || firstImage.representations.first is NSBitmapImageRep
            secondLoaded = secondLoaded || secondImage.representations.first is NSBitmapImageRep
            let deadline = Date().addingTimeInterval(30)
            while (!firstLoaded || !secondLoaded) && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            }
            precondition(firstLoaded && secondLoaded, "后台图标加载应完成")
            let bitmap = imageView.image?.representations.first as? NSBitmapImageRep
            let color = bitmap?.colorAt(x: 1, y: 1)?.usingColorSpace(.deviceRGB)
            precondition((color?.greenComponent ?? 0) > 0.9 && (color?.redComponent ?? 1) < 0.1,
                "复用视图应保留最新请求的图标")
        } catch {
            preconditionFailure("图标回归fixture创建失败 \(error)")
        }
    }

    private static func checkDefaultAlerts() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("macpulse-alerts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let store = try PerfStore(directory: directory)
            defer { store.close() }
            let engine = AlertEngine(store: store)
            var config = AlertConfig([:])
            precondition(config.temperatureC == 80 && config.cpuPercent == 90 && config.memoryLevel == 4,
                         "Fresh settings must alert at 80°C, 90% CPU and the 80% memory warning tier")
            precondition(AlertConfig(["alert_temperature_c": 85]).temperatureC == 85, "Explicit user thresholds must be retained")
            config.applicationsEnabled = false
            config.cooldownMinutes = 0
            engine.config = config
            var sample = Sample(t: 1000)
            sample.cpu = CPUSample(total: 90)
            sample.sensors = SensorSample(cpu: 80)
            sample.memory = MemorySample(pressure: 1, pressurePercent: 80)
            for stamp in [1000.0, 1010, 1020] {
                sample.t = stamp
                precondition(engine.evaluate(sample).isEmpty, "Brief peaks must wait for the 30-second alert duration")
            }
            sample.t = 1030
            let events = engine.evaluate(sample)
            precondition(Set(events.map(\.kind)) == ["cpu", "temperature", "memory_level"],
                         "All three numeric thresholds must produce events after 30 seconds")
            for event in events {
                precondition(EventNotification.wanted(event, config: [:]), "New alerts must be eligible for notifications by default")
                let content = EventNotification.content(for: event)
                precondition(!content.title.isEmpty && !content.body.isEmpty && content.eventID == event.id,
                             "Generated alerts must carry usable notification content and routing")
            }
            precondition(!EventNotification.wanted(events.first { $0.kind == "temperature" }!, config: ["notify_temperature": false]),
                         "Category switches must still suppress notifications")
            sample.t = 1040
            precondition(engine.evaluate(sample).isEmpty, "An ongoing abnormal condition must not send duplicate notifications")
            precondition(NotificationCategory.temperature.summary([:]).contains("80°C"), "Settings summaries must show the new default")
            precondition(NotificationCategory.memory.summary([:]).contains("80%"), "Memory summaries must show the numeric threshold")
        } catch { preconditionFailure("Alert fixture failed: \(error)") }
    }
}
