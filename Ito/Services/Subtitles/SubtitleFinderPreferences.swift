import Foundation

/// Subtitle finder settings, read when a search starts (spec §4.5, §4.6, §6).
nonisolated struct SubtitleFinderPreferences: Equatable, Sendable {
    let autoFindMode: SubtitleAutoFindModePreference
    /// Ordered search languages. The first entry is the primary language.
    let languages: [SubtitleLanguage]
    let allowTitleMatching: Bool
    /// Whether automatic search may spend quota on providers that charge per download.
    let useQuotaAutomatically: Bool

    init(
        autoFindMode: SubtitleAutoFindModePreference = .off,
        languages: [SubtitleLanguage] = SubtitleFinderPreferences.defaultLanguages(),
        allowTitleMatching: Bool = false,
        useQuotaAutomatically: Bool = false
    ) {
        self.autoFindMode = autoFindMode
        self.languages = languages
        self.allowTitleMatching = allowTitleMatching
        self.useQuotaAutomatically = useQuotaAutomatically
    }

    /// Languages from the system preference order, with Japanese appended when no Japanese tag is present.
    static func defaultLanguages(preferredLanguages: [String] = Locale.preferredLanguages) -> [SubtitleLanguage] {
        var languages = uniqueLanguages(from: preferredLanguages)
        if languages.isEmpty {
            languages = [.english]
        }
        if !languages.contains(where: { $0.code == SubtitleLanguage.japanese.code }) {
            languages.append(.japanese)
        }
        return languages
    }

    /// Decodes the stored JSON array of BCP-47 tags. Missing or unreadable values fall back to the defaults.
    static func languages(fromJSON json: String) -> [SubtitleLanguage] {
        guard let tags = try? JSONDecoder().decode([String].self, from: Data(json.utf8)) else {
            return defaultLanguages()
        }
        let languages = uniqueLanguages(from: tags)
        return languages.isEmpty ? defaultLanguages() : languages
    }

    private static func uniqueLanguages(from tags: [String]) -> [SubtitleLanguage] {
        var languages: [SubtitleLanguage] = []
        for tag in tags {
            guard let language = SubtitleLanguage(tag: tag), !languages.contains(language) else { continue }
            languages.append(language)
        }
        return languages
    }
}

extension SubtitleProviderID {
    /// Whether a download draws on a paid or capped quota. Automatic search skips these unless the user opts in.
    var costsQuota: Bool {
        self == .subdl || self == .opensubtitles
    }
}
