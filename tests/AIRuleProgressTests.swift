import AppKit

enum AIRuleProgressTests {
    static func run() throws {
        var lines = BackendJSONLines()
        let events = ["{\"event\":\"progress\",\"total\":121,\"uploaded\":60,\"analyzed\":0,\"batch\":1,\"batches\":3}",
                      "{\"event\":\"progress\",\"total\":121,\"uploaded\":60,\"analyzed\":60,\"batch\":1,\"batches\":3}"]
        let final = "{\"ok\":true,\"suggestions\":[],\"text\":\"中文结果\"}"
        let stream = Data((events.joined(separator: "\n") + "\n" + final).utf8)
        var received: [[String: Any]] = []
        for byte in stream { received += lines.append(Data([byte])) }
        received += lines.finish()
        precondition(received.count == 2, "Fragmented pipe data must emit each progress event once")
        let result = BackendResult(status: 0, output: lines.output)
        precondition(result.ok && result.json["text"] as? String == "中文结果", "UTF-8 fragments and a final line without newline must survive decoding")
        let submitted = RuleSuggestionProgress(received[0])
        precondition(submitted.uploaded == 60 && submitted.analyzed == 0 && submitted.total == 121,
                     "Submitted directories must remain distinct from completed analysis")
        precondition(submitted.text.contains("已上传 60") && submitted.text.contains("已分析 0"), "Both counters must appear in user-facing progress")
        let invalid = RuleSuggestionProgress(["total": 60, "uploaded": 99, "analyzed": -1, "batches": 1, "batch": 8])
        precondition(invalid.uploaded == 60 && invalid.analyzed == 0 && invalid.batch == 1, "Invalid progress values must remain bounded")
        let cancellation = BackendCancellation()
        cancellation.cancel()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        let launched = try cancellation.launch(process)
        precondition(!launched, "A cancelled request must not launch after the sheet closes")
        precondition(!process.isRunning, "Cancellation must leave the queued process unstarted")
        _ = NSApplication.shared
        let windowCount = NSApplication.shared.windows.count
        let originalAnalysis = CleanupRuleSuggestionsView.analyze
        AIAdvisor.shared.seed(configured: true, cache: [:])
        defer {
            CleanupRuleSuggestionsView.analyze = originalAnalysis
            AIAdvisor.shared.seed(configured: false, cache: [:])
        }
        var captions: [String] = []
        var complete: (([String: Any]) -> Void)?
        CleanupRuleSuggestionsView.analyze = { progress, _, completion in
            progress(["total": 121, "uploaded": 60, "analyzed": 0, "batch": 1, "batches": 3])
            complete = completion
        }
        let preview = CleanupRuleSuggestionsView(openAISettings: {}, onApplied: { _ in }, onProgress: { text, _ in
            if let text = text { captions.append(text) }
        })
        preview.start()
        precondition(preview.isRunning && preview.isHidden, "Analysis must leave the preview hidden while progress stays at the button")
        precondition(captions.last == "上传 60/121 · 分析 0/121", "The initiating button must receive both directory counts")
        precondition(NSApplication.shared.windows.count == windowCount, "Starting analysis must not create a window or sheet")
        complete?(["ok": true, "candidates": 121, "uploaded": 121, "analyzed": 121, "suggestions": []])
        precondition(!preview.isRunning && !preview.isHidden, "Completed analysis must reveal its result in the existing page")
        precondition(NSApplication.shared.windows.count == windowCount, "Showing the result must not create a window or sheet")
        print("AI rule progress decoding and cancellation tests passed")
    }
}
