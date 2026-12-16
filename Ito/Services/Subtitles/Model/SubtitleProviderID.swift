import Foundation

/// Stable identifier of a subtitle provider. Raw values are persisted in cache manifests and settings keys.
nonisolated enum SubtitleProviderID: String, CaseIterable, Hashable, Sendable {
    case jimaku
    case subdl
    case opensubtitles
}
