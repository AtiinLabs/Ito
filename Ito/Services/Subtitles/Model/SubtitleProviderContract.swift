import Foundation

/// The provider-neutral inputs for one provider search. Built by the finder, consumed by providers.
nonisolated struct SubtitleProviderQuery: Hashable, Sendable {
    /// The resolved series, or nil when only the title is known.
    let series: SeriesIdentity?
    let episode: EpisodeTarget
    let languages: [SubtitleLanguage]
    let seriesKey: ProviderSeriesKey?
    /// Primary search title and alternates, for providers that search by title.
    var title: String = ""
    var alternateTitles: [String] = []
}

/// An API key or token for one provider. Held in memory only for the request; never logged or persisted here.
nonisolated struct SubtitleCredential: Hashable, Sendable {
    let provider: SubtitleProviderID
    let secret: String

    /// Redacted on purpose: credentials must not appear in logs or diagnostics.
    var description: String { "SubtitleCredential(\(provider.rawValue), <redacted>)" }
}

/// Bytes fetched from a provider before format detection and decoding.
nonisolated struct SubtitlePayload: Hashable, Sendable {
    let candidate: SubtitleCandidate
    let bytes: Data
}

/// What a provider can do, used by the finder to plan searches and show setup state.
nonisolated struct SubtitleProviderCapabilities: OptionSet, Hashable, Sendable {
    let rawValue: Int

    static let search = SubtitleProviderCapabilities(rawValue: 1 << 0)
    static let seriesLookup = SubtitleProviderCapabilities(rawValue: 1 << 1)
    static let requiresCredential = SubtitleProviderCapabilities(rawValue: 1 << 2)
    /// Can search with only a title, without a resolved series.
    static let searchesByTitle = SubtitleProviderCapabilities(rawValue: 1 << 3)
    /// Needs the AniList id of a resolved series.
    static let needsAniListID = SubtitleProviderCapabilities(rawValue: 1 << 4)
}
