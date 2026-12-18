import Foundation

/// Result of one provider's part of a search. One failing provider never fails the whole search.
nonisolated enum SubtitleProviderOutcome: Sendable {
    case candidates(SubtitleProviderID, [SubtitleCandidate])
    case failed(SubtitleProviderID, SubtitleProviderError)
    case skipped(SubtitleProviderID, SubtitleSkipReason)

    var provider: SubtitleProviderID {
        switch self {
        case let .candidates(provider, _), let .failed(provider, _), let .skipped(provider, _): provider
        }
    }
}

nonisolated enum SubtitleSkipReason: Equatable, Sendable {
    /// The person has not saved a key for this provider, so it was not searched.
    case needsKey
    case notConfigured
    /// The provider needs the series to be identified before it can search.
    case needsSeries
    case timedOut
}

/// Supplies the provider credential for one search or download. Results are only ever passed to the
/// provider; they are never logged or exposed.
nonisolated protocol SubtitleCredentialSource: Sendable {
    func credential(for provider: SubtitleProviderID) async -> SubtitleCredential?
}

/// Finds and downloads subtitles from every configured provider.
nonisolated protocol SubtitleFinding: Sendable {
    func search(_ request: SubtitleSearchRequest) async -> [SubtitleProviderOutcome]
    func download(_ candidate: SubtitleCandidate) async throws -> SubtitlePayload
}

