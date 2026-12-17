import Foundation

/// Stable identifier of a subtitle provider. Raw values are persisted in cache manifests and settings keys.
nonisolated enum SubtitleProviderID: String, CaseIterable, Hashable, Sendable {
    /// OpenSubtitles through Stremio's keyless add-on endpoint: no key and no daily download allowance.
    case openSubtitlesStremio = "opensubtitles-stremio"
    case opensubtitles
    case jimaku
    case subdl

    /// Product name. Provider names are proper nouns and are not translated.
    var displayName: String {
        switch self {
        case .openSubtitlesStremio: "OpenSubtitles (Stremio)"
        case .opensubtitles: "OpenSubtitles"
        case .jimaku: "Jimaku"
        case .subdl: "SubDL"
        }
    }
}
