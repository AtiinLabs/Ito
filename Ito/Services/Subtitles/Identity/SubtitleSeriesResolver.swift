import Foundation

/// How a series identity was established. Evidence is `SeriesEvidence`, the same type the model carries.
/// Title matches and user choices are never silent.
nonisolated enum SeriesResolution: Equatable, Sendable {
    /// The identity carries the AniList id, plus the MAL id when the chain knew it. The resolver does not know the
    /// format, titles, episode count or season year. The AniList metadata fetch fills them in.
    case resolved(SeriesIdentity, evidence: SeriesEvidence)
    /// Several candidates matched, or a link was many-to-one. The caller must ask the user.
    case ambiguous
    case unresolved
}

nonisolated enum SubtitleSeriesResolverError: Error, Equatable, Sendable {
    /// A saved series choice is not a positive AniList id. It is never ignored silently.
    case malformedSavedChoice
}

/// Outcome of a lookup that can return several candidates.
nonisolated enum SubtitleSeriesLookupOutcome<Value: Equatable & Sendable>: Equatable, Sendable {
    case unique(Value)
    case ambiguous
    case none
}

/// Resolves a plugin media to an AniList series id, in the order the spec's resolver chain defines:
/// saved choice, tracker AniList link, tracker MAL link, Bangumi unique link, strict title match (opt-in), unresolved.
///
/// Each step is an injected loader, so the chain stays pure and testable. A throwing loader fails the whole
/// resolution: a failed lookup must not be read as "no match".
nonisolated struct SubtitleSeriesResolver: Sendable {
    typealias SavedChoiceLoader = @Sendable (MediaIdentity) async throws -> String?
    typealias TrackerAniListLoader = @Sendable (MediaIdentity) async throws -> Int?
    typealias TrackerMALLoader = @Sendable (MediaIdentity) async throws -> Int?
    typealias MALToAniListLoader = @Sendable (Int) async throws -> Int?
    typealias BangumiMALLoader = @Sendable (MediaIdentity) async throws -> SubtitleSeriesLookupOutcome<Int>
    typealias TitleMatchLoader = @Sendable (String) async throws -> SubtitleSeriesLookupOutcome<Int>

    private let savedChoice: SavedChoiceLoader
    private let trackerAniList: TrackerAniListLoader
    private let trackerMAL: TrackerMALLoader
    private let malToAniList: MALToAniListLoader
    private let bangumiMAL: BangumiMALLoader
    private let titleMatch: TitleMatchLoader

    init(
        savedChoice: @escaping SavedChoiceLoader,
        trackerAniList: @escaping TrackerAniListLoader,
        trackerMAL: @escaping TrackerMALLoader,
        malToAniList: @escaping MALToAniListLoader,
        bangumiMAL: @escaping BangumiMALLoader,
        titleMatch: @escaping TitleMatchLoader
    ) {
        self.savedChoice = savedChoice
        self.trackerAniList = trackerAniList
        self.trackerMAL = trackerMAL
        self.malToAniList = malToAniList
        self.bangumiMAL = bangumiMAL
        self.titleMatch = titleMatch
    }

    /// - Parameter title: the caller's display title. Title matching runs only when `titleMatchingEnabled` is true
    ///   and the title is non-empty.
    func resolve(
        _ media: MediaIdentity,
        title: String?,
        titleMatchingEnabled: Bool
    ) async throws -> SeriesResolution {
        if let saved = try await savedChoice(media) {
            guard let aniListID = Int(saved), aniListID > 0 else {
                throw SubtitleSeriesResolverError.malformedSavedChoice
            }
            return .resolved(Self.identity(aniListID: aniListID), evidence: .userChoice)
        }

        if let aniListID = try await trackerAniList(media) {
            return .resolved(Self.identity(aniListID: aniListID), evidence: .trackerLink)
        }

        if let malID = try await trackerMAL(media), let aniListID = try await malToAniList(malID) {
            return .resolved(Self.identity(aniListID: aniListID, malID: malID), evidence: .malIDLookup)
        }

        switch try await bangumiMAL(media) {
        case .ambiguous:
            return .ambiguous
        case .unique(let malID):
            if let aniListID = try await malToAniList(malID) {
                return .resolved(Self.identity(aniListID: aniListID, malID: malID), evidence: .bangumiUnique)
            }
        case .none:
            break
        }

        if titleMatchingEnabled, let title, !title.isEmpty {
            switch try await titleMatch(title) {
            case .ambiguous:
                return .ambiguous
            case .unique(let aniListID):
                return .resolved(Self.identity(aniListID: aniListID), evidence: .titleMatch)
            case .none:
                break
            }
        }

        return .unresolved
    }

    private static func identity(aniListID: Int, malID: Int? = nil) -> SeriesIdentity {
        SeriesIdentity(aniListID: aniListID, malID: malID, format: nil, episodeCount: nil, titles: [], seasonYear: nil)
    }

    /// Keys a title for exact matching: case and punctuation are ignored, letters and digits are kept.
    static func normalizedTitleKey(_ title: String) -> String {
        title.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Unique only when exactly one candidate's title matches exactly. Several exact matches are ambiguous.
    static func titleMatchOutcome(
        title: String,
        candidates: [AniListSeriesCandidate]
    ) -> SubtitleSeriesLookupOutcome<Int> {
        let key = normalizedTitleKey(title)
        guard !key.isEmpty else { return .none }
        let matches = candidates.filter { normalizedTitleKey($0.title) == key }
        switch matches.count {
        case 0: return .none
        case 1: return .unique(matches[0].aniListID)
        default: return .ambiguous
        }
    }
}
