import Foundation
import XCTest
import ito_runner
@testable import Ito

final class SubtitleFinderTests: XCTestCase {
    func testFailingProviderDoesNotFailTheSearch() async throws {
        let jimakuCandidate = candidate("jimaku-ep1", provider: .jimaku)
        let finder = SubtitleFinder(
            providers: [
                FakeSubtitleProvider(id: .jimaku, searchResult: .failure(.httpStatus(503))),
                FakeSubtitleProvider(id: .subdl, searchResult: .success([jimakuCandidate]))
            ],
            credentials: FakeCredentials(secrets: [.jimaku: "key-jimaku", .subdl: "key-subdl"]),
            timeoutNanoseconds: 5_000_000_000
        )

        let outcomes = await finder.search(request(providers: [.jimaku, .subdl]))

        XCTAssertEqual(outcomes.map(\.provider), [.jimaku, .subdl])
        guard case let .failed(failedProvider, error) = outcomes[0] else {
            return XCTFail("jimaku must report its own failure, got \(outcomes[0])")
        }
        XCTAssertEqual(failedProvider, .jimaku)
        XCTAssertEqual(error, .httpStatus(503))
        guard case let .candidates(succeededProvider, candidates) = outcomes[1] else {
            return XCTFail("subdl must still deliver its candidates, got \(outcomes[1])")
        }
        XCTAssertEqual(succeededProvider, .subdl)
        XCTAssertEqual(candidates.map(\.id), [jimakuCandidate.id])
    }

    func testOutcomesFollowTheRequestedProviderOrder() async {
        let finder = SubtitleFinder(
            providers: [
                FakeSubtitleProvider(id: .jimaku, searchResult: .success([])),
                FakeSubtitleProvider(id: .subdl, searchResult: .success([]))
            ],
            credentials: FakeCredentials(),
            timeoutNanoseconds: 5_000_000_000
        )

        let outcomes = await finder.search(request(providers: [.subdl, .jimaku]))

        XCTAssertEqual(outcomes.map(\.provider), [.subdl, .jimaku])
    }

    func testProviderRequiringCredentialIsSkippedWhenNoneIsStored() async {
        let finder = SubtitleFinder(
            providers: [
                FakeSubtitleProvider(
                    id: .jimaku,
                    capabilities: [.search, .requiresCredential],
                    searchResult: .success([candidate("jimaku-ep1", provider: .jimaku)])
                )
            ],
            credentials: FakeCredentials(),
            timeoutNanoseconds: 5_000_000_000
        )

        let outcomes = await finder.search(request(providers: [.jimaku]))

        guard case let .skipped(provider, reason) = outcomes.first else {
            return XCTFail("a credential-gated provider without a key must be skipped, got \(outcomes)")
        }
        XCTAssertEqual(provider, .jimaku)
        XCTAssertEqual(reason, .needsKey)
    }

    func testCredentialForProviderIsPassedThroughToSearch() async {
        let finder = SubtitleFinder(
            providers: [
                FakeSubtitleProvider(
                    id: .jimaku,
                    capabilities: [.search, .requiresCredential],
                    searchResult: .success([candidate("jimaku-ep1", provider: .jimaku)]),
                    requiredSecret: "key-123"
                )
            ],
            credentials: FakeCredentials(secrets: [.jimaku: "key-123"]),
            timeoutNanoseconds: 5_000_000_000
        )

        let outcomes = await finder.search(request(providers: [.jimaku]))

        guard case let .candidates(provider, candidates) = outcomes.first else {
            return XCTFail("a stored credential must reach the provider, got \(outcomes)")
        }
        XCTAssertEqual(provider, .jimaku)
        XCTAssertEqual(candidates.count, 1)
    }

    func testRequestedProviderWithoutRegistrationIsNotConfigured() async {
        let finder = SubtitleFinder(
            providers: [FakeSubtitleProvider(id: .jimaku, searchResult: .success([]))],
            credentials: FakeCredentials(),
            timeoutNanoseconds: 5_000_000_000
        )

        let outcomes = await finder.search(request(providers: [.subdl]))

        guard case let .skipped(provider, reason) = outcomes.first else {
            return XCTFail("an unregistered provider must be skipped, got \(outcomes)")
        }
        XCTAssertEqual(provider, .subdl)
        XCTAssertEqual(reason, .notConfigured)
    }

    func testProviderThatExceedsItsBudgetIsSkippedAsTimedOut() async {
        let finder = SubtitleFinder(
            providers: [
                HangingSubtitleProvider(id: .jimaku),
                FakeSubtitleProvider(id: .subdl, searchResult: .success([candidate("subdl-ep1", provider: .subdl)]))
            ],
            credentials: FakeCredentials(secrets: [.jimaku: "key-jimaku", .subdl: "key-subdl"]),
            timeoutNanoseconds: 1_000_000
        )

        let outcomes = await finder.search(request(providers: [.jimaku, .subdl]))

        guard case let .skipped(hungProvider, reason) = outcomes[0] else {
            return XCTFail("a hung provider must not block the search, got \(outcomes[0])")
        }
        XCTAssertEqual(hungProvider, .jimaku)
        XCTAssertEqual(reason, .timedOut)
    }

