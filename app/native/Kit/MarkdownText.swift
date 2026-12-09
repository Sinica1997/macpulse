// GitHub Release Markdown 的原生富文本排版。

import AppKit

/// Markdown 专用的多行文字。不报告自然宽度，避免长链接把设置窗口撑宽。
final class MarkdownTextView: NSView {
    private let textView = NSTextView(frame: .zero)
    private var measuredWidth: CGFloat = 0

    init(_ text: NSAttributedString = NSAttributedString()) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.importsGraphics = false
        textView.drawsBackground = false
        textView.focusRingType = .none
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.heightTracksTextView = false
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textView)
        textView.pin(to: self)
        set(text)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var stringValue: String { textView.string }
    var attributedStringValue: NSAttributedString {
        textView.textStorage.map { NSAttributedString(attributedString: $0) } ?? NSAttributedString()
    }

    func set(_ text: NSAttributedString) {
        guard attributedStringValue != text else { return }
        textView.textStorage?.setAttributedString(text)
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: NSSize {
        let width = bounds.width > 1 ? bounds.width : 360
        textView.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        if let layout = textView.layoutManager, let container = textView.textContainer { layout.ensureLayout(for: container) }
        let height = textView.layoutManager.flatMap { layout in textView.textContainer.map { layout.usedRect(for: $0).height } } ?? 0
        return NSSize(width: NSView.noIntrinsicMetric, height: ceil(height))
    }

    override func layout() {
        super.layout()
        if abs(bounds.width - measuredWidth) > 0.5 {
            measuredWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
    }
}

enum MarkdownText {
    static func releaseNotes(version: String, markdown: String?, baseURL: URL?) -> NSAttributedString {
        let output = NSMutableAttributedString()
        appendBlock("MacPulse \(version)", to: output, font: Theme.font(15, .semibold), color: Theme.ink,
                    spacing: 14, baseURL: baseURL)

        let source = markdown?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !source.isEmpty else {
            appendBlock("发布说明请前往 GitHub 查看。", to: output, font: Theme.font(12.5), color: Theme.ink2,
                        spacing: 0, baseURL: baseURL)
            return output
        }

        let lines = source.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var paragraph: [String] = []
        var code: [String] = []
        var fence: Character?

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            appendBlock(paragraph.joined(separator: " "), to: output, font: Theme.font(12.5), color: Theme.ink2,
                        spacing: 9, baseURL: baseURL)
            paragraph.removeAll(keepingCapacity: true)
        }

        func flushCode() {
            guard !code.isEmpty else { return }
            let style = paragraphStyle(spacing: 10, lineSpacing: 3)
            style.firstLineHeadIndent = 10
            style.headIndent = 10
            style.tailIndent = -10
            append(code.joined(separator: "\n"), to: output, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular),
                .foregroundColor: Theme.ink2,
                .backgroundColor: Theme.track,
                .paragraphStyle: style,
            ])
            code.removeAll(keepingCapacity: true)
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let activeFence = fence {
                if trimmed.count >= 3 && trimmed.allSatisfy({ $0 == activeFence }) {
                    flushCode()
                    fence = nil
                } else {
                    code.append(line)
                }
                continue
            }
            if let marker = trimmed.first, (marker == "`" || marker == "~"),
               trimmed.prefix(3).allSatisfy({ $0 == marker }), trimmed.count >= 3 {
                flushParagraph()
                fence = marker
                continue
            }
            if trimmed.isEmpty {
                flushParagraph()
                continue
            }
            if let heading = capture(line, pattern: #"^\s{0,3}(#{1,6})\s+(.+?)\s*#*\s*$"#) {
                flushParagraph()
                let level = heading[0].count
                let size: CGFloat = level == 1 ? 17 : level == 2 ? 15 : level == 3 ? 13.5 : 12.5
                appendBlock(heading[1], to: output, font: Theme.font(size, .semibold), color: Theme.ink,
                            spacing: level <= 2 ? 10 : 7, baseURL: baseURL)
                continue
            }
            if let item = capture(line, pattern: #"^(\s*)[-+*]\s+(.+)$"#) {
                flushParagraph()
                appendListItem(item[1], marker: "•", indent: item[0].count, to: output, baseURL: baseURL)
                continue
            }
            if let item = capture(line, pattern: #"^(\s*)(\d+)[.)]\s+(.+)$"#) {
                flushParagraph()
                appendListItem(item[2], marker: item[1] + ".", indent: item[0].count, to: output, baseURL: baseURL)
                continue
            }
            if let quote = capture(line, pattern: #"^\s*>\s?(.*)$"#) {
                flushParagraph()
                let style = paragraphStyle(spacing: 9, lineSpacing: 2)
                style.firstLineHeadIndent = 8
                style.headIndent = 20
                appendInline("▎  " + quote[0], to: output, font: Theme.font(12.5), color: Theme.muted,
                             paragraphStyle: style, baseURL: baseURL)
                finishBlock(output)
                continue
            }
            if trimmed.range(of: #"^([-*_])(?:\s*\1){2,}$"#, options: .regularExpression) != nil {
                flushParagraph()
                append("────────────", to: output, attributes: [
                    .font: Theme.font(10), .foregroundColor: Theme.border,
                    .paragraphStyle: paragraphStyle(spacing: 9),
                ])
                finishBlock(output)
                continue
            }
            paragraph.append(trimmed)
        }
        flushParagraph()
        flushCode()
        if output.string.hasSuffix("\n") { output.deleteCharacters(in: NSRange(location: output.length - 1, length: 1)) }
        return output
    }

    private static func appendListItem(_ text: String, marker: String, indent: Int,
                                       to output: NSMutableAttributedString, baseURL: URL?) {
        let level = CGFloat(min(indent / 2, 4))
        let markerIndent = level * 16
        let contentIndent = markerIndent + 20
        let style = paragraphStyle(spacing: 4, lineSpacing: 2)
        style.firstLineHeadIndent = markerIndent
        style.headIndent = contentIndent
        style.tabStops = [NSTextTab(textAlignment: .left, location: contentIndent)]
        appendInline(marker + "\t" + text, to: output, font: Theme.font(12.5), color: Theme.ink2,
                     paragraphStyle: style, baseURL: baseURL)
        finishBlock(output)
    }

    private static func appendBlock(_ text: String, to output: NSMutableAttributedString, font: NSFont,
                                    color: NSColor, spacing: CGFloat, baseURL: URL?) {
        appendInline(text, to: output, font: font, color: color,
                     paragraphStyle: paragraphStyle(spacing: spacing, lineSpacing: 2), baseURL: baseURL)
        finishBlock(output)
    }

    private static func paragraphStyle(spacing: CGFloat, lineSpacing: CGFloat = 0) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        style.lineSpacing = lineSpacing
        style.paragraphSpacing = spacing
        return style
    }

    private static func finishBlock(_ output: NSMutableAttributedString) {
        output.append(NSAttributedString(string: "\n"))
    }

    private static func appendInline(_ source: String, to output: NSMutableAttributedString, font: NSFont,
                                     color: NSColor, paragraphStyle: NSParagraphStyle, baseURL: URL?) {
        let text = NSMutableAttributedString(string: source, attributes: [
            .font: font, .foregroundColor: color, .paragraphStyle: paragraphStyle,
        ])
        replaceLinks(in: text, pattern: #"!\[([^\]]*)\]\(([^\s)]+)(?:\s+[\"'][^\"']*[\"'])?\)"#,
                     image: true, baseURL: baseURL)
        replaceLinks(in: text, pattern: #"(?<!!)\[([^\]]+)\]\(([^\s)]+)(?:\s+[\"'][^\"']*[\"'])?\)"#,
                     image: false, baseURL: baseURL)
        styleDelimited(in: text, pattern: #"`([^`\n]+)`"#, trait: nil, code: true)
        styleDelimited(in: text, pattern: #"\*\*([^*\n]+)\*\*|__([^_\n]+)__"#, trait: .boldFontMask)
        styleDelimited(in: text, pattern: #"~~([^~\n]+)~~"#, trait: nil, strike: true)
        styleDelimited(in: text, pattern: #"(?<!\*)\*([^*\n]+)\*(?!\*)|(?<![\p{L}\p{N}_])_([^_\n]+)_(?![\p{L}\p{N}_])"#,
                       trait: .italicFontMask)
        addAutomaticLinks(to: text)
        output.append(text)
    }

    private static func replaceLinks(in text: NSMutableAttributedString, pattern: String, image: Bool, baseURL: URL?) {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return }
        let matches = expression.matches(in: text.string, range: NSRange(location: 0, length: text.length))
        for match in matches.reversed() {
            guard match.numberOfRanges == 3,
                  let labelRange = Range(match.range(at: 1), in: text.string),
                  let targetRange = Range(match.range(at: 2), in: text.string) else { continue }
            let label = String(text.string[labelRange])
            let target = String(text.string[targetRange])
            var attributes = text.attributes(at: match.range.location, effectiveRange: nil)
            let resolved = URL(string: target, relativeTo: baseURL)?.absoluteURL
            if let resolved, ["http", "https"].contains(resolved.scheme?.lowercased() ?? "") {
                attributes[.link] = resolved
                attributes[.foregroundColor] = Theme.accent
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            let visible = image ? (label.isEmpty ? "图片" : "图片：" + label) : label
            text.replaceCharacters(in: match.range, with: NSAttributedString(string: visible, attributes: attributes))
        }
    }

    private static func styleDelimited(in text: NSMutableAttributedString, pattern: String,
                                       trait: NSFontTraitMask?, code: Bool = false, strike: Bool = false) {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return }
        let matches = expression.matches(in: text.string, range: NSRange(location: 0, length: text.length))
        for match in matches.reversed() {
            let contentRange = (1..<match.numberOfRanges).map { match.range(at: $0) }.first { $0.location != NSNotFound }
            guard let contentRange else { continue }
            let content = NSMutableAttributedString(attributedString: text.attributedSubstring(from: contentRange))
            let whole = NSRange(location: 0, length: content.length)
            if code {
                content.addAttributes([.font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular),
                                       .foregroundColor: Theme.ink, .backgroundColor: Theme.track], range: whole)
            } else if strike {
                content.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: whole)
            } else if let trait {
                content.enumerateAttribute(.font, in: whole) { value, range, _ in
                    guard let font = value as? NSFont else { return }
                    content.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: trait), range: range)
                }
            }
            text.replaceCharacters(in: match.range, with: content)
        }
    }

    private static func addAutomaticLinks(to text: NSMutableAttributedString) {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return }
        let range = NSRange(location: 0, length: text.length)
        for match in detector.matches(in: text.string, range: range) {
            guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  text.attribute(.link, at: match.range.location, effectiveRange: nil) == nil else { continue }
            text.addAttributes([.link: url, .foregroundColor: Theme.accent,
                                .underlineStyle: NSUnderlineStyle.single.rawValue], range: match.range)
        }
    }

    private static func append(_ string: String, to output: NSMutableAttributedString,
                               attributes: [NSAttributedString.Key: Any]) {
        output.append(NSAttributedString(string: string, attributes: attributes))
    }

    private static func capture(_ string: String, pattern: String) -> [String]? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)),
              match.range.location == 0, match.range.length == string.utf16.count else { return nil }
        return (1..<match.numberOfRanges).compactMap { index in
            guard let range = Range(match.range(at: index), in: string) else { return nil }
            return String(string[range])
        }
    }
}
