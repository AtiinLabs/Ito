import Foundation
import GRDB

nonisolated enum PluginCompletionScopeError: Error, Equatable, Sendable {
    case invalidMetadata
    case configurationChanged
    case invalidSettingEncoding
}

nonisolated enum PluginCompletionScope {
    static let tableName = "pluginCompletionScope"
    static let outboxTableName = "pluginCompletionOutbox"

    static func capture(pluginID: String, in db: Database) throws -> String {
        try db.execute(
            sql: """
                INSERT INTO pluginCompletionScope(pluginId, epoch)
                VALUES (?, lower(hex(randomblob(16)))) ON CONFLICT(pluginId) DO NOTHING
                """,
            arguments: [pluginID]
        )
        guard let epoch = try current(pluginID: pluginID, in: db) else {
            throw PluginCompletionScopeError.invalidMetadata
        }
        return epoch
    }

    static func current(pluginID: String, in db: Database) throws -> String? {
        guard let epoch = try String.fetchOne(
            db, sql: "SELECT epoch FROM pluginCompletionScope WHERE pluginId = ?", arguments: [pluginID]
        ) else { return nil }
        guard PluginImageCacheEpoch.isValidEpoch(epoch) else {
            throw PluginCompletionScopeError.invalidMetadata
        }
        return epoch
    }

    static func serverScope(pluginID: String, in db: Database) throws -> PluginServerScope? {
        // Old migration fixtures can intentionally stop before v30.
        guard try db.columns(in: tableName).contains(where: { $0.name == "serverScopeId" }) else { return nil }
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM pluginCompletionScope WHERE pluginId = ?",
                                        arguments: [pluginID]),
              let scopeID: String = row["serverScopeId"] else { return nil }
        guard let generation: String = row["accountGeneration"],
              PluginImageCacheEpoch.isValidEpoch(scopeID),
              PluginImageCacheEpoch.isValidEpoch(generation),
              let epoch = try current(pluginID: pluginID, in: db) else {
            throw PluginCompletionScopeError.invalidMetadata
        }
        return PluginServerScope(serverScopeId: scopeID, serverIdentity: row["serverIdentity"],
                                 accountGeneration: generation, epoch: epoch)
    }

    /// Caller canonicalizes the base URL (including its case-sensitive path) before binding.
    /// This method never stamps legacy outbox rows with the new identity.
    @discardableResult
    static func bindServer(pluginID: String, serverIdentity: String?, rotateAccountGeneration: Bool,
                           in db: Database) throws -> PluginServerScope {
        if let serverIdentity {
            guard let url = URLComponents(string: serverIdentity),
                  ["http", "https"].contains(url.scheme ?? ""), url.host?.isEmpty == false,
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
                throw PluginCompletionScopeError.invalidMetadata
            }
        }
        let previous = try serverScope(pluginID: pluginID, in: db)
        if let previous, previous.serverIdentity == serverIdentity, !rotateAccountGeneration { return previous }
        let generation = rotateAccountGeneration || previous == nil
            ? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            : previous!.accountGeneration
        try db.execute(sql: """
            INSERT INTO pluginCompletionScope(pluginId, epoch, serverScopeId, serverIdentity, accountGeneration)
            VALUES (?, lower(hex(randomblob(16))), lower(hex(randomblob(16))), ?, ?)
            ON CONFLICT(pluginId) DO UPDATE SET epoch = excluded.epoch, serverScopeId = excluded.serverScopeId,
                serverIdentity = excluded.serverIdentity, accountGeneration = excluded.accountGeneration
            """, arguments: [pluginID, serverIdentity, generation])
        try db.execute(sql: """
            UPDATE pluginCompletionOutbox SET status = 'paused', pauseReason = 'unknownOrigin',
                revision = revision + 1 WHERE pluginId = ? AND serverScopeId IS NULL
            """, arguments: [pluginID])
        guard let bound = try serverScope(pluginID: pluginID, in: db) else {
            throw PluginCompletionScopeError.invalidMetadata
        }
        return bound
    }

    /// Called in the same writer transaction as image-cache invalidation, before Keychain mutation.
    static func rotate(pluginID: String?, in db: Database) throws {
        let hasScope = try db.tableExists(tableName)
        let hasOutbox = try db.tableExists(outboxTableName)
        guard hasScope || hasOutbox else { return } // Bootstrapping a pre-v14 database.
        guard hasScope && hasOutbox else { throw PluginCompletionScopeError.invalidMetadata }
        if let pluginID {
            try db.execute(
                sql: """
                    INSERT INTO pluginCompletionScope(pluginId, epoch)
                    VALUES (?, lower(hex(randomblob(16))))
                    ON CONFLICT(pluginId) DO UPDATE SET epoch = excluded.epoch
                    """,
                arguments: [pluginID]
            )
        } else {
            try db.execute(sql: "UPDATE pluginCompletionScope SET epoch = lower(hex(randomblob(16)))")
        }
    }
}