    func testCancelledSearchDeliversNoCandidates() async {
        let finder = SubtitleFinder(
            providers: [FakeSubtitleProvider(id: .jimaku, searchResult: .success([candidate("jimaku-ep1", provider: .jimaku)]))],
            credentials: FakeCredentials(),
            timeoutNanoseconds: 5_000_000_000
        )
        let searchRequest = request(providers: [.jimaku])

        // The search starts only once the task has observed its own cancellation, so the outcome
        // never depends on scheduling.
        let task = Task {
            while !Task.isCancelled {
                await Task.yield()
            }
            return await finder.search(searchRequest)
        }
        task.cancel()
        let outcomes = await task.value

        let delivered = outcomes.contains { outcome in
            if case .candidates = outcome { return true }
            return false
        }
        XCTAssertFalse(delivered, "a cancelled search must not hand candidates to the caller")
    }

    func testDownloadReturnsBytesFromTheProviderThatOwnsTheCandidate() async throws {
        let subdlCandidate = candidate("subdl-ep1", provider: .subdl)
        let finder = SubtitleFinder(
            providers: [
                FakeSubtitleProvider(id: .jimaku, searchResult: .success([])),
                FakeSubtitleProvider(id: .subdl, searchResult: .success([]), payload: Data("1\n".utf8))
            ],
            credentials: FakeCredentials(secrets: [.subdl: "key-subdl"]),
            timeoutNanoseconds: 5_000_000_000
        )

        let payload = try await finder.download(subdlCandidate)

        XCTAssertEqual(payload.bytes, Data("1\n".utf8))
        XCTAssertEqual(payload.candidate.id, subdlCandidate.id)
    }

    func testDownloadForUnregisteredProviderFailsAsInvalidRequest() async {
        let finder = SubtitleFinder(
            providers: [FakeSubtitleProvider(id: .jimaku, searchResult: .success([]))],
            credentials: FakeCredentials(),
            timeoutNanoseconds: 5_000_000_000
        )

        do {
            _ = try await finder.download(candidate("os-ep1", provider: .opensubtitles))
            XCTFail("downloading from an unregistered provider must throw")
        } catch {
            XCTAssertEqual(error as? SubtitleProviderError, .invalidRequest)
        }
    }

    // MARK: - Helpers

    private func request(providers: [SubtitleProviderID]) -> SubtitleSearchRequest {
        SubtitleSearchRequest(
            media: MediaIdentity(pluginId: "test-plugin", canonicalMediaId: "show-1", mediaKind: .anime),
            episodeKey: "ep-1",
            series: SeriesIdentity(aniListID: 1, malID: nil, format: .tv, episodeCount: nil, titles: ["Example Show"], seasonYear: nil),
            episode: EpisodeTarget(number: 1, season: nil, evidence: .userProvided),
            languages: [.japanese, .english],
            providers: providers
        )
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
}

private struct FakeCredentials: SubtitleCredentialSource {
    var secrets: [SubtitleProviderID: String] = [:]

    func credential(for provider: SubtitleProviderID) async -> SubtitleCredential? {
        secrets[provider].map { SubtitleCredential(provider: provider, secret: $0) }
    }
}

private struct FakeSubtitleProvider: SubtitleProvider {
    let id: SubtitleProviderID
    var capabilities: SubtitleProviderCapabilities = [.search]
    let searchResult: Result<[SubtitleCandidate], SubtitleProviderError>
    var payload: Data = Data()
    /// When set, `search` rejects any credential whose secret differs, so the finder must pass the right key.
    var requiredSecret: String?

    func search(_ query: SubtitleProviderQuery, credential: SubtitleCredential?) async throws -> [SubtitleCandidate] {
        try Task.checkCancellation()
        if let requiredSecret, credential?.secret != requiredSecret {
            throw SubtitleProviderError.unauthorized
        }
        return try searchResult.get()
    }

    func fetch(_ candidate: SubtitleCandidate, credential: SubtitleCredential?) async throws -> SubtitlePayload {
        SubtitlePayload(candidate: candidate, bytes: payload)
    }
}

/// Never answers on its own; it only finishes when the finder cancels it.
private struct HangingSubtitleProvider: SubtitleProvider {
    let id: SubtitleProviderID
    let capabilities: SubtitleProviderCapabilities = [.search]

    func search(_ query: SubtitleProviderQuery, credential: SubtitleCredential?) async throws -> [SubtitleCandidate] {
        try await Task.sleep(nanoseconds: 3_600_000_000_000)
        return []
    }

    func fetch(_ candidate: SubtitleCandidate, credential: SubtitleCredential?) async throws -> SubtitlePayload {
        throw SubtitleProviderError.invalidRequest
    }
}
