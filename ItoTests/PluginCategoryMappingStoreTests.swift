import Foundation
import GRDB
import Testing
@testable import Ito

struct PluginCategoryMappingStoreTests {
    private static let scope = "scope-a"
    private static let otherScope = "scope-b"

    /// A database holding the built-in list and two user lists.
    private func makeDatabase() throws -> TestDatabase {
        let database = try TestDatabase()
        try database.dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO libraryCategory (id, name, sortOrder, isSystemCategory, createdAt)
                VALUES ('test-system', 'Uncategorized', 100, 1, 0),
                       ('reading', 'Reading', 101, 0, 0),
                       ('done', 'Done', 102, 0, 0)
                """)
        }
        return database
    }

    @Test func anExplicitMappingIsReadBackOnlyInItsScope() async throws {
        let database = try makeDatabase()
        defer { database.cleanup() }
        let store = PluginCategoryMappingStore(dbPool: database.dbPool)

        let mapping = try await store.setMapping(
            pluginId: "suwayomi", serverScopeId: Self.scope, remoteCategoryId: "7", remoteName: "Reading", itoCategoryId: "reading"
        )

        #expect(try await store.boundMappings(pluginId: "suwayomi", serverScopeId: Self.scope) == [mapping])
        #expect(try await store.boundMappings(pluginId: "suwayomi", serverScopeId: Self.otherScope).isEmpty)
        #expect(try await store.boundMappings(pluginId: "komga", serverScopeId: Self.scope).isEmpty)
        #expect(try await store.restoredMappings(pluginId: "suwayomi").isEmpty)
        let local = try await database.dbPool.read { db in
            try PluginCategoryMappingStore.localCategoryIds(
                pluginId: "suwayomi", serverScopeId: Self.scope, remoteCategoryIds: ["7", "unmapped"], in: db
            )
        }
        #expect(local == ["reading"])
    }

    @Test func remappingARemoteCategoryReplacesItsChoiceAndClearingRemovesIt() async throws {
        let database = try makeDatabase()
        defer { database.cleanup() }
        let store = PluginCategoryMappingStore(dbPool: database.dbPool)
        _ = try await store.setMapping(
            pluginId: "suwayomi", serverScopeId: Self.scope, remoteCategoryId: "7", remoteName: "Reading", itoCategoryId: "reading"
        )

        _ = try await store.setMapping(
            pluginId: "suwayomi", serverScopeId: Self.scope, remoteCategoryId: "7", remoteName: "Finished", itoCategoryId: "done"
        )

        let mappings = try await store.boundMappings(pluginId: "suwayomi", serverScopeId: Self.scope)
        #expect(mappings.map(\.itoCategoryId) == ["done"])
        #expect(mappings.map(\.remoteName) == ["Finished"])
        #expect(try await store.clearMapping(pluginId: "suwayomi", serverScopeId: Self.scope, remoteCategoryId: "7"))
        #expect(try await store.clearMapping(pluginId: "suwayomi", serverScopeId: Self.scope, remoteCategoryId: "7") == false)
        #expect(try await store.boundMappings(pluginId: "suwayomi", serverScopeId: Self.scope).isEmpty)
    }

    @Test func systemDefaultAndUnknownCategoriesAreRefused() async throws {
        let database = try makeDatabase()
        defer { database.cleanup() }
        let store = PluginCategoryMappingStore(dbPool: database.dbPool)
        _ = try await store.setMapping(
            pluginId: "suwayomi", serverScopeId: Self.scope, remoteCategoryId: "7", remoteName: "Reading", itoCategoryId: "reading"
        )

        await #expect(throws: PluginCategoryMappingError.systemCategory(itoCategoryId: "test-system")) {
            _ = try await store.setMapping(
                pluginId: "suwayomi", serverScopeId: Self.scope, remoteCategoryId: "1", remoteName: "Default", itoCategoryId: "test-system"
            )
        }
        await #expect(throws: PluginCategoryMappingError.unknownLocalCategory(itoCategoryId: "missing")) {
            _ = try await store.setMapping(
                pluginId: "suwayomi", serverScopeId: Self.scope, remoteCategoryId: "1", remoteName: "X", itoCategoryId: "missing"
            )
        }
        // Remote ids are opaque: another plugin may use "0" for a real category.
        _ = try await store.setMapping(
            pluginId: "opaque.source", serverScopeId: Self.scope, remoteCategoryId: "0", remoteName: "Reading", itoCategoryId: "reading"
        )
        let zeroMappings = try await store.boundMappings(pluginId: "opaque.source", serverScopeId: Self.scope)
        #expect(zeroMappings.map(\.remoteCategoryId) == ["0"])
        #expect(zeroMappings.map(\.itoCategoryId) == ["reading"])
        await #expect(throws: PluginCategoryMappingError.emptyRemoteCategoryId) {
            _ = try await store.setMapping(
                pluginId: "suwayomi", serverScopeId: Self.scope, remoteCategoryId: "", remoteName: "X", itoCategoryId: "done"
            )
        }
        await #expect(throws: PluginCategoryMappingError.emptyServerScopeId) {
            _ = try await store.setMapping(
                pluginId: "suwayomi", serverScopeId: "", remoteCategoryId: "9", remoteName: "X", itoCategoryId: "done"
            )
        }
        // The same Ito category may be mapped in another scope or for another plugin.
        _ = try await store.setMapping(
            pluginId: "suwayomi", serverScopeId: Self.otherScope, remoteCategoryId: "8", remoteName: "Other", itoCategoryId: "reading"
        )
        _ = try await store.setMapping(
            pluginId: "komga", serverScopeId: Self.scope, remoteCategoryId: "8", remoteName: "Other", itoCategoryId: "reading"
        )
        #expect(try await store.boundMappings(pluginId: "suwayomi", serverScopeId: Self.scope).map(\.remoteCategoryId) == ["7"])
    }

    @Test func deletingOrPromotingAnItoCategoryRemovesItsMappings() async throws {
        let database = try makeDatabase()
        defer { database.cleanup() }
        let store = PluginCategoryMappingStore(dbPool: database.dbPool)
        _ = try await store.setMapping(
            pluginId: "suwayomi", serverScopeId: Self.scope, remoteCategoryId: "7", remoteName: "Reading", itoCategoryId: "reading"
        )
        _ = try await store.setMapping(
            pluginId: "suwayomi", serverScopeId: Self.scope, remoteCategoryId: "8", remoteName: "Done", itoCategoryId: "done"
        )
        _ = try await database.dbPool.write { db in
            try PluginCategoryMappingStore.restoreMapping(
                pluginId: "suwayomi", remoteCategoryId: "7", remoteName: "Reading", itoCategoryId: "reading", in: db
            )
        }

        try await database.dbPool.write { db in
            try db.execute(sql: "DELETE FROM libraryCategory WHERE id = 'reading'")
            try db.execute(sql: "UPDATE libraryCategory SET isSystemCategory = 1 WHERE id = 'done'")
        }

        #expect(try await store.boundMappings(pluginId: "suwayomi", serverScopeId: Self.scope).isEmpty)
        #expect(try await store.restoredMappings(pluginId: "suwayomi").isEmpty)
        let foreignKeyViolations = try await database.dbPool.read { db in
            try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count
        }
        #expect(foreignKeyViolations == 0)
    }

    @Test func restoredMappingsStayInertUntilExplicitlyBound() async throws {
        let database = try makeDatabase()
        defer { database.cleanup() }
        let store = PluginCategoryMappingStore(dbPool: database.dbPool)
        _ = try await database.dbPool.write { db in
            try PluginCategoryMappingStore.restoreMapping(
                pluginId: "suwayomi", remoteCategoryId: "7", remoteName: "Old name", itoCategoryId: "reading", in: db
            )
        }

        let restored = try await store.restoredMappings(pluginId: "suwayomi")
        #expect(restored.map(\.remoteCategoryId) == ["7"])
        #expect(restored.allSatisfy { $0.isRestoredUnbound })
        #expect(try await store.boundMappings(pluginId: "suwayomi", serverScopeId: Self.scope).isEmpty)
        let inertLookup = try await database.dbPool.read { db in
            try PluginCategoryMappingStore.localCategoryIds(
                pluginId: "suwayomi", serverScopeId: Self.scope, remoteCategoryIds: ["7"], in: db
            )
        }
        #expect(inertLookup.isEmpty)

        let bound = try await store.bindRestored(
            pluginId: "suwayomi", remoteCategoryId: "7", remoteName: "Reading", serverScopeId: Self.scope
        )

        #expect(bound.serverScopeId == Self.scope)
        #expect(bound.remoteName == "Reading")
        #expect(try await store.boundMappings(pluginId: "suwayomi", serverScopeId: Self.scope) == [bound])
        #expect(try await store.restoredMappings(pluginId: "suwayomi").isEmpty)
        await #expect(throws: PluginCategoryMappingError.restoredMappingNotFound(remoteCategoryId: "7")) {
            _ = try await store.bindRestored(
                pluginId: "suwayomi", remoteCategoryId: "7", remoteName: "Reading", serverScopeId: Self.scope
            )
        }
    }

    @Test func choosingForARestoredCategoryBindsAndDiscardsInOneWrite() async throws {
        let database = try makeDatabase()
        defer { database.cleanup() }
        let store = PluginCategoryMappingStore(dbPool: database.dbPool)
        _ = try await database.dbPool.write { db in
            try PluginCategoryMappingStore.restoreMapping(
                pluginId: "suwayomi", remoteCategoryId: "7", remoteName: "Old name", itoCategoryId: "reading", in: db
            )
        }

        let chosen = try await store.setMappingReplacingRestored(
            pluginId: "suwayomi", serverScopeId: Self.scope, remoteCategoryId: "7", remoteName: "Reading",
            itoCategoryId: "done"
        )

        #expect(try await store.boundMappings(pluginId: "suwayomi", serverScopeId: Self.scope) == [chosen])
        #expect(chosen.itoCategoryId == "done")
        #expect(try await store.restoredMappings(pluginId: "suwayomi").isEmpty)
    }

    @Test func aFailureDiscardingTheRestoredRowLeavesNoBoundMapping() async throws {
        let database = try makeDatabase()
        defer { database.cleanup() }
        let store = PluginCategoryMappingStore(dbPool: database.dbPool)
        try await database.dbPool.write { db in
            try PluginCategoryMappingStore.restoreMapping(
                pluginId: "suwayomi", remoteCategoryId: "7", remoteName: "Old name", itoCategoryId: "reading", in: db
            )
            // The discard is the second write; refusing it must undo the first.
            try db.execute(sql: """
                CREATE TRIGGER refuse_restored_delete BEFORE DELETE ON pluginCategoryMapping
                WHEN OLD.serverScopeId IS NULL
                BEGIN SELECT RAISE(ABORT, 'refused'); END
                """)
        }

        await #expect(throws: DatabaseError.self) {
            _ = try await store.setMappingReplacingRestored(
                pluginId: "suwayomi", serverScopeId: Self.scope, remoteCategoryId: "7", remoteName: "Reading",
                itoCategoryId: "done"
            )
        }

        #expect(try await store.boundMappings(pluginId: "suwayomi", serverScopeId: Self.scope).isEmpty)
        #expect(try await store.restoredMappings(pluginId: "suwayomi").map(\.itoCategoryId) == ["reading"])
    }

    @Test func bindingNeverOverwritesABoundMapping() async throws {
        let database = try makeDatabase()
        defer { database.cleanup() }
        let store = PluginCategoryMappingStore(dbPool: database.dbPool)
        _ = try await store.setMapping(
            pluginId: "suwayomi", serverScopeId: Self.scope, remoteCategoryId: "7", remoteName: "Reading", itoCategoryId: "reading"
        )
        _ = try await database.dbPool.write { db in
            try PluginCategoryMappingStore.restoreMapping(
                pluginId: "suwayomi", remoteCategoryId: "7", remoteName: "Done", itoCategoryId: "done", in: db
            )
            try PluginCategoryMappingStore.restoreMapping(
                pluginId: "suwayomi", remoteCategoryId: "9", remoteName: "Reading again", itoCategoryId: "reading", in: db
            )
        }

        await #expect(throws: PluginCategoryMappingError.remoteCategoryAlreadyMapped(remoteCategoryId: "7")) {
            _ = try await store.bindRestored(pluginId: "suwayomi", remoteCategoryId: "7", remoteName: "Done", serverScopeId: Self.scope)
        }
        #expect(try await store.boundMappings(pluginId: "suwayomi", serverScopeId: Self.scope).map(\.itoCategoryId) == ["reading"])
        #expect(try await store.restoredMappings(pluginId: "suwayomi").count == 2)
        // Remote ids need not be one-to-one with local categories.
        let another = try await store.bindRestored(
            pluginId: "suwayomi", remoteCategoryId: "9", remoteName: "R", serverScopeId: Self.scope
        )
        #expect(another.itoCategoryId == "reading")
        #expect(try await store.boundMappings(pluginId: "suwayomi", serverScopeId: Self.scope).map(\.remoteCategoryId) == ["7", "9"])
        #expect(try await store.restoredMappings(pluginId: "suwayomi").map(\.remoteCategoryId) == ["7"])
    }

    @Test func scopeInvalidationAndPluginRemovalDeleteOnlyTheirRows() async throws {
        let database = try makeDatabase()
        defer { database.cleanup() }
        let store = PluginCategoryMappingStore(dbPool: database.dbPool)
        _ = try await store.setMapping(
            pluginId: "suwayomi", serverScopeId: Self.scope, remoteCategoryId: "7", remoteName: "Reading", itoCategoryId: "reading"
        )
        _ = try await store.setMapping(
            pluginId: "suwayomi", serverScopeId: Self.otherScope, remoteCategoryId: "7", remoteName: "Reading", itoCategoryId: "reading"
        )
        _ = try await store.setMapping(
            pluginId: "komga", serverScopeId: Self.scope, remoteCategoryId: "7", remoteName: "Reading", itoCategoryId: "reading"
        )
        _ = try await database.dbPool.write { db in
            try PluginCategoryMappingStore.restoreMapping(
                pluginId: "suwayomi", remoteCategoryId: "7", remoteName: "Reading", itoCategoryId: "reading", in: db
            )
        }

        let invalidated = try await database.dbPool.write { db in
            try PluginCategoryMappingStore.deleteBound(pluginId: "suwayomi", serverScopeId: Self.scope, in: db)
        }
        #expect(invalidated == 1)
        #expect(try await store.boundMappings(pluginId: "suwayomi", serverScopeId: Self.otherScope).count == 1)
        #expect(try await store.restoredMappings(pluginId: "suwayomi").count == 1)

        let removed = try await database.dbPool.write { db in
            try PluginCategoryMappingStore.deleteAll(pluginId: "suwayomi", in: db)
        }
        #expect(removed == 2)
        #expect(try await store.boundMappings(pluginId: "komga", serverScopeId: Self.scope).count == 1)
    }
}
