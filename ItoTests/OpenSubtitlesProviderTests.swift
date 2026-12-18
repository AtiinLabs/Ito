import Security
import XCTest
@testable import Ito

// MARK: - Shared fixtures

nonisolated struct OSRoute: Sendable {
    let status: Int
    let body: Data
    let headers: [String: String]

    static func json(_ status: Int, _ body: String, headers: [String: String] = [:]) -> OSRoute {
        var merged = ["content-type": "application/json"]
        merged.merge(headers) { _, new in new }
        return OSRoute(status: status, body: Data(body.utf8), headers: merged)
    }

    static func bytes(_ status: Int, _ body: Data) -> OSRoute {
        OSRoute(status: status, body: body, headers: ["content-type": "application/x-subrip"])
    }

    static func empty(_ status: Int, headers: [String: String] = [:]) -> OSRoute {
        OSRoute(status: status, body: Data(), headers: headers)
    }
}

nonisolated func osLocked<T>(_ lock: NSLock, _ body: () -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    return body()
}

/// Serves queued responses keyed by "METHOD path". The last queued response for a key repeats.
nonisolated final class OSTransportStub: @unchecked Sendable {
    private let lock = NSLock()
    private var queues: [String: [OSRoute]]
    private var recorded: [URLRequest] = []

    init(routes: [String: [OSRoute]]) {
        queues = routes
    }

    var requests: [URLRequest] { osLocked(lock) { recorded } }

    func requestData(_ request: URLRequest, _ limit: Int) async throws -> (Data, URLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let key = "\(request.httpMethod ?? "GET") \(url.path)"
        let route = next(for: key, request: request)
        guard let response = HTTPURLResponse(
            url: url, statusCode: route.status, httpVersion: "HTTP/1.1", headerFields: route.headers
        ) else {
            throw URLError(.badServerResponse)
        }
        return (route.body, response)
    }

    private func next(for key: String, request: URLRequest) -> OSRoute {
        osLocked(lock) {
            recorded.append(request)
            guard let queue = queues[key], let first = queue.first else {
                return OSRoute.empty(404)
            }
            if queue.count > 1 {
                queues[key] = Array(queue.dropFirst())
            }
            return first
        }
    }
}

nonisolated final class OSClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        current = start
    }

    func read() -> Date { osLocked(lock) { current } }

    func advance(by seconds: TimeInterval) {
        osLocked(lock) { current = current.addingTimeInterval(seconds) }
    }
}

nonisolated final class OSMemoryKeychain: KeychainSecurityClient, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var copyFailure: OSStatus?

    init(copyFailure: OSStatus? = nil) {
        self.copyFailure = copyFailure
    }

    /// Makes every subsequent read fail with `status`, to simulate an unreadable keychain.
    func failReads(with status: OSStatus?) {
        osLocked(lock) { copyFailure = status }
    }

    func copyTokenData(service: String, account: String) -> (OSStatus, Data?) {
        osLocked(lock) {
            if let copyFailure { return (copyFailure, nil) }
            guard let data = items[account] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data)
        }
    }

    func updateTokenData(_ data: Data, service: String, account: String) -> OSStatus {
        osLocked(lock) {
            guard items[account] != nil else { return errSecItemNotFound }
            items[account] = data
            return errSecSuccess
        }
    }

    func addTokenData(_ data: Data, service: String, account: String) -> OSStatus {
        osLocked(lock) {
            guard items[account] == nil else { return errSecDuplicateItem }
            items[account] = data
            return errSecSuccess
        }
    }

    func deleteTokenData(service: String, account: String) -> OSStatus {
        osLocked(lock) {
            guard items.removeValue(forKey: account) != nil else { return errSecItemNotFound }
            return errSecSuccess
        }
    }
}

nonisolated struct OSHarness {
    let provider: OpenSubtitlesProvider
    let session: OpenSubtitlesSession
    let store: SubtitleCredentialStore
    let keychain: OSMemoryKeychain
    let transport: OSTransportStub
    let clock: OSClock
}

