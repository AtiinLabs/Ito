import Foundation
import XCTest
import ito_runner
@testable import Ito

final class SubtitleFinderCapabilityTests: XCTestCase {
    func testKeylessProviderIsSearchedWithoutACredential() async {
        let provider = RecordingSubtitleProvider(
            id: .jimaku,
            capabilities: [.search, .searchesByTitle],
            result: .success([candidate("jimaku-ep1", provider: .jimaku)])
        )
        let finder = makeFinder(providers: [provider], credentials: StaticCredentials())

        let outcomes = await finder.search(request(providers: [.jimaku], series: identity()))

        guard case let .candidates(id, candidates) = outcomes.first else {
            return XCTFail("a keyless provider must still be searched, got \(outcomes)")
        }
        XCTAssertEqual(id, .jimaku)
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(provider.credentials.count, 1)
        XCTAssertNil(provider.credentials.first ?? nil)
    }

    func testCredentialGatedProviderWithoutKeyIsSkippedBeforeAnySearch() async {
        let provider = RecordingSubtitleProvider(
            id: .subdl,
            capabilities: [.search, .requiresCredential, .searchesByTitle],
            result: .success([candidate("subdl-ep1", provider: .subdl)])
        )
        let finder = makeFinder(providers: [provider], credentials: StaticCredentials())

        let outcomes = await finder.search(request(providers: [.subdl], series: identity()))

        guard case let .skipped(id, reason) = outcomes.first else {
            return XCTFail("a gated provider without a key must be skipped, got \(outcomes)")
        }
        XCTAssertEqual(id, .subdl)
        XCTAssertEqual(reason, .needsKey)
        XCTAssertTrue(provider.queries.isEmpty, "a gated provider without a key must not be called")
    }

    func testSeriesDependentProviderIsSkippedWhenNoSeriesIsResolved() async {
        let provider = RecordingSubtitleProvider(
            id: .jimaku,
            capabilities: [.search],
            result: .success([candidate("jimaku-ep1", provider: .jimaku)])
        )
        let finder = makeFinder(providers: [provider], credentials: StaticCredentials())

        let outcomes = await finder.search(request(providers: [.jimaku], series: nil))

        guard case let .skipped(id, reason) = outcomes.first else {
            return XCTFail("a provider that needs a series must be skipped, got \(outcomes)")
        }
        XCTAssertEqual(id, .jimaku)
        XCTAssertEqual(reason, .needsSeries)
        XCTAssertTrue(provider.queries.isEmpty)
    }

    func testAniListKeyedProviderIsSkippedEvenWhenItCanSearchByTitle() async {
        let provider = RecordingSubtitleProvider(
            id: .jimaku,
            capabilities: [.search, .searchesByTitle, .needsAniListID],
            result: .success([candidate("jimaku-ep1", provider: .jimaku)])
        )
        let finder = makeFinder(providers: [provider], credentials: StaticCredentials())

        let outcomes = await finder.search(request(providers: [.jimaku], series: nil, title: "Example"))

        guard case let .skipped(_, reason) = outcomes.first else {
            return XCTFail("an AniList-keyed provider must not run without a resolved series, got \(outcomes)")
        }
        XCTAssertEqual(reason, .needsSeries)
        XCTAssertTrue(provider.queries.isEmpty)
    }

    func testTitleOnlySearchReachesATitleCapableProviderWithItsTitles() async {
        let provider = RecordingSubtitleProvider(
            id: .opensubtitles,
            capabilities: [.search, .searchesByTitle],
            result: .success([candidate("os-ep1", provider: .opensubtitles)])
        )
        let finder = makeFinder(providers: [provider], credentials: StaticCredentials())

        let outcomes = await finder.search(
            request(providers: [.opensubtitles], series: nil, title: "Primary Title", alternateTitles: ["Alternate"])
        )

        guard case let .candidates(id, _) = outcomes.first else {
            return XCTFail("a title-only search must reach a title-capable provider, got \(outcomes)")
        }
        XCTAssertEqual(id, .opensubtitles)
        let query = provider.queries.first
        XCTAssertNil(query?.series)
        XCTAssertEqual(query?.title, "Primary Title")
        XCTAssertEqual(query?.alternateTitles, ["Alternate"])
    }

    func testProviderReportingNotConfiguredIsSkippedRatherThanFailed() async {
        let provider = RecordingSubtitleProvider(
            id: .jimaku,
            capabilities: [.search],
            result: .failure(.notConfigured)
        )
        let finder = makeFinder(providers: [provider], credentials: StaticCredentials())

        let outcomes = await finder.search(request(providers: [.jimaku], series: identity()))

        guard case let .skipped(id, reason) = outcomes.first else {
            return XCTFail("a provider missing app configuration must be skipped, got \(outcomes)")
        }
        XCTAssertEqual(id, .jimaku)
        XCTAssertEqual(reason, .notConfigured)
    }

