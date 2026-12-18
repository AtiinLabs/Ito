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
                              context: CueContext(
                                  format: eventFormat,
                                  styles: styles,
                                  wrapStyle: wrapStyle,
                                  isLegacy: isLegacy,
                                  resolution: playResolution(width: playWidth, height: playHeight)
                              )
                          ) {
                    events.append(cue)
                }
            default:
                break
            }
        }

        return SubtitleDocument(
            format: format,
            playResolution: playResolution(width: playWidth, height: playHeight),
            styles: styles,
            cues: events.enumerated()
                .sorted { ($0.element.start, $0.element.layer, $0.offset) < ($1.element.start, $1.element.layer, $1.offset) }
                .map(\.element)
        )
    }

    /// The script's PlayRes. Both axes absent gives 384x288. A single absent axis is derived at 4:3 from the other.
    private static func playResolution(width: Double?, height: Double?) -> CGSize {
        let validWidth = width.flatMap { $0 > 0 ? $0 : nil }
        let validHeight = height.flatMap { $0 > 0 ? $0 : nil }
        switch (validWidth, validHeight) {
        case let (width?, height?):
            return CGSize(width: width, height: height)
        case let (width?, nil):
            return CGSize(width: width, height: width * 3 / 4)
        case let (nil, height?):
            return CGSize(width: height * 4 / 3, height: height)
        case (nil, nil):
            return CGSize(width: 384, height: 288)
        }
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
            alignment: isLegacy ? (legacyAlignment[alignment] ?? 2) : alignment,
            outlineWidth: number(row, "outline", 2),
            shadowDistance: number(row, "shadow", 1),
            scaleX: number(row, "scalex", 100),
            scaleY: number(row, "scaley", 100),
            angle: number(row, "angle", 0),
            marginLeft: number(row, "marginl", 10),
            marginRight: number(row, "marginr", 10),
            marginVertical: number(row, "marginv", 20)
        )
    }

    private static func number(_ row: [String: String], _ key: String, _ fallback: Double) -> Double {
        Double(row[key] ?? "") ?? fallback
    }

    /// What every dialogue line needs from the script header and styles.
    private struct CueContext {
        let format: [String]
        let styles: [String: SubtitleAuthorStyle]
        let wrapStyle: Int
        let isLegacy: Bool
        let resolution: CGSize
    }

    private static func makeCue(_ value: String, context: CueContext) -> SubtitleDocumentCue? {
        guard let row = fields(value, format: context.format),
              let start = time(row["start"]),
              let end = time(row["end"]),
              end > start,
              let rawText = row["text"]
        else { return nil }

        let styleName = row["style"]
        let base = styleName.flatMap { context.styles[$0] }
        var state = CueState(
            builder: SubtitleRunBuilder(style: runStyle(for: base)),
            base: base,
            styles: context.styles,
            alignment: base?.alignment ?? 2,
            wrapStyle: context.wrapStyle,
            isLegacy: context.isLegacy
        )
        parseText(Substring(rawText), into: &state)
        flushDrawingText(into: &state)
        let text = state.builder.finish()
        let hasText = text.contains { !$0.text.allSatisfy(\.isWhitespace) }
        let drawing = makeDrawing(state, row: row, resolution: context.resolution)
        guard hasText || drawing != nil else { return nil }

        return SubtitleDocumentCue(
            start: start,
            end: end,
            runs: hasText ? text : [],
            alignment: state.alignment,
            styleName: styleName,
            layer: Int(row["layer"] ?? "") ?? 0,
            position: state.position,
            drawing: drawing
        )
    }

    /// Builds the drawing from the final cue state. nil when no `\p` segment produced geometry.
    private static func makeDrawing(
        _ state: CueState,
        row: [String: String],
        resolution: CGSize
    ) -> SubtitleDrawing? {
        let commands = state.drawing.commands
        guard !commands.isEmpty else { return nil }
        let drawing = state.drawing
        return SubtitleDrawing(
            commands: commands,
            playResolution: resolution,
            position: state.position,
            alignment: state.alignment,
            margins: margins(row, base: state.base),
            scale: CGSize(width: drawing.scaleX / 100, height: drawing.scaleY / 100),
            rotationDegrees: drawing.rotationDegrees,
            rotationOrigin: state.rotationOrigin,
            baselineOffset: drawing.baselineOffset,
            fill: rgba(drawing.fill),
            outline: drawing.outlineWidth > 0 ? rgba(drawing.outline) : nil,
            outlineWidth: drawing.outlineWidth,
            shadow: drawing.shadowOffset != 0 ? rgba(drawing.shadow) : nil,
            shadowOffset: drawing.shadowOffset
        )
    }

    /// Dialogue margins override the style's when non-zero. A zero margin falls back to the style.
    private static func margins(_ row: [String: String], base: SubtitleAuthorStyle?) -> SubtitleDrawing.Margins {
        SubtitleDrawing.Margins(
            left: CGFloat(nonZero(row["marginl"]) ?? base?.marginLeft ?? 10),
            right: CGFloat(nonZero(row["marginr"]) ?? base?.marginRight ?? 10),
            vertical: CGFloat(nonZero(row["marginv"]) ?? base?.marginVertical ?? 20)
        )
    }

    private static func nonZero(_ raw: String?) -> Double? {
        guard let value = Double(raw ?? ""), value != 0 else { return nil }
        return value
    }

    // MARK: - Text and overrides

    private struct CueState {
        var builder: SubtitleRunBuilder
        let base: SubtitleAuthorStyle?
        let styles: [String: SubtitleAuthorStyle]
        var alignment: Int
        var position: CGPoint?
        var rotationOrigin: CGPoint?
        var drawing: DrawingState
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
            drawing = DrawingState(base: base)
        }
    }

    /// Drawing-mode state. Colours are kept as `VTTColor` so alpha tags can change them independently.
    private struct DrawingState {
        /// The `\p` level. 0 is text; n > 0 divides coordinates by 2^(n-1).
        var level = 0
        /// Drawing text of the current `\p` segment, parsed when the level changes or the cue ends.
        var text = ""
        var commands: [SubtitleDrawing.Command] = []
        var scaleX: Double
        var scaleY: Double
        var rotationDegrees: Double
        var baselineOffset = 0.0
        var fill: VTTColor
        var outline: VTTColor
        var shadow: VTTColor
        var outlineWidth: Double
        var shadowOffset: Double

        init(base: SubtitleAuthorStyle?) {
            scaleX = base?.scaleX ?? 100
            scaleY = base?.scaleY ?? 100
            rotationDegrees = base?.angle ?? 0
            fill = base?.primaryColor ?? VTTColor(red: 1, green: 1, blue: 1, alpha: 1)
            outline = base?.outlineColor ?? VTTColor(red: 0, green: 0, blue: 0, alpha: 1)
            shadow = base?.backColor ?? VTTColor(red: 0, green: 0, blue: 0, alpha: 1)
            outlineWidth = base?.outlineWidth ?? 2
            shadowOffset = base?.shadowDistance ?? 1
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
            // Escapes are text, not drawing, so they are only read outside drawing mode.
            if character == "\\", next < text.endIndex, state.drawing.level == 0 {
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
            if state.drawing.level > 0 {
                state.drawing.text.append(character)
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
        if applyLayoutTag(tag, into: &state) { return }
        if applyStyleTag(tag, into: &state) { return }
        if applyColorTag(tag, into: &state) { return }
        if applyAlphaTag(tag, into: &state) { return }
        applyDrawingTag(tag, into: &state)
    }

    /// `\pos`, `\move`, `\org`, `\an`, and the legacy SSA `\a`.
    private static func applyLayoutTag(_ tag: String, into state: inout CueState) -> Bool {
        if tag.hasPrefix("pos(") {
            state.position = point(tag, prefix: "pos(", counts: [2])
        } else if tag.hasPrefix("move(") {
            state.position = point(tag, prefix: "move(", counts: [4, 6])
        } else if tag.hasPrefix("org(") {
            state.rotationOrigin = point(tag, prefix: "org(", counts: [2])
        } else if tag.hasPrefix("an"), let value = Int(tag.dropFirst(2)), (1...9).contains(value) {
            state.alignment = value
        } else if state.isLegacy, tag.hasPrefix("a"), let value = Int(tag.dropFirst()) {
            state.alignment = legacyAlignment[value] ?? state.alignment
        } else {
            return false
        }
        return true
    }

    /// `\i`, `\b`, `\u`, `\r`. These change the text run style only.
    private static func applyStyleTag(_ tag: String, into state: inout CueState) -> Bool {
        var style = state.builder.style
        if tag.hasPrefix("i"), isFlagTag(tag) {
            style.isItalic = flagValue(tag.dropFirst())
        } else if tag.hasPrefix("b"), isFlagTag(tag) {
            style.isBold = weightIsBold(tag.dropFirst())
        } else if tag.hasPrefix("u"), isFlagTag(tag) {
            style.isUnderlined = flagValue(tag.dropFirst())
        } else if tag.hasPrefix("r") {
            let name = String(tag.dropFirst())
            let target = name.isEmpty ? state.base : state.styles[name]
            state.builder.setStyle(runStyle(for: target))
            return true
        } else {
            return false
        }
        state.builder.setStyle(style)
        return true
    }

    /// `\1c`, `\c` (text colour, also the drawing fill), `\3c` and `\4c` (drawing outline and shadow).
    private static func applyColorTag(_ tag: String, into state: inout CueState) -> Bool {
        if let raw = colorValue(tag, "1c") ?? colorValue(tag, "c") {
            let parsed = color(raw)
            var style = state.builder.style
            style.color = parsed
            state.builder.setStyle(style)
            if let parsed {
                state.drawing.fill = withRGB(state.drawing.fill, parsed)
            }
        } else if let raw = colorValue(tag, "3c") {
            if let parsed = color(raw) {
                state.drawing.outline = withRGB(state.drawing.outline, parsed)
            }
        } else if let raw = colorValue(tag, "4c") {
            if let parsed = color(raw) {
                state.drawing.shadow = withRGB(state.drawing.shadow, parsed)
            }
        } else {
            return false
        }
        return true
    }

    /// `\alpha` sets all three; `\1a`, `\3a`, `\4a` set one. Each is `&H..&`, where 00 is opaque.
    private static func applyAlphaTag(_ tag: String, into state: inout CueState) -> Bool {
        if let value = argument(tag, "alpha"), let alpha = alphaValue(value) {
            state.drawing.fill = withAlpha(state.drawing.fill, alpha)
            state.drawing.outline = withAlpha(state.drawing.outline, alpha)
            state.drawing.shadow = withAlpha(state.drawing.shadow, alpha)
        } else if let value = argument(tag, "1a"), let alpha = alphaValue(value) {
            state.drawing.fill = withAlpha(state.drawing.fill, alpha)
        } else if let value = argument(tag, "3a"), let alpha = alphaValue(value) {
            state.drawing.outline = withAlpha(state.drawing.outline, alpha)
        } else if let value = argument(tag, "4a"), let alpha = alphaValue(value) {
            state.drawing.shadow = withAlpha(state.drawing.shadow, alpha)
        } else {
            return false
        }
        return true
    }

    /// `\p`, `\pbo`, `\fscx`, `\fscy`, `\frz`/`\fr`, `\bord`, `\shad`.
    private static func applyDrawingTag(_ tag: String, into state: inout CueState) {
        if let value = argument(tag, "pbo"), let offset = Double(value) {
            state.drawing.baselineOffset = offset
        } else if tag.hasPrefix("p"), isFlagTag(tag) {
            setDrawingLevel(max(0, Int(tag.dropFirst()) ?? 0), into: &state)
        } else if let value = argument(tag, "fscx"), let scale = numeric(value, reset: state.base?.scaleX ?? 100) {
            state.drawing.scaleX = scale
        } else if let value = argument(tag, "fscy"), let scale = numeric(value, reset: state.base?.scaleY ?? 100) {
            state.drawing.scaleY = scale
        } else if let value = argument(tag, "frz") ?? argument(tag, "fr"),
                  let angle = numeric(value, reset: state.base?.angle ?? 0) {
            state.drawing.rotationDegrees = angle
        } else if let value = argument(tag, "bord"), let width = Double(value) {
            state.drawing.outlineWidth = width
        } else if let value = argument(tag, "shad"), let distance = Double(value) {
            state.drawing.shadowOffset = distance
        }
    }

    /// Changes the `\p` level. Pending drawing text is parsed at the old level first.
    private static func setDrawingLevel(_ level: Int, into state: inout CueState) {
        flushDrawingText(into: &state)
        state.drawing.level = level
    }

    /// Parses the pending drawing text at the current level and appends its commands.
    private static func flushDrawingText(into state: inout CueState) {
        let text = state.drawing.text
        state.drawing.text = ""
        guard state.drawing.level > 0, !text.isEmpty else { return }
        let divisor = pow(2, Double(state.drawing.level - 1))
        state.drawing.commands += drawingCommands(text, divisor: divisor)
    }

    /// The text after `name` when the tag starts with it, otherwise nil.
    private static func argument(_ tag: String, _ name: String) -> Substring? {
        tag.hasPrefix(name) ? tag.dropFirst(name.count) : nil
    }

    /// `&H…&` for a colour tag such as `\1c&H0000FF&`, or nil when the argument is not a colour.
    private static func colorValue(_ tag: String, _ name: String) -> String? {
        guard let value = argument(tag, name), value.hasPrefix("&") else { return nil }
        return String(value)
    }

    /// An empty argument (`\fscx` alone) resets to the style value. Otherwise the number, or nil when malformed.
    private static func numeric(_ argument: Substring, reset: Double) -> Double? {
        if argument.isEmpty { return reset }
        return Double(argument)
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
        guard let raw, let parsed = hexDigits(raw) else { return nil }
        let alphaByte = parsed.count > 6 ? (parsed.value >> 24) & 0xFF : 0
        return VTTColor(
            red: Double(parsed.value & 0xFF) / 255,
            green: Double((parsed.value >> 8) & 0xFF) / 255,
            blue: Double((parsed.value >> 16) & 0xFF) / 255,
            alpha: 1 - Double(alphaByte) / 255
        )
    }

    /// Parses an alpha override such as `&H80&` into opacity, where `&H00` is opaque.
    private static func alphaValue(_ raw: Substring) -> Double? {
        guard let parsed = hexDigits(String(raw)), parsed.value <= 0xFF else { return nil }
        return 1 - Double(parsed.value) / 255
    }

    /// Strips an optional `&H` prefix and trailing `&`, then parses the hex digits. `count` is the digit count.
    private static func hexDigits(_ raw: String) -> (value: UInt32, count: Int)? {
        var hex = raw.trimmingCharacters(in: .whitespaces)
        if hex.hasPrefix("&H") || hex.hasPrefix("&h") { hex.removeFirst(2) }
        hex = hex.trimmingCharacters(in: CharacterSet(charactersIn: "&"))
        guard let value = UInt32(hex, radix: 16) else { return nil }
        return (value, hex.count)
    }

    private static func withRGB(_ base: VTTColor, _ source: VTTColor) -> VTTColor {
        VTTColor(red: source.red, green: source.green, blue: source.blue, alpha: base.alpha)
    }

    private static func withAlpha(_ base: VTTColor, _ alpha: Double) -> VTTColor {
        VTTColor(red: base.red, green: base.green, blue: base.blue, alpha: alpha)
    }

    /// A drawing colour as `SubtitleRGBA`, or nil when fully transparent.
    private static func rgba(_ value: VTTColor) -> SubtitleRGBA? {
        guard value.alpha > 0 else { return nil }
        return SubtitleRGBA(red: value.red, green: value.green, blue: value.blue, alpha: value.alpha)
    }

    /// Numbers inside `prefix…)` such as `\pos(10,20)`. nil when a value is not a number.
    private static func numbers(_ tag: String, prefix: String) -> [Double]? {
        let inner = tag.dropFirst(prefix.count).prefix(while: { $0 != ")" })
        var values: [Double] = []
        for part in inner.split(separator: ",", omittingEmptySubsequences: false) {
            guard let value = Double(part.trimmingCharacters(in: .whitespaces)) else { return nil }
            values.append(value)
        }
        return values
    }

    /// The point of `\pos`, `\org`, or the start of `\move`. `counts` lists the accepted argument counts.
    private static func point(_ tag: String, prefix: String, counts: [Int]) -> CGPoint? {
        guard let values = numbers(tag, prefix: prefix), counts.contains(values.count) else { return nil }
        return CGPoint(x: values[0], y: values[1])
    }

    // MARK: - Drawing commands

    /// Parses one `\p` segment's text. Letters are verbs and numbers are `[+-]?digits[.digits]`; other characters separate tokens.
    private static func drawingCommands(_ text: String, divisor: Double) -> [SubtitleDrawing.Command] {
        var path = DrawingPath(divisor: divisor)
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character.isLetter {
                path.letter(character)
                index = text.index(after: index)
            } else if "0123456789+-.".contains(character) {
                let end = numberEnd(in: text, from: index)
                if let value = Double(String(text[index..<end])) {
                    path.number(value)
                }
                index = end
            } else {
                index = text.index(after: index)
            }
        }
        return path.finish()
    }

    /// End of the number starting at `start`. The first character is always part of it, so a sign starts a number and a later sign starts the next one.
    private static func numberEnd(in text: String, from start: String.Index) -> String.Index {
        var index = text.index(after: start)
        while index < text.endIndex, "0123456789.".contains(text[index]) {
            index = text.index(after: index)
        }
        return index
    }

    /// Accumulates the commands of one `\p` segment. The pen starts at (0,0) for every segment.
    private struct DrawingPath {
        let divisor: Double
        private(set) var commands: [SubtitleDrawing.Command] = []
        private var verb: Character?
        private var pending: [Double] = []
        /// True after `m` or `n` until its first point. That point is a move; later points are lines.
        private var startsRun = false

        init(divisor: Double) {
            self.divisor = divisor
        }

        mutating func letter(_ character: Character) {
            pending.removeAll(keepingCapacity: true)
            startsRun = character == "m" || character == "n"
            switch character {
            case "m", "n", "l", "s", "p", "b":
                verb = character
            case "c":
                verb = nil
                closeSubpath()
            default:
                verb = nil
            }
        }

        mutating func number(_ value: Double) {
            guard let verb else { return }
            pending.append(value / divisor)
            let size = verb == "b" ? 6 : 2
            guard pending.count == size else { return }
            let values = pending
            pending.removeAll(keepingCapacity: true)
            emit(verb, values)
        }

        /// Closes the last subpath and returns the commands. A segment with no line or curve yields nothing.
        mutating func finish() -> [SubtitleDrawing.Command] {
            closeSubpath()
            return hasGeometry ? commands : []
        }

        private var hasGeometry: Bool {
            commands.contains { command in
                switch command {
                case .line, .cubic: return true
                case .move, .close: return false
                }
            }
        }

        private mutating func emit(_ verb: Character, _ values: [Double]) {
            if verb == "b" {
                ensureStart()
                commands.append(.cubic(point(values, 0), point(values, 2), point(values, 4)))
            } else if startsRun {
                startsRun = false
                if verb == "m" { closeSubpath() }
                commands.append(.move(point(values, 0)))
            } else {
                ensureStart()
                commands.append(.line(point(values, 0)))
            }
        }

        private func point(_ values: [Double], _ index: Int) -> CGPoint {
            CGPoint(x: values[index], y: values[index + 1])
        }

        /// A segment that draws before any move starts at the pen origin.
        private mutating func ensureStart() {
            if commands.isEmpty { commands.append(.move(.zero)) }
        }

        private mutating func closeSubpath() {
            guard let last = commands.last, last != .close else { return }
            commands.append(.close)
        }
    }

    // MARK: - Time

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
