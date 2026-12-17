import Foundation

/// Stable identifier of a subtitle provider. Raw values are persisted in cache manifests and settings keys.
nonisolated enum SubtitleProviderID: String, CaseIterable, Hashable, Sendable {
    case opensubtitles
    case jimaku
    case subdl

    /// Product name. Provider names are proper nouns and are not translated.
    var displayName: String {
        switch self {
        case .opensubtitles: "OpenSubtitles"
        case .jimaku: "Jimaku"
        case .subdl: "SubDL"
        }
    }
}
