import Foundation
import XCTest
@testable import Ito

@MainActor
final class SubDLProviderTests: XCTestCase {
    nonisolated private static let credential = SubtitleCredential(provider: .subdl, secret: "key-abc")
    nonisolated private static let movieSearchFrieren = "/api/v2/movies/search?q=Frieren&type=tv&limit=10"
    nonisolated private static let subtitlesFor123 = "/api/v2/subtitles/search?sd_id=123&episode=3&languages=ja"

    func testTitleSearchResolvesTheMovieThenListsItsSubtitlesWithBearerAuth() async throws {
        let stub = SubDLTransportStub(routes: [
            Self.movieSearchFrieren: .ok(#"{"results":[{"sd_id":123}]}"#),
            Self.subtitlesFor123: .ok(#"{"subtitles":[{"n_id":"77","name":"Frieren 03.srt","language":"ja","episode":3}]}"#)
        ])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(), credential: Self.credential)

        XCTAssertEqual(stub.keys, [Self.movieSearchFrieren, Self.subtitlesFor123])
        XCTAssertEqual(stub.requests.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer key-abc", "Bearer key-abc"])
        XCTAssertFalse(stub.keys.contains { $0.contains("key-abc") })
        XCTAssertEqual(candidates.map(\.displayName), ["Frieren 03.srt"])
        let candidate = try XCTUnwrap(candidates.first)
        XCTAssertEqual(candidate.language, .japanese)
        XCTAssertEqual(candidate.languageEvidence, .provider)
        XCTAssertEqual(candidate.episode, .exact)
        XCTAssertEqual(candidate.fetch, .subdlFile(id: "77"))
    }

    func testKnownSeriesKeySkipsTheMovieSearch() async throws {
        let stub = SubDLTransportStub(routes: [Self.subtitlesFor123: .ok(#"{"subtitles":[]}"#)])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .subdl, value: "123")),
            credential: Self.credential
        )

        XCTAssertEqual(candidates, [])
        XCTAssertEqual(stub.keys, [Self.subtitlesFor123])
    }

    func testTitleShorterThanTwoCharactersIsSkippedAndAtMostTwoAlternatesAreTried() async throws {
        let stub = SubDLTransportStub(routes: [
            "/api/v2/movies/search?q=Frieren&type=tv&limit=10": .ok(#"{"results":[]}"#),
            "/api/v2/movies/search?q=Beta&type=tv&limit=10": .ok(#"{"results":[]}"#)
        ])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(title: "F", alternates: ["Frieren", "Beta", "Gamma"]),
            credential: Self.credential
        )

        XCTAssertEqual(candidates, [])
        XCTAssertEqual(stub.keys, [
            "/api/v2/movies/search?q=Frieren&type=tv&limit=10",
            "/api/v2/movies/search?q=Beta&type=tv&limit=10"
        ])
    }

    func testNoMovieMatchYieldsNoCandidatesWithoutASubtitleRequest() async throws {
        let stub = SubDLTransportStub(routes: [Self.movieSearchFrieren: .ok(#"{"results":[]}"#)])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(), credential: Self.credential)

        XCTAssertEqual(candidates, [])
        XCTAssertEqual(stub.keys, [Self.movieSearchFrieren])
    }

    func testKnownSeasonIsSentWithTheSubtitleSearch() async throws {
        let stub = SubDLTransportStub(routes: [
            "/api/v2/subtitles/search?sd_id=123&episode=3&languages=ja&season=2": .ok(#"{"subtitles":[]}"#)
        ])
        let provider = Self.makeProvider(stub: stub)

        _ = try await provider.search(
            Self.query(season: 2, seriesKey: ProviderSeriesKey(provider: .subdl, value: "123")),
            credential: Self.credential
        )

        XCTAssertEqual(stub.keys, ["/api/v2/subtitles/search?sd_id=123&episode=3&languages=ja&season=2"])
    }

    func testPackFilesBecomeOneCandidateEachAndOnlyDownloadHostLinksAreKept() async throws {
        let stub = SubDLTransportStub(routes: [Self.subtitlesFor123: .ok(#"""
        {"subtitles":[{"n_id":"1","name":"Pack","unpack_files":[
          {"name":"a.srt","url":"/subtitle/a.srt","language":"ja"},
          {"name":"b.ass","url":"https://evil.example/b.ass"},
          {"name":"c.ass","url":"https://dl.subdl.com/subtitle/c.ass"}
        ]}]}
        """#)])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .subdl, value: "123")),
            credential: Self.credential
        )

        XCTAssertEqual(candidates.map(\.displayName), ["a.srt", "c.ass"])
        let firstURL = try XCTUnwrap(URL(string: "https://dl.subdl.com/subtitle/a.srt"))
        let secondURL = try XCTUnwrap(URL(string: "https://dl.subdl.com/subtitle/c.ass"))
        XCTAssertEqual(candidates.map(\.fetch), [.url(firstURL), .url(secondURL)])
    }

    func testSubtitleFetchByIdUsesTheDownloadEndpointWithBearerAuthAndTheTextLimit() async throws {
        let stub = SubDLTransportStub(routes: [
            Self.subtitlesFor123: .ok(#"{"subtitles":[{"n_id":"77","name":"Frieren 03.srt"}]}"#),
            "/api/v2/subtitles/77/download?format=file": .ok("subtitle-bytes")
        ])
        let provider = Self.makeProvider(stub: stub)
        let results = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .subdl, value: "123")),
            credential: Self.credential
        )
        let candidate = try XCTUnwrap(results.first)

        let payload = try await provider.fetch(candidate, credential: Self.credential)

        XCTAssertEqual(payload.bytes, Data("subtitle-bytes".utf8))
        XCTAssertEqual(stub.keys.last, "/api/v2/subtitles/77/download?format=file")
        XCTAssertEqual(stub.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer key-abc")
        XCTAssertEqual(stub.limits.last, 4 * 1024 * 1024)
    }

    func testArchiveFetchByIdRequestsZipAndUsesTheLargerLimit() async throws {
        let stub = SubDLTransportStub(routes: [
            Self.subtitlesFor123: .ok(#"{"subtitles":[{"n_id":"78","name":"Pack.zip"}]}"#),
            "/api/v2/subtitles/78/download?format=zip": .ok("zip-bytes")
        ])
        let provider = Self.makeProvider(stub: stub)
        let results = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .subdl, value: "123")),
            credential: Self.credential
        )
        let candidate = try XCTUnwrap(results.first)

        _ = try await provider.fetch(candidate, credential: Self.credential)

        XCTAssertEqual(stub.keys.last, "/api/v2/subtitles/78/download?format=zip")
        XCTAssertEqual(stub.limits.last, 16 * 1024 * 1024)
    }

    func testDownloadHostLinkReceivesTheKeyOnlyAsXAPIKey() async throws {
        let stub = SubDLTransportStub(routes: ["/subtitle/a.srt?": .ok("bytes")])
        let provider = Self.makeProvider(stub: stub)
        let candidate = try Self.candidate(url: "https://dl.subdl.com/subtitle/a.srt")

        _ = try await provider.fetch(candidate, credential: Self.credential)

        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-API-Key"), "key-abc")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testFetchRefusesLinksOutsideTheDownloadHostWithoutAnyRequest() async throws {
        let stub = SubDLTransportStub(routes: [:])
        let provider = Self.makeProvider(stub: stub)
        let candidates = [
            try Self.candidate(url: "https://evil.example/subtitle/a.srt"),
            try Self.candidate(url: "https://api.subdl.com/subtitle/a.srt")
        ]

        for candidate in candidates {
            let error = await Self.fetchError(provider, candidate)
            XCTAssertEqual(error, .invalidRequest)
        }
        XCTAssertEqual(stub.keys, [])
    }

    func testArchiveWithUnsupportedExtensionIsRefusedOnFetchWithoutDownloading() async throws {
        let stub = SubDLTransportStub(routes: [
            Self.subtitlesFor123: .ok(#"{"subtitles":[{"n_id":"9","name":"pack.7z"}]}"#)
        ])
        let provider = Self.makeProvider(stub: stub)
        let results = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .subdl, value: "123")),
            credential: Self.credential
        )
        let candidate = try XCTUnwrap(results.first)

        XCTAssertEqual(candidate.format, .unsupported(extension: "7z"))
        let error = await Self.fetchError(provider, candidate)

        XCTAssertEqual(error, .unsupportedFormat)
        XCTAssertEqual(stub.keys, [Self.subtitlesFor123])
    }

    func testEpisodeRangeAndMismatchAndMissingNumberAreClassifiedSeparately() async throws {
        let stub = SubDLTransportStub(routes: [Self.subtitlesFor123: .ok(#"""
        {"subtitles":[
          {"n_id":"1","name":"range.srt","episode_from":1,"episode_end":12},
          {"n_id":"2","name":"other.srt","episode":4},
          {"n_id":"3","name":"unnumbered.srt"}
        ]}
        """#)])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .subdl, value: "123")),
            credential: Self.credential
        )

        XCTAssertEqual(candidates.map(\.episode), [.exact, .mismatch, .unknown])
    }

    func testHearingImpairedFlagAcceptsBooleanAndStringFormsOnly() async throws {
        let stub = SubDLTransportStub(routes: [Self.subtitlesFor123: .ok(#"""
        {"subtitles":[
          {"n_id":"1","name":"hi.srt","hi":true},
          {"n_id":"2","name":"normal.srt","hi":"0"}
        ]}
        """#)])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .subdl, value: "123")),
            credential: Self.credential
        )

        XCTAssertEqual(candidates.map(\.flags), [.hearingImpaired, SubtitleFlags()])
    }

    func testLanguageNamesMapToCodesAndUnknownNamesHaveNoLanguage() async throws {
        let stub = SubDLTransportStub(routes: [Self.subtitlesFor123: .ok(#"""
        {"subtitles":[
          {"n_id":"1","name":"named.srt","language":"Japanese"},
          {"n_id":"2","name":"unknown.srt","language":"Klingon"}
        ]}
        """#)])
        let provider = Self.makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.query(seriesKey: ProviderSeriesKey(provider: .subdl, value: "123")),
            credential: Self.credential
        )

        XCTAssertEqual(candidates.map(\.language), [.japanese, nil])
    }

    func testSearchResponseOfTheWrongShapeIsADecodingError() async throws {
        let stub = SubDLTransportStub(routes: [Self.movieSearchFrieren: .ok("[]")])
        let provider = Self.makeProvider(stub: stub)

        let error = await Self.searchError(provider, Self.query(), Self.credential)

        XCTAssertEqual(error, .decoding)
    }

    func testBlankKeyIsUnauthorizedBeforeAnyRequest() async throws {
        let stub = SubDLTransportStub(routes: [:])
        let provider = Self.makeProvider(stub: stub)

        let error = await Self.searchError(
            provider,
            Self.query(),
            SubtitleCredential(provider: .subdl, secret: "  \n ")
        )

        XCTAssertEqual(error, .unauthorized)
        XCTAssertEqual(stub.keys, [])
    }

    func testCredentialForAnotherProviderIsRejectedBeforeAnyRequest() async throws {
        let stub = SubDLTransportStub(routes: [:])
        let provider = Self.makeProvider(stub: stub)

        let error = await Self.searchError(
            provider,
            Self.query(),
            SubtitleCredential(provider: .jimaku, secret: "key-abc")
        )

        XCTAssertEqual(error, .invalidRequest)
        XCTAssertEqual(stub.keys, [])
    }

    func testSeriesKeyWithUnsafeIdentifierOrAnotherProviderIsRejectedWithoutRequests() async throws {
        let stub = SubDLTransportStub(routes: [:])
        let provider = Self.makeProvider(stub: stub)
        let keys = [
            ProviderSeriesKey(provider: .subdl, value: "../admin"),
            ProviderSeriesKey(provider: .subdl, value: "12 3"),
            ProviderSeriesKey(provider: .subdl, value: ""),
            ProviderSeriesKey(provider: .jimaku, value: "123")
        ]

        for key in keys {
            let error = await Self.searchError(provider, Self.query(seriesKey: key), Self.credential)
            XCTAssertEqual(error, .invalidRequest, "\(key.value)")
        }
        XCTAssertEqual(stub.keys, [])
    }

    // MARK: - Fixtures

    nonisolated private static func makeProvider(stub: SubDLTransportStub) -> SubDLProvider {
        SubDLProvider(gate: SubtitleRateGate(), requestData: stub.requestData)
    }

    nonisolated private static func query(
        title: String = "Frieren",
        alternates: [String] = [],
        episode: Int = 3,
        season: Int? = nil,
        seriesKey: ProviderSeriesKey? = nil
    ) -> SubtitleProviderQuery {
        SubtitleProviderQuery(
            series: SeriesIdentity(aniListID: 1, malID: nil, format: .tv, episodeCount: nil, titles: [title] + alternates, seasonYear: nil),
            episode: EpisodeTarget(number: episode, season: season, evidence: .userProvided),
            languages: [.japanese],
            seriesKey: seriesKey
        )
    }

    nonisolated private static func candidate(
        url: String,
        provider: SubtitleProviderID = .subdl
    ) throws -> SubtitleCandidate {
        SubtitleCandidate(
            id: SubtitleCandidateID(provider: provider, value: "fixture"),
            provider: provider,
            displayName: "fixture",
            language: .japanese,
            languageEvidence: .assumed,
            format: .srt,
            episode: .unknown,
            flags: [],
            downloadCount: nil,
            fetch: .url(try XCTUnwrap(URL(string: url))),
            providerScore: nil
        )
    }

    /// Returns the provider error thrown by `search`, or nil when the search succeeds.
    nonisolated private static func searchError(
        _ provider: SubDLProvider,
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
        _ provider: SubDLProvider,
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

/// A scripted HTTP response for the stub transport.
private nonisolated struct SubDLRoute: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data

    static func ok(_ text: String) -> SubDLRoute {
        SubDLRoute(status: 200, headers: [:], body: Data(text.utf8))
    }

    static func status(_ code: Int, headers: [String: String] = [:]) -> SubDLRoute {
        SubDLRoute(status: code, headers: headers, body: Data())
    }
}

/// Records every request the provider sends and answers from a route table keyed by path and query.
/// Unlisted routes answer 404, so an unexpected request fails the test.
private nonisolated final class SubDLTransportStub: @unchecked Sendable {
    private let lock = NSLock()
    private let routes: [String: SubDLRoute]
    private var recorded: [(key: String, request: URLRequest, limit: Int)] = []

    init(routes: [String: SubDLRoute]) {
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
