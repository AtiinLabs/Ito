import Foundation

/// Container or text format of a subtitle payload, decided by content sniffing before file extension.
nonisolated enum SubtitleFormat: Hashable, Sendable {
    case srt
    case ass
    case ssa
    case vtt
    case zip
    case gzip
    /// Unsupported or unknown format; `extension` keeps the lowercased file extension for diagnostics only.
    case unsupported(extension: String)

    /// Subtitle text formats that the parsers can read.
    var isTextSubtitle: Bool {
        switch self {
        case .srt, .ass, .ssa, .vtt: true
        case .zip, .gzip, .unsupported: false
        }
    }

    init(fileExtension: String) {
        let lowered = fileExtension.lowercased()
        switch lowered {
        case "srt": self = .srt
        case "ass": self = .ass
        case "ssa": self = .ssa
        case "vtt": self = .vtt
        case "zip": self = .zip
        case "gz", "gzip": self = .gzip
        default: self = .unsupported(extension: lowered)
        }
    }
}
