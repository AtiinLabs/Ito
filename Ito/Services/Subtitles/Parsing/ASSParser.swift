import CoreGraphics
import Foundation

/// Parses Advanced SubStation (.ass) and SubStation (.ssa) text into a `SubtitleDocument`.
/// Reads `[Script Info]`, `[V4+ Styles]` / `[V4 Styles]` and `[Events]` by their `Format:` lines and keeps
/// the override tags that change text style, alignment, position, and drawings.
nonisolated enum ASSParser {
    /// SSA alignment values use a different layout from the numpad values ASS uses.
    private static let legacyAlignment: [Int: Int] = [
        1: 1, 2: 2, 3: 3, 5: 7, 6: 8, 7: 9, 9: 4, 10: 5, 11: 6
    ]

    static func parse(_ text: String, format: SubtitleFormat = .ass) -> SubtitleDocument {
        let isLegacy = format == .ssa
        var section = ""
        var playWidth: Double?
        var playHeight: Double?
        var wrapStyle = 0
        var styleFormat: [String] = []
        var eventFormat: [String] = []
        var styles: [String: SubtitleAuthorStyle] = [:]
        var events: [SubtitleDocumentCue] = []

        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix(";") { continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                section = line.lowercased()
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)

            switch section {
            case "[script info]":
                switch key {
                case "playresx": playWidth = Double(value)
                case "playresy": playHeight = Double(value)
                case "wrapstyle": wrapStyle = Int(value) ?? 0
                default: break
                }
            case "[v4+ styles]", "[v4 styles]":
                if key == "format" {
                    styleFormat = formatNames(value)
                } else if key == "style",
                          let style = makeStyle(value, format: styleFormat, isLegacy: isLegacy) {
                    styles[style.name] = style
                }
            case "[events]":
                if key == "format" {
                    eventFormat = formatNames(value)
                } else if key == "dialogue",
                          let cue = makeCue(
                              value,
                              format: eventFormat,
                              styles: styles,
                              wrapStyle: wrapStyle,
                              isLegacy: isLegacy
                          ) {
                    events.append(cue)
                }
            default:
                break
            }
        }

        let resolution: CGSize?
        if let playWidth, let playHeight, playWidth > 0, playHeight > 0 {
            resolution = CGSize(width: playWidth, height: playHeight)
        } else {
            resolution = nil
        }
        return SubtitleDocument(
            format: format,
            playResolution: resolution,
            styles: styles,
            cues: events.enumerated()
                .sorted { ($0.element.start, $0.element.layer, $0.offset) < ($1.element.start, $1.element.layer, $1.offset) }
                .map(\.element)
        )
    }

    // MARK: - Sections

    private static func formatNames(_ value: String) -> [String] {
        value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
    }

    private static func fields(_ value: String, format: [String]) -> [String: String]? {
        guard !format.isEmpty else { return nil }
        let parts = value.split(separator: ",", maxSplits: format.count - 1, omittingEmptySubsequences: false)
        guard parts.count == format.count else { return nil }
        var result: [String: String] = [:]
        for (name, part) in zip(format, parts) {
            result[name] = part.trimmingCharacters(in: .whitespaces)
        }
        return result
    }

    private static func makeStyle(_ value: String, format: [String], isLegacy: Bool) -> SubtitleAuthorStyle? {
        guard let row = fields(value, format: format), let name = row["name"] else { return nil }
        let alignment = Int(row["alignment"] ?? "") ?? 2
        return SubtitleAuthorStyle(
            name: name,
            fontName: row["fontname"] ?? "",
            fontSize: Double(row["fontsize"] ?? "") ?? 0,
            isBold: flag(row["bold"]),
            isItalic: flag(row["italic"]),
            isUnderlined: flag(row["underline"]),
            primaryColor: color(row["primarycolour"]),
            outlineColor: color(row["outlinecolour"]),
            backColor: color(row["backcolour"]),
            alignment: isLegacy ? (legacyAlignment[alignment] ?? 2) : alignment
        )
    }

    private static func makeCue(
        _ value: String,
        format: [String],
        styles: [String: SubtitleAuthorStyle],
        wrapStyle: Int,
        isLegacy: Bool
    ) -> SubtitleDocumentCue? {
        guard let row = fields(value, format: format),
              let start = time(row["start"]),
              let end = time(row["end"]),
              end > start,
              let rawText = row["text"]
        else { return nil }

        let styleName = row["style"]
        let base = styleName.flatMap { styles[$0] }
        var state = CueState(
            builder: SubtitleRunBuilder(style: runStyle(for: base)),
            base: base,
            styles: styles,
            alignment: base?.alignment ?? 2,
            wrapStyle: wrapStyle,
            isLegacy: isLegacy
        )
        parseText(Substring(rawText), into: &state)
        let runs = state.builder.finish()
        let hasText = runs.contains { !$0.text.allSatisfy(\.isWhitespace) }
        guard hasText || state.isDrawing else { return nil }

        return SubtitleDocumentCue(
            start: start,
            end: end,
            runs: runs,
            alignment: state.alignment,
            styleName: styleName,
            layer: Int(row["layer"] ?? "") ?? 0,
            position: state.position,
            isDrawing: state.isDrawing
        )
    }

    // MARK: - Text and overrides

    private struct CueState {
        var builder: SubtitleRunBuilder
        let base: SubtitleAuthorStyle?
        let styles: [String: SubtitleAuthorStyle]
        var alignment: Int
        var position: CGPoint?
        var isDrawing = false
        var drawingMode = false
        let wrapStyle: Int
        let isLegacy: Bool

        init(
            builder: SubtitleRunBuilder,
            base: SubtitleAuthorStyle?,
            styles: [String: SubtitleAuthorStyle],
            alignment: Int,
            wrapStyle: Int,
            isLegacy: Bool
        ) {
            self.builder = builder
            self.base = base
            self.styles = styles
            self.alignment = alignment
            self.wrapStyle = wrapStyle
            self.isLegacy = isLegacy
        }
    }

    private static func parseText(_ text: Substring, into state: inout CueState) {
        var index = text.startIndex
        // Once a "{" has no "}" after some position, none exists after any later position.
        // Remembering that keeps the scan linear on lines with many unclosed braces.
        var braceCloserMayExist = true
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            if character == "{", braceCloserMayExist {
                if let close = text[next...].firstIndex(of: "}") {
                    applyOverrides(text[next..<close], into: &state)
                    index = text.index(after: close)
                    continue
                }
                braceCloserMayExist = false
            }
            if character == "\\", next < text.endIndex {
                let escaped = text[next]
                let after = text.index(after: next)
                switch escaped {
                case "N":
                    state.builder.newline()
                    index = after
                    continue
                case "n":
                    if state.wrapStyle == 2 {
                        state.builder.newline()
                    } else {
                        state.builder.append(" ")
                    }
                    index = after
                    continue
                case "h":
                    state.builder.append("\u{00A0}")
                    index = after
                    continue
                default:
                    break
                }
            }
            if state.drawingMode {
                state.isDrawing = true
            } else {
                state.builder.append(character)
            }
            index = next
        }
    }

    private static func applyOverrides(_ block: Substring, into state: inout CueState) {
        for token in block.split(separator: "\\") {
            let tag = token.trimmingCharacters(in: .whitespaces)
            guard !tag.isEmpty else { continue }
            applyTag(tag, into: &state)
        }
    }

    private static func applyTag(_ tag: String, into state: inout CueState) {
        var style = state.builder.style
        if tag.hasPrefix("pos(") {
            state.position = point(tag)
        } else if tag.hasPrefix("an") {
            if let value = Int(tag.dropFirst(2)), (1...9).contains(value) { state.alignment = value }
        } else if tag.hasPrefix("a"), let value = Int(tag.dropFirst()), state.isLegacy {
            state.alignment = legacyAlignment[value] ?? state.alignment
        } else if tag.hasPrefix("i"), isFlagTag(tag) {
            style.isItalic = flagValue(tag.dropFirst())
        } else if tag.hasPrefix("b"), isFlagTag(tag) {
            style.isBold = weightIsBold(tag.dropFirst())
        } else if tag.hasPrefix("u"), isFlagTag(tag) {
            style.isUnderlined = flagValue(tag.dropFirst())
        } else if tag.hasPrefix("p"), isFlagTag(tag) {
            let value = Int(tag.dropFirst()) ?? 0
            state.drawingMode = value > 0
        } else if tag.hasPrefix("r") {
            let name = String(tag.dropFirst())
            let target = name.isEmpty ? state.base : state.styles[name]
            state.builder.setStyle(runStyle(for: target))
            return
        } else if tag.hasPrefix("1c&") || tag.hasPrefix("c&") {
            let hex = tag.hasPrefix("1c") ? tag.dropFirst(2) : tag.dropFirst(1)
            style.color = color(String(hex))
        } else {
            return
        }
        state.builder.setStyle(style)
    }

    /// `\i`, `\b`, `\u`, `\p` take a bare or numeric argument. Anything else (`\bord`, `\blur`, `\iclip`) is a different tag.
    private static func isFlagTag(_ tag: String) -> Bool {
        let argument = tag.dropFirst()
        return argument.isEmpty || argument.allSatisfy(\.isNumber)
    }

    private static func runStyle(for style: SubtitleAuthorStyle?) -> SubtitleRunStyle {
        SubtitleRunStyle(
            isItalic: style?.isItalic ?? false,
            isBold: style?.isBold ?? false,
            isUnderlined: style?.isUnderlined ?? false,
            color: style?.primaryColor
        )
    }

    /// ASS style flags: -1 or any non-zero value is on.
    private static func flag(_ value: String?) -> Bool {
        (Int(value ?? "") ?? 0) != 0
    }

    private static func flagValue(_ value: Substring) -> Bool {
        value == "1"
    }

    /// `\b1` is bold, `\b0` is not, and `\bN` with N >= 600 is bold.
    private static func weightIsBold(_ value: Substring) -> Bool {
        guard let weight = Int(value) else { return false }
        return weight == 1 || weight >= 600
    }

    /// Parses `&HAABBGGRR&`, `&HBBGGRR&`, or the same without the trailing ampersand. The alpha byte is inverted.
    private static func color(_ raw: String?) -> VTTColor? {
        guard var hex = raw?.trimmingCharacters(in: .whitespaces) else { return nil }
        if hex.hasPrefix("&H") || hex.hasPrefix("&h") { hex.removeFirst(2) }
        hex = hex.trimmingCharacters(in: CharacterSet(charactersIn: "&"))
        guard let value = UInt32(hex, radix: 16) else { return nil }
        let hasAlpha = hex.count > 6
        let alphaByte = hasAlpha ? (value >> 24) & 0xFF : 0
        return VTTColor(
            red: Double(value & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double((value >> 16) & 0xFF) / 255,
            alpha: 1 - Double(alphaByte) / 255
        )
    }

    /// Parses `\pos(x,y)`.
    private static func point(_ tag: String) -> CGPoint? {
        let inner = tag.dropFirst(4).prefix(while: { $0 != ")" })
        let parts = inner.split(separator: ",")
        guard parts.count == 2,
              let x = Double(parts[0].trimmingCharacters(in: .whitespaces)),
              let y = Double(parts[1].trimmingCharacters(in: .whitespaces))
        else { return nil }
        return CGPoint(x: x, y: y)
    }

    /// Parses `H:MM:SS.cc`.
    private static func time(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]),
              hours >= 0, minutes >= 0, seconds >= 0
        else { return nil }
        return hours * 3600 + minutes * 60 + seconds
    }
}
