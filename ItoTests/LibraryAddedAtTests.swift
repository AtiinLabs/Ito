import Foundation
import GRDB
import Testing
import ito_runner
@testable import Ito

struct LibraryAddedAtTests {
    private func makeItem(id: String, addedAt: Date? = nil) -> LibraryItem {
        LibraryItem(
            id: id,
            title: "Series \(id)",
            coverUrl: nil,
            pluginId: "plugin.test",
            isAnime: false,
            pluginType: .manga,
            rawPayload: Data("{}".utf8),
            anilistId: nil,
            addedAt: addedAt
        )
    }

    private func migratedQueue() throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try AppDatabase.makeMigrator().migrate(queue)
        return queue
    }

    @Test func insertWithoutDateStampsNowInAFormatThatDecodes() throws {
        let queue = try migratedQueue()
        let before = Date()
        try queue.write { db in try makeItem(id: "a").insert(db) }
        let after = Date()

        let stored = try #require(try queue.read { db in try LibraryItem.fetchOne(db, key: "a") })
        let addedAt = try #require(stored.addedAt)
        // The stamp keeps millisecond precision, so allow a one-second margin on both sides.
        #expect(addedAt >= before.addingTimeInterval(-1))
        #expect(addedAt <= after.addingTimeInterval(1))
    }

    @Test func insertWithExplicitDateKeepsItExactly() throws {
        let queue = try migratedQueue()
        let explicit = Date(timeIntervalSince1970: 1_600_000_000.125)
        try queue.write { db in try makeItem(id: "a", addedAt: explicit).insert(db) }

        let stored = try #require(try queue.read { db in try LibraryItem.fetchOne(db, key: "a") })
        #expect(stored.addedAt == explicit)
    }

    @Test func savingAStructWithoutDateKeepsTheStoredDate() throws {
        let queue = try migratedQueue()
        let explicit = Date(timeIntervalSince1970: 1_600_000_000)
        try queue.write { db in try makeItem(id: "a", addedAt: explicit).insert(db) }

        try queue.write { db in
            var rebuilt = makeItem(id: "a")
            rebuilt.status = "updated"
            try rebuilt.update(db)
            try makeItem(id: "a").save(db)
        }

        let stored = try #require(try queue.read { db in try LibraryItem.fetchOne(db, key: "a") })
        #expect(stored.status == nil)
        #expect(stored.addedAt == explicit)
    }

    @Test func explicitNewDateReplacesTheStoredDate() throws {
        let queue = try migratedQueue()
        let first = Date(timeIntervalSince1970: 1_600_000_000)
        let second = Date(timeIntervalSince1970: 1_700_000_000)
        try queue.write { db in try makeItem(id: "a", addedAt: first).insert(db) }
        try queue.write { db in try makeItem(id: "a", addedAt: second).update(db) }

        let stored = try #require(try queue.read { db in try LibraryItem.fetchOne(db, key: "a") })
        #expect(stored.addedAt == second)
    }

    @Test func backfillTakesTheEarliestLinkAndLeavesUnlinkedItemsEmpty() throws {
        let queue = try DatabaseQueue()
        let migrator = AppDatabase.makeMigrator()
        try migrator.migrate(queue, upTo: "v33")

        let earlier = Date(timeIntervalSince1970: 1_500_000_000)
        let later = Date(timeIntervalSince1970: 1_600_000_000)
        try queue.write { db in
            for id in ["linked", "unlinked"] {
                try db.execute(
                    sql: """
                        INSERT INTO libraryItem (id, title, pluginId, isAnime, rawPayload)
                        VALUES (?, 'T', 'plugin.test', 0, ?)
                        """,
                    arguments: [id, Data("{}".utf8)]
                )
            }
            for (categoryId, date) in [("c-late", later), ("c-early", earlier)] {
                try db.execute(
                    sql: "INSERT INTO libraryCategory (id, name, sortOrder, isSystemCategory, createdAt) VALUES (?, ?, 1, 0, ?)",
                    arguments: [categoryId, categoryId, date]
                )
                try db.execute(
                    sql: "INSERT INTO itemCategoryLink (itemId, categoryId, addedAt) VALUES ('linked', ?, ?)",
                    arguments: [categoryId, date]
                )
            }
        }

        try migrator.migrate(queue)

        let items = try queue.read { db in try LibraryItem.fetchAll(db) }
        let byId = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        #expect(byId["linked"]?.addedAt == earlier)
        #expect(try #require(byId["unlinked"]).addedAt == nil)
    }
}
