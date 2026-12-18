import Foundation

/// Stable identity of one candidate within a single search result set.
nonisolated struct SubtitleCandidateID: Hashable, Sendable {
    let provider: SubtitleProviderID
    let value: String
}

/// Where a provider fetches a candidate's bytes. Provider-private; never logged or persisted with credentials.
nonisolated enum SubtitleFetchDescriptor: Hashable, Sendable {
    case url(URL)
    case subdlFile(id: String)
    /// A provider-scoped file identifier resolved by the provider at fetch time.
    case providerFile(id: String)
}

/// Why a candidate's language was assigned.
nonisolated enum LanguageEvidence: Hashable, Sendable {
    /// The provider declared the language explicitly.
    case provider
    /// The language tag was parsed from the file name.
    case fileName
    /// No tag was present; the language is an assumption from the provider's catalog.
    case assumed
}

/// How a candidate's episode number relates to the requested episode.
nonisolated enum EpisodeMatch: Hashable, Sendable {
    case exact
    /// The candidate covers an inclusive range that contains the requested episode.
    case range(lower: Int, upper: Int)
    case none
    /// The candidate names a different episode.
    case mismatch
    /// No episode number could be parsed. Never treated as exact.
    case unknown
}

nonisolated struct SubtitleFlags: OptionSet, Hashable, Sendable {
    let rawValue: Int

    static let hearingImpaired = SubtitleFlags(rawValue: 1 << 0)
    static let forced = SubtitleFlags(rawValue: 1 << 1)
    static let ocr = SubtitleFlags(rawValue: 1 << 2)
    static let dualLanguage = SubtitleFlags(rawValue: 1 << 3)
    static let signsOnly = SubtitleFlags(rawValue: 1 << 4)
}

/// One subtitle offered by a provider for a search. Values are provider-normalized, not yet fetched.
nonisolated struct SubtitleCandidate: Hashable, Sendable {
    let id: SubtitleCandidateID
    let provider: SubtitleProviderID
    let displayName: String
    let language: SubtitleLanguage?
    let languageEvidence: LanguageEvidence
    let format: SubtitleFormat
    let episode: EpisodeMatch
    let flags: SubtitleFlags
    let downloadCount: Int?
    let fetch: SubtitleFetchDescriptor
    /// Provider rank hint for stable ordering; higher is better. Nil when the provider gives none.
    let providerScore: Double?
    /// The show or movie title the provider files this subtitle under; nil when unknown. Used to trust title-based results.
    var featureTitle: String?
    /// Cross-provider identity of the same subtitle (e.g. `opensubtitles:<id>`); nil when none is given.
    var duplicateKey: String?
}
