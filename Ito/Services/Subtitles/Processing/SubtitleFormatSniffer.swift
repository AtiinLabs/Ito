import Foundation

/// Decides a subtitle's format from its content. Content wins over the file extension; the extension is only
/// the fallback when the content is not recognizable.
nonisolated enum SubtitleFormatSniffer {
    private static let headByteLimit = 8_192

    // A pattern that fails to compile disables the SRT content check; the extension then decides.
    private static let srtCueRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?m)^\s*\d+\s*\n\s*\d{2}:\d{2}:\d{2}[,.]\d{3}\s*-->"#
    )

    static func format(for data: Data, fileName: String?) -> SubtitleFormat {
        let text = String(sniffText(data).drop(while: { $0.isWhitespace || $0 == "\u{FEFF}" }))
        if text.hasPrefix("WEBVTT") {
            return .vtt
        }
        if text.contains("[V4+ Styles]") {
            return .ass
        }
        if text.contains("[V4 Styles]") {
            return .ssa
        }
        if text.contains("[Script Info]") {
            return .ass
        }
        let range = NSRange(text.startIndex..., in: text)
        if let srtCueRegex, srtCueRegex.firstMatch(in: text, range: range) != nil {
            return .srt
        }
        let ext = fileName.map { ($0 as NSString).pathExtension.lowercased() } ?? ""
        return SubtitleFormat(fileExtension: ext)
    }

    /// Text for sniffing only. A lossy read is acceptable here because no text is published from it; the head is
    /// trimmed to whole code units for UTF-16 BOMs.
    private static func sniffText(_ data: Data) -> String {
        let head = data.prefix(headByteLimit)
        if head.starts(with: [0xFF, 0xFE]) {
            return String(bytes: head.dropFirst(2).prefix(head.count - 2 - (head.count % 2)), encoding: .utf16LittleEndian) ?? ""
        }
        if head.starts(with: [0xFE, 0xFF]) {
            return String(bytes: head.dropFirst(2).prefix(head.count - 2 - (head.count % 2)), encoding: .utf16BigEndian) ?? ""
        }
        // swiftlint:disable:next optional_data_string_conversion
        return String(decoding: head, as: UTF8.self)
    }
}
