import Foundation

/// The provider-neutral inputs for one provider search. Built by the finder, consumed by providers.
nonisolated struct SubtitleProviderQuery: Hashable, Sendable {
    let series: SeriesIdentity
    let episode: EpisodeTarget
    let languages: [SubtitleLanguage]
    let seriesKey: ProviderSeriesKey?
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
}
