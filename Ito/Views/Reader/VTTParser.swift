import Foundation

/// An author color with components in 0...1.
nonisolated struct VTTColor: Hashable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double
}

/// Horizontal alignment of cue text inside its box.
nonisolated enum VTTTextAlign: Hashable, Sendable {
    case start
    case center
    case end
}

/// Cue box geometry from WebVTT cue settings, in percent of the frame. A nil `line` means automatic placement.
nonisolated struct VTTCueAnchor: Hashable, Sendable {
    /// Distance from the top of the frame, 0...100.
    let line: Double?
    /// Distance from the left of the frame, 0...100.
    let position: Double?
    /// Width of the cue box, 0...100.
    let size: Double?
    let align: VTTTextAlign
}

/// A span of cue text sharing one style. Line breaks are kept inside run text as "\n".
nonisolated struct VTTRun: Hashable, Sendable {
    let text: String
    let isItalic: Bool
    let isBold: Bool
    let isUnderlined: Bool
    /// Author text color, or nil when the cue sets none.
    var color: VTTColor?
    /// Author background color, or nil when the cue sets none.
    var backgroundColor: VTTColor?

    func replacingText(_ text: String) -> VTTRun {
        VTTRun(
            text: text,
            isItalic: isItalic,
            isBold: isBold,
            isUnderlined: isUnderlined,
            color: color,
            backgroundColor: backgroundColor
        )
    }

    func hasSameStyle(as other: VTTRun) -> Bool {
        isItalic == other.isItalic
            && isBold == other.isBold
            && isUnderlined == other.isUnderlined
            && color == other.color
            && backgroundColor == other.backgroundColor
    }
}

/// Where a cue is shown: the bottom of the frame by default, or the top when the cue asks for it.
nonisolated enum VTTCuePlacement: Hashable, Sendable {
    case bottom
    case top
}

nonisolated struct VTTCue: Hashable, Sendable {
    let start: Double
    let end: Double
    let runs: [VTTRun]
    let placement: VTTCuePlacement
    /// Cue box geometry from cue settings, or nil when the cue sets none.
    var anchor: VTTCueAnchor?
    /// The first `<v>` speaker of the cue.
    var voice: String?
    /// Vector drawing from an ASS `\p` cue, or nil. Drawing cues carry empty `runs`.
    var drawing: SubtitleDrawing?

    /// Plain cue text with lines separated by "\n".
    var text: String { runs.map(\.text).joined() }
}

extension Array where Element == VTTCue {
    /// Every cue covering `time` (start inclusive, end exclusive), in file order. Linear scan: use `VTTCueIndex`
    /// for lookups during playback.
    nonisolated func activeCues(at time: Double) -> [VTTCue] {
        filter { $0.start <= time && time < $0.end }
    }

    /// Styled runs of every cue at `placement` covering `time`, one line per cue in file order.
    nonisolated func activeRuns(at time: Double, placement: VTTCuePlacement) -> [VTTRun] {
        joinedRuns(activeCues(at: time).filter { $0.placement == placement })
    }
}

