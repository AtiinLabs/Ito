import CoreGraphics
import Foundation

/// A parsed subtitle track. Keeps author styling and layout that `VTTCue` cannot express; `vttCues` projects it for the renderer.
nonisolated struct SubtitleDocument: Sendable {
    let format: SubtitleFormat
    /// Authoring resolution that `position` coordinates are measured in, when the script declares one.
    let playResolution: CGSize?
    let styles: [String: SubtitleAuthorStyle]
    /// Cues in parse order: sorted by start, then layer, then file order for ASS/SSA.
    let cues: [SubtitleDocumentCue]
}

nonisolated struct SubtitleDocumentCue: Sendable {
    let start: Double
    let end: Double
    let runs: [VTTRun]
    /// Numpad-style alignment, 1...9. 2 is bottom center.
    let alignment: Int
    let styleName: String?
    let layer: Int
    /// Explicit position in `SubtitleDocument.playResolution` units, or nil when the cue is not positioned.
    let position: CGPoint?
    /// Vector drawing from a `\p` drawing-mode cue. Drawing cues carry no text runs.
    let drawing: SubtitleDrawing?
    /// Box geometry already in percent of frame, set by the WebVTT path. Takes precedence over `position`.
    var presetAnchor: VTTCueAnchor?
    /// The first `<v>` speaker of a WebVTT cue.
    var voice: String?

    init(
        start: Double,
        end: Double,
        runs: [VTTRun],
        alignment: Int,
        styleName: String?,
        layer: Int,
        position: CGPoint?,
        drawing: SubtitleDrawing?,
        presetAnchor: VTTCueAnchor? = nil,
        voice: String? = nil
    ) {
        self.start = start
        self.end = end
        self.runs = runs
        self.alignment = alignment
        self.styleName = styleName
        self.layer = layer
        self.position = position
        self.drawing = drawing
        self.presetAnchor = presetAnchor
        self.voice = voice
    }
}

/// A named style from an ASS/SSA `[V4+ Styles]` section.
nonisolated struct SubtitleAuthorStyle: Sendable, Equatable {
    let name: String
    let fontName: String
    let fontSize: Double
    let isBold: Bool
    let isItalic: Bool
    let isUnderlined: Bool
    let primaryColor: VTTColor?
    let outlineColor: VTTColor?
    let backColor: VTTColor?
    let alignment: Int
    /// Outline and shadow distances in PlayRes px.
    let outlineWidth: Double
    let shadowDistance: Double
    /// Scale in percent, rotation in degrees, and margins in PlayRes px.
    let scaleX: Double
    let scaleY: Double
    let angle: Double
    let marginLeft: Double
    let marginRight: Double
    let marginVertical: Double
}

extension SubtitleDocument {
    /// Cues for the existing renderer. Alignment 7...9 places a cue at the top.
    /// A cue with both text and a drawing yields a text cue and a drawing cue that share timing.
    /// A `\pos` position becomes a percent-of-frame anchor when `playResolution` is known.
    nonisolated var vttCues: [VTTCue] {
        cues.flatMap { cue -> [VTTCue] in
            let cueAnchor = cue.presetAnchor ?? anchor(for: cue)
            let placement: VTTCuePlacement = (7...9).contains(cue.alignment) ? .top : .bottom
            var result: [VTTCue] = []
            if cue.drawing == nil || !cue.runs.isEmpty {
                result.append(VTTCue(
                    start: cue.start,
                    end: cue.end,
                    runs: cue.runs,
                    placement: placement,
                    anchor: cueAnchor,
                    voice: cue.voice
                ))
            }
            if let drawing = cue.drawing {
                result.append(VTTCue(
                    start: cue.start,
                    end: cue.end,
                    runs: [],
                    placement: placement,
                    anchor: cueAnchor,
                    voice: cue.voice,
                    drawing: drawing
                ))
            }
            return result
        }
    }

    private nonisolated func anchor(for cue: SubtitleDocumentCue) -> VTTCueAnchor? {
        guard let position = cue.position,
              let resolution = playResolution,
              resolution.width > 0,
              resolution.height > 0
        else { return nil }
        return VTTCueAnchor(
            line: position.y / resolution.height * 100,
            position: position.x / resolution.width * 100,
            size: nil,
            align: Self.textAlign(for: cue.alignment)
        )
    }

    private nonisolated static func textAlign(for alignment: Int) -> VTTTextAlign {
        switch alignment {
        case 1, 4, 7: .start
        case 3, 6, 9: .end
        default: .center
        }
    }
}

/// The style a run is drawn with. Used while building runs from override tags.
nonisolated struct SubtitleRunStyle: Sendable, Equatable {
    var isItalic = false
    var isBold = false
    var isUnderlined = false
    var color: VTTColor?
}

/// Accumulates styled text into `VTTRun`s, merging adjacent runs that share a style.
nonisolated struct SubtitleRunBuilder {
    private var runs: [VTTRun] = []
    private var buffer = ""
    private(set) var style: SubtitleRunStyle

    init(style: SubtitleRunStyle = SubtitleRunStyle()) {
        self.style = style
    }

    var hasContent: Bool {
        !runs.isEmpty || !buffer.isEmpty
    }

    mutating func append(_ character: Character) {
        buffer.append(character)
    }

    mutating func append(_ text: String) {
        buffer += text
    }

    mutating func newline() {
        buffer.append("\n")
    }

    mutating func setStyle(_ newStyle: SubtitleRunStyle) {
        guard newStyle != style else { return }
        flush()
        style = newStyle
    }

    /// Flushes pending text and returns the runs. Newlines at the start and end of the cue are dropped.
    mutating func finish() -> [VTTRun] {
        flush()
        if let first = runs.first {
            runs[0] = first.replacingText(String(first.text.drop(while: \.isNewline)))
        }
        if let last = runs.last {
            let trimmed = String(last.text.reversed().drop(while: \.isNewline).reversed())
            runs[runs.count - 1] = last.replacingText(trimmed)
        }
        return runs.filter { !$0.text.isEmpty }
    }

    private mutating func flush() {
        guard !buffer.isEmpty else { return }
        let run = VTTRun(
            text: buffer,
            isItalic: style.isItalic,
            isBold: style.isBold,
            isUnderlined: style.isUnderlined,
            color: style.color,
            backgroundColor: nil
        )
        buffer = ""
        if let last = runs.last, last.hasSameStyle(as: run) {
            runs[runs.count - 1] = last.replacingText(last.text + run.text)
        } else {
            runs.append(run)
        }
    }
}
