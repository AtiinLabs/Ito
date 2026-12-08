import Foundation
import GRDB

/// SQL authority for explicit links between a plugin's remote categories and Ito categories.
///
/// Nothing here maps or creates a category on its own: every bound mapping comes from an explicit user choice.
/// Delivery reads only mappings bound to the server scope it captured. A mapping restored from a backup has no
/// scope and stays inert until the user binds it to the current server after checking it against that server's
/// freshly fetched categories. Deleting an Ito category deletes its mappings.
nonisolated final class PluginCategoryMappingStore: Sendable {
    private let dbPool: DatabasePool

    init(dbPool: DatabasePool) {
        self.dbPool = dbPool
    }

    func boundMappings(pluginId: String, serverScopeId: String) async throws -> [PluginCategoryMapping] {
        try await dbPool.read { db in try Self.boundMappings(pluginId: pluginId, serverScopeId: serverScopeId, in: db) }
    }

    func restoredMappings(pluginId: String) async throws -> [PluginCategoryMapping] {
        try await dbPool.read { db in try Self.restoredMappings(pluginId: pluginId, in: db) }
    }

    func setMapping(
        pluginId: String,
        serverScopeId: String,
        remoteCategoryId: String,
        remoteName: String,
        itoCategoryId: String
    ) async throws -> PluginCategoryMapping {
        try await dbPool.write { db in
            try Self.setMapping(
                pluginId: pluginId,
                serverScopeId: serverScopeId,
                remoteCategoryId: remoteCategoryId,
                remoteName: remoteName,
                itoCategoryId: itoCategoryId,
                in: db
            )
        }
    }

    func setMappingReplacingRestored(
        pluginId: String,
        serverScopeId: String,
        remoteCategoryId: String,
        remoteName: String,
        itoCategoryId: String
    ) async throws -> PluginCategoryMapping {
        try await dbPool.write { db in
            try Self.setMappingReplacingRestored(
                pluginId: pluginId,
                serverScopeId: serverScopeId,
                remoteCategoryId: remoteCategoryId,
                remoteName: remoteName,
                itoCategoryId: itoCategoryId,
                in: db
            )
        }
    }

    func clearMapping(pluginId: String, serverScopeId: String, remoteCategoryId: String) async throws -> Bool {
        try await dbPool.write { db in
            try Self.clearMapping(
                pluginId: pluginId, serverScopeId: serverScopeId, remoteCategoryId: remoteCategoryId, in: db
            )
        }
    }

    func bindRestored(
        pluginId: String,
        remoteCategoryId: String,
        remoteName: String,
        serverScopeId: String
    ) async throws -> PluginCategoryMapping {
        try await dbPool.write { db in
            try Self.bindRestored(
                pluginId: pluginId,
                remoteCategoryId: remoteCategoryId,
                remoteName: remoteName,
                serverScopeId: serverScopeId,
                in: db
            )
        }
    }

    func discardRestored(pluginId: String, remoteCategoryId: String) async throws -> Bool {
        try await dbPool.write { db in
            try Self.discardRestored(pluginId: pluginId, remoteCategoryId: remoteCategoryId, in: db)
        }
    }

    // MARK: - In-transaction reads

    static func boundMappings(pluginId: String, serverScopeId: String, in db: Database) throws -> [PluginCategoryMapping] {
        try PluginCategoryMapping.fetchAll(
            db,
            sql: """
                SELECT pluginId, serverScopeId, remoteCategoryId, remoteName, itoCategoryId
                FROM pluginCategoryMapping WHERE pluginId = ? AND serverScopeId = ?
                ORDER BY remoteCategoryId
                """,
            arguments: [pluginId, serverScopeId]
        )
    }

    static func restoredMappings(pluginId: String, in db: Database) throws -> [PluginCategoryMapping] {
        try PluginCategoryMapping.fetchAll(
            db,
            sql: """
                SELECT pluginId, serverScopeId, remoteCategoryId, remoteName, itoCategoryId
                FROM pluginCategoryMapping WHERE pluginId = ? AND serverScopeId IS NULL
                ORDER BY remoteCategoryId
                """,
            arguments: [pluginId]
        )
    }

    /// The Ito categories bound to any of `remoteCategoryIds` in this scope. Unmapped ids contribute nothing.
    static func localCategoryIds(
        pluginId: String,
        serverScopeId: String,
        remoteCategoryIds: some Collection<String>,
        in db: Database
    ) throws -> Set<String> {
        guard !remoteCategoryIds.isEmpty else { return [] }
        return try PluginCategoryMapping
            .select(Column("itoCategoryId"), as: String.self)
            .filter(Column("pluginId") == pluginId)
            .filter(Column("serverScopeId") == serverScopeId)
            .filter(remoteCategoryIds.contains(Column("remoteCategoryId")))
            .fetchSet(db)
    }

    // MARK: - In-transaction writes

    /// Binds a remote category to an Ito category in one server scope, replacing the remote category's previous
    /// choice. Several remote categories may map to the same Ito category.
    /// The caller must resolve the user's choice against the plugin's current category list; remote ids are
    /// opaque, and provider-specific virtual/default categories must be omitted by the plugin.
    static func setMapping(
        pluginId: String,
        serverScopeId: String,
        remoteCategoryId: String,
        remoteName: String,
        itoCategoryId: String,
        in db: Database
    ) throws -> PluginCategoryMapping {
        guard !serverScopeId.isEmpty else { throw PluginCategoryMappingError.emptyServerScopeId }
        return try upsert(
            PluginCategoryMapping(
                pluginId: pluginId,
                serverScopeId: serverScopeId,
                remoteCategoryId: remoteCategoryId,
                remoteName: remoteName,
                itoCategoryId: itoCategoryId
            ),
            in: db
        )
    }

    /// An explicit choice for a server category that holds an inert restored mapping: binds the choice in the scope
    /// and discards the restored row. One transaction, so the pair never persists beside each other.
    static func setMappingReplacingRestored(
        pluginId: String,
        serverScopeId: String,
        remoteCategoryId: String,
        remoteName: String,
        itoCategoryId: String,
        in db: Database
    ) throws -> PluginCategoryMapping {
        let mapping = try setMapping(
            pluginId: pluginId,
            serverScopeId: serverScopeId,
            remoteCategoryId: remoteCategoryId,
            remoteName: remoteName,
            itoCategoryId: itoCategoryId,
            in: db
        )
        _ = try discardRestored(pluginId: pluginId, remoteCategoryId: remoteCategoryId, in: db)
        return mapping
    }

    /// Writes a mapping read from a backup. It has no server scope, so no delivery or pull reads it until
    /// `bindRestored` is called.
    @discardableResult
    static func restoreMapping(
        pluginId: String,
        remoteCategoryId: String,
        remoteName: String,
        itoCategoryId: String,
        in db: Database
    ) throws -> PluginCategoryMapping {
        try upsert(
            PluginCategoryMapping(
                pluginId: pluginId,
                serverScopeId: nil,
                remoteCategoryId: remoteCategoryId,
                remoteName: remoteName,
                itoCategoryId: itoCategoryId
            ),
            in: db
        )
    }

    static func clearMapping(
        pluginId: String,
        serverScopeId: String,
        remoteCategoryId: String,
        in db: Database
    ) throws -> Bool {
        try db.execute(
            sql: """
                DELETE FROM pluginCategoryMapping
                WHERE pluginId = ? AND serverScopeId = ? AND remoteCategoryId = ?
                """,
            arguments: [pluginId, serverScopeId, remoteCategoryId]
        )
        return db.changesCount > 0
    }

    /// Moves one restored mapping into `serverScopeId` after the user confirmed it against that server's
    /// current categories; `remoteName` is the freshly fetched name. Never overwrites a bound mapping.
    static func bindRestored(
        pluginId: String,
        remoteCategoryId: String,
        remoteName: String,
        serverScopeId: String,
        in db: Database
    ) throws -> PluginCategoryMapping {
        guard !serverScopeId.isEmpty else { throw PluginCategoryMappingError.emptyServerScopeId }
        guard let restored = try fetchMapping(
            pluginId: pluginId, serverScopeId: nil, remoteCategoryId: remoteCategoryId, in: db
        ) else {
            throw PluginCategoryMappingError.restoredMappingNotFound(remoteCategoryId: remoteCategoryId)
        }
        if try fetchMapping(pluginId: pluginId, serverScopeId: serverScopeId, remoteCategoryId: remoteCategoryId, in: db) != nil {
            throw PluginCategoryMappingError.remoteCategoryAlreadyMapped(remoteCategoryId: remoteCategoryId)
        }
        let bound = PluginCategoryMapping(
            pluginId: pluginId,
            serverScopeId: serverScopeId,
            remoteCategoryId: remoteCategoryId,
            remoteName: remoteName,
            itoCategoryId: restored.itoCategoryId
        )
        try db.execute(
            sql: """
                UPDATE pluginCategoryMapping SET serverScopeId = ?, remoteName = ?
                WHERE pluginId = ? AND serverScopeId IS NULL AND remoteCategoryId = ?
                """,
            arguments: [serverScopeId, remoteName, pluginId, remoteCategoryId]
        )
        return bound
    }

    static func discardRestored(pluginId: String, remoteCategoryId: String, in db: Database) throws -> Bool {
        try db.execute(
            sql: """
                DELETE FROM pluginCategoryMapping
                WHERE pluginId = ? AND serverScopeId IS NULL AND remoteCategoryId = ?
                """,
            arguments: [pluginId, remoteCategoryId]
        )
        return db.changesCount > 0
    }

    /// Drops every mapping bound to one server scope, as a server identity or account change does. Restored
    /// and other scopes' mappings are untouched.
    @discardableResult
    static func deleteBound(pluginId: String, serverScopeId: String, in db: Database) throws -> Int {
        try db.execute(
            sql: "DELETE FROM pluginCategoryMapping WHERE pluginId = ? AND serverScopeId = ?",
            arguments: [pluginId, serverScopeId]
        )
        return db.changesCount
    }

    /// Drops every mapping of the plugin, bound or restored, as plugin removal does.
    @discardableResult
    static func deleteAll(pluginId: String, in db: Database) throws -> Int {
        try db.execute(sql: "DELETE FROM pluginCategoryMapping WHERE pluginId = ?", arguments: [pluginId])
        return db.changesCount
    }

    // MARK: - Private

    private static func upsert(_ mapping: PluginCategoryMapping, in db: Database) throws -> PluginCategoryMapping {
        guard !mapping.remoteCategoryId.isEmpty else { throw PluginCategoryMappingError.emptyRemoteCategoryId }
        guard let isSystem = try Bool.fetchOne(
            db,
            sql: "SELECT isSystemCategory FROM libraryCategory WHERE id = ?",
            arguments: [mapping.itoCategoryId]
        ) else {
            throw PluginCategoryMappingError.unknownLocalCategory(itoCategoryId: mapping.itoCategoryId)
        }
        guard !isSystem else { throw PluginCategoryMappingError.systemCategory(itoCategoryId: mapping.itoCategoryId) }
        let existing = try fetchMapping(
            pluginId: mapping.pluginId,
            serverScopeId: mapping.serverScopeId,
            remoteCategoryId: mapping.remoteCategoryId,
            in: db
        )
        if existing == mapping { return mapping }
        if existing != nil {
            try db.execute(
                sql: """
                    UPDATE pluginCategoryMapping SET remoteName = ?, itoCategoryId = ?
                    WHERE pluginId = ? AND serverScopeId IS ? AND remoteCategoryId = ?
                    """,
                arguments: [
                    mapping.remoteName, mapping.itoCategoryId,
                    mapping.pluginId, mapping.serverScopeId, mapping.remoteCategoryId
                ]
            )
        } else {
            try db.execute(
                sql: """
                    INSERT INTO pluginCategoryMapping
                        (pluginId, serverScopeId, remoteCategoryId, remoteName, itoCategoryId)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                arguments: [
                    mapping.pluginId, mapping.serverScopeId, mapping.remoteCategoryId,
                    mapping.remoteName, mapping.itoCategoryId
                ]
            )
        }
        return mapping
    }

    private static func fetchMapping(
        pluginId: String,
        serverScopeId: String?,
        remoteCategoryId: String,
        in db: Database
    ) throws -> PluginCategoryMapping? {
        try PluginCategoryMapping.fetchOne(
            db,
            sql: """
                SELECT pluginId, serverScopeId, remoteCategoryId, remoteName, itoCategoryId
                FROM pluginCategoryMapping
                WHERE pluginId = ? AND serverScopeId IS ? AND remoteCategoryId = ?
                """,
            arguments: [pluginId, serverScopeId, remoteCategoryId]
        )
    }
}