/// Start-sorted lookup over one parsed track. Build it once per track; each query costs O(log n + matches).
nonisolated struct VTTCueIndex: Sendable {
    /// The indexed cues in file order.
    let cues: [VTTCue]
    /// Indices into `cues`, ordered by start time.
    private let startOrder: [Int]
    /// `prefixMaxEnd[k]` is the latest end among `startOrder[0...k]`, which bounds how far back a query scans.
    private let prefixMaxEnd: [Double]

    init(cues: [VTTCue]) {
        self.cues = cues
        let order = cues.indices.sorted { lhs, rhs in
            cues[lhs].start == cues[rhs].start ? lhs < rhs : cues[lhs].start < cues[rhs].start
        }
        var maxEnd = -Double.infinity
        prefixMaxEnd = order.map { index in
            maxEnd = max(maxEnd, cues[index].end)
            return maxEnd
        }
        startOrder = order
    }

    /// Every cue covering `time` (start inclusive, end exclusive), in file order.
    func activeCues(at time: Double) -> [VTTCue] {
        var low = 0
        var high = startOrder.count
        while low < high {
            let middle = (low + high) / 2
            if cues[startOrder[middle]].start <= time {
                low = middle + 1
            } else {
                high = middle
            }
        }
        var matches: [Int] = []
        var position = low - 1
        while position >= 0, prefixMaxEnd[position] > time {
            let index = startOrder[position]
            if cues[index].end > time {
                matches.append(index)
            }
            position -= 1
        }
        return matches.sorted().map { cues[$0] }
    }

    /// Styled runs of every cue at `placement` covering `time`, one line per cue in file order.
    func activeRuns(at time: Double, placement: VTTCuePlacement) -> [VTTRun] {
        joinedRuns(activeCues(at: time).filter { $0.placement == placement })
    }
}

private nonisolated func joinedRuns(_ cues: [VTTCue]) -> [VTTRun] {
    var result: [VTTRun] = []
    for cue in cues {
        if !result.isEmpty {
            result.append(VTTRun(text: "\n", isItalic: false, isBold: false, isUnderlined: false))
        }
        result.append(contentsOf: cue.runs)
    }
    return result
}

