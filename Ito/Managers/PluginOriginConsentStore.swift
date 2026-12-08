import Foundation
import GRDB

nonisolated enum PluginOriginConsentSchema {
    static let installationLocalTableReasons = Dictionary(uniqueKeysWithValues: [
        "pluginOriginConsent", "pluginOriginDeclaration", "pluginOriginCleanup"
    ].map { ($0, "Installation-local server/account consent, declaration identity and cleanup state; never restored from backups.") })

    static func install(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE pluginOriginConsent (
                pluginId TEXT PRIMARY KEY NOT NULL, serverScopeId TEXT NOT NULL,
                serverIdentity TEXT NOT NULL, accountGeneration TEXT NOT NULL,
                usesMask INTEGER NOT NULL, insecureAcknowledged BOOLEAN NOT NULL,
                revision TEXT NOT NULL,
                approvedOutboundMask INTEGER NOT NULL DEFAULT 0 CHECK(approvedOutboundMask BETWEEN 0 AND 31),
                approvedInboundMask INTEGER NOT NULL DEFAULT 0 CHECK(approvedInboundMask BETWEEN 0 AND 31)
            );
            CREATE TABLE pluginOriginDeclaration (
                pluginId TEXT PRIMARY KEY NOT NULL,
                baseKind TEXT NOT NULL CHECK(baseKind IN ('setting', 'manifest')),
                settingId TEXT CHECK((baseKind = 'setting') = (settingId IS NOT NULL)),
                defaultURL TEXT NOT NULL,
                accountSettingIds BLOB NOT NULL,
                accountControlPolicy TEXT NOT NULL CHECK(accountControlPolicy IN ('declared', 'all_explicit')),
                lastConsentedIdentity TEXT
            );
            CREATE TABLE pluginOriginCleanup (
                pluginId TEXT NOT NULL, serverScopeId TEXT NOT NULL, serverIdentity TEXT,
                accountGeneration TEXT NOT NULL, epoch TEXT NOT NULL,
                clearCookies BOOLEAN NOT NULL, PRIMARY KEY(pluginId, serverScopeId)
            );
            """)
    }
}

nonisolated final class PluginOriginConsentStore: Sendable {
    let dbPool: DatabasePool
    init(dbPool: DatabasePool) { self.dbPool = dbPool }

    struct Consent: Sendable {
        let scopeID: String
        let identity: String
        let account: String
        let usesMask: Int
        let insecureAcknowledged: Bool
        let revision: String
        let approvedOutboundMask: Int
        let approvedInboundMask: Int
    }

    static func consent(pluginID: String, in db: Database) throws -> Consent? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM pluginOriginConsent WHERE pluginId = ?", arguments: [pluginID]) else { return nil }
        return Consent(scopeID: row["serverScopeId"], identity: row["serverIdentity"], account: row["accountGeneration"],
                       usesMask: row["usesMask"], insecureAcknowledged: row["insecureAcknowledged"], revision: row["revision"],
                       approvedOutboundMask: row["approvedOutboundMask"], approvedInboundMask: row["approvedInboundMask"])
    }

    /// Backup restore composes this in its restore transaction. Restored preferences are never authorization.
    static func clearApprovalsForRestore(pluginID: String? = nil, in db: Database) throws {
        let predicate = pluginID == nil ? "" : " WHERE pluginId = ?"
        try db.execute(sql: """
            UPDATE pluginOriginConsent SET approvedOutboundMask=0, approvedInboundMask=0,
                revision=lower(hex(randomblob(16)))
            """ + predicate, arguments: pluginID.map { StatementArguments([$0]) } ?? StatementArguments())
    }

    static func hasCleanup(pluginID: String, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM pluginOriginCleanup WHERE pluginId = ?)", arguments: [pluginID]) == true
    }

    /// Last server identity the user consented to. Survives revocation and identity changes; read by the sync-origin UI only.
    static func lastConsentedIdentity(pluginID: String, in db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT lastConsentedIdentity FROM pluginOriginDeclaration WHERE pluginId = ?", arguments: [pluginID])
    }

    static func recordConsentedIdentity(_ identity: String, pluginID: String, in db: Database) throws {
        try db.execute(sql: "UPDATE pluginOriginDeclaration SET lastConsentedIdentity = ? WHERE pluginId = ?", arguments: [identity, pluginID])
    }

    /// Changing which controls define identity is not evidence that an existing account is still the same.
    static func saveDeclaration(_ declaration: PluginSiteDeclaration, pluginID: String, in db: Database) throws -> Bool {
        let accountIDs = try JSONEncoder().encode(declaration.accountSettingIDs.sorted())
        let identityChanged: Bool
        if let previous = try Row.fetchOne(db, sql: "SELECT * FROM pluginOriginDeclaration WHERE pluginId = ?", arguments: [pluginID]) {
            let oldKind: String = previous["baseKind"]
            let oldSetting: String? = previous["settingId"]
            let oldAccounts: Data = previous["accountSettingIds"]
            let oldPolicy: String = previous["accountControlPolicy"]
            identityChanged = oldKind != declaration.storedBaseKind || oldSetting != declaration.settingID
                || oldAccounts != accountIDs || oldPolicy != declaration.storedPolicy
        } else {
            identityChanged = try PluginCompletionScope.serverScope(pluginID: pluginID, in: db) != nil
        }
        // lastConsentedIdentity is deliberately absent from the update set: it is only written at grant.
        try db.execute(sql: """
            INSERT INTO pluginOriginDeclaration(pluginId, baseKind, settingId, defaultURL, accountSettingIds, accountControlPolicy)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(pluginId) DO UPDATE SET baseKind=excluded.baseKind, settingId=excluded.settingId,
                defaultURL=excluded.defaultURL, accountSettingIds=excluded.accountSettingIds,
                accountControlPolicy=excluded.accountControlPolicy
            """, arguments: [pluginID, declaration.storedBaseKind, declaration.settingID,
                              declaration.storedDefaultURL, accountIDs, declaration.storedPolicy])
        return identityChanged
    }

    /// Invoked inside the settings write, before commit. Only IDs reach this hook, never secret values.
    static func settingEdited(pluginID: String, key: String, explicit: Bool, in db: Database) throws {
        guard try db.tableExists("pluginOriginDeclaration"),
              let row = try Row.fetchOne(db, sql: "SELECT * FROM pluginOriginDeclaration WHERE pluginId = ?", arguments: [pluginID]) else { return }
        let kind: String = row["baseKind"]
        let policy: String = row["accountControlPolicy"]
        let ids = try JSONDecoder().decode([String].self, from: row["accountSettingIds"] as Data)
        let rotatesAccount = explicit && (policy == "all_explicit" || ids.contains(key))
        // Manifest-based servers have no setting-backed identity, so only account controls can matter.
        let isBaseKey = kind == "setting" && key == (row["settingId"] as String?)
        guard isBaseKey || rotatesAccount else { return }
        let identity: String?
        if kind == "setting" {
            let settingID: String = row["settingId"]
            let value = try String.fetchOne(db, sql: "SELECT CAST(value AS TEXT) FROM pluginSetting WHERE pluginId = ? AND key = ?", arguments: [pluginID, settingID])
            let fallback: String = row["defaultURL"]
            identity = try? PluginServerBase.normalize(value ?? fallback).identity
        } else {
            let stored: String = row["defaultURL"]
            identity = stored.isEmpty ? nil : stored
        }
        try replace(pluginID: pluginID, identity: identity, rotateAccount: rotatesAccount, clearCookies: true, in: db)
    }

    @discardableResult
    static func replace(pluginID: String, identity: String?, rotateAccount: Bool, clearCookies: Bool, in db: Database) throws -> PluginServerScope {
        let old = try PluginCompletionScope.serverScope(pluginID: pluginID, in: db)
        let replacement = try PluginCompletionScope.bindServer(pluginID: pluginID, serverIdentity: identity,
                                                              rotateAccountGeneration: rotateAccount, in: db)
        if let old, old.serverScopeId != replacement.serverScopeId {
            try db.execute(sql: """
                INSERT INTO pluginOriginCleanup(pluginId, serverScopeId, serverIdentity, accountGeneration, epoch, clearCookies)
                VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(pluginId, serverScopeId) DO NOTHING
                """, arguments: [pluginID, old.serverScopeId, old.serverIdentity, old.accountGeneration, old.epoch, clearCookies])
            try db.execute(sql: "DELETE FROM pluginOriginConsent WHERE pluginId = ?", arguments: [pluginID])
            try PluginImageCacheEpoch.rotate(in: db)
        }
        return replacement
    }

    func drainCleanup(pluginID: String, work: @Sendable (PluginServerScope, PluginServerScope, Bool) async throws -> Void) async throws {
        let pending = try await dbPool.read { db in
            try GRDB.Row.fetchAll(db, sql: "SELECT * FROM pluginOriginCleanup WHERE pluginId = ?", arguments: [pluginID])
                .map { row -> (PluginServerScope, Bool) in
                    (PluginServerScope(serverScopeId: row["serverScopeId"], serverIdentity: row["serverIdentity"],
                                       accountGeneration: row["accountGeneration"], epoch: row["epoch"]),
                     row["clearCookies"])
                }
        }
        for (old, clearCookies) in pending {
            guard let replacement = try await dbPool.read({ db in try PluginCompletionScope.serverScope(pluginID: pluginID, in: db) }) else {
                throw PluginOriginError.staleBinding
            }
            try await work(old, replacement, clearCookies)
            try await dbPool.write { db in
                guard try PluginCompletionScope.serverScope(pluginID: pluginID, in: db)?.serverScopeId == replacement.serverScopeId else {
                    throw PluginOriginError.staleBinding
                }
                try db.execute(sql: "DELETE FROM pluginOriginCleanup WHERE pluginId = ? AND serverScopeId = ?", arguments: [pluginID, old.serverScopeId])
            }
        }
    }
}
