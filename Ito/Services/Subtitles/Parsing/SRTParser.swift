import Foundation

/// Parses SubRip (.srt) text. Tolerates an index line before each timing, `.` or `,` as the millisecond separator,
/// and a missing hour field. Text after a blank line without its own timing stays with the cue above it.
nonisolated enum SRTParser {
    static func parse(_ text: String) -> SubtitleDocument {
        let lines = text
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }

        var pending: [PendingCue] = []
        var activeIndex: Int?
        for (index, line) in lines.enumerated() {
            if line.isEmpty { continue }
            if line.contains("-->") {
                if let timing = timing(in: line) {
                    pending.append(PendingCue(start: timing.start, end: timing.end))
                    activeIndex = pending.count - 1
                } else {
                    activeIndex = nil
                }
                continue
            }
            let next = index + 1 < lines.count ? lines[index + 1] : nil
            if isIndexLine(line, next: next) { continue }
            guard let active = activeIndex else { continue }
            pending[active].append(line)
        }

        let cues = pending
            .enumerated()
            .sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }
            .compactMap { $0.element.cue() }
        return SubtitleDocument(format: .srt, playResolution: nil, styles: [:], cues: cues)
    }

    private struct PendingCue {
        let start: Double
        let end: Double
        var builder = SubtitleRunBuilder()
        var alignment: Int?

        init(start: Double, end: Double) {
            self.start = start
            self.end = end
        }

        mutating func append(_ line: String) {
            if builder.hasContent { builder.newline() }
            SRTParser.appendLine(line, to: &builder, alignment: &alignment)
        }

        func cue() -> SubtitleDocumentCue? {
            guard end > start else { return nil }
            var runBuilder = builder
            let runs = runBuilder.finish()
            guard runs.contains(where: { !$0.text.allSatisfy(\.isWhitespace) }) else { return nil }
            return SubtitleDocumentCue(
                start: start,
                end: end,
                runs: runs,
                alignment: alignment ?? 2,
                styleName: nil,
                layer: 0,
                position: nil,
                isDrawing: false
            )
        }
    }

    private static func isIndexLine(_ line: String, next: String?) -> Bool {
        guard !line.isEmpty, line.allSatisfy(\.isNumber), let next else { return false }
        return next.contains("-->") && timing(in: next) != nil
    }

    private static func timing(in line: String) -> (start: Double, end: Double)? {
        let parts = line.components(separatedBy: "-->")
        guard parts.count == 2,
              let start = time(parts[0].trimmingCharacters(in: .whitespaces)),
              let endToken = parts[1].trimmingCharacters(in: .whitespaces).split(separator: " ").first,
              let end = time(String(endToken))
        else { return nil }
        return (start, end)
    }

    /// Parses `[HH:]MM:SS[,.]mmm`.
    private static func time(_ raw: String) -> Double? {
        let normalized = raw.replacingOccurrences(of: ",", with: ".")
        let parts = normalized.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        let values = parts.compactMap { Double($0) }
        guard values.count == parts.count, values.allSatisfy({ $0 >= 0 }) else { return nil }
        if values.count == 2 { return values[0] * 60 + values[1] }
        return values[0] * 3600 + values[1] * 60 + values[2]
    }

    private static func appendLine(_ line: String, to builder: inout SubtitleRunBuilder, alignment: inout Int?) {
        var index = line.startIndex
        // Once a delimiter has no closer after some position, none exists after any later position.
        // Remembering that keeps the scan linear on lines with many unclosed delimiters.
        var angleCloserMayExist = true
        var braceCloserMayExist = true
        while index < line.endIndex {
            let character = line[index]
            if character == "<", angleCloserMayExist {
                if let close = line[index...].firstIndex(of: ">") {
                    applyHTMLTag(line[line.index(after: index)..<close], to: &builder)
                    index = line.index(after: close)
                    continue
                }
                angleCloserMayExist = false
            }
            if character == "{", braceCloserMayExist {
                if let close = line[index...].firstIndex(of: "}") {
                    if alignment == nil, let value = alignmentOverride(in: line[index...close]) {
                        alignment = value
                    }
                    index = line.index(after: close)
                    continue
                }
                braceCloserMayExist = false
            }
            builder.append(character)
            index = line.index(after: index)
        }
    }

    /// Applies `<i>`, `<b>`, `<u>` and their closing forms. Every other tag, such as `<font>`, is dropped.
    private static func applyHTMLTag(_ tag: Substring, to builder: inout SubtitleRunBuilder) {
        let body = tag.trimmingCharacters(in: .whitespaces)
        let isClosing = body.hasPrefix("/")
        let name = body.drop(while: { $0 == "/" }).prefix(while: \.isLetter).lowercased()
        var style = builder.style
        switch name {
        case "i": style.isItalic = !isClosing
        case "b": style.isBold = !isClosing
        case "u": style.isUnderlined = !isClosing
        default: return
        }
        builder.setStyle(style)
    }

    /// Reads `\anN` from a `{...}` override block.
    private static func alignmentOverride(in block: Substring) -> Int? {
        guard let range = block.range(of: "\\an") else { return nil }
        let digits = block[range.upperBound...].prefix(while: \.isNumber)
        guard let value = Int(digits), (1...9).contains(value) else { return nil }
        return value
    }
}
