import Foundation

/// Failures while turning subtitle bytes into a `SubtitleDocument`. Carries no track content.
nonisolated enum SubtitleDecodeError: Error, Sendable, Equatable {
    case unsupportedFormat
    case noCues
}

/// Routes subtitle bytes or decoded text to the matching parser. Pure and thread-safe: call it off the main actor.
nonisolated enum SubtitleDecoder {
    /// Decodes raw track bytes. Content sniffing wins over the file name; `formatHint` is used only when sniffing
    /// cannot identify a text format.
    static func decode(
        _ data: Data,
        fileName: String?,
        language: SubtitleLanguage?,
        formatHint: SubtitleFormat?
    ) throws -> SubtitleDocument {
        var format = SubtitleFormatSniffer.format(for: data, fileName: fileName)
        if !format.isTextSubtitle, let formatHint, formatHint.isTextSubtitle {
            format = formatHint
        }
        guard format.isTextSubtitle else { throw SubtitleDecodeError.unsupportedFormat }
        let text = try SubtitleTextDecoder.decode(data, language: language)
        return try decode(text: text, format: format)
    }

    /// Parses already-decoded, LF-normalized text as the given text format.
    static func decode(text: String, format: SubtitleFormat) throws -> SubtitleDocument {
        let document: SubtitleDocument
        switch format {
        case .srt:
            document = SRTParser.parse(text)
        case .ass, .ssa:
            document = ASSParser.parse(text, format: format)
        case .vtt:
            document = webVTTDocument(text)
        case .zip, .gzip, .unsupported:
            throw SubtitleDecodeError.unsupportedFormat
        }
        guard !document.vttCues.isEmpty else { throw SubtitleDecodeError.noCues }
        return document
    }

    /// WebVTT keeps its existing parser so its behavior does not change. Cue geometry and voice pass through unchanged.
    private static func webVTTDocument(_ text: String) -> SubtitleDocument {
        let cues = VTTParser.parse(text).map { cue in
            SubtitleDocumentCue(
                start: cue.start,
                end: cue.end,
                runs: cue.runs,
                alignment: cue.placement == .top ? 8 : 2,
                styleName: nil,
                layer: 0,
                position: nil,
                isDrawing: false,
                presetAnchor: cue.anchor,
                voice: cue.voice
            )
        }
        return SubtitleDocument(format: .vtt, playResolution: nil, styles: [:], cues: cues)
    }
}
