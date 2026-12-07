import Foundation
import GRDB
import Testing
@testable import Ito

/// The stores are nonisolated; these tests need no actor.
struct PluginSyncConfigurationStoreTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func anUnconfiguredPluginHasEveryTopicOffAndNoRow() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = PluginSyncConfigurationStore(dbPool: database.dbPool)

        let configuration = try await store.configuration(pluginId: "komga")

        #expect(configuration == .disabled(pluginId: "komga"))
        #expect(configuration.outbound.isEmpty && configuration.inbound.isEmpty)
        #expect(try await rowCount(database) == 0)
    }

    @Test func directionsRoundTripIndependentlyAndPerPlugin() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = PluginSyncConfigurationStore(dbPool: database.dbPool)

        _ = try await store.setOutbound([.library, .bookmarks], enabled: true, pluginId: "komga", now: now)
        _ = try await store.setInbound(.readState, enabled: true, pluginId: "komga", now: now)
        _ = try await store.setInbound(.pageProgress, enabled: true, pluginId: "suwayomi", now: now)

        let komga = try await store.configuration(pluginId: "komga")
        #expect(komga.outbound == [.library, .bookmarks])
        #expect(komga.inbound == .readState)
        let suwayomi = try await store.configuration(pluginId: "suwayomi")
        #expect(suwayomi.outbound.isEmpty)
        #expect(suwayomi.inbound == .pageProgress)

        let masks = try #require(try await storedMasks(database, pluginId: "komga"))
        #expect(masks.outbound == (1 << 0 | 1 << 4))
        #expect(masks.inbound == 1 << 2)
    }

    @Test func turningTopicsOffReportsExactlyTheDisabledTopics() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = PluginSyncConfigurationStore(dbPool: database.dbPool)
        _ = try await store.setOutbound([.library, .categories, .readState], enabled: true, pluginId: "komga", now: now)

        let change = try await store.setOutbound([.categories, .pageProgress], enabled: false, pluginId: "komga", now: now)

        #expect(change.disabledOutbound == .categories)
        #expect(change.enabledOutbound.isEmpty)
        #expect(change.current.outbound == [.library, .readState])
        #expect(try await store.configuration(pluginId: "komga").outbound == [.library, .readState])
    }

    @Test func repeatingAChoiceWritesNothing() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = PluginSyncConfigurationStore(dbPool: database.dbPool)
        _ = try await store.setOutbound(.library, enabled: true, pluginId: "komga", now: now)

        let change = try await store.setOutbound(.library, enabled: true, pluginId: "komga", now: now.addingTimeInterval(60))

        #expect(change.isEmpty)
        let updatedAt = try await database.dbPool.read { db in
            try Date.fetchOne(db, sql: "SELECT updatedAt FROM pluginSyncConfig WHERE pluginId = 'komga'")
        }
        #expect(updatedAt == now)
    }

    @Test func unknownStoredBitsAreIgnoredAndNeverWritten() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = PluginSyncConfigurationStore(dbPool: database.dbPool)
        try await database.dbPool.write { db in
            try db.execute(
                sql: "INSERT INTO pluginSyncConfig (pluginId, outboundMask, inboundMask, updatedAt) VALUES ('komga', ?, ?, ?)",
                arguments: [1 << 40 | 1 << 5 | 1 << 2, 1 << 1 | 1 << 9 | 1 << 4, now]
            )
        }

        let read = try await store.configuration(pluginId: "komga")
        #expect(read.outbound == .readState)
        #expect(read.inbound == .bookmarks)

        let restored = PluginSyncConfiguration(
            pluginId: "komga",
            outbound: PluginSyncOutboundTopics(rawValue: 0xFF),
            inbound: PluginSyncInboundTopics(rawValue: 0xFF)
        )
        _ = try await database.dbPool.write { db in
            try PluginSyncConfigurationStore.replace(restored, now: now, in: db)
        }
        let masks = try #require(try await storedMasks(database, pluginId: "komga"))
        #expect(masks.outbound == PluginSyncOutboundTopics.supported.rawValue)
        #expect(masks.inbound == PluginSyncInboundTopics.supported.rawValue)
        #expect(PluginSyncInboundTopics.supported.rawValue & (1 << 1) == 0)
        #expect(PluginSyncOutboundTopics(storedMask: -1).isEmpty)
    }

    @Test func failingTransactionWorkRollsBackTheChoice() async throws {
        struct Rejected: Error {}
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = PluginSyncConfigurationStore(dbPool: database.dbPool)
        _ = try await store.setOutbound(.bookmarks, enabled: true, pluginId: "komga", now: now)

        await #expect(throws: Rejected.self) {
            _ = try await store.setOutbound(.bookmarks, enabled: false, pluginId: "komga", now: now) { _, change in
                #expect(change.disabledOutbound == .bookmarks)
                throw Rejected()
            }
        }

        #expect(try await store.configuration(pluginId: "komga").outbound == .bookmarks)
    }

    @Test func deletingForgetsOnlyThatPlugin() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = PluginSyncConfigurationStore(dbPool: database.dbPool)
        _ = try await store.setOutbound(.library, enabled: true, pluginId: "komga", now: now)
        _ = try await store.setOutbound(.library, enabled: true, pluginId: "suwayomi", now: now)

        let change = try await database.dbPool.write { db in
            try PluginSyncConfigurationStore.delete(pluginId: "komga", in: db)
        }

        #expect(change.disabledOutbound == .library)
        #expect(try await store.configuration(pluginId: "komga") == .disabled(pluginId: "komga"))
        #expect(try await store.configuration(pluginId: "suwayomi").outbound == .library)
    }

    private func rowCount(_ database: TestDatabase) async throws -> Int {
        try await database.dbPool.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pluginSyncConfig") ?? 0 }
    }

    private func storedMasks(_ database: TestDatabase, pluginId: String) async throws -> (outbound: Int, inbound: Int)? {
        try await database.dbPool.read { db in
            try Row.fetchOne(
                db,
                sql: "SELECT outboundMask, inboundMask FROM pluginSyncConfig WHERE pluginId = ?",
                arguments: [pluginId]
            ).map { row -> (outbound: Int, inbound: Int) in (row["outboundMask"], row["inboundMask"]) }
        }
    }
}