    func testOfficialCandidateDuplicatingAKeylessResultIsDropped() async {
        let keyless = RecordingSubtitleProvider(
            id: .openSubtitlesStremio,
            capabilities: [.search, .searchesByTitle],
            result: .success([duplicateCandidate("stremio-1", provider: .openSubtitlesStremio, key: "opensubtitles:77")])
        )
        let official = RecordingSubtitleProvider(
            id: .opensubtitles,
            capabilities: [.search, .searchesByTitle],
            result: .success([
                duplicateCandidate("os-77", provider: .opensubtitles, key: "opensubtitles:77"),
                duplicateCandidate("os-78", provider: .opensubtitles, key: "opensubtitles:78"),
                candidate("os-no-key", provider: .opensubtitles)
            ])
        )
        let finder = makeFinder(providers: [keyless, official], credentials: StaticCredentials())

        let outcomes = await finder.search(
            request(providers: [.openSubtitlesStremio, .opensubtitles], series: nil, title: "Show")
        )

        let officialValues = outcomes.compactMap { outcome -> [String]? in
            guard case let .candidates(.opensubtitles, candidates) = outcome else { return nil }
            return candidates.map(\.id.value)
        }
        XCTAssertEqual(officialValues, [["os-78", "os-no-key"]],
                       "the official copy of a keyless result must be dropped, the keyless copy kept")
        guard case let .candidates(_, keylessKept) = outcomes.first else {
            return XCTFail("the keyless route must keep its results, got \(outcomes)")
        }
        XCTAssertEqual(keylessKept.map(\.id.value), ["stremio-1"])
    }

    func testTitleIsPartOfTheSearchCacheIdentity() async {
        let provider = RecordingSubtitleProvider(
            id: .opensubtitles,
            capabilities: [.search, .searchesByTitle],
            result: .success([candidate("os-ep1", provider: .opensubtitles)])
        )
        let finder = makeFinder(providers: [provider], credentials: StaticCredentials())

        _ = await finder.search(request(providers: [.opensubtitles], series: nil, title: "Show One"))
        _ = await finder.search(request(providers: [.opensubtitles], series: nil, title: "Show Two"))
        XCTAssertEqual(provider.queries.map(\.title), ["Show One", "Show Two"],
                       "different titles must never share a cached result")

        _ = await finder.search(request(providers: [.opensubtitles], series: nil, title: "Show One"))
        XCTAssertEqual(provider.queries.count, 2, "a repeated title must be served from the cache")
    }

    // MARK: - Helpers

    private func makeFinder(providers: [any SubtitleProvider], credentials: StaticCredentials) -> SubtitleFinder {
        SubtitleFinder(providers: providers, credentials: credentials, timeoutNanoseconds: 5_000_000_000)
    }

    private func identity() -> SeriesIdentity {
        SeriesIdentity(aniListID: 1, malID: nil, format: .tv, episodeCount: nil, titles: ["Example Show"], seasonYear: nil)
    }

    private func request(
        providers: [SubtitleProviderID],
        series: SeriesIdentity?,
        title: String = "",
        alternateTitles: [String] = []
    ) -> SubtitleSearchRequest {
        var searchRequest = SubtitleSearchRequest(
            media: MediaIdentity(pluginId: "test-plugin", canonicalMediaId: "show-1", mediaKind: .anime),
            episodeKey: "ep-1",
            series: series,
            episode: EpisodeTarget(number: 1, season: nil, evidence: .userProvided),
            languages: [.english],
            providers: providers
        )
        searchRequest.title = title
        searchRequest.alternateTitles = alternateTitles
        return searchRequest
    }

    private func candidate(_ value: String, provider: SubtitleProviderID) -> SubtitleCandidate {
        SubtitleCandidate(
            id: SubtitleCandidateID(provider: provider, value: value),
            provider: provider,
            displayName: value,
            language: .english,
            languageEvidence: .provider,
            format: .srt,
            episode: .exact,
            flags: [],
            downloadCount: nil,
            fetch: .url(URL(fileURLWithPath: "/tmp/\(value).srt")),
            providerScore: nil
        )
    }

    private func duplicateCandidate(_ value: String, provider: SubtitleProviderID, key: String) -> SubtitleCandidate {
        var result = candidate(value, provider: provider)
        result.duplicateKey = key
        return result
    }
}

private struct StaticCredentials: SubtitleCredentialSource {
    var secrets: [SubtitleProviderID: String] = [:]

    func credential(for provider: SubtitleProviderID) async -> SubtitleCredential? {
        secrets[provider].map { SubtitleCredential(provider: provider, secret: $0) }
    }
}

/// Records every query and credential it receives, so tests can assert what the finder passed through.
private final class RecordingSubtitleProvider: SubtitleProvider, @unchecked Sendable {
    let id: SubtitleProviderID
    let capabilities: SubtitleProviderCapabilities
    private let result: Result<[SubtitleCandidate], SubtitleProviderError>
    private let lock = NSLock()
    private var recordedQueries: [SubtitleProviderQuery] = []
    private var recordedCredentials: [SubtitleCredential?] = []

    init(
        id: SubtitleProviderID,
        capabilities: SubtitleProviderCapabilities,
        result: Result<[SubtitleCandidate], SubtitleProviderError>
    ) {
        self.id = id
        self.capabilities = capabilities
        self.result = result
    }

    var queries: [SubtitleProviderQuery] {
        locked { recordedQueries }
    }

    var credentials: [SubtitleCredential?] {
        locked { recordedCredentials }
    }

    func search(_ query: SubtitleProviderQuery, credential: SubtitleCredential?) async throws -> [SubtitleCandidate] {
        locked {
            recordedQueries.append(query)
            recordedCredentials.append(credential)
        }
        return try result.get()
    }

    func fetch(_ candidate: SubtitleCandidate, credential: SubtitleCredential?) async throws -> SubtitlePayload {
        throw SubtitleProviderError.invalidRequest
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