nonisolated struct SubtitleFinder: SubtitleFinding {
    /// Per-provider search budget (spec §4.2), in nanoseconds for `Task.sleep(nanoseconds:)`.
    static let providerTimeoutNanoseconds: UInt64 = 15_000_000_000

    private let providers: [SubtitleProviderID: any SubtitleProvider]
    private let credentials: any SubtitleCredentialSource
    private let timeoutNanoseconds: UInt64
    private let searchCache: SubtitleSearchResultCache

    init(
        providers: [any SubtitleProvider],
        credentials: any SubtitleCredentialSource,
        timeoutNanoseconds: UInt64 = SubtitleFinder.providerTimeoutNanoseconds,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        var byID: [SubtitleProviderID: any SubtitleProvider] = [:]
        for provider in providers {
            byID[provider.id] = provider
        }
        self.providers = byID
        self.credentials = credentials
        self.timeoutNanoseconds = timeoutNanoseconds
        self.searchCache = SubtitleSearchResultCache(ttl: SubtitleSearchResultCache.defaultTTL, now: now)
    }

    func search(_ request: SubtitleSearchRequest) async -> [SubtitleProviderOutcome] {
        await withTaskGroup(of: SubtitleProviderOutcome.self) { group in
            for providerID in request.providers {
                group.addTask {
                    await self.searchOne(providerID, request: request)
                }
            }
            var outcomes: [SubtitleProviderOutcome] = []
            for await outcome in group {
                outcomes.append(outcome)
            }
        let ordered = request.providers.compactMap { id in outcomes.first { $0.provider == id } }
        return Self.droppingOfficialDuplicates(ordered)
        }
    }

    func download(_ candidate: SubtitleCandidate) async throws -> SubtitlePayload {
        guard let provider = providers[candidate.provider] else {
            throw SubtitleProviderError.invalidRequest
        }
        let credential = await credentials.credential(for: candidate.provider)
        if credential == nil, provider.capabilities.contains(.requiresCredential) {
            throw SubtitleProviderError.unauthorized
        }
        return try await provider.fetch(candidate, credential: credential)
    }

    private func searchOne(_ providerID: SubtitleProviderID, request: SubtitleSearchRequest) async -> SubtitleProviderOutcome {
        guard let provider = providers[providerID] else {
            return .skipped(providerID, .notConfigured)
        }
        let credential = await credentials.credential(for: providerID)
        if credential == nil, provider.capabilities.contains(.requiresCredential) {
            return .skipped(providerID, .needsKey)
        }
        if request.series == nil,
           provider.capabilities.contains(.needsAniListID) || !provider.capabilities.contains(.searchesByTitle) {
            return .skipped(providerID, .needsSeries)
        }
        let cacheKey = SubtitleSearchCacheKey(
            provider: providerID,
            series: request.series,
            season: request.episode.season,
            episode: request.episode.number,
            languages: request.languages,
            title: request.title
        )
        if let cached = await searchCache.candidates(for: cacheKey) {
            return .candidates(providerID, cached)
        }
        let query = SubtitleProviderQuery(
            series: request.series,
            episode: request.episode,
            languages: request.languages,
            seriesKey: nil,
            title: request.title,
            alternateTitles: request.alternateTitles
        )
        let timeoutNanoseconds = timeoutNanoseconds
        return await withTaskGroup(of: SubtitleProviderOutcome.self) { group in
            group.addTask {
                do {
                    let candidates = try await provider.search(query, credential: credential)
                    return .candidates(providerID, candidates)
                } catch SubtitleProviderError.notConfigured {
                    return .skipped(providerID, .notConfigured)
                } catch let error as SubtitleProviderError {
                    return .failed(providerID, error)
                } catch {
                    return .failed(providerID, .network(.unknown))
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                return .skipped(providerID, .timedOut)
            }
            let first = await group.next() ?? .skipped(providerID, .timedOut)
            group.cancelAll()
            if case let .candidates(_, candidates) = first {
                await searchCache.store(candidates, for: cacheKey)
            }
            return first
        }
    }

    /// Drops official-API candidates whose subtitle the keyless route already returned, so the keyless copy (which
    /// needs no download quota) is kept.
    private static func droppingOfficialDuplicates(_ outcomes: [SubtitleProviderOutcome]) -> [SubtitleProviderOutcome] {
        let keylessKeys = Set(outcomes.flatMap { outcome -> [String] in
            guard case let .candidates(id, candidates) = outcome, id == .openSubtitlesStremio else { return [] }
            return candidates.compactMap(\.duplicateKey)
        })
        guard !keylessKeys.isEmpty else { return outcomes }
        return outcomes.map { outcome in
            guard case let .candidates(id, candidates) = outcome, id == .opensubtitles else { return outcome }
            let kept = candidates.filter { candidate in
                candidate.duplicateKey.map { !keylessKeys.contains($0) } ?? true
            }
            return .candidates(id, kept)
        }
    }
}

/// Identity of one cached provider search (spec §3.8). Scoped to a finder instance, which lives for one player session.
nonisolated struct SubtitleSearchCacheKey: Hashable, Sendable {
    let provider: SubtitleProviderID
    let series: SeriesIdentity?
    let season: Int?
    let episode: Int
    let languages: [SubtitleLanguage]
    /// Title-only searches are keyed by their title so different shows never share results.
    let title: String
}

/// In-memory search results with a fixed time-to-live. Expired entries are dropped on read and on write.
actor SubtitleSearchResultCache {
    static let defaultTTL: TimeInterval = 30 * 60

    private struct Entry {
        let candidates: [SubtitleCandidate]
        let storedAt: Date
    }

    private let ttl: TimeInterval
    private let now: @Sendable () -> Date
    private var entries: [SubtitleSearchCacheKey: Entry] = [:]

    init(ttl: TimeInterval, now: @escaping @Sendable () -> Date) {
        self.ttl = ttl
        self.now = now
    }

    func candidates(for key: SubtitleSearchCacheKey) -> [SubtitleCandidate]? {
        guard let entry = entries[key] else { return nil }
        guard now().timeIntervalSince(entry.storedAt) < ttl else {
            entries[key] = nil
            return nil
        }
        return entry.candidates
    }

    func store(_ candidates: [SubtitleCandidate], for key: SubtitleSearchCacheKey) {
        let current = now()
        entries = entries.filter { current.timeIntervalSince($0.value.storedAt) < ttl }
        entries[key] = Entry(candidates: candidates, storedAt: current)
    }
}