nonisolated enum VTTParser {
    static func parse(_ vtt: String) -> [VTTCue] {
        let lines = vtt.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
        let rules = styleRules(in: lines)
        var cues: [VTTCue] = []
        var positions: [CueBody: [Int]] = [:]
        var builder: CueBuilder?
        var lastTiming: CueTiming?
        var atBlockStart = true

        for (index, rawLine) in lines.enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)

            if line.contains("-->") {
                emit(builder, into: &cues, positions: &positions)
                // A malformed timing line starts a new cue that reuses the previous timing.
                let cueTiming = timing(from: line) ?? lastTiming
                lastTiming = cueTiming
                builder = cueTiming.map { CueBuilder(timing: $0, rules: rules) }
                atBlockStart = false
                continue
            }
            if line.isEmpty {
                atBlockStart = true
                continue
            }
            if atBlockStart {
                atBlockStart = false
                // A block-leading line followed by a timing line is a cue identifier.
                if index + 1 < lines.count, lines[index + 1].contains("-->") {
                    continue
                }
                // WEBVTT header, NOTE, STYLE and REGION blocks never belong to a cue.
                if startsNonCueBlock(line) {
                    emit(builder, into: &cues, positions: &positions)
                    builder = nil
                    continue
                }
            }
            // Text after a blank line without its own timing belongs to the open cue.
            builder?.appendLine(line)
        }
        emit(builder, into: &cues, positions: &positions)
        return cues
    }

    /// Appends the built cue, or widens an earlier cue with the same text and overlapping time.
    private static func emit(_ builder: CueBuilder?, into cues: inout [VTTCue], positions: inout [CueBody: [Int]]) {
        guard let cue = builder?.build() else { return }
        let body = CueBody(cue: cue)
        for position in positions[body, default: []] {
            let existing = cues[position]
            guard cue.start < existing.end, existing.start < cue.end else { continue }
            cues[position] = VTTCue(
                start: min(cue.start, existing.start),
                end: max(cue.end, existing.end),
                runs: existing.runs,
                placement: existing.placement,
                anchor: existing.anchor,
                voice: existing.voice
            )
            return
        }
        positions[body, default: []].append(cues.count)
        cues.append(cue)
    }

    private static func startsNonCueBlock(_ line: String) -> Bool {
        ["WEBVTT", "NOTE", "STYLE", "REGION"].contains { keyword in
            line == keyword || line.hasPrefix(keyword + " ") || line.hasPrefix(keyword + "\t")
        }
    }

    private static func isStyleHeader(_ line: String) -> Bool {
        line == "STYLE" || line.hasPrefix("STYLE ") || line.hasPrefix("STYLE\t")
    }

    /// Reads every block-leading STYLE block into `::cue` rules. Runs before cue parsing so rules apply to all cues.
    private static func styleRules(in lines: [String]) -> [CueStyleRule] {
        var body = ""
        var inStyle = false
        var atBlockStart = true
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                inStyle = false
                atBlockStart = true
                continue
            }
            if atBlockStart && isStyleHeader(line) {
                inStyle = true
            } else if inStyle {
                body += line + "\n"
            }
            atBlockStart = false
        }

        var rules: [CueStyleRule] = []
        var rest = Substring(body)
        while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
            let selector = rest[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
            if let scope = styleScope(selector) {
                rules.append(styleRule(scope: scope, declarations: rest[rest.index(after: open)..<close]))
            }
            rest = rest[rest.index(after: close)...]
        }
        return rules
    }

    /// Scope of a selector the parser supports: `::cue`, `::cue(.class)`, or `::cue(v[voice="Name"])`.
    private static func styleScope(_ selector: String) -> CueStyleRule.Scope? {
        guard selector.hasPrefix("::cue") else { return nil }
        let rest = selector.dropFirst("::cue".count)
        if rest.isEmpty { return .all }
        guard rest.hasPrefix("("), rest.hasSuffix(")") else { return nil }
        let inner = rest.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
        if inner.hasPrefix("."), inner.count > 1 {
            return .className(String(inner.dropFirst()))
        }
        guard inner.hasPrefix("v["), inner.hasSuffix("]") else { return nil }
        let parts = inner.dropFirst(2).dropLast().split(separator: "=", maxSplits: 1)
        guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "voice" else { return nil }
        let name = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        if name.isEmpty { return nil }
        return .voice(name)
    }

    /// Reads the supported declarations: color, background-color, font-style, font-weight, text-decoration.
    private static func styleRule(scope: CueStyleRule.Scope, declarations: Substring) -> CueStyleRule {
        var rule = CueStyleRule(scope: scope)
        for declaration in declarations.split(separator: ";") {
            let pair = declaration.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let property = pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch property {
            case "color":
                rule.color = parseColor(value)
            case "background-color":
                rule.backgroundColor = parseColor(value)
            case "font-style":
                if value == "italic" || value == "oblique" {
                    rule.isItalic = true
                } else if value == "normal" {
                    rule.isItalic = false
                }
            case "font-weight":
                if value == "bold" {
                    rule.isBold = true
                } else if value == "normal" {
                    rule.isBold = false
                } else if let weight = Int(value) {
                    rule.isBold = weight >= 600
                }
            case "text-decoration":
                if value == "none" {
                    rule.isUnderlined = false
                } else if value.contains("underline") {
                    rule.isUnderlined = true
                }
            default:
                break
            }
        }
        return rule
    }

    private static let palette: [String: VTTColor] = [
        "white": VTTColor(red: 1, green: 1, blue: 1, alpha: 1),
        "lime": VTTColor(red: 0, green: 1, blue: 0, alpha: 1),
        "cyan": VTTColor(red: 0, green: 1, blue: 1, alpha: 1),
        "red": VTTColor(red: 1, green: 0, blue: 0, alpha: 1),
        "yellow": VTTColor(red: 1, green: 1, blue: 0, alpha: 1),
        "magenta": VTTColor(red: 1, green: 0, blue: 1, alpha: 1),
        "blue": VTTColor(red: 0, green: 0, blue: 1, alpha: 1),
        "black": VTTColor(red: 0, green: 0, blue: 0, alpha: 1)
    ]

    /// Palette color for a WebVTT class such as `white` (or `bg_white` without its prefix).
    private static func namedColor(_ name: String) -> VTTColor? {
        palette[name]
    }

    /// Parses a CSS color: palette name, `transparent`, `#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`, `rgb()`, `rgba()`.
    private static func parseColor(_ value: String) -> VTTColor? {
        if value == "transparent" {
            return VTTColor(red: 0, green: 0, blue: 0, alpha: 0)
        }
        if let named = palette[value] {
            return named
        }
        if value.hasPrefix("#") {
            return hexColor(value.dropFirst())
        }
        if value.hasPrefix("rgb"), value.hasSuffix(")"), let open = value.firstIndex(of: "(") {
            let numbers = value[value.index(after: open)..<value.index(before: value.endIndex)]
                .split(separator: ",")
                .map { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard numbers.count == 3 || numbers.count == 4, !numbers.contains(where: { $0 == nil }) else {
                return nil
            }
            let components = numbers.compactMap { $0 }
            guard components.prefix(3).allSatisfy({ (0.0...255.0).contains($0) }),
                  components.count == 3 || (0.0...1.0).contains(components[3]) else {
                return nil
            }
            return VTTColor(
                red: components[0] / 255,
                green: components[1] / 255,
                blue: components[2] / 255,
                alpha: components.count == 4 ? components[3] : 1
            )
        }
        return nil
    }

    private static func hexColor(_ hex: Substring) -> VTTColor? {
        guard [3, 4, 6, 8].contains(hex.count) else { return nil }
        let digits = hex.count <= 4 ? hex.map { String([$0, $0]) }.joined() : String(hex)
        guard let packed = UInt64(digits, radix: 16) else { return nil }
        let rgba = digits.count == 8 ? packed : (packed << 8) | 0xFF
        return VTTColor(
            red: Double((rgba >> 24) & 0xFF) / 255,
            green: Double((rgba >> 16) & 0xFF) / 255,
            blue: Double((rgba >> 8) & 0xFF) / 255,
            alpha: Double(rgba & 0xFF) / 255
        )
    }

    /// Start and end times, plus the placement and anchor given by the cue settings after the end timestamp.
    private static func timing(from line: String) -> CueTiming? {
        let parts = line.components(separatedBy: "-->")
        guard parts.count == 2 else { return nil }
        let startString = parts[0]
            .trimmingCharacters(in: .whitespaces)
            .components(separatedBy: .whitespaces)
            .first ?? ""
        let endTokens = parts[1]
            .trimmingCharacters(in: .whitespaces)
            .components(separatedBy: .whitespaces)
        let endString = endTokens.first ?? ""
        let settings = cueSettings(endTokens.dropFirst())
        return CueTiming(
            start: parseTime(startString),
            end: parseTime(endString),
            placement: settings.placement,
            anchor: settings.anchor
        )
    }

    /// Reads `line`, `position`, `size` and `align`. A `line:` percentage under 50% or an integer line 0–3 places
    /// the cue at the top.
    private static func cueSettings(
        _ settings: ArraySlice<String>
    ) -> (placement: VTTCuePlacement, anchor: VTTCueAnchor?) {
        func value(_ key: String) -> Substring? {
            settings.first { $0.hasPrefix(key + ":") }.map { setting in
                setting.dropFirst(key.count + 1).prefix { $0 != "," }
            }
        }

        let line = value("line")
        let placement: VTTCuePlacement
        if let line, line.hasSuffix("%") {
            placement = (Double(line.dropLast()).map { $0 < 50 } ?? false) ? .top : .bottom
        } else if let line, let number = Int(line), (0...3).contains(number) {
            placement = .top
        } else {
            placement = .bottom
        }

        let linePercent = line.flatMap { percentage($0) }
        let position = value("position").flatMap { percentage($0) }
        let size = value("size").flatMap { percentage($0) }
        let align = value("align").flatMap { textAlign($0) }
        guard linePercent != nil || position != nil || size != nil || align != nil else {
            return (placement, nil)
        }
        return (
            placement,
            VTTCueAnchor(line: linePercent, position: position, size: size, align: align ?? .center)
        )
    }

    private static func percentage(_ text: Substring) -> Double? {
        guard text.hasSuffix("%"), let value = Double(text.dropLast()), (0.0...100.0).contains(value) else {
            return nil
        }
        return value
    }

    private static func textAlign(_ text: Substring) -> VTTTextAlign? {
        switch text {
        case "start", "left": return .start
        case "center", "middle": return .center
        case "end", "right": return .end
        default: return nil
        }
    }

    private static func parseTime(_ timeString: String) -> Double {
        let parts = timeString.components(separatedBy: ":")
        var seconds: Double = 0
        if parts.count == 3 {
            seconds += (Double(parts[0]) ?? 0) * 3600
            seconds += (Double(parts[1]) ?? 0) * 60
            seconds += Double(
                parts[2].replacingOccurrences(of: ",", with: ".")
            ) ?? 0
        } else if parts.count == 2 {
            seconds += (Double(parts[0]) ?? 0) * 60
            seconds += Double(
                parts[1].replacingOccurrences(of: ",", with: ".")
            ) ?? 0
        }
        return seconds
    }

    private nonisolated struct CueTiming {
        let start: Double
        let end: Double
        let placement: VTTCuePlacement
        let anchor: VTTCueAnchor?
    }

    /// Identity of a cue apart from its times, used to find overlapping repeats of the same text.
    private nonisolated struct CueBody: Hashable {
        let runs: [VTTRun]
        let placement: VTTCuePlacement
        let anchor: VTTCueAnchor?
        let voice: String?

        init(cue: VTTCue) {
            runs = cue.runs
            placement = cue.placement
            anchor = cue.anchor
            voice = cue.voice
        }
    }

    /// One `::cue` STYLE rule. Declared properties override earlier rules; undeclared ones are left alone.
    private nonisolated struct CueStyleRule {
        nonisolated enum Scope {
            case all
            case voice(String)
            case className(String)
        }

        let scope: Scope
        var color: VTTColor?
        var backgroundColor: VTTColor?
        var isItalic: Bool?
        var isBold: Bool?
        var isUnderlined: Bool?

        /// Cascade order: `::cue` first, then voice rules, then class rules.
        var specificity: Int {
            switch scope {
            case .all: return 0
            case .voice: return 1
            case .className: return 2
            }
        }

        func matches(voice: String?, classes: [String]) -> Bool {
            switch scope {
            case .all: return true
            case let .voice(name): return voice == name
            case let .className(name): return classes.contains(name)
            }
        }
    }

    /// Accumulates one cue's lines into styled runs. Recognized WebVTT tags (`<i>`, `<b>`, `<u>`, `<c>`, `<v>`) change
    /// the style and are consumed. Any other angle-bracket text is kept as written. Entities and ASS override blocks
    /// are resolved per text segment, after tag parsing.
    private nonisolated struct CueBuilder {
        let start: Double
        let end: Double
        private var placement: VTTCuePlacement
        private var anchor: VTTCueAnchor?
        private let rules: [CueStyleRule]
        private var voice: String?
        private var runs: [VTTRun] = []
        private var italicDepth = 0
        private var boldDepth = 0
        private var underlineDepth = 0
        /// Class names of the open `<c>` spans, outermost first.
        private var openClasses: [[String]] = []

        init(timing: CueTiming, rules: [CueStyleRule]) {
            start = timing.start
            end = timing.end
            placement = timing.placement
            anchor = timing.anchor
            self.rules = rules
        }

        mutating func appendLine(_ line: String) {
            var lineRuns: [VTTRun] = []
            var remainder = Substring(line)
            while let open = remainder.firstIndex(of: "<"),
                  let close = remainder[open...].firstIndex(of: ">") {
                appendText(String(remainder[..<open]), to: &lineRuns)
                let tag = remainder[open...close]
                if !applyTag(tag) {
                    appendText(String(tag), to: &lineRuns)
                }
                remainder = remainder[remainder.index(after: close)...]
            }
            appendText(String(remainder), to: &lineRuns)

            guard !lineRuns.isEmpty else { return }
            if let last = runs.last {
                Self.merge(last.replacingText("\n"), into: &runs)
            }
            for run in lineRuns {
                Self.merge(run, into: &runs)
            }
        }

        func build() -> VTTCue? {
            let cueRuns = Self.trimmed(runs)
            guard !cueRuns.isEmpty else { return nil }
            let cue = VTTCue(
                start: start,
                end: end,
                runs: cueRuns,
                placement: placement,
                anchor: anchor,
                voice: voice
            )
            return Self.isDrawing(cue.text) ? nil : cue
        }

        /// Resolves ASS overrides and entities in a text segment, then appends it with the current style.
        private mutating func appendText(_ segment: String, to lineRuns: inout [VTTRun]) {
            let text = Self.decodeEntities(stripOverrides(segment))
            Self.merge(styledRun(text), into: &lineRuns)
        }

        /// Removes ASS override blocks (`{\...}`). An `\an7`–`\an9` alignment override places the cue at the top.
        private mutating func stripOverrides(_ segment: String) -> String {
            guard segment.contains("{") else { return segment }
            var result = ""
            var rest = Substring(segment)
            while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
                result += rest[..<open]
                let block = rest[open...close]
                if block.contains("\\an7") || block.contains("\\an8") || block.contains("\\an9") {
                    placement = .top
                }
                rest = rest[rest.index(after: close)...]
            }
            result += rest
            return result
        }

        /// The run for `text` under the open tags, `<c>` classes, the `<v>` voice, and the matching STYLE rules.
        /// Rules cascade `::cue`, then voice, then class; inline palette classes win over rules.
        private func styledRun(_ text: String) -> VTTRun {
            let classes = openClasses.flatMap { $0 }
            var isItalic = false
            var isBold = false
            var isUnderlined = false
            var color: VTTColor?
            var backgroundColor: VTTColor?
            for specificity in 0...2 {
                for rule in rules where rule.specificity == specificity
                    && rule.matches(voice: voice, classes: classes) {
                    isItalic = rule.isItalic ?? isItalic
                    isBold = rule.isBold ?? isBold
                    isUnderlined = rule.isUnderlined ?? isUnderlined
                    color = rule.color ?? color
                    backgroundColor = rule.backgroundColor ?? backgroundColor
                }
            }
            for name in classes {
                if let value = VTTParser.namedColor(name) {
                    color = value
                }
                if name.hasPrefix("bg_"), let value = VTTParser.namedColor(String(name.dropFirst(3))) {
                    backgroundColor = value
                }
            }
            return VTTRun(
                text: text,
                isItalic: italicDepth > 0 || isItalic,
                isBold: boldDepth > 0 || isBold,
                isUnderlined: underlineDepth > 0 || isUnderlined,
                color: color,
                backgroundColor: backgroundColor
            )
        }

        /// Applies a tag to the style state. Returns false for unknown names, so sign text such as
        /// `<Tomo de Pagma>` stays literal while known markup such as `<font>` is consumed.
        private mutating func applyTag(_ tag: Substring) -> Bool {
            let inner = tag.dropFirst().dropLast()
            let isClosing = inner.first == "/"
            let body = isClosing ? inner.dropFirst() : inner
            let head = body.prefix { $0 != " " && $0 != "\t" }
            let name = head.prefix { $0 != "." }
            guard let first = name.first, first.isASCII, first.isLetter else {
                return !isClosing && Self.isTimestamp(body)
            }
            switch name.lowercased() {
            case "i", "em":
                italicDepth = Self.depth(italicDepth, closing: isClosing)
            case "b", "strong":
                boldDepth = Self.depth(boldDepth, closing: isClosing)
            case "u":
                underlineDepth = Self.depth(underlineDepth, closing: isClosing)
            case "lang", "ruby", "rt", "span", "font", "s", "strike", "br":
                // Markup without a supported style; consume the tag and keep its text.
                break
            case "c":
                if isClosing {
                    if !openClasses.isEmpty {
                        openClasses.removeLast()
                    }
                } else {
                    openClasses.append(head.split(separator: ".").dropFirst().map { String($0) })
                }
            case "v":
                if !isClosing, voice == nil {
                    let speaker = body.dropFirst(head.count).trimmingCharacters(in: .whitespaces)
                    if !speaker.isEmpty {
                        voice = speaker
                    }
                }
            default:
                return false
            }
            return true
        }

        private static func depth(_ current: Int, closing: Bool) -> Int {
            closing ? max(current - 1, 0) : current + 1
        }

        private static func isTimestamp(_ name: Substring) -> Bool {
            guard let first = name.first, first.isASCII, first.isNumber else { return false }
            return name.allSatisfy { $0.isASCII && ($0.isNumber || $0 == ":" || $0 == ".") }
        }

        /// Decodes named and numeric character references. Runs after tag parsing, so a decoded `<` stays text.
        private static func decodeEntities(_ text: String) -> String {
            guard text.contains("&") else { return text }
            var result = ""
            var rest = Substring(text)
            while let ampersand = rest.firstIndex(of: "&") {
                result += rest[..<ampersand]
                let afterAmpersand = rest[rest.index(after: ampersand)...]
                if let semicolon = afterAmpersand.prefix(10).firstIndex(of: ";"),
                   let decoded = decodeReference(afterAmpersand[..<semicolon]) {
                    result += decoded
                    rest = afterAmpersand[afterAmpersand.index(after: semicolon)...]
                } else {
                    result += "&"
                    rest = afterAmpersand
                }
            }
            result += rest
            return result
        }

        private static func decodeReference(_ name: Substring) -> String? {
            if name.hasPrefix("#") {
                let digits = name.dropFirst()
                let scalar: UInt32?
                if digits.first == "x" || digits.first == "X" {
                    scalar = UInt32(digits.dropFirst(), radix: 16)
                } else {
                    scalar = UInt32(digits)
                }
                return scalar.flatMap { Unicode.Scalar($0) }.map { String(Character($0)) }
            }
            switch name {
            case "amp": return "&"
            case "lt": return "<"
            case "gt": return ">"
            case "quot": return "\""
            case "apos": return "'"
            case "nbsp": return "\u{00A0}"
            case "lrm": return "\u{200E}"
            case "rlm": return "\u{200F}"
            default: return nil
            }
        }

        private static func merge(_ run: VTTRun, into runs: inout [VTTRun]) {
            guard !run.text.isEmpty else { return }
            if let last = runs.last, last.hasSameStyle(as: run) {
                runs[runs.count - 1] = last.replacingText(last.text + run.text)
            } else {
                runs.append(run)
            }
        }

        /// Removes whitespace-only runs and trims whitespace from the outer edges of the cue.
        private static func trimmed(_ runs: [VTTRun]) -> [VTTRun] {
            var result = runs
            while let first = result.first {
                let text = first.text.drop { $0.isWhitespace }
                guard text.isEmpty else {
                    result[0] = first.replacingText(String(text))
                    break
                }
                result.removeFirst()
            }
            while let last = result.last {
                var text = last.text
                while text.last?.isWhitespace == true {
                    text.removeLast()
                }
                guard text.isEmpty else {
                    result[result.count - 1] = last.replacingText(text)
                    break
                }
                result.removeLast()
            }
            return result
        }

        /// ASS vector-drawing path (`m x y l x y ...`), which is markup for a shape rather than subtitle text.
        private static func isDrawing(_ text: String) -> Bool {
            let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmedText.hasPrefix("m "), trimmedText.contains(where: { $0.isNumber }) else { return false }
            return trimmedText.allSatisfy { $0.isWhitespace || "mlbspc0123456789-+.".contains($0) }
        }
    }
}
