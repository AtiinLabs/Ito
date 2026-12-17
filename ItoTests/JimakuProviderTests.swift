import Foundation
import XCTest
@testable import Ito

@MainActor
final class JimakuProviderTests: XCTestCase {
    nonisolated private static let credential = SubtitleCredential(provider: .jimaku, secret: "key-abc")
    nonisolated private static let searchAniList = "/api/entries/search?anilist_id=1&anime=true"
    nonisolated private static let searchFrieren = "/api/entries/search?query=Frieren&anime=true"
    nonisolated private static let filesFor42 = "/api/entries/42/files?episode=3"

    func testSearchResolvesTheAniListEntryThenListsItsFilesForTheEpisode() async throws {
        let files = try Self.filesRoute([Self.file("Frieren - 03 [En].srt", size: 1_000)])
        let stub = JimakuTransportStub(routes: [
            Self.searchAniList: .ok(#"[{"id":42}]"#),
            Self.filesFor42: files
        ])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(), credential: Self.credential)

        XCTAssertEqual(stub.keys, [Self.searchAniList, Self.filesFor42])
        XCTAssertEqual(candidates.map(\.displayName), ["Frieren - 03 [En].srt"])
        let candidate = try XCTUnwrap(candidates.first)
        XCTAssertEqual(candidate.format, .srt)
        XCTAssertEqual(candidate.episode, .unknown)
        guard case let .url(url) = candidate.fetch else {
            return XCTFail("Jimaku candidates must fetch by URL")
        }
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "jimaku.cc")
    }

    func testAniListLookupWithNoEntryFallsBackToTitleSearch() async throws {
        let files = try Self.filesRoute([Self.file("Frieren - 03.srt")])
        let stub = JimakuTransportStub(routes: [
            Self.searchAniList: .ok("[]"),
            Self.searchFrieren: .ok(#"[{"id":42}]"#),
            Self.filesFor42: files
        ])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(), credential: Self.credential)

        XCTAssertEqual(stub.keys, [Self.searchAniList, Self.searchFrieren, Self.filesFor42])
        XCTAssertEqual(candidates.map(\.displayName), ["Frieren - 03.srt"])
    }

    func testMoreThanOneAniListEntryIsAmbiguousSoNoEntryOrFileIsChosen() async throws {
        let stub = JimakuTransportStub(routes: [Self.searchAniList: .ok(#"[{"id":42},{"id":43}]"#)])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(), credential: Self.credential)

        XCTAssertEqual(candidates, [])
        XCTAssertEqual(stub.keys, [Self.searchAniList])
    }

    func testAniListEntryIsTheSeriesKeyAndAmbiguityLeavesNoKey() async throws {
        let resolved = JimakuTransportStub(routes: [Self.searchAniList: .ok(#"[{"id":42}]"#)])
        let ambiguous = JimakuTransportStub(routes: [Self.searchAniList: .ok(#"[{"id":42},{"id":43}]"#)])
        let series = try XCTUnwrap(Self.query().series)

        let key = try await Self.makeProvider(stub: resolved).seriesKey(for: series, credential: Self.credential)
        let ambiguousKey = try await Self.makeProvider(stub: ambiguous).seriesKey(for: series, credential: Self.credential)

        XCTAssertEqual(key, ProviderSeriesKey(provider: .jimaku, value: "42"))
        XCTAssertNil(ambiguousKey)
        XCTAssertEqual(ambiguous.keys, [Self.searchAniList])
    }

    func testTitleSearchFallsBackToAtMostTwoAlternateTitles() async throws {
        let stub = JimakuTransportStub(routes: [
            Self.searchAniList: .ok("[]"),
            "/api/entries/search?query=Alpha&anime=true": .ok("[]"),
            "/api/entries/search?query=Beta&anime=true": .ok("[]"),
            "/api/entries/search?query=Gamma&anime=true": .ok("[]"),
            "/api/entries/search?query=Delta&anime=true": .ok(#"[{"id":9}]"#)
        ])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(title: "Alpha", alternates: ["Beta", "Gamma", "Delta"]),
            credential: Self.credential
        )

        XCTAssertEqual(candidates, [])
        XCTAssertEqual(stub.keys, [
            Self.searchAniList,
            "/api/entries/search?query=Alpha&anime=true",
            "/api/entries/search?query=Beta&anime=true",
            "/api/entries/search?query=Gamma&anime=true"
        ])
    }

    func testTitleSearchStopsAtTheFirstTitleThatReturnsAnEntry() async throws {
        let files = try Self.filesRoute([Self.file("Show - 03.srt", size: 1_000)])
        let stub = JimakuTransportStub(routes: [
            Self.searchAniList: .ok("[]"),
            "/api/entries/search?query=Alpha&anime=true": .ok("[]"),
            "/api/entries/search?query=Beta&anime=true": .ok(#"[{"id":7}]"#),
            "/api/entries/7/files?episode=3": files
        ])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(title: "Alpha", alternates: ["Beta", "Gamma"]),
            credential: Self.credential
        )

        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(stub.keys, [
            Self.searchAniList,
            "/api/entries/search?query=Alpha&anime=true",
            "/api/entries/search?query=Beta&anime=true",
            "/api/entries/7/files?episode=3"
        ])
    }

    func testKnownSeriesKeySkipsTheTitleSearch() async throws {
        let stub = JimakuTransportStub(routes: ["/api/entries/99/files?episode=3": try Self.filesRoute([])])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .jimaku, value: "99")),
            credential: Self.credential
        )

        XCTAssertEqual(candidates, [])
        XCTAssertEqual(stub.keys, ["/api/entries/99/files?episode=3"])
    }

    func testSeriesKeyForAnotherProviderOrNonNumericValueIsRejectedWithoutRequests() async throws {
        let stub = JimakuTransportStub(routes: [:])
        let provider = Self.makeProvider(stub: stub)
        let keys = [
            ProviderSeriesKey(provider: .subdl, value: "99"),
            ProviderSeriesKey(provider: .jimaku, value: "abc"),
            ProviderSeriesKey(provider: .jimaku, value: "-1")
        ]

        for key in keys {
            let error = await Self.searchError(provider, Self.query(seriesKey: key), Self.credential)
            XCTAssertEqual(error, .invalidRequest, "\(key.value)")
        }
        XCTAssertEqual(stub.keys, [])
    }

    func testBlankKeyIsUnauthorizedBeforeAnyRequest() async throws {
        let stub = JimakuTransportStub(routes: [:])
        let provider = Self.makeProvider(stub: stub)

        let error = await Self.searchError(
            provider,
            Self.query(),
            SubtitleCredential(provider: .jimaku, secret: "  \n ")
        )

        XCTAssertEqual(error, .unauthorized)
        XCTAssertEqual(stub.keys, [])
    }

    func testCredentialForAnotherProviderIsRejectedBeforeAnyRequest() async throws {
        let stub = JimakuTransportStub(routes: [:])
        let provider = Self.makeProvider(stub: stub)

        let error = await Self.searchError(
            provider,
            Self.query(),
            SubtitleCredential(provider: .subdl, secret: "key-abc")
        )

        XCTAssertEqual(error, .invalidRequest)
        XCTAssertEqual(stub.keys, [])
    }

    func testKeyIsTrimmedSentRawInAuthorizationAndNeverPlacedInTheURL() async throws {
        let stub = JimakuTransportStub(routes: [Self.filesFor42: try Self.filesRoute([])])
        let provider = Self.makeProvider(stub: stub)

        _ = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .jimaku, value: "42")),
            credential: SubtitleCredential(provider: .jimaku, secret: "  key-abc123  ")
        )

        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "key-abc123")
        XCTAssertFalse(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer") ?? true)
        XCTAssertFalse(request.url?.absoluteString.contains("key-abc123") ?? true)
    }

    func testFilesOutsideTheJimakuHostOrOnANonStandardPortAreNotListed() async throws {
        let files = try Self.filesRoute([
            Self.file("a.srt", host: "https://evil.example/files/"),
            Self.file("b.srt", host: "https://jimaku.cc:8443/files/"),
            Self.file("c.srt", host: "https://jimaku.cc/files/")
        ])
        let stub = JimakuTransportStub(routes: [Self.filesFor42: files])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .jimaku, value: "42")),
            credential: Self.credential
        )

        XCTAssertEqual(candidates.map(\.displayName), ["c.srt"])
    }

    func testFileSizeLimitIsInclusiveAtSixteenMiB() async throws {
        let limit: Int64 = 16 * 1024 * 1024
        let files = try Self.filesRoute([
            Self.file("exact.srt", size: limit),
            Self.file("over.srt", size: limit + 1)
        ])
        let stub = JimakuTransportStub(routes: [Self.filesFor42: files])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .jimaku, value: "42")),
            credential: Self.credential
        )

        XCTAssertEqual(candidates.map(\.displayName), ["exact.srt"])
    }

    func testBitmapAndSidecarFormatsAreNotListedWhateverTheExtensionCase() async throws {
        let files = try Self.filesRoute([
            Self.file("a.sub"),
            Self.file("b.SUP"),
            Self.file("c.idx"),
            Self.file("d.ass")
        ])
        let stub = JimakuTransportStub(routes: [Self.filesFor42: files])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .jimaku, value: "42")),
            credential: Self.credential
        )

        XCTAssertEqual(candidates.map(\.displayName), ["d.ass"])
    }

    func testArchivesAreListedWithTheirFormatAndUnsupportedArchivesAreRefusedOnFetch() async throws {
        let files = try Self.filesRoute([
            Self.file("pack.zip"),
            Self.file("pack.7z")
        ])
        let stub = JimakuTransportStub(routes: [Self.filesFor42: files])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .jimaku, value: "42")),
            credential: Self.credential
        )

        XCTAssertEqual(candidates.map(\.format), [.zip, .unsupported(extension: "7z")])
        let unsupported = try XCTUnwrap(candidates.last)
        do {
            _ = try await provider.fetch(unsupported, credential: Self.credential)
            XCTFail("expected unsupported format")
        } catch {
            XCTAssertEqual(error as? SubtitleProviderError, .unsupportedFormat)
        }
        XCTAssertEqual(stub.keys, [Self.filesFor42])
    }

    func testLanguageComesFromTheFileNameWhenTaggedAndDefaultsToJapaneseWhenNot() async throws {
        let files = try Self.filesRoute([
            Self.file("Show - 03 [En].srt"),
            Self.file("Show - 03.ass")
        ])
        let stub = JimakuTransportStub(routes: [Self.filesFor42: files])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .jimaku, value: "42")),
            credential: Self.credential
        )

        let tagged = try XCTUnwrap(candidates.first { $0.displayName == "Show - 03 [En].srt" })
        XCTAssertEqual(tagged.language, .english)
        XCTAssertEqual(tagged.languageEvidence, .fileName)
        let untagged = try XCTUnwrap(candidates.first { $0.displayName == "Show - 03.ass" })
        XCTAssertEqual(untagged.language, .japanese)
        XCTAssertEqual(untagged.languageEvidence, .assumed)
    }

    func testFileWithTwoDistinctLanguageTagsIsDualLanguageAndUsesTheFirstTag() async throws {
        let files = try Self.filesRoute([Self.file("Show - 03.jpn.eng.srt")])
        let stub = JimakuTransportStub(routes: [Self.filesFor42: files])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .jimaku, value: "42")),
            credential: Self.credential
        )

        let candidate = try XCTUnwrap(candidates.first)
        XCTAssertEqual(candidate.language, .japanese)
        XCTAssertTrue(candidate.flags.contains(.dualLanguage))
    }

    func testRepeatedLanguageTagIsNotDualLanguage() async throws {
        let files = try Self.filesRoute([Self.file("Show - 03.en.eng.srt")])
        let stub = JimakuTransportStub(routes: [Self.filesFor42: files])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .jimaku, value: "42")),
            credential: Self.credential
        )

        let candidate = try XCTUnwrap(candidates.first)
        XCTAssertEqual(candidate.language, .english)
        XCTAssertFalse(candidate.flags.contains(.dualLanguage))
    }

    func testChineseTagsMapToScriptSpecificLanguages() {
        let languages = JimakuProvider.languageTags(in: "Show [CHS] [CHT] [CN]")

        XCTAssertEqual(languages, [
            SubtitleLanguage(code: "zh", script: "Hans"),
            SubtitleLanguage(code: "zh", script: "Hant"),
            SubtitleLanguage(code: "zh")
        ])
    }

    func testCandidatesInOneResultSetHaveDistinctIdentifiers() async throws {
        let files = try Self.filesRoute([Self.file("a.srt"), Self.file("b.srt")])
        let stub = JimakuTransportStub(routes: [Self.filesFor42: files])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .jimaku, value: "42")),
            credential: Self.credential
        )

        XCTAssertEqual(Set(candidates.map(\.id)).count, 2)
    }

    func testEmptyFileListYieldsNoCandidates() async throws {
        let stub = JimakuTransportStub(routes: [Self.filesFor42: try Self.filesRoute([])])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .jimaku, value: "42")),
            credential: Self.credential
        )

        XCTAssertEqual(candidates, [])
    }

    func testUnauthorizedSearchResponseMapsToUnauthorized() async throws {
        let stub = JimakuTransportStub(routes: [Self.searchAniList: .status(401)])
        let provider = Self.makeProvider(stub: stub)

        let error = await Self.searchError(provider, Self.query(), Self.credential)

        XCTAssertEqual(error, .unauthorized)
    }

    func testRateLimitedSearchBlocksTheNextSearchWithoutTransport() async throws {
        let clock = JimakuTestClock()
        let gate = SubtitleRateGate(now: { clock.current })
        let start = clock.current
        let stub = JimakuTransportStub(routes: [Self.searchAniList: .status(429, headers: ["retry-after": "600"])])
        let provider = Self.makeProvider(stub: stub, gate: gate)

        let first = await Self.searchError(provider, Self.query(), Self.credential)
        let second = await Self.searchError(provider, Self.query(), Self.credential)

        XCTAssertEqual(first, .rateLimited(until: start.addingTimeInterval(600)))
        XCTAssertEqual(second, .rateLimited(until: start.addingTimeInterval(600)))
        XCTAssertEqual(stub.keys, [Self.searchAniList])
    }

    func testSearchResponseOfTheWrongShapeIsADecodingError() async throws {
        let stub = JimakuTransportStub(routes: [Self.searchAniList: .ok(#"{"id":42}"#)])
        let provider = Self.makeProvider(stub: stub)

        let error = await Self.searchError(provider, Self.query(), Self.credential)

        XCTAssertEqual(error, .decoding)
    }

    func testFetchDownloadsTheFileWithTheKeyAndTheTextLimit() async throws {
        let stub = JimakuTransportStub(routes: ["/files/a.srt?": .ok("subtitle-bytes")])
        let provider = Self.makeProvider(stub: stub)
        let candidate = try Self.candidate(url: "https://jimaku.cc/files/a.srt", format: .srt)

        let payload = try await provider.fetch(candidate, credential: Self.credential)

        XCTAssertEqual(payload.bytes, Data("subtitle-bytes".utf8))
        XCTAssertEqual(stub.requests.first?.value(forHTTPHeaderField: "Authorization"), "key-abc")
        XCTAssertEqual(stub.limits, [4 * 1024 * 1024])
    }

    func testArchiveFetchUsesTheLargerLimit() async throws {
        let stub = JimakuTransportStub(routes: ["/files/pack.zip?": .ok("zip-bytes")])
        let provider = Self.makeProvider(stub: stub)
        let candidate = try Self.candidate(url: "https://jimaku.cc/files/pack.zip", format: .zip)

        _ = try await provider.fetch(candidate, credential: Self.credential)

        XCTAssertEqual(stub.limits, [16 * 1024 * 1024])
    }

    func testFetchRefusesCandidatesFromAnotherProviderOrWithoutAURL() async throws {
        let stub = JimakuTransportStub(routes: [:])
        let provider = Self.makeProvider(stub: stub)
        let foreign = try Self.candidate(url: "https://jimaku.cc/files/a.srt", provider: .subdl)
        let urlless = SubtitleCandidate(
            id: SubtitleCandidateID(provider: .jimaku, value: "fixture"),
            provider: .jimaku,
            displayName: "a.srt",
            language: .japanese,
            languageEvidence: .assumed,
            format: .srt,
            episode: .unknown,
            flags: [],
            downloadCount: nil,
            fetch: .subdlFile(id: "1"),
            providerScore: nil
        )

        for candidate in [foreign, urlless] {
            let error = await Self.fetchError(provider, candidate)
            XCTAssertEqual(error, .invalidRequest)
        }
        XCTAssertEqual(stub.keys, [])
    }

    func testFetchNeverSendsTheKeyToAnotherHost() async throws {
        let stub = JimakuTransportStub(routes: [:])
        let provider = Self.makeProvider(stub: stub)
        let candidate = try Self.candidate(url: "https://evil.example/files/a.srt", format: .srt)

        let error = await Self.fetchError(provider, candidate)

        XCTAssertEqual(error, .invalidRequest)
        XCTAssertEqual(stub.requests.count, 0)
    }

    // MARK: - Fixtures

    nonisolated private static func makeProvider(
        stub: JimakuTransportStub,
        gate: SubtitleRateGate = SubtitleRateGate()
    ) -> JimakuProvider {
        JimakuProvider(gate: gate, requestData: stub.requestData)
    }

    nonisolated private static func query(
        title: String = "Frieren",
        alternates: [String] = [],
        episode: Int = 3,
        seriesKey: ProviderSeriesKey? = nil
    ) -> SubtitleProviderQuery {
        SubtitleProviderQuery(
            series: SeriesIdentity(aniListID: 1, malID: nil, format: .tv, episodeCount: nil, titles: [title] + alternates, seasonYear: nil),
            episode: EpisodeTarget(number: episode, season: nil, evidence: .userProvided),
            languages: [.japanese],
            seriesKey: seriesKey
        )
    }

    nonisolated private static func file(
        _ name: String,
        host: String = "https://jimaku.cc/files/",
        size: Int64 = 1_000
    ) -> JimakuFileFixture {
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        return JimakuFileFixture(url: host + encoded, name: name, size: size)
    }

    nonisolated private static func filesRoute(_ files: [JimakuFileFixture]) throws -> JimakuRoute {
        let json = try JSONEncoder().encode(files)
        return .ok(try XCTUnwrap(String(bytes: json, encoding: .utf8)))
    }

    nonisolated private static func candidate(
        url: String,
        provider: SubtitleProviderID = .jimaku,
        format: SubtitleFormat = .srt
    ) throws -> SubtitleCandidate {
        SubtitleCandidate(
            id: SubtitleCandidateID(provider: provider, value: "fixture"),
            provider: provider,
            displayName: "fixture",
            language: .japanese,
            languageEvidence: .assumed,
            format: format,
            episode: .unknown,
            flags: [],
            downloadCount: nil,
            fetch: .url(try XCTUnwrap(URL(string: url))),
            providerScore: nil
        )
    }

    /// Returns the provider error thrown by `search`, or nil when the search succeeds.
    nonisolated private static func searchError(
        _ provider: JimakuProvider,
        _ query: SubtitleProviderQuery,
        _ credential: SubtitleCredential
    ) async -> SubtitleProviderError? {
        do {
            _ = try await provider.search(query, credential: credential)
            return nil
        } catch {
            return error as? SubtitleProviderError
        }
    }

    /// Returns the provider error thrown by `fetch`, or nil when the fetch succeeds.
    nonisolated private static func fetchError(
        _ provider: JimakuProvider,
        _ candidate: SubtitleCandidate
    ) async -> SubtitleProviderError? {
        do {
            _ = try await provider.fetch(candidate, credential: credential)
            return nil
        } catch {
            return error as? SubtitleProviderError
        }
    }
}

/// One file entry in Jimaku's file-list response, encoded for fixtures only.
private nonisolated struct JimakuFileFixture: Encodable, Sendable {
    let url: String
    let name: String
    let size: Int64
}

/// A scripted HTTP response for the stub transport.
private nonisolated struct JimakuRoute: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data

    static func ok(_ text: String) -> JimakuRoute {
        JimakuRoute(status: 200, headers: [:], body: Data(text.utf8))
    }

    static func status(_ code: Int, headers: [String: String] = [:]) -> JimakuRoute {
        JimakuRoute(status: code, headers: headers, body: Data())
    }
}

/// Records every request the provider sends and answers from a route table keyed by path and query.
/// Unlisted routes answer 404, so an unexpected request fails the test.
private nonisolated final class JimakuTransportStub: @unchecked Sendable {
    private let lock = NSLock()
    private let routes: [String: JimakuRoute]
    private var recorded: [(key: String, request: URLRequest, limit: Int)] = []

    init(routes: [String: JimakuRoute]) {
        self.routes = routes
    }

    var requestData: SubtitleProviderHTTP.RequestData {
        { [self] request, limit in
            record(request, limit: limit)
            return try respond(request)
        }
    }

    var keys: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded.map(\.key)
    }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded.map(\.request)
    }

    var limits: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return recorded.map(\.limit)
    }

    private func record(_ request: URLRequest, limit: Int) {
        lock.lock()
        defer { lock.unlock() }
        let key = request.url.map(Self.key(for:)) ?? ""
        recorded.append((key, request, limit))
    }

    private func respond(_ request: URLRequest) throws -> (Data, URLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let route = routes[Self.key(for: url)] ?? .status(404)
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: route.status,
            httpVersion: nil,
            headerFields: route.headers
        ) else {
            throw URLError(.badServerResponse)
        }
        return (route.body, response)
    }

    nonisolated private static func key(for url: URL) -> String {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery ?? ""
        return "\(url.path)?\(query)"
    }
}

/// A clock that tests move forward explicitly, so no test depends on wall time or sleeps.
private nonisolated final class JimakuTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now = Date(timeIntervalSince1970: 1_000_000)

    var current: Date {
        lock.lock()
        defer { lock.unlock() }
        return now
    }
}