nonisolated func osMakeHarness(
    appKey: String? = "test-key",
    routes: [String: [OSRoute]] = [:],
    keychain: OSMemoryKeychain = OSMemoryKeychain()
) -> OSHarness {
    let clock = OSClock(Date(timeIntervalSince1970: 1_800_000_000))
    let transport = OSTransportStub(routes: routes)
    let store = SubtitleCredentialStore(service: "test", client: keychain)
    let session = OpenSubtitlesSession(
        appKey: appKey,
        credentials: store,
        gate: SubtitleRateGate(now: { clock.read() }),
        now: { clock.read() },
        requestData: transport.requestData
    )
    return OSHarness(
        provider: OpenSubtitlesProvider(session: session),
        session: session,
        store: store,
        keychain: keychain,
        transport: transport,
        clock: clock
    )
}

nonisolated func osSeedAccount(_ store: SubtitleCredentialStore) async throws {
    try await store.setAccountSecret("user", for: .openSubtitlesUsername)
    try await store.setAccountSecret("pass", for: .openSubtitlesPassword)
}

nonisolated func osQuery(
    episode: Int = 5,
    season: Int? = 1,
    format: AnimeFormat = .tv,
    languages: [SubtitleLanguage] = [.english, .japanese],
    title: String = "Frieren",
    alternates: [String] = []
) -> SubtitleProviderQuery {
    SubtitleProviderQuery(
        series: SeriesIdentity(
            aniListID: 1, malID: nil, format: format, episodeCount: nil, titles: [title], seasonYear: nil
        ),
        episode: EpisodeTarget(number: episode, season: season, evidence: .userProvided),
        languages: languages,
        seriesKey: nil,
        title: title,
        alternateTitles: alternates
    )
}

nonisolated func osCandidate(
    provider: SubtitleProviderID = .opensubtitles,
    format: SubtitleFormat = .srt,
    fetch: SubtitleFetchDescriptor
) -> SubtitleCandidate {
    SubtitleCandidate(
        id: SubtitleCandidateID(provider: provider, value: "1"),
        provider: provider,
        displayName: "Test",
        language: .english,
        languageEvidence: .provider,
        format: format,
        episode: .exact,
        flags: [],
        downloadCount: nil,
        fetch: fetch,
        providerScore: nil
    )
}

nonisolated func osEpisodeResult(fileID: Int, details: String) -> String {
    let files = #"[{"file_id":\#(fileID),"file_name":"e\#(fileID).srt"}]"#
    return #"{"attributes":{"language":"en","files":\#(files),"feature_details":\#(details)}}"#
}

nonisolated func osSearchBody(_ results: String...) -> String {
    #"{"data":["# + results.joined(separator: ",") + "]}"
}

