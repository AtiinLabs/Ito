import Foundation
import XCTest
@testable import Ito

@MainActor
final class AnimeEpisodeOffsetStoreTests: XCTestCase {
    nonisolated private static let base = Date(timeIntervalSince1970: 1_700_000_000)
    nonisolated private static let gateNow = Date(timeIntervalSince1970: 1_700_000_000)
    nonisolated private static let kometaKey = "/Kometa-Team/Anime-IDs/master/anime_ids.json?"
    nonisolated private static let day: TimeInterval = 24 * 60 * 60

    private var directories: [URL] = []

    override func tearDown() async throws {
        for directory in directories {
            try? FileManager.default.removeItem(at: directory)
        }
        directories = []
        try await super.tearDown()
    }

    // MARK: - Freshness and fallback

    func testFreshFileIsUsedWithoutADownload() async throws {
        let transport = ScriptedTransport()
        let clock = OffsetStoreClock(Self.base)
        let fileURL = try writeTable(
            Self.table(Self.record(key: "r1", anilistID: 104_578, season: 3, offset: 12)),
            modified: Self.base
        )
        clock.now = Self.base.addingTimeInterval(Self.day)
        let store = makeStore(transport: transport, fileURL: fileURL, clock: clock)

        let offset = await store.offset(forAniListID: 104_578)

        XCTAssertEqual(offset, AnimeEpisodeOffset(season: 3, episodeOffset: 12))
        XCTAssertEqual(transport.keys, [])
    }

    func testStaleFileIsReplacedByADownload() async throws {
        let transport = ScriptedTransport()
        transport.script(
            status: 200,
            body: Self.table(Self.record(key: "r1", anilistID: 104_578, season: 3, offset: 12))
        )
        let clock = OffsetStoreClock(Self.base)
        let fileURL = try writeTable(
            Self.table(Self.record(key: "r1", anilistID: 104_578, season: 1, offset: 0)),
            modified: Self.base
        )
        clock.now = Self.base.addingTimeInterval(8 * Self.day)
        let store = makeStore(transport: transport, fileURL: fileURL, clock: clock)

        let offset = await store.offset(forAniListID: 104_578)

        XCTAssertEqual(offset, AnimeEpisodeOffset(season: 3, episodeOffset: 12))
        XCTAssertEqual(transport.keys, [Self.kometaKey])
    }

    func testStaleFileIsTheFallbackWhenTheDownloadFails() async throws {
        let transport = ScriptedTransport()
        transport.script(status: 500)
        let clock = OffsetStoreClock(Self.base)
        let fileURL = try writeTable(
            Self.table(Self.record(key: "r1", anilistID: 104_578, season: 1, offset: 0)),
            modified: Self.base
        )
        clock.now = Self.base.addingTimeInterval(8 * Self.day)
        let store = makeStore(transport: transport, fileURL: fileURL, clock: clock)

        let offset = await store.offset(forAniListID: 104_578)

        XCTAssertEqual(offset, AnimeEpisodeOffset(season: 1, episodeOffset: 0))
        XCTAssertEqual(transport.keys, [Self.kometaKey])
    }

    // MARK: - Table validation

    func testTableBelowTheMinimumEntryCountIsUnavailable() async throws {
        let transport = ScriptedTransport()
        transport.script(status: 404)
        let clock = OffsetStoreClock(Self.base)
        let fileURL = try writeTable(Self.table(filler: 4_999), modified: Self.base)
        let store = makeStore(transport: transport, fileURL: fileURL, clock: clock)

        let offset = await store.offset(forAniListID: 1_000)

        XCTAssertNil(offset)
        XCTAssertEqual(transport.keys, [Self.kometaKey])
    }

    func testTableAtTheMinimumEntryCountIsAvailableAndMissingRecordsDefaultToNoOffset() async throws {
        let transport = ScriptedTransport()
        let clock = OffsetStoreClock(Self.base)
        let fileURL = try writeTable(Self.table(filler: 5_000), modified: Self.base)
        let store = makeStore(transport: transport, fileURL: fileURL, clock: clock)

        let present = await store.offset(forAniListID: 1_000)
        let missing = await store.offset(forAniListID: 104_578)

        XCTAssertEqual(present, AnimeEpisodeOffset(season: 1, episodeOffset: 0))
        XCTAssertEqual(missing, AnimeEpisodeOffset(season: nil, episodeOffset: 0))
        XCTAssertEqual(transport.keys, [])
    }

    func testConflictingDuplicateRecordsForOneAniListIDAreDropped() async throws {
        let transport = ScriptedTransport()
        let clock = OffsetStoreClock(Self.base)
        let fileURL = try writeTable(
            Self.table(
                Self.record(key: "a", anilistID: 104_578, season: 3, offset: 12),
                Self.record(key: "b", anilistID: 104_578, season: 2, offset: 5)
            ),
            modified: Self.base
        )
        let store = makeStore(transport: transport, fileURL: fileURL, clock: clock)

        let offset = await store.offset(forAniListID: 104_578)

        XCTAssertEqual(offset, AnimeEpisodeOffset(season: nil, episodeOffset: 0))
    }

