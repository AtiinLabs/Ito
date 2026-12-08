import Foundation
import GRDB
import Testing
@testable import Ito

/// V30: the plugin sync metadata tables arrive empty, keep every earlier row and hold their constraints.
struct PluginSyncMetadataMigrationTests {
    private func databaseAtV29() throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try AppDatabase.makeMigrator().migrate(queue, upTo: "v29")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO libraryCategory (id, name, sortOrder, isSystemCategory, createdAt)
                VALUES ('system', 'Uncategorized', 0, 1, 0), ('reading', 'Reading', 1, 0, 0);
                INSERT INTO libraryItem (id, title, coverUrl, pluginId, isAnime, pluginType, rawPayload)
                VALUES ('plugin.test_series-1', 'Series', NULL, 'plugin.test', 0, 'manga', x'7B7D');
                INSERT INTO itemCategoryLink (itemId, categoryId, addedAt) VALUES ('plugin.test_series-1', 'reading', 0);
                """)
        }
        return queue
    }

    @Test func v30KeepsEarlierRowsAndCreatesEmptyTables() throws {
        let queue = try databaseAtV29()
        let before = try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT id, name, isSystemCategory FROM libraryCategory ORDER BY id")
        }

        try AppDatabase.makeMigrator().migrate(queue)

        try queue.read { db in
            let after = try Row.fetchAll(db, sql: "SELECT id, name, isSystemCategory FROM libraryCategory ORDER BY id")
            #expect(after == before)
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM itemCategoryLink WHERE categoryId = 'reading'") == 1)
            for table in ["chapterBookmark", "pluginSyncConfig", "pluginCategoryMapping"] {
                #expect(try db.tableExists(table))
                #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") == 0)
            }
            let foreignKeys = try Row.fetchAll(db, sql: "PRAGMA foreign_key_list(pluginCategoryMapping)")
            let categoryKey = try #require(foreignKeys.first { ($0["table"] as String?) == "libraryCategory" })
            #expect((categoryKey["from"] as String?) == "itoCategoryId")
            #expect((categoryKey["on_delete"] as String?) == "CASCADE")
            #expect(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
    }

    @Test func tablesRejectRowsOutsideTheirContract() throws {
        let queue = try databaseAtV29()
        try AppDatabase.makeMigrator().migrate(queue)

        try queue.write { db in
            #expect(throws: DatabaseError.self) {
                try db.execute(sql: """
                    INSERT INTO chapterBookmark (pluginId, canonicalMediaId, mediaKind, chapterKey, createdAt)
                    VALUES ('p', 'm', 'comic', 'c', 0)
                    """)
            }
            #expect(throws: DatabaseError.self) {
                try db.execute(sql: """
                    INSERT INTO chapterBookmark (pluginId, canonicalMediaId, mediaKind, chapterKey, createdAt)
                    VALUES ('p', 'm', 'manga', '', 0)
                    """)
            }
            #expect(throws: DatabaseError.self) {
                try db.execute(sql: "INSERT INTO pluginSyncConfig (pluginId, outboundMask, inboundMask, updatedAt) VALUES ('p', -1, 0, 0)")
            }
            #expect(throws: DatabaseError.self) {
                try db.execute(sql: """
                    INSERT INTO pluginCategoryMapping (pluginId, serverScopeId, remoteCategoryId, remoteName, itoCategoryId)
                    VALUES ('p', 'scope', 'r', 'R', 'missing')
                    """)
            }
            #expect(throws: DatabaseError.self) {
                try db.execute(sql: """
                    INSERT INTO pluginCategoryMapping (pluginId, serverScopeId, remoteCategoryId, remoteName, itoCategoryId)
                    VALUES ('p', 'scope', 'r', 'R', 'system')
                    """)
            }
            #expect(throws: DatabaseError.self) {
                try db.execute(sql: """
                    INSERT INTO pluginCategoryMapping (pluginId, serverScopeId, remoteCategoryId, remoteName, itoCategoryId)
                    VALUES ('p', '', 'r', 'R', 'reading')
                    """)
            }
            // A restored (unscoped) row and a scoped row may share a remote id; two restored rows may not.
            try db.execute(sql: """
                INSERT INTO pluginCategoryMapping (pluginId, serverScopeId, remoteCategoryId, remoteName, itoCategoryId)
                VALUES ('p', NULL, 'r', 'R', 'reading'), ('p', 'scope', 'r', 'R', 'reading')
                """)
            #expect(throws: DatabaseError.self) {
                try db.execute(sql: """
                    INSERT INTO pluginCategoryMapping (pluginId, serverScopeId, remoteCategoryId, remoteName, itoCategoryId)
                    VALUES ('p', NULL, 'r', 'Other', 'reading')
                    """)
            }
        }
    }
}
