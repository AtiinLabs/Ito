import Foundation
import GRDB

/// SQL authority for per-plugin sync direction choices. A plugin without a row has every topic off.
///
/// Writes are static and run inside the caller's transaction, so a topic change commits together with the
/// caller's own work (for example discarding pending outbound rows for `disabledOutbound`). The instance
/// methods run one transaction each and take the same work as `inTransaction`.
nonisolated final class PluginSyncConfigurationStore: Sendable {
    typealias TransactionWork = @Sendable (Database, PluginSyncConfigurationChange) throws -> Void

    private let dbPool: DatabasePool

    init(dbPool: DatabasePool) {
        self.dbPool = dbPool
    }

    func configuration(pluginId: String) async throws -> PluginSyncConfiguration {
        try await dbPool.read { db in try Self.configuration(pluginId: pluginId, in: db) }
    }

    func setOutbound(
        _ topics: PluginSyncOutboundTopics,
        enabled: Bool,
        pluginId: String,
        now: Date,
        inTransaction work: TransactionWork? = nil
    ) async throws -> PluginSyncConfigurationChange {
        try await dbPool.write { db in
            let change = try Self.setOutbound(topics, enabled: enabled, pluginId: pluginId, now: now, in: db)
            try work?(db, change)
            return change
        }
    }

    func setInbound(
        _ topics: PluginSyncInboundTopics,
        enabled: Bool,
        pluginId: String,
        now: Date,
        inTransaction work: TransactionWork? = nil
    ) async throws -> PluginSyncConfigurationChange {
        try await dbPool.write { db in
            let change = try Self.setInbound(topics, enabled: enabled, pluginId: pluginId, now: now, in: db)
            try work?(db, change)
            return change
        }
    }

    // MARK: - In-transaction API

    static func configuration(pluginId: String, in db: Database) throws -> PluginSyncConfiguration {
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT outboundMask, inboundMask FROM pluginSyncConfig WHERE pluginId = ?",
            arguments: [pluginId]
        ) else {
            return .disabled(pluginId: pluginId)
        }
        return PluginSyncConfiguration(
            pluginId: pluginId,
            outbound: PluginSyncOutboundTopics(storedMask: row["outboundMask"]),
            inbound: PluginSyncInboundTopics(storedMask: row["inboundMask"])
        )
    }

    static func setOutbound(
        _ topics: PluginSyncOutboundTopics,
        enabled: Bool,
        pluginId: String,
        now: Date,
        in db: Database
    ) throws -> PluginSyncConfigurationChange {
        let previous = try configuration(pluginId: pluginId, in: db)
        let outbound = enabled ? previous.outbound.union(topics) : previous.outbound.subtracting(topics)
        return try replace(
            PluginSyncConfiguration(pluginId: pluginId, outbound: outbound, inbound: previous.inbound),
            previous: previous,
            now: now,
            in: db
        )
    }

    static func setInbound(
        _ topics: PluginSyncInboundTopics,
        enabled: Bool,
        pluginId: String,
        now: Date,
        in db: Database
    ) throws -> PluginSyncConfigurationChange {
        let previous = try configuration(pluginId: pluginId, in: db)
        let inbound = enabled ? previous.inbound.union(topics) : previous.inbound.subtracting(topics)
        return try replace(
            PluginSyncConfiguration(pluginId: pluginId, outbound: previous.outbound, inbound: inbound),
            previous: previous,
            now: now,
            in: db
        )
    }

    /// Writes a whole configuration, as a restore does. Unknown bits were already dropped by
    /// `PluginSyncConfiguration`.
    static func replace(
        _ configuration: PluginSyncConfiguration,
        now: Date,
        in db: Database
    ) throws -> PluginSyncConfigurationChange {
        let previous = try self.configuration(pluginId: configuration.pluginId, in: db)
        return try replace(configuration, previous: previous, now: now, in: db)
    }

    /// Forgets the plugin's choices, as plugin removal or a server identity change does.
    @discardableResult
    static func delete(pluginId: String, in db: Database) throws -> PluginSyncConfigurationChange {
        let previous = try configuration(pluginId: pluginId, in: db)
        try db.execute(sql: "DELETE FROM pluginSyncConfig WHERE pluginId = ?", arguments: [pluginId])
        return PluginSyncConfigurationChange(previous: previous, current: .disabled(pluginId: pluginId))
    }

    private static func replace(
        _ current: PluginSyncConfiguration,
        previous: PluginSyncConfiguration,
        now: Date,
        in db: Database
    ) throws -> PluginSyncConfigurationChange {
        let change = PluginSyncConfigurationChange(previous: previous, current: current)
        guard !change.isEmpty else { return change }
        try db.execute(
            sql: """
                INSERT INTO pluginSyncConfig (pluginId, outboundMask, inboundMask, updatedAt)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(pluginId) DO UPDATE SET
                    outboundMask = excluded.outboundMask,
                    inboundMask = excluded.inboundMask,
                    updatedAt = excluded.updatedAt
                """,
            arguments: [current.pluginId, current.outbound.rawValue, current.inbound.rawValue, now]
        )
        return change
    }
}