    // MARK: - Load coordination

    func testFailedLoadIsRetriedOnlyAfterTenMinutes() async throws {
        let transport = ScriptedTransport()
        transport.script(status: 404)
        let clock = OffsetStoreClock(Self.base)
        let store = makeStore(transport: transport, fileURL: try makeFileURL(), clock: clock)

        let first = await store.offset(forAniListID: 104_578)
        XCTAssertNil(first)

        transport.script(
            status: 200,
            body: Self.table(Self.record(key: "r1", anilistID: 104_578, season: 3, offset: 12))
        )
        clock.now = Self.base.addingTimeInterval(9 * 60)
        let second = await store.offset(forAniListID: 104_578)
        XCTAssertNil(second)
        XCTAssertEqual(transport.keys.count, 1)

        clock.now = Self.base.addingTimeInterval(10 * 60)
        let third = await store.offset(forAniListID: 104_578)
        XCTAssertEqual(third, AnimeEpisodeOffset(season: 3, episodeOffset: 12))
        XCTAssertEqual(transport.keys.count, 2)
    }

    func testConcurrentCallersShareOneDownload() async throws {
        let transport = ScriptedTransport()
        transport.script(
            status: 200,
            body: Self.table(Self.record(key: "r1", anilistID: 104_578, season: 3, offset: 12))
        )
        let clock = OffsetStoreClock(Self.base)
        let store = makeStore(transport: transport, fileURL: try makeFileURL(), clock: clock)

        async let first = store.offset(forAniListID: 104_578)
        async let second = store.offset(forAniListID: 200_000)
        let firstOffset = await first
        let secondOffset = await second

        XCTAssertEqual(firstOffset, AnimeEpisodeOffset(season: 3, episodeOffset: 12))
        XCTAssertEqual(secondOffset, AnimeEpisodeOffset(season: nil, episodeOffset: 0))
        XCTAssertEqual(transport.keys, [Self.kometaKey])
    }

    // MARK: - Fixtures

    private func makeStore(
        transport: ScriptedTransport,
        fileURL: URL?,
        clock: OffsetStoreClock
    ) -> AnimeEpisodeOffsetStore {
        let http = SubtitleProviderHTTP(
            allowedHosts: [AnimeEpisodeOffsetStore.sourceHost],
            authorizedHosts: [],
            gate: SubtitleRateGate(now: { Self.gateNow }),
            requestData: transport.requestData
        )
        return AnimeEpisodeOffsetStore(http: http, fileURL: fileURL, now: { clock.now })
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        return directory
    }

    private func makeFileURL() throws -> URL {
        try makeDirectory().appendingPathComponent("anime_ids.json")
    }

    private func writeTable(_ data: Data, modified: Date) throws -> URL {
        let fileURL = try makeFileURL()
        try data.write(to: fileURL)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: fileURL.path)
        return fileURL
    }

    /// Kometa-shaped JSON. Filler records use AniList ids 1000 and up, so the table reaches the minimum entry
    /// count unless `count` is lowered.
    nonisolated private static func table(filler count: Int = 5_000, _ records: String...) -> Data {
        let fillers = (0..<count).map { record(key: "f\($0)", anilistID: 1_000 + $0, season: 1, offset: 0) }
        return Data(("{" + (fillers + records).joined(separator: ",") + "}").utf8)
    }

    nonisolated private static func record(key: String, anilistID: Int, season: Int?, offset: Int) -> String {
        let seasonJSON = season.map { String($0) } ?? "null"
        return #""\#(key)":{"anilist_id":\#(anilistID),"tvdb_season":\#(seasonJSON),"tvdb_epoffset":\#(offset)}"#
    }
}

/// Scripts one reply for every request and records each request key (`path?query`).
private final class ScriptedTransport: @unchecked Sendable {
    private let lock = NSLock()
    private var reply: (status: Int, body: Data) = (404, Data())
    private var recorded: [String] = []

    var keys: [String] {
        lock.withLock { recorded }
    }

    func script(status: Int, body: Data = Data()) {
        lock.withLock { reply = (status, body) }
    }

    var requestData: SubtitleProviderHTTP.RequestData {
        { [self] request, _ in
            guard let url = request.url else { throw URLError(.badURL) }
            let key = "\(url.path)?\(url.query ?? "")"
            let scripted = lock.withLock { () -> (status: Int, body: Data) in
                recorded.append(key)
                return reply
            }
            guard let response = HTTPURLResponse(
                url: url,
                statusCode: scripted.status,
                httpVersion: nil,
                headerFields: nil
            ) else {
                throw URLError(.badServerResponse)
            }
            return (scripted.body, response)
        }
    }
}

/// A clock the test moves forward explicitly.
private final class OffsetStoreClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        current = start
    }

    var now: Date {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}
