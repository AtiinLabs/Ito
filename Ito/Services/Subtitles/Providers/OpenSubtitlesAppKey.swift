import Foundation

/// The OpenSubtitles API key, read from the app's Info.plist. The build setting `OPENSUBTITLES_API_KEY` supplies it.
/// A missing value, an empty value or an unexpanded build setting counts as not configured. The key is never logged.
nonisolated enum OpenSubtitlesAppKey {
    static let infoDictionaryKey = "ITOOpenSubtitlesAPIKey"

    static var current: String? {
        value(in: .main)
    }

    static func value(in bundle: Bundle) -> String? {
        guard let raw = bundle.object(forInfoDictionaryKey: infoDictionaryKey) as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("$(") else { return nil }
        return trimmed
    }
}