nonisolated func osFileResult() -> String {
    osSearchBody(osEpisodeResult(fileID: 501, details: #"{"parent_title":"Frieren","episode_number":5,"season_number":1}"#))
}

nonisolated func osSRTData() -> Data {
    Data("1\n00:00:01,000 --> 00:00:02,000\nHello\n".utf8)
}

nonisolated func osFileRoutes(link: String) -> [String: [OSRoute]] {
    [
        "GET /api/v1/subtitles": [.json(200, osFileResult())],
        "POST /api/v1/download": [.json(200, #"{"link":"\#(link)"}"#)],
        "GET /file/abc": [.bytes(200, osSRTData())]
    ]
}

/// Decodes the query as a form: `+` stands for a space, as in the canonical OpenSubtitles URLs.
nonisolated func osQueryItems(_ request: URLRequest) -> [String: String] {
    var items: [String: String] = [:]
    let formQuery = request.url?.query?.replacingOccurrences(of: "+", with: "%20")
    var components = URLComponents()
    components.percentEncodedQuery = formQuery
    for item in components.queryItems ?? [] {
        items[item.name] = item.value ?? ""
    }
    return items
}

nonisolated func osJSONObject(_ request: URLRequest) -> [String: Int]? {
    guard let body = request.httpBody else { return nil }
    return (try? JSONSerialization.jsonObject(with: body)) as? [String: Int]
}

nonisolated func osFileID(_ candidate: SubtitleCandidate) -> String? {
    if case .providerFile(let id) = candidate.fetch {
        return id
    }
    return nil
}

nonisolated func osMatchName(_ match: EpisodeMatch) -> String {
    switch match {
    case .exact:
        return "exact"
    case .range:
        return "range"
    case .none:
        return "none"
    case .mismatch:
        return "mismatch"
    case .unknown:
        return "unknown"
    }
}

/// Returns the provider error an operation throws, or nil when it succeeds.
nonisolated func osProviderError<T>(_ operation: () async throws -> T) async -> SubtitleProviderError? {
    do {
        _ = try await operation()
        return nil
    } catch {
        return error as? SubtitleProviderError
    }
}

nonisolated let osLoginPath = "/api/v1/login"
nonisolated let osSearchPath = "/api/v1/subtitles"
nonisolated let osDownloadPath = "/api/v1/download"

// MARK: - Search

@MainActor
final class OpenSubtitlesSearchTests: XCTestCase {
    func testAnonymousSearchSendsAPIKeyWithoutBearer() async throws {
        let h = osMakeHarness(routes: ["GET /api/v1/subtitles": [.json(200, #"{"data":[]}"#)]])
        let candidates = try await h.provider.search(osQuery(), credential: nil)
        XCTAssertEqual(candidates, [])
        let request = try XCTUnwrap(h.transport.requests.first)
        XCTAssertEqual(h.transport.requests.count, 1)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Api-Key"), "test-key")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testSignedInSearchLogsInOnceAndSendsBearer() async throws {
        let h = osMakeHarness(routes: [
            "POST /api/v1/login": [.json(200, #"{"token":"tok-1"}"#)],
            "GET /api/v1/subtitles": [.json(200, #"{"data":[]}"#)]
        ])
        try await osSeedAccount(h.store)
        _ = try await h.provider.search(osQuery(), credential: nil)
        _ = try await h.provider.search(osQuery(), credential: nil)
        let requests = h.transport.requests
        XCTAssertEqual(requests.map { $0.url?.path ?? "" }, [osLoginPath, osSearchPath, osSearchPath])
        XCTAssertEqual(requests.first?.httpMethod, "POST")
        XCTAssertNil(requests.first?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(requests.dropFirst().first?.value(forHTTPHeaderField: "Authorization"), "Bearer tok-1")
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer tok-1")
    }

    func testRejectedTokenIsDiscardedAndRetriedAnonymously() async throws {
        let h = osMakeHarness(routes: [
            "POST /api/v1/login": [.json(200, #"{"token":"tok-1"}"#)],
            "GET /api/v1/subtitles": [.json(401, #"{}"#), .json(200, #"{"data":[]}"#)]
        ])
        try await osSeedAccount(h.store)
        let first = try await h.provider.search(osQuery(), credential: nil)
        XCTAssertEqual(first, [])
        let afterFirst = h.transport.requests
        XCTAssertEqual(afterFirst.map { $0.url?.path ?? "" }, [osLoginPath, osSearchPath, osSearchPath])
        XCTAssertEqual(afterFirst[1].value(forHTTPHeaderField: "Authorization"), "Bearer tok-1")
        XCTAssertNil(afterFirst[2].value(forHTTPHeaderField: "Authorization"))

        h.clock.advance(by: 1)
        _ = try await h.provider.search(osQuery(), credential: nil)
        let afterSecond = h.transport.requests
        XCTAssertEqual(afterSecond.count, 5, "the discarded token must trigger a fresh login")
        XCTAssertEqual(afterSecond[3].url?.path, osLoginPath)
        XCTAssertEqual(afterSecond[4].value(forHTTPHeaderField: "Authorization"), "Bearer tok-1")
    }

    func testAnonymousUnauthorizedSurfacesAsUnauthorized() async throws {
        let h = osMakeHarness(routes: ["GET /api/v1/subtitles": [.empty(401)]])
        let failure = await osProviderError { try await h.provider.search(osQuery(), credential: nil) }
        XCTAssertEqual(failure, SubtitleProviderError.unauthorized)
        XCTAssertEqual(h.transport.requests.map { $0.url?.path ?? "" }, [osSearchPath])
    }

    func testEpisodeQueryCarriesEpisodeSeasonLanguagesAndDownloadOrdering() async throws {
        let h = osMakeHarness(routes: ["GET /api/v1/subtitles": [.json(200, #"{"data":[]}"#)]])
        let query = osQuery(episode: 5, season: 2, languages: [.japanese, .english])
        _ = try await h.provider.search(query, credential: nil)
        let request = try XCTUnwrap(h.transport.requests.first)
        XCTAssertEqual(osQueryItems(request), [
            "query": "frieren",
            "type": "episode",
            "episode_number": "5",
            "season_number": "2",
            "languages": "en,ja",
            "order_by": "download_count",
            "order_direction": "desc"
        ])
        // The canonical form: names sorted and values lowercase, or the API redirects and misses its cache.
        XCTAssertEqual(
            request.url?.query,
            "episode_number=5&languages=en,ja&order_by=download_count&order_direction=desc&query=frieren"
                + "&season_number=2&type=episode"
        )
    }

    func testMovieQueryOmitsEpisodeFieldsAndEmptyLanguages() async throws {
        let h = osMakeHarness(routes: ["GET /api/v1/subtitles": [.json(200, #"{"data":[]}"#)]])
        let query = osQuery(episode: 1, season: nil, format: .movie, languages: [])
        _ = try await h.provider.search(query, credential: nil)
        let request = try XCTUnwrap(h.transport.requests.first)
        XCTAssertEqual(osQueryItems(request), [
            "query": "frieren",
            "type": "movie",
            "order_by": "download_count",
            "order_direction": "desc"
        ])
    }

    func testFallbackTitlesAreCappedAndBlankOrRepeatedTitlesDropped() async throws {
        let h = osMakeHarness(routes: ["GET /api/v1/subtitles": [.json(200, #"{"data":[]}"#)]])
        let alternates = ["", "Frieren", "Sousou no Frieren", "Frieren: Beyond", "Extra", "Overflow"]
        _ = try await h.provider.search(osQuery(alternates: alternates), credential: nil)
        let queries = h.transport.requests.map { osQueryItems($0)["query"] }
        XCTAssertEqual(queries, ["frieren", "sousou no frieren", "frieren: beyond", "extra"])
        XCTAssertEqual(h.transport.requests[1].url?.query?.contains("query=sousou+no+frieren"), true)
    }

    func testFallbackStopsAtFirstTitleWithCandidates() async throws {
        let h = osMakeHarness(routes: [
            "GET /api/v1/subtitles": [.json(200, #"{"data":[]}"#), .json(200, osFileResult())]
        ])
        let query = osQuery(alternates: ["Sousou no Frieren", "Frieren: Beyond"])
        let candidates = try await h.provider.search(query, credential: nil)
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(h.transport.requests.map { osQueryItems($0)["query"] }, ["frieren", "sousou no frieren"])
    }

    func testCandidateMappingKeepsUsableFilesAndSkipsTheRest() async throws {
        let body = #"""
        {"data":[
        {"attributes":{"language":"en","download_count":42,"hearing_impaired":true,"foreign_parts_only":false,"release":" Frieren.S01E05.WEB ","files":[{"file_id":501,"file_name":"Frieren.S01E05.srt"},{"file_id":0,"file_name":"zero.srt"},{"file_id":502,"file_name":"   "},{"file_name":"nofid.srt"},{"file_id":503,"file_name":"archive.rar"},{"file_id":504,"file_name":"noext"}],"feature_details":{"title":"Episode 5","parent_title":"Frieren","episode_number":5,"season_number":1}}},
        {"attributes":{"language":"  ","foreign_parts_only":true,"release":null,"files":[{"file_id":600,"file_name":"Other.ass"}],"feature_details":{"title":"Frieren Special"}}}
        ]}
        """#
        let h = osMakeHarness(routes: ["GET /api/v1/subtitles": [.json(200, body)]])
        let candidates = try await h.provider.search(osQuery(), credential: nil)
        XCTAssertEqual(candidates.map { osFileID($0) }, ["501", "504", "600"])

        let first = try XCTUnwrap(candidates.first)
        XCTAssertEqual(first.provider, .opensubtitles)
        XCTAssertEqual(first.displayName, "Frieren.S01E05.WEB")
        XCTAssertEqual(first.language?.code, "en")
        XCTAssertEqual(first.languageEvidence, .provider)
        XCTAssertEqual(first.format, .srt)
        XCTAssertEqual(first.flags, .hearingImpaired)
        XCTAssertEqual(first.downloadCount, 42)
        XCTAssertEqual(first.featureTitle, "Frieren")
        XCTAssertEqual(osMatchName(first.episode), "exact")

        let extensionless = try XCTUnwrap(candidates.dropFirst().first)
        XCTAssertEqual(extensionless.format, .srt)

        let other = try XCTUnwrap(candidates.last)
        XCTAssertEqual(other.displayName, "Other.ass")
        XCTAssertNil(other.language)
        XCTAssertEqual(other.languageEvidence, .assumed)
        XCTAssertEqual(other.format, .ass)
        XCTAssertEqual(other.flags, .forced)
        XCTAssertEqual(other.featureTitle, "Frieren Special")
        XCTAssertNil(other.downloadCount)
        XCTAssertEqual(osMatchName(other.episode), "unknown")
    }

    func testLegacySubtitleIDBecomesDuplicateKey() async throws {
        let body = #"""
        {"data":[{"attributes":{"language":"en","legacy_subtitle_id":987654,"files":[{"file_id":901,"file_name":"legacy.srt"}],"feature_details":{"episode_number":5,"season_number":1}}},
        {"attributes":{"language":"en","files":[{"file_id":902,"file_name":"noLegacy.srt"}],"feature_details":{"episode_number":5,"season_number":1}}}]}
        """#
        let h = osMakeHarness(routes: ["GET /api/v1/subtitles": [.json(200, body)]])
        let candidates = try await h.provider.search(osQuery(), credential: nil)
        XCTAssertEqual(candidates.map { osFileID($0) }, ["901", "902"])
        XCTAssertEqual(candidates.first?.duplicateKey, "opensubtitles:987654")
        XCTAssertNil(candidates.last?.duplicateKey)
    }

    func testEpisodeMatchClassifiesNumberSeasonAndMissingNumber() async throws {
        let body = osSearchBody(
            osEpisodeResult(fileID: 701, details: #"{"episode_number":5,"season_number":1}"#),
            osEpisodeResult(fileID: 702, details: #"{"episode_number":2,"season_number":1}"#),
            osEpisodeResult(fileID: 703, details: #"{"title":"Untitled"}"#),
            osEpisodeResult(fileID: 704, details: #"{"episode_number":5,"season_number":2}"#),
            osEpisodeResult(fileID: 705, details: #"{"episode_number":5}"#)
        )
        let h = osMakeHarness(routes: ["GET /api/v1/subtitles": [.json(200, body)]])
        let candidates = try await h.provider.search(osQuery(episode: 5, season: 1), credential: nil)
        var matches: [String: String] = [:]
        for candidate in candidates {
            if let id = osFileID(candidate) {
                matches[id] = osMatchName(candidate.episode)
            }
        }
        XCTAssertEqual(matches, ["701": "exact", "702": "mismatch", "703": "unknown", "704": "mismatch", "705": "exact"])
    }

    func testMovieResultsAreExactRegardlessOfEpisodeNumber() async throws {
        let body = osSearchBody(osEpisodeResult(fileID: 900, details: #"{"episode_number":9}"#))
        let h = osMakeHarness(routes: ["GET /api/v1/subtitles": [.json(200, body)]])
        let candidates = try await h.provider.search(osQuery(episode: 1, season: nil, format: .movie), credential: nil)
        let first = try XCTUnwrap(candidates.first)
        XCTAssertEqual(osMatchName(first.episode), "exact")
    }

    func testRateLimitBlocksFollowingSearchWithoutRequest() async throws {
        let h = osMakeHarness(routes: [
            "GET /api/v1/subtitles": [.json(429, #"{}"#, headers: ["retry-after": "30"])]
        ])
        let firstFailure = await osProviderError { try await h.provider.search(osQuery(), credential: nil) }
        let first = try XCTUnwrap(firstFailure)
        guard case .rateLimited = first else {
            XCTFail("expected rateLimited")
            return
        }
        let secondFailure = await osProviderError { try await h.provider.search(osQuery(), credential: nil) }
        XCTAssertEqual(secondFailure, first)
        XCTAssertEqual(h.transport.requests.count, 1)
    }

    func testQuotaExceededBodyMapsToQuotaExceeded() async throws {
        let body = #"{"error":{"code":"quota_exceeded"}}"#
        let h = osMakeHarness(routes: ["GET /api/v1/subtitles": [.json(429, body)]])
        let failure = await osProviderError { try await h.provider.search(osQuery(), credential: nil) }
        XCTAssertEqual(failure, SubtitleProviderError.quotaExceeded)
    }

    func testMissingAppKeyFailsBeforeAnyRequest() async throws {
        let h = osMakeHarness(appKey: nil)
        let failure = await osProviderError { try await h.provider.search(osQuery(), credential: nil) }
        XCTAssertEqual(failure, SubtitleProviderError.notConfigured)
        XCTAssertTrue(h.transport.requests.isEmpty)
    }

    func testLanguageCodesMapPortugueseAndChineseVariants() throws {
        let cases: [(tag: String, codes: [String])] = [
            ("pt", ["pt-br", "pt-pt"]),
            ("pt-BR", ["pt-br"]),
            ("zh-Hant", ["zh-tw"]),
            ("zh-TW", ["zh-tw"]),
            ("zh-Hans", ["zh-cn"]),
            ("zh", ["zh-cn", "zh-tw"]),
            ("en", ["en"])
        ]
        for testCase in cases {
            let language = try XCTUnwrap(SubtitleLanguage(tag: testCase.tag), testCase.tag)
            XCTAssertEqual(OpenSubtitlesProvider.languageCodes(language), testCase.codes, testCase.tag)
        }
    }

    func testPortugueseLanguageSearchRequestsBothRegionalVariants() async throws {
        let h = osMakeHarness(routes: ["GET /api/v1/subtitles": [.json(200, #"{"data":[]}"#)]])
        _ = try await h.provider.search(osQuery(languages: [SubtitleLanguage(code: "pt")]), credential: nil)
        let request = try XCTUnwrap(h.transport.requests.first)
        XCTAssertEqual(osQueryItems(request)["languages"], "pt-br,pt-pt")
    }

    func testRegionalProviderLanguageMapsToBaseCodeAndRegion() async throws {
        let body = #"""
        {"data":[{"attributes":{"language":"pt-BR","files":[{"file_id":811,"file_name":"e811.srt"}],
        "feature_details":{"parent_title":"Frieren","episode_number":5,"season_number":1}}}]}
        """#
        let h = osMakeHarness(routes: ["GET /api/v1/subtitles": [.json(200, body)]])
        let candidates = try await h.provider.search(osQuery(), credential: nil)
        let candidate = try XCTUnwrap(candidates.first)
        let language = try XCTUnwrap(candidate.language)
        XCTAssertEqual(language.code, "pt")
        XCTAssertEqual(language.region, "BR")
        XCTAssertEqual(candidate.languageEvidence, .provider)
    }

    func testTitlesDifferingOnlyByCaseAreSearchedOnce() async throws {
        let h = osMakeHarness(routes: ["GET /api/v1/subtitles": [.json(200, #"{"data":[]}"#)]])
        _ = try await h.provider.search(osQuery(title: "Frieren", alternates: ["FRIEREN"]), credential: nil)
        XCTAssertEqual(h.transport.requests.count, 1)
        XCTAssertEqual(h.transport.requests.map { osQueryItems($0)["query"] }, ["frieren"])
    }
}

// MARK: - Download

@MainActor
final class OpenSubtitlesDownloadTests: XCTestCase {
    func testDownloadPostsFileIDAndFetchesLinkAnonymously() async throws {
        let h = osMakeHarness(routes: osFileRoutes(link: "https://dl.opensubtitles.com/file/abc"))
        let candidates = try await h.provider.search(osQuery(), credential: nil)
        let candidate = try XCTUnwrap(candidates.first)
        let payload = try await h.provider.fetch(candidate, credential: nil)
        XCTAssertEqual(payload.candidate, candidate)
        XCTAssertEqual(payload.bytes, osSRTData())

        let requests = h.transport.requests
        XCTAssertEqual(requests.map { $0.url?.path ?? "" }, [osSearchPath, osDownloadPath, "/file/abc"])
        XCTAssertEqual(osJSONObject(requests[1]), ["file_id": 501])
        XCTAssertNil(requests[1].value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(requests[2].value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(requests[2].value(forHTTPHeaderField: "Api-Key"))
        XCTAssertTrue(requests[2].value(forHTTPHeaderField: "User-Agent")?.hasPrefix("Ito") == true)
    }

    func testSignedInDownloadSendsBearerButLinkDoesNot() async throws {
        var routes = osFileRoutes(link: "https://dl.opensubtitles.com/file/abc")
        routes["POST /api/v1/login"] = [.json(200, #"{"token":"tok-1"}"#)]
        let h = osMakeHarness(routes: routes)
        try await osSeedAccount(h.store)
        let candidates = try await h.provider.search(osQuery(), credential: nil)
        let candidate = try XCTUnwrap(candidates.first)
        _ = try await h.provider.fetch(candidate, credential: nil)

        let requests = h.transport.requests
        XCTAssertEqual(requests.map { $0.url?.path ?? "" }, [osLoginPath, osSearchPath, osDownloadPath, "/file/abc"])
        XCTAssertEqual(requests[2].value(forHTTPHeaderField: "Authorization"), "Bearer tok-1")
        XCTAssertNil(requests[3].value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(requests[3].value(forHTTPHeaderField: "Api-Key"))
    }

    func testUnsafeDownloadLinksAreRefusedBeforeAnyLinkRequest() async throws {
        let links = [
            "https://dl.evil.example.com/file/abc",
            "https://evilopensubtitles.com/file/abc",
            "https://opensubtitles.com.evil.net/file/abc",
            "https://opensubtitles.com/file/abc",
            "http://dl.opensubtitles.com/file/abc",
            "https://dl.opensubtitles.com:8443/file/abc",
            "https://user:pass@dl.opensubtitles.com/file/abc"
        ]
        for link in links {
            let h = osMakeHarness(routes: osFileRoutes(link: link))
            let candidates = try await h.provider.search(osQuery(), credential: nil)
            let candidate = try XCTUnwrap(candidates.first)
            let failure = await osProviderError { try await h.provider.fetch(candidate, credential: nil) }
            XCTAssertEqual(failure, SubtitleProviderError.transportRefused)
            XCTAssertEqual(h.transport.requests.count, 2, "only the search and download requests may be sent")
        }
    }

    func testInvalidCandidatesFailBeforeAnyRequest() async throws {
        let cases: [(SubtitleCandidate, SubtitleProviderError)] = [
            (osCandidate(provider: .subdl, fetch: .providerFile(id: "501")), .invalidRequest),
            (osCandidate(fetch: .url(URL(fileURLWithPath: "/tmp/x.srt"))), .invalidRequest),
            (osCandidate(fetch: .providerFile(id: "0")), .invalidRequest),
            (osCandidate(fetch: .providerFile(id: "abc")), .invalidRequest),
            (osCandidate(format: .zip, fetch: .providerFile(id: "501")), .unsupportedFormat)
        ]
        let h = osMakeHarness()
        for (candidate, expected) in cases {
            let failure = await osProviderError { try await h.provider.fetch(candidate, credential: nil) }
            XCTAssertEqual(failure, expected)
        }
        XCTAssertTrue(h.transport.requests.isEmpty)
    }

    func testDownloadStatus406MapsToQuotaExceeded() async throws {
        var routes = osFileRoutes(link: "https://dl.opensubtitles.com/file/abc")
        routes["POST /api/v1/download"] = [OSRoute.empty(406)]
        let h = osMakeHarness(routes: routes)
        let candidates = try await h.provider.search(osQuery(), credential: nil)
        let candidate = try XCTUnwrap(candidates.first)
        let failure = await osProviderError { try await h.provider.fetch(candidate, credential: nil) }
        XCTAssertEqual(failure, SubtitleProviderError.quotaExceeded)
    }

    func testOversizedLinkPayloadIsRefused() async throws {
        var routes = osFileRoutes(link: "https://dl.opensubtitles.com/file/abc")
        let oversized = Data(count: OpenSubtitlesProvider.fetchLimit + 1)
        routes["GET /file/abc"] = [OSRoute.bytes(200, oversized)]
        let h = osMakeHarness(routes: routes)
        let candidates = try await h.provider.search(osQuery(), credential: nil)
        let candidate = try XCTUnwrap(candidates.first)
        let failure = await osProviderError { try await h.provider.fetch(candidate, credential: nil) }
        XCTAssertEqual(failure, SubtitleProviderError.payloadTooLarge)
    }
}
