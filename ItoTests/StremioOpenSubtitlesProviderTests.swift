import Foundation
import XCTest
@testable import Ito

@MainActor
final class StremioOpenSubtitlesProviderTests: XCTestCase {
    nonisolated private static let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
    nonisolated private static let armPath = "/api/v2/ids?source=anilist&id=1"
    nonisolated private static let armTV = #"{"imdb":"tt0000001","thetvdb-season":2,"media":"TV"}"#
    nonisolated private static let movieKey = "/subtitles/movie/tt0000001.json?"
    private var fixtureDirectories: [URL] = []

    nonisolated private static func episodeKey(imdb: String = "tt0000001", season: Int, episode: Int) -> String {
        "/subtitles/series/\(imdb):\(season):\(episode).json?"
    }

    // MARK: - Endpoints

    func testEpisodeSearchResolvesTheSeasonThroughARMThenQueriesTheEpisodeURL() async throws {
        let episode = Self.episodeKey(season: 2, episode: 3)
        let stub = StremioTransportStub([
            Self.armPath: [.ok(Self.armTV)],
            episode: [.ok(Self.subtitles(Self.row("r1", lang: "jpn", extra: #","season":2,"episode":3"#)))]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(), credential: nil)

        XCTAssertEqual(stub.keys, [Self.armPath, episode])
        XCTAssertEqual(stub.requests.map { $0.value(forHTTPHeaderField: "Authorization") }, [nil, nil])
        XCTAssertTrue(stub.requests.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("Ito/") == true })
        XCTAssertEqual(candidates.count, 1)
        let candidate = try XCTUnwrap(candidates.first)
        XCTAssertEqual(candidate.id, SubtitleCandidateID(provider: .openSubtitlesStremio, value: "r1"))
        XCTAssertEqual(candidate.provider, .openSubtitlesStremio)
        XCTAssertEqual(candidate.displayName, "Show 03.srt")
        XCTAssertEqual(candidate.language, .japanese)
        XCTAssertEqual(candidate.languageEvidence, .provider)
        XCTAssertEqual(candidate.format, .srt)
        XCTAssertEqual(candidate.episode, .exact)
        XCTAssertEqual(candidate.fetch, .url(try XCTUnwrap(URL(string: "https://dl.strem.io/sub/r1.srt"))))
    }

    func testMissingSeasonInARMDefaultsToSeasonOne() async throws {
        let episode = Self.episodeKey(season: 1, episode: 3)
        let stub = StremioTransportStub([
            Self.armPath: [.ok(#"{"imdb":"tt0000001","thetvdb-season":0,"media":"TV"}"#)],
            episode: [.ok(Self.subtitles())]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(), credential: nil)

        XCTAssertEqual(candidates, [])
        XCTAssertEqual(stub.keys, [Self.armPath, episode])
    }

    func testARMMovieEntryUsesTheMovieEndpointAndAnyRowNumberingIsExact() async throws {
        let stub = StremioTransportStub([
            Self.armPath: [.ok(#"{"imdb":"tt0000001","media":"Movie"}"#)],
            Self.movieKey: [.ok(Self.subtitles(Self.row("m1", lang: "jpn", extra: #","season":9,"episode":9"#)))]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(), credential: nil)

        XCTAssertEqual(stub.keys, [Self.armPath, Self.movieKey])
        XCTAssertEqual(candidates.map(\.episode), [.exact])
    }

    func testMovieFormatUsesTheMovieEndpointEvenWhenARMReportsTV() async throws {
        let stub = StremioTransportStub([
            Self.armPath: [.ok(Self.armTV)],
            Self.movieKey: [.ok(Self.subtitles())]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(series: Self.makeSeries(format: .movie)), credential: nil)

        XCTAssertEqual(candidates, [])
        XCTAssertEqual(stub.keys, [Self.armPath, Self.movieKey])
    }

    func testSearchWithoutASeriesOrTitleMakesNoRequests() async throws {
        let stub = StremioTransportStub([:])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(series: nil), credential: nil)

        XCTAssertEqual(candidates, [])
        XCTAssertEqual(stub.keys, [])
    }

    func testTitleSearchStripsTheSeasonAndMatchesTheEpisodeWithoutAnOffset() async throws {
        let episode = Self.episodeKey(imdb: "tt2560140", season: 2, episode: 3)
        let stub = StremioTransportStub([
            Self.cinemetaKey("frieren"): [.ok(Self.cinemeta(Self.meta("tt2560140", name: "Frieren")))],
            episode: [.ok(Self.subtitles(Self.row("t1", lang: "jpn", extra: #","season":2,"episode":3"#)))]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.titledQuery("Frieren Season 2", series: nil),
            credential: nil
        )

        XCTAssertEqual(stub.keys, [Self.cinemetaKey("frieren"), episode])
        XCTAssertEqual(candidates.map(\.episode), [.exact])
        XCTAssertEqual(candidates.map(\.featureTitle), ["Frieren Season 2"])
    }

    func testOrdinalSeasonPhraseSetsTheEpisodeSeason() async throws {
        let episode = Self.episodeKey(imdb: "tt2560140", season: 2, episode: 3)
        let stub = StremioTransportStub([
            Self.cinemetaKey("frieren"): [.ok(Self.cinemeta(Self.meta("tt2560140", name: "Frieren")))],
            episode: [.ok(Self.subtitles(Self.row("o1", lang: "jpn", extra: #","season":2,"episode":3"#)))]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(Self.titledQuery("Frieren 2nd Season", series: nil), credential: nil)

        XCTAssertEqual(stub.keys, [Self.cinemetaKey("frieren"), episode])
        XCTAssertEqual(candidates.map(\.episode), [.exact])
    }

    func testTitleMatchOnlyReadsTheFirstThreeCinemetaResults() async throws {
        let stub = StremioTransportStub([
            Self.cinemetaKey("frieren"): [.ok(Self.cinemeta(
                Self.meta("tt0000001", name: "Other One"),
                Self.meta("tt0000002", name: "Other Two"),
                Self.meta("tt0000003", name: "Other Three"),
                Self.meta("tt2560140", name: "Frieren")
            ))]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(Self.titledQuery("Frieren", series: nil), credential: nil)

        XCTAssertEqual(candidates, [])
        XCTAssertEqual(stub.keys, [Self.cinemetaKey("frieren")])
    }

    func testTitleMatchAcceptsAWordBoundaryPrefixButNotAPartialWord() async throws {
        let episode = Self.episodeKey(imdb: "tt2560140", season: 1, episode: 3)
        let stub = StremioTransportStub([
            Self.cinemetaKey("frieren"): [.ok(Self.cinemeta(
                Self.meta("tt0000001", name: "Frierenfan"),
                Self.meta("tt2560140", name: "Frieren Beyond Journey's End")
            ))],
            episode: [.ok(Self.subtitles(Self.row("p1", lang: "jpn", extra: #","season":1,"episode":3"#)))]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(Self.titledQuery("Frieren", series: nil), credential: nil)

        XCTAssertEqual(stub.keys, [Self.cinemetaKey("frieren"), episode])
        XCTAssertEqual(candidates.count, 1)
    }

    func testAlternateTitleIsSearchedAfterAMiss() async throws {
        let episode = Self.episodeKey(imdb: "tt2560140", season: 1, episode: 3)
        let stub = StremioTransportStub([
            Self.cinemetaKey("unknown show"): [.ok(Self.cinemeta())],
            Self.cinemetaKey("frieren"): [.ok(Self.cinemeta(Self.meta("tt2560140", name: "Frieren")))],
            episode: [.ok(Self.subtitles(Self.row("a1", lang: "jpn", extra: #","season":1,"episode":3"#)))]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.titledQuery("Unknown Show", alternateTitles: ["Frieren"], series: nil),
            credential: nil
        )

        XCTAssertEqual(stub.keys, [Self.cinemetaKey("unknown show"), Self.cinemetaKey("frieren"), episode])
        XCTAssertEqual(candidates.map(\.episode), [.exact])
    }

    func testTitleCandidatesSkipBlankAndDuplicateTitlesAndStopAtThree() async throws {
        let stub = StremioTransportStub([:])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.titledQuery("Frieren", alternateTitles: ["  ", "frieren", "Other", "Extra", "Fourth"], series: nil),
            credential: nil
        )

        XCTAssertEqual(candidates, [])
        XCTAssertEqual(stub.keys, [Self.cinemetaKey("frieren"), Self.cinemetaKey("other"), Self.cinemetaKey("extra")])
    }

    func testCinemetaMatchIsCachedPerNormalizedTitle() async throws {
        let episode = Self.episodeKey(imdb: "tt2560140", season: 1, episode: 3)
        let stub = StremioTransportStub([
            Self.cinemetaKey("frieren"): [.ok(Self.cinemeta(Self.meta("tt2560140", name: "Frieren")))],
            episode: [
                .ok(Self.subtitles(Self.row("c1", lang: "jpn"))),
                .ok(Self.subtitles(Self.row("c1", lang: "jpn")))
            ]
        ])
        let provider = try makeProvider(stub: stub)

        _ = try await provider.search(Self.titledQuery("Frieren", series: nil), credential: nil)
        let second = try await provider.search(Self.titledQuery("FRIEREN", series: nil), credential: nil)

        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(stub.keys, [Self.cinemetaKey("frieren"), episode, episode])
    }

    func testARMMappingWithoutAnIMDbIDFallsBackToTheTitleSearch() async throws {
        let episode = Self.episodeKey(imdb: "tt2560140", season: 1, episode: 3)
        let stub = StremioTransportStub([
            Self.armPath: [.ok(#"{"media":"TV"}"#)],
            Self.cinemetaKey("frieren"): [.ok(Self.cinemeta(Self.meta("tt2560140", name: "Frieren")))],
            episode: [.ok(Self.subtitles(Self.row("f1", lang: "jpn", extra: #","season":1,"episode":3"#)))]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(
            Self.titledQuery("Frieren", series: Self.makeSeries()),
            credential: nil
        )

        XCTAssertEqual(stub.keys, [Self.armPath, Self.cinemetaKey("frieren"), episode])
        XCTAssertEqual(candidates.map(\.episode), [.exact])
    }

    func testMalformedIMDbIDIsNotSearched() async throws {
        let stub = StremioTransportStub([
            Self.armPath: [.ok(#"{"imdb":"tt12a","thetvdb-season":1,"media":"TV"}"#)]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(), credential: nil)

        XCTAssertEqual(candidates, [])
        XCTAssertEqual(stub.keys, [Self.armPath])
    }

    func testNullARMBodyIsAnUnknownEntryAndIsNotSearched() async throws {
        let stub = StremioTransportStub([Self.armPath: [.ok("null")]])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(), credential: nil)

        XCTAssertEqual(candidates, [])
        XCTAssertEqual(stub.keys, [Self.armPath])
    }

    // MARK: - ARM cache

    func testMissingIMDbIsAnEmptyResultAndIsAskedAgain() async throws {
        let stub = StremioTransportStub([
            Self.armPath: [.ok(#"{"thetvdb-season":1,"media":"TV"}"#), .ok(#"{"thetvdb-season":1,"media":"TV"}"#)]
        ])
        let provider = try makeProvider(stub: stub)

        let first = try await provider.search(Self.query(), credential: nil)
        let second = try await provider.search(Self.query(), credential: nil)

        XCTAssertEqual(first, [])
        XCTAssertEqual(second, [])
        XCTAssertEqual(stub.keys, [Self.armPath, Self.armPath])
    }

    func testFailedARMLookupIsNotCachedButASuccessfulOneIs() async throws {
        let episode = Self.episodeKey(season: 2, episode: 3)
        let row = Self.subtitles(Self.row("r1", lang: "jpn", extra: #","season":2,"episode":3"#))
        let stub = StremioTransportStub([
            Self.armPath: [.status(404), .ok(Self.armTV)],
            episode: [.ok(row), .ok(row)]
        ])
        let provider = try makeProvider(stub: stub)

        let first = try await provider.search(Self.query(), credential: nil)
        let second = try await provider.search(Self.query(), credential: nil)
        let third = try await provider.search(Self.query(), credential: nil)

        XCTAssertEqual(first, [])
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(third.count, 1)
        XCTAssertEqual(stub.keys, [Self.armPath, Self.armPath, episode, episode])
    }

    // MARK: - Language

    func testLanguageCodesMapToTheirTagsAndUnknownCodesAreDropped() async throws {
        let stub = StremioTransportStub([
            Self.armPath: [.ok(Self.armTV)],
            Self.episodeKey(season: 2, episode: 3): [.ok(Self.subtitles(
                Self.row("a", lang: "eng"),
                Self.row("b", lang: "fre"),
                Self.row("c", lang: "fra"),
                Self.row("d", lang: "pob"),
                Self.row("e", lang: "por"),
                Self.row("f", lang: "zht"),
                Self.row("g", lang: "spn"),
                Self.row("h", lang: "klingon")
            ))]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(languages: []), credential: nil)

        XCTAssertEqual(candidates.map(\.language), [
            SubtitleLanguage(code: "en"),
            SubtitleLanguage(code: "fr"),
            SubtitleLanguage(code: "fr"),
            SubtitleLanguage(code: "pt", region: "BR"),
            SubtitleLanguage(code: "pt"),
            SubtitleLanguage(code: "zh", script: "Hant"),
            SubtitleLanguage(code: "es", region: "419")
        ])
    }

    func testLanguageFilterKeepsOnlyTheRequestedLanguages() async throws {
        let stub = StremioTransportStub([
            Self.armPath: [.ok(Self.armTV)],
            Self.episodeKey(season: 2, episode: 3): [.ok(Self.subtitles(
                Self.row("j", lang: "jpn", file: "ja.srt"),
                Self.row("e", lang: "eng", file: "en.srt")
            ))]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(languages: [.japanese]), credential: nil)

        XCTAssertEqual(candidates.map(\.displayName), ["ja.srt"])
    }

    // MARK: - Rows

    func testRowsWithUnsafeOrMissingURLsOrIDsAreDropped() async throws {
        let stub = StremioTransportStub([
            Self.armPath: [.ok(Self.armTV)],
            Self.episodeKey(season: 2, episode: 3): [.ok(#"""
            {"subtitles":[
              {"id":"ok","url":"https://dl.strem.io/sub/ok.srt","lang":"jpn","subtitleFileName":"ok.srt"},
              {"id":"http","url":"http://dl.strem.io/sub/http.srt","lang":"jpn","subtitleFileName":"http.srt"},
              {"id":"evil","url":"https://evil.example/sub/evil.srt","lang":"jpn","subtitleFileName":"evil.srt"},
              {"id":"bare","url":"https://strem.io/sub/bare.srt","lang":"jpn","subtitleFileName":"bare.srt"},
              {"id":"suffix","url":"https://dl.strem.io.evil.example/sub/x.srt","lang":"jpn","subtitleFileName":"suffix.srt"},
              {"id":"","url":"https://dl.strem.io/sub/empty.srt","lang":"jpn","subtitleFileName":"empty.srt"},
              {"id":"nourl","lang":"jpn","subtitleFileName":"nourl.srt"}
            ]}
            """#)]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(), credential: nil)

        XCTAssertEqual(candidates.map(\.displayName), ["ok.srt"])
    }

    func testEpisodeMatchIsExactMismatchOrUnknownFromTheRow() async throws {
        let stub = StremioTransportStub([
            Self.armPath: [.ok(Self.armTV)],
            Self.episodeKey(season: 2, episode: 3): [.ok(Self.subtitles(
                Self.row("r1", lang: "jpn", extra: #","season":2,"episode":3"#),
                Self.row("r2", lang: "jpn", extra: #","season":2,"episode":4"#),
                Self.row("r3", lang: "jpn", extra: #","season":3,"episode":3"#),
                Self.row("r4", lang: "jpn")
            ))]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(), credential: nil)

        XCTAssertEqual(candidates.map(\.episode), [.exact, .mismatch, .mismatch, .unknown])
    }

    func testUnsupportedFormatsAreDroppedAndDisplayNamesFallBack() async throws {
        let stub = StremioTransportStub([
            Self.armPath: [.ok(Self.armTV)],
            Self.episodeKey(season: 2, episode: 3): [.ok(#"""
            {"subtitles":[
              {"id":"z","url":"https://dl.strem.io/sub/z.7z","lang":"jpn","subtitleFileName":"pack.7z"},
              {"id":"n1","url":"https://dl.strem.io/sub/n1","lang":"jpn"},
              {"id":"n2","url":"https://dl.strem.io/sub/n2","lang":"jpn","movieReleaseName":"Release.Name"}
            ]}
            """#)]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(), credential: nil)

        XCTAssertEqual(candidates.map(\.displayName), ["OpenSubtitles n1", "Release.Name"])
        XCTAssertEqual(candidates.map(\.format), [.srt, .srt])
    }

    // MARK: - Retry and rate limits

    func testServerErrorOnTheSearchIsRetriedOnceImmediately() async throws {
        let episode = Self.episodeKey(season: 2, episode: 3)
        let stub = StremioTransportStub([
            Self.armPath: [.ok(Self.armTV)],
            episode: [.status(503), .ok(Self.subtitles(Self.row("r1", lang: "jpn")))]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(), credential: nil)

        XCTAssertEqual(stub.keys, [Self.armPath, episode, episode])
        XCTAssertEqual(candidates.map(\.displayName), ["Show 03.srt"])
    }

    func testSecondServerErrorIsReportedWithoutAThirdRequest() async throws {
        let episode = Self.episodeKey(season: 2, episode: 3)
        let stub = StremioTransportStub([
            Self.armPath: [.ok(Self.armTV)],
            episode: [.status(503), .status(502)]
        ])
        let provider = try makeProvider(stub: stub)

        let error = await Self.searchError(provider, Self.query())

        XCTAssertEqual(error, .httpStatus(502))
        XCTAssertEqual(stub.keys, [Self.armPath, episode, episode])
    }

    func testTransportTimeoutOnTheSearchIsRetriedOnce() async throws {
        let episode = Self.episodeKey(season: 2, episode: 3)
        let stub = StremioTransportStub([
            Self.armPath: [.ok(Self.armTV)],
            episode: [.timeout, .ok(Self.subtitles(Self.row("r1", lang: "jpn")))]
        ])
        let provider = try makeProvider(stub: stub)

        let candidates = try await provider.search(Self.query(), credential: nil)

        XCTAssertEqual(stub.keys, [Self.armPath, episode, episode])
        XCTAssertEqual(candidates.count, 1)
    }

    func testRateLimitReportsTheBlockAndLaterSearchesFailFastWithoutRequests() async throws {
        let episode = Self.episodeKey(season: 2, episode: 3)
        let blockedUntil = Self.fixedNow.addingTimeInterval(120)
        let stub = StremioTransportStub([
            Self.armPath: [.ok(Self.armTV)],
            episode: [.status(429, headers: ["retry-after": "120"])]
        ])
        let provider = try makeProvider(stub: stub)

        let first = await Self.searchError(provider, Self.query())

        XCTAssertEqual(first, .rateLimited(until: blockedUntil))
        XCTAssertEqual(stub.keys, [Self.armPath, episode])

        let second = await Self.searchError(provider, Self.query())

        XCTAssertEqual(second, .rateLimited(until: blockedUntil))
        XCTAssertEqual(stub.keys, [Self.armPath, episode])
    }

    // MARK: - Fetch

    func testFetchDownloadsFromAStremHostWithoutAuthorization() async throws {
        let download = "/sub/r1.srt?"
        let stub = StremioTransportStub([download: [.ok("subtitle-bytes")]])
        let provider = try makeProvider(stub: stub)
        let candidate = try Self.candidate(url: "https://dl.strem.io/sub/r1.srt")

        let payload = try await provider.fetch(candidate, credential: nil)

        XCTAssertEqual(payload.bytes, Data("subtitle-bytes".utf8))
        XCTAssertEqual(stub.keys, [download])
        XCTAssertEqual(stub.limits, [StremioOpenSubtitlesProvider.fetchLimit])
        XCTAssertNil(stub.requests.first?.value(forHTTPHeaderField: "Authorization"))
    }

    func testFetchRefusesLinksOutsideTheStremDownloadHostWithoutAnyRequest() async throws {
        let stub = StremioTransportStub([:])
        let provider = try makeProvider(stub: stub)
        let candidates = try [
            Self.candidate(url: "https://evil.example/sub/a.srt"),
            Self.candidate(url: "http://dl.strem.io/sub/a.srt"),
            Self.candidate(url: "https://strem.io/sub/a.srt"),
            Self.candidate(url: "https://dl.strem.io.evil.example/sub/a.srt"),
            Self.candidate(url: "https://dl.strem.io/sub/a.srt", provider: .subdl)
        ]

        for candidate in candidates {
            let error = await Self.fetchError(provider, candidate)
            XCTAssertEqual(error, .invalidRequest)
        }
        XCTAssertEqual(stub.keys, [])
    }

    func testFetchRefusesUnsupportedFormatsWithoutDownloading() async throws {
        let stub = StremioTransportStub([:])
        let provider = try makeProvider(stub: stub)
        let candidate = try Self.candidate(
            url: "https://dl.strem.io/sub/a.7z",
            format: .unsupported(extension: "7z")
        )

        let error = await Self.fetchError(provider, candidate)

        XCTAssertEqual(error, .unsupportedFormat)
        XCTAssertEqual(stub.keys, [])
    }

    func testDownloadLargerThanTheFetchLimitIsRefused() async throws {
        let oversized = String(repeating: "a", count: StremioOpenSubtitlesProvider.fetchLimit + 1)
        let stub = StremioTransportStub(["/sub/big.srt?": [.ok(oversized)]])
        let provider = try makeProvider(stub: stub)
        let candidate = try Self.candidate(url: "https://dl.strem.io/sub/big.srt")

        let error = await Self.fetchError(provider, candidate)

        XCTAssertEqual(error, .payloadTooLarge)
    }

    func testAniListOffsetMovesEpisodeOneToTheMappedSeasonAndEpisode() async throws {
        let episode = Self.episodeKey(imdb: "tt2560140", season: 3, episode: 13)
        let stub = StremioTransportStub([
            "/api/v2/ids?source=anilist&id=104578": [.ok(#"{"imdb":"tt2560140","thetvdb-season":1,"media":"TV"}"#)],
            episode: [.ok(Self.subtitles(Self.row("r1", lang: "jpn", extra: #","season":3,"episode":13"#)))]
        ])
        let provider = try makeProvider(
            stub: stub,
            offsetRecords: [#""104578":{"anilist_id":104578,"tvdb_season":3,"tvdb_epoffset":12}"#]
        )
        let series = Self.makeSeries(aniListID: 104578)

        let candidates = try await provider.search(Self.query(series: series, episode: 1), credential: nil)

        XCTAssertEqual(stub.keys, ["/api/v2/ids?source=anilist&id=104578", episode])
        XCTAssertEqual(candidates.first?.episode, .exact)
    }

    func testOffsetSeasonBelowOneKeepsTheARMSeasonAndEpisode() async throws {
        for (aniListID, season) in [(2, -1), (3, 0)] {
            let armPath = "/api/v2/ids?source=anilist&id=\(aniListID)"
            let episode = Self.episodeKey(season: 2, episode: 3)
            let stub = StremioTransportStub([
                armPath: [.ok(Self.armTV)],
                episode: [.ok(Self.subtitles(Self.row("r1", lang: "jpn", extra: #","season":2,"episode":3"#)))]
            ])
            let provider = try makeProvider(
                stub: stub,
                offsetRecords: [#""\#(aniListID)":{"anilist_id":\#(aniListID),"tvdb_season":\#(season),"tvdb_epoffset":5}"#]
            )

            let candidates = try await provider.search(
                Self.query(series: Self.makeSeries(aniListID: aniListID), episode: 3),
                credential: nil
            )

            XCTAssertEqual(stub.keys, [armPath, episode])
            XCTAssertEqual(candidates.first?.episode, .exact)
        }
    }

    func testUnavailableOffsetTableSearchesWithoutAnOffsetAndMarksRowsUnknown() async throws {
        let kometaKey = "/Kometa-Team/Anime-IDs/master/anime_ids.json?"
        let episode = Self.episodeKey(season: 2, episode: 3)
        let stub = StremioTransportStub([
            Self.armPath: [.ok(Self.armTV)],
            episode: [.ok(Self.subtitles(Self.row("r1", lang: "jpn")))]
        ])
        let provider = try makeProvider(stub: stub, withOffsetTable: false)

        let candidates = try await provider.search(Self.query(), credential: nil)

        XCTAssertEqual(Set(stub.keys), [Self.armPath, episode, kometaKey])
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates.first?.episode, .unknown)
    }

    // MARK: - Fixtures

    override func tearDown() async throws {
        for directory in fixtureDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        fixtureDirectories = []
        try await super.tearDown()
    }

    private func makeProvider(
        stub: StremioTransportStub,
        withOffsetTable: Bool = true,
        offsetRecords: [String] = []
    ) throws -> StremioOpenSubtitlesProvider {
        let offsetFileURL: URL? = try withOffsetTable ? makeOffsetTable(records: offsetRecords) : nil
        return StremioOpenSubtitlesProvider(
            gate: SubtitleRateGate(now: { Self.fixedNow }),
            requestData: stub.requestData,
            offsetFileURL: offsetFileURL
        )
    }

    /// Writes a Kometa table to a fresh temp directory. Filler ids 1000...5999 meet the store's
    /// minimum entry count and leave AniList 1 without a record, so it keeps the ARM season.
    private func makeOffsetTable(records: [String]) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fixtureDirectories.append(directory)
        let filler = (1000..<6000).map { #""\#($0)":{"anilist_id":\#($0),"tvdb_season":1,"tvdb_epoffset":0}"# }
        let json = "{" + (filler + records).joined(separator: ",") + "}"
        let file = directory.appendingPathComponent("anime_ids.json")
        try Data(json.utf8).write(to: file)
        return file
    }

    nonisolated private static func makeSeries(aniListID: Int = 1, format: AnimeFormat = .tv) -> SeriesIdentity {
        SeriesIdentity(
            aniListID: aniListID, malID: nil, format: format, episodeCount: nil, titles: ["Frieren"], seasonYear: nil
        )
    }

    nonisolated private static func query(
        series: SeriesIdentity? = StremioOpenSubtitlesProviderTests.makeSeries(),
        episode: Int = 3,
        languages: [SubtitleLanguage] = [.japanese]
    ) -> SubtitleProviderQuery {
        SubtitleProviderQuery(
            series: series,
            episode: EpisodeTarget(number: episode, season: nil, evidence: .userProvided),
            languages: languages,
            seriesKey: nil
        )
    }

    nonisolated private static func titledQuery(
        _ title: String,
        alternateTitles: [String] = [],
        series: SeriesIdentity?
    ) -> SubtitleProviderQuery {
        var query = Self.query(series: series)
        query.title = title
        query.alternateTitles = alternateTitles
        return query
    }

    nonisolated private static func cinemetaKey(_ title: String) -> String {
        "/catalog/series/top/search=\(title).json?"
    }

    nonisolated private static func cinemeta(_ metas: String...) -> String {
        #"{"metas":["# + metas.joined(separator: ",") + "]}"
    }

    nonisolated private static func meta(_ imdb: String, name: String) -> String {
        #"{"id":"\#(imdb)","imdb_id":"\#(imdb)","name":"\#(name)"}"#
    }

    /// One Stremio `subtitles` row. `extra` adds raw JSON members such as `"season":2`.
    nonisolated private static func row(
        _ id: String,
        lang: String,
        file: String = "Show 03.srt",
        extra: String = ""
    ) -> String {
        #"{"id":"\#(id)","url":"https://dl.strem.io/sub/\#(id).srt","lang":"\#(lang)","subtitleFileName":"\#(file)"\#(extra)}"#
    }

    nonisolated private static func subtitles(_ rows: String...) -> String {
        #"{"subtitles":["# + rows.joined(separator: ",") + "]}"
    }

    nonisolated private static func candidate(
        url: String,
        provider: SubtitleProviderID = .openSubtitlesStremio,
        format: SubtitleFormat = .srt
    ) throws -> SubtitleCandidate {
        SubtitleCandidate(
            id: SubtitleCandidateID(provider: provider, value: "fixture"),
            provider: provider,
            displayName: "fixture",
            language: .japanese,
            languageEvidence: .provider,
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
        _ provider: StremioOpenSubtitlesProvider,
        _ query: SubtitleProviderQuery
    ) async -> SubtitleProviderError? {
        do {
            _ = try await provider.search(query, credential: nil)
            return nil
        } catch {
            return error as? SubtitleProviderError
        }
    }

    /// Returns the provider error thrown by `fetch`, or nil when the fetch succeeds.
    nonisolated private static func fetchError(
        _ provider: StremioOpenSubtitlesProvider,
        _ candidate: SubtitleCandidate
    ) async -> SubtitleProviderError? {
        do {
            _ = try await provider.fetch(candidate, credential: nil)
            return nil
        } catch {
            return error as? SubtitleProviderError
        }
    }
}

/// One scripted transport outcome: an HTTP reply, or a transport failure.
private nonisolated struct StremioReply: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data
    let transportFailure: Bool

    static func ok(_ text: String) -> StremioReply {
        StremioReply(status: 200, headers: [:], body: Data(text.utf8), transportFailure: false)
    }

    static func status(_ code: Int, headers: [String: String] = [:]) -> StremioReply {
        StremioReply(status: code, headers: headers, body: Data(), transportFailure: false)
    }

    static var timeout: StremioReply {
        StremioReply(status: 0, headers: [:], body: Data(), transportFailure: true)
    }
}

/// Records every request and answers each path and query key with its scripted outcomes, in order. A key with no
/// outcome left answers 404, so an unexpected request fails the test.
private nonisolated final class StremioTransportStub: @unchecked Sendable {
    private let lock = NSLock()
    private var scripts: [String: [StremioReply]]
    private var recorded: [(key: String, request: URLRequest, limit: Int)] = []

    init(_ scripts: [String: [StremioReply]]) {
        self.scripts = scripts
    }

    var requestData: SubtitleProviderHTTP.RequestData {
        { [self] request, limit in
            try respond(to: request, limit: limit)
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

    private func respond(to request: URLRequest, limit: Int) throws -> (Data, URLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let reply = nextReply(for: url, request: request, limit: limit)
        if reply.transportFailure { throw URLError(.timedOut) }
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: reply.status,
            httpVersion: nil,
            headerFields: reply.headers
        ) else {
            throw URLError(.badServerResponse)
        }
        return (reply.body, response)
    }

    private func nextReply(for url: URL, request: URLRequest, limit: Int) -> StremioReply {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.key(for: url)
        recorded.append((key, request, limit))
        guard let queue = scripts[key], let reply = queue.first else { return .status(404) }
        scripts[key] = Array(queue.dropFirst())
        return reply
    }

    nonisolated private static func key(for url: URL) -> String {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery ?? ""
        return "\(url.path)?\(query)"
    }
}
