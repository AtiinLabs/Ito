import Foundation
import GRDB
import Testing
import ito_runner
@testable import Ito

struct ChapterBookmarkStoreTests {
    private static let series = MediaIdentity(pluginId: "komga", canonicalMediaId: "series-1", mediaKind: .manga)
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func localSetAndClearAreIdempotentAndKeepTheFirstCreationTime() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = ChapterBookmarkStore(dbPool: database.dbPool)
        let id = ChapterBookmarkID(media: Self.series, chapterKey: "Ch/1 ✓")

        #expect(try await store.setLocal(id, bookmarked: true, now: Self.start) == .bookmarked)
        #expect(try await store.setLocal(id, bookmarked: true, now: Self.start.addingTimeInterval(60)) == .unchanged)
        #expect(try await store.isBookmarked(id))
        let records = try await database.dbPool.read { db in try ChapterBookmarkStore.allBookmarks(in: db) }
        #expect(records.map(\.createdAt) == [Self.start])
        #expect(records.map(\.id) == [id])

        #expect(try await store.setLocal(id, bookmarked: false, now: Self.start) == .cleared)
        #expect(try await store.setLocal(id, bookmarked: false, now: Self.start) == .unchanged)
        #expect(try await store.isBookmarked(id) == false)
        #expect(try await store.bookmarkedChapterKeys(for: Self.series).isEmpty)
    }

    @Test func localTransactionWorkSeesTheChangeAndItsFailureRollsBackTheEdit() async throws {
        struct Rejected: Error {}
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = ChapterBookmarkStore(dbPool: database.dbPool)
        let id = ChapterBookmarkID(media: Self.series, chapterKey: "c1")

        let seen = try await store.setLocal(id, bookmarked: true, now: Self.start) { db, change in
            #expect(change == .bookmarked)
            let committedInTransaction = try ChapterBookmarkStore.isBookmarked(id, in: db)
            #expect(committedInTransaction)
        }
        #expect(seen == .bookmarked)

        await #expect(throws: Rejected.self) {
            _ = try await store.setLocal(id, bookmarked: false, now: Self.start) { _, change in
                #expect(change == .cleared)
                throw Rejected()
            }
        }
        #expect(try await store.isBookmarked(id))
    }

    @Test func remoteAdditionsOnlyAddAndReportOnlyNewKeys() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = ChapterBookmarkStore(dbPool: database.dbPool)
        _ = try await store.setLocal(
            ChapterBookmarkID(media: Self.series, chapterKey: "local"), bookmarked: true, now: Self.start
        )

        let first = try await store.applyRemoteAdditions(
            media: Self.series, chapterKeys: ["local", "r1", "r2", "r2"], now: Self.start.addingTimeInterval(10)
        )
        let again = try await store.applyRemoteAdditions(
            media: Self.series, chapterKeys: ["r1"], now: Self.start.addingTimeInterval(20)
        )
        // A remote report that omits a bookmark never removes it.
        let omitting = try await store.applyRemoteAdditions(media: Self.series, chapterKeys: [], now: Self.start)

        #expect(first == ["r1", "r2"])
        #expect(again.isEmpty)
        #expect(omitting.isEmpty)
        #expect(try await store.bookmarkedChapterKeys(for: Self.series) == ["local", "r1", "r2"])
        let records = try await database.dbPool.read { db in try ChapterBookmarkStore.allBookmarks(in: db) }
        let created = Dictionary(uniqueKeysWithValues: records.map { ($0.chapterKey, $0.createdAt) })
        #expect(created["local"] == Self.start)
        #expect(created["r1"] == Self.start.addingTimeInterval(10))
    }

    @Test func bookmarksAreIsolatedByPluginKindAndCanonicalId() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = ChapterBookmarkStore(dbPool: database.dbPool)
        let neighbours = [
            MediaIdentity(pluginId: "suwayomi", canonicalMediaId: "series-1", mediaKind: .manga),
            MediaIdentity(pluginId: "komga", canonicalMediaId: "series-1", mediaKind: .novel),
            MediaIdentity(pluginId: "komga", canonicalMediaId: "series-2", mediaKind: .manga)
        ]
        _ = try await store.setLocal(ChapterBookmarkID(media: Self.series, chapterKey: "c1"), bookmarked: true, now: Self.start)

        for media in neighbours {
            #expect(try await store.bookmarkedChapterKeys(for: media).isEmpty)
            #expect(try await store.isBookmarked(ChapterBookmarkID(media: media, chapterKey: "c1")) == false)
            #expect(try await store.setLocal(ChapterBookmarkID(media: media, chapterKey: "c1"), bookmarked: false, now: Self.start) == .unchanged)
        }
        #expect(try await store.bookmarkedChapterKeys(for: Self.series) == ["c1"])

        _ = try await store.applyRemoteAdditions(media: neighbours[1], chapterKeys: ["c1"], now: Self.start)
        #expect(try await store.bookmarkedChapterKeys(for: neighbours[1]) == ["c1"])
        #expect(try await store.bookmarkedChapterKeys(for: Self.series) == ["c1"])
        #expect(try await database.dbPool.read { db in try ChapterBookmarkStore.allBookmarks(in: db) }.count == 2)
    }

    @Test func anEmptyChapterKeyIsRefusedOnEitherPath() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = ChapterBookmarkStore(dbPool: database.dbPool)

        await #expect(throws: DatabaseError.self) {
            _ = try await store.setLocal(ChapterBookmarkID(media: Self.series, chapterKey: ""), bookmarked: true, now: Self.start)
        }
        await #expect(throws: DatabaseError.self) {
            _ = try await store.applyRemoteAdditions(media: Self.series, chapterKeys: ["ok", ""], now: Self.start)
        }
        #expect(try await store.bookmarkedChapterKeys(for: Self.series).isEmpty)
    }
}
