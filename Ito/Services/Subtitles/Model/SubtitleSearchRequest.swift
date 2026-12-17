import Foundation

/// Provider-independent series identity for a search, as defined by the architecture spec §2.2. How it was
/// established is carried by the resolution (`SeriesResolution.resolved(_:evidence:)`), not here.
nonisolated struct SeriesIdentity: Hashable, Sendable {
    let aniListID: Int
    let malID: Int?
    let format: AnimeFormat?
    let episodeCount: Int?
    /// Romaji, English, native and synonym titles, most preferred first.
    let titles: [String]
    let seasonYear: Int?
}

/// AniList media format. `movie` disables the episode parameter; `episodeCount` is per entry, not per season.
nonisolated enum AnimeFormat: String, Hashable, Sendable {
    case tv = "TV"
    case tvShort = "TV_SHORT"
    case movie = "MOVIE"
    case special = "SPECIAL"
    case ova = "OVA"
    case ona = "ONA"
    case music = "MUSIC"
}

nonisolated enum SeriesEvidence: Hashable, Sendable {
    /// Series identified through the user's tracker link.
    case trackerLink
    /// Series identified through a MyAnimeList ID lookup.
    case malIDLookup
    /// Series identified because one Bangumi entry is unique for the title.
    case bangumiUnique
    /// Series the user picked explicitly.
    case userChoice
    /// Series matched by title text. Used only when the user opted into title matching.
    case titleMatch
}

/// The episode being searched for. `season` is set only when the user supplied it; season is never inferred.
nonisolated struct EpisodeTarget: Hashable, Sendable {
    let number: Int
    let season: Int?
    let evidence: EpisodeEvidence
}

nonisolated enum EpisodeEvidence: Hashable, Sendable {
    case userProvided
    case metadata
    case fileName
}

/// A provider-specific series key (for example a Jimaku entry id). Opaque to callers.
nonisolated struct ProviderSeriesKey: Hashable, Sendable {
    let provider: SubtitleProviderID
    let value: String
}

/// One subtitle search for the media and episode the user is watching.
nonisolated struct SubtitleSearchRequest: Hashable, Sendable {
    let media: MediaIdentity
    /// Stable key for the episode, used for cache and manifest scoping. Never a URL or file path.
    let episodeKey: String
    /// The resolved series, or nil when only the title is known; title-based providers still search.
    let series: SeriesIdentity?
    let episode: EpisodeTarget
    let languages: [SubtitleLanguage]
    let providers: [SubtitleProviderID]
    /// Primary search title and alternates (romaji, English, native), for providers that search by title.
    var title: String = ""
    var alternateTitles: [String] = []
}
