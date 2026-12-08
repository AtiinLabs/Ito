import Foundation
import GRDB
import ito_runner

/// Payload-free dirty markers, except the explicit ordered read decision. All static writes share
/// the caller's transaction with its local edit. Settings/consent and network execution live elsewhere.
nonisolated final class PluginSyncStore: Sendable {
    private let dbPool: DatabasePool

    init(dbPool: DatabasePool) { self.dbPool = dbPool }

    static func isCurrent(_ context: PluginDeliveryContext, in db: Database) throws -> Bool {
        try PluginCompletionScope.serverScope(pluginID: context.entry.pluginID, in: db) == context.scope
    }

    /// General Connect is not topic approval. Every privileged sync path checks this in its
    /// transaction, never cached preferences alone. Binary support is supplied by the host.
    static func effectiveTopics(_ authorization: PluginSyncAuthorization?, context: PluginDeliveryContext,
                                inbound: Bool, in db: Database) throws -> Set<PluginSyncTopic> {
        guard let authorization, authorization.binding.pluginID == context.entry.pluginID,
              authorization.binding.scope == context.scope, try isCurrent(context, in: db),
              try db.tableExists("pluginOriginConsent"),
              let consent = try PluginOriginConsentStore.consent(pluginID: context.entry.pluginID, in: db),
              consent.scopeID == context.scope.serverScopeId,
              consent.identity == context.scope.serverIdentity,
              consent.account == context.scope.accountGeneration,
              consent.revision == authorization.binding.consentRevision,
              consent.usesMask & 1 != 0,
              !(try PluginOriginConsentStore.hasCleanup(pluginID: context.entry.pluginID, in: db)) else { return [] }
        let config = try PluginSyncConfigurationStore.configuration(pluginId: context.entry.pluginID, in: db)
        let mask = inbound
            ? config.inbound.rawValue & consent.approvedInboundMask & authorization.supportedInbound.rawValue
            : config.outbound.rawValue & consent.approvedOutboundMask & authorization.supportedOutbound.rawValue
        return Set(PluginSyncTopic.allCases.filter { topic in
            // Inbound categories are governed by the shared library+categories bit.
            mask & (inbound && topic == .categories ? 1 : topic.approvalBit) != 0
        })
    }

    /// Outbound topics the person approved, ignoring the plugin's binary support. Used only while the
    /// support cache is cold, so a local edit is recorded rather than lost; delivery re-checks support
    /// through `effectiveTopics` before anything is claimed or sent.
    static func consentedOutboundTopics(context: PluginDeliveryContext, in db: Database) throws -> Set<PluginSyncTopic> {
        guard try isCurrent(context, in: db), try db.tableExists("pluginOriginConsent"),
              let consent = try PluginOriginConsentStore.consent(pluginID: context.entry.pluginID, in: db),
              consent.scopeID == context.scope.serverScopeId,
              consent.identity == context.scope.serverIdentity,
              consent.account == context.scope.accountGeneration,
              consent.usesMask & 1 != 0,
              !(try PluginOriginConsentStore.hasCleanup(pluginID: context.entry.pluginID, in: db)) else { return [] }
        let config = try PluginSyncConfigurationStore.configuration(pluginId: context.entry.pluginID, in: db)
        let mask = config.outbound.rawValue & consent.approvedOutboundMask
        return Set(PluginSyncTopic.allCases.filter { mask & $0.approvalBit != 0 })
    }

    private static let supersededByCompletion = """
        EXISTS(SELECT 1 FROM pluginCompletionOutbox c WHERE c.pluginId = p.pluginId
            AND c.serverScopeId = p.serverScopeId AND c.kind = p.mediaKind AND c.mediaKey = p.mediaKey
            AND c.unitKey = p.unitKey AND c.intentSequence > p.intentSequence)
        """

    /// Unclaimed markers (alias `p`) that can never be delivered: a page position for a chapter that is
    /// already read or has a later completion, and a paused read decision a later completion replaced.
    /// They are retired by claiming, never counted as pending local intent, and never block an inbound merge.
    static let deadMarkerPredicate = """
        p.claimToken IS NULL AND (
            (p.topic = 'page' AND (
                EXISTS(SELECT 1 FROM readProgressKey r WHERE r.pluginId = p.pluginId
                    AND r.canonicalMediaId = p.canonicalMediaId AND r.mediaKind = p.mediaKind AND r.chapterKey = p.unitKey)
                OR \(supersededByCompletion)))
            OR (p.topic = 'read' AND p.status = 'paused' AND \(supersededByCompletion)))
        """

    /// A row the host paused because the source does not (currently) support its topic. Source failures
    /// pause with a failure category; this one carries none, which is how the two are told apart.
    private static let hostPausedUnsupported = """
        p.status = 'paused' AND p.pauseReason = 'incompatible' AND p.lastErrorCategory IS NULL
        """

    /// Markers (alias `p`) that are neither deliverable nor local intent still waiting: dead markers, and
    /// rows paused because the source does not support their topic. They stay visible in Waiting Changes
    /// but never count as pending, so they do not defer an inbound merge.
    static let inertMarkerPredicate = """
        (\(deadMarkerPredicate)) OR (p.claimToken IS NULL AND \(hostPausedUnsupported))
        """

    static func entryArguments(_ context: PluginDeliveryContext) -> StatementArguments {
        [context.entry.pluginID, context.scope.serverScopeId, context.entry.mediaKind.rawValue, context.entry.mediaKey]
    }

    static func bound(_ context: PluginDeliveryContext, unitKey: String = "", in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM pluginSyncEntryBinding WHERE pluginId = ? AND serverScopeId = ?
                AND mediaKind = ? AND mediaKey = ? AND unitKey = ? AND canonicalMediaId = ?)
            """, arguments: [context.entry.pluginID, context.scope.serverScopeId, context.entry.mediaKind.rawValue,
                             context.entry.mediaKey, unitKey, context.canonicalMediaID]) ?? false
    }

    /// Only a freshly verified browse/pull association or explicit user link may call this.
    static func bindEntry(context: PluginDeliveryContext, unitKeys: [String] = [], now: Date, in db: Database) throws {
        guard try isCurrent(context, in: db) else { throw PluginDeliveryError.scopeMismatch }
        func bind(_ key: String) throws {
            if let existing = try String.fetchOne(db, sql: """
                SELECT canonicalMediaId FROM pluginSyncEntryBinding WHERE pluginId = ? AND serverScopeId = ?
                    AND mediaKind = ? AND mediaKey = ? AND unitKey = ?
                """, arguments: [context.entry.pluginID, context.scope.serverScopeId, context.entry.mediaKind.rawValue,
                                 context.entry.mediaKey, key]), existing != context.canonicalMediaID {
                throw PluginDeliveryError.unboundEntry
            }
            try db.execute(sql: """
                INSERT INTO pluginSyncEntryBinding
                    (pluginId, serverScopeId, mediaKind, mediaKey, unitKey, canonicalMediaId, boundAt)
                VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT DO NOTHING
                """, arguments: [context.entry.pluginID, context.scope.serverScopeId, context.entry.mediaKind.rawValue,
                                 context.entry.mediaKey, key, context.canonicalMediaID, now])
        }
        try bind("")
        for key in unitKeys where !key.isEmpty { try bind(key) }
        try ensureEntry(context, in: db)
    }

    static func captureContext(media: MediaIdentity, mediaKey: String, in db: Database) throws -> PluginDeliveryContext? {
        guard let scope = try PluginCompletionScope.serverScope(pluginID: media.pluginId, in: db),
              let kind = PluginCompletionKind(rawValue: media.mediaKind.rawValue) else { return nil }
        let context = PluginDeliveryContext(entry: .init(pluginID: media.pluginId, mediaKind: kind, mediaKey: mediaKey),
                                            canonicalMediaID: media.canonicalMediaId, scope: scope)
        return try bound(context, in: db) ? context : nil
    }

    static func ensureEntry(_ context: PluginDeliveryContext, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO pluginDeliveryEntry(pluginId, serverScopeId, mediaKind, mediaKey) VALUES (?, ?, ?, ?)
            ON CONFLICT DO NOTHING
            """, arguments: entryArguments(context))
    }

    @discardableResult
    static func noteLocalMutation(context: PluginDeliveryContext, in db: Database) throws -> Int64 {
        guard try isCurrent(context, in: db), try bound(context, in: db) else { throw PluginDeliveryError.scopeMismatch }
        try ensureEntry(context, in: db)
        try db.execute(sql: """
            UPDATE pluginDeliveryEntry SET localRevision = localRevision + 1
            WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ?
            """, arguments: entryArguments(context))
        return try Int64.fetchOne(db, sql: """
            SELECT localRevision FROM pluginDeliveryEntry
            WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ?
            """, arguments: entryArguments(context))!
    }

    /// Shared by BOTH outboxes, including coalesces. SQLite writer serialization is the authority.
    static func allocateSequence(context: PluginDeliveryContext, in db: Database) throws -> Int64 {
        try ensureEntry(context, in: db)
        try db.execute(sql: """
            UPDATE pluginDeliveryEntry SET nextSequence = nextSequence + 1, localRevision = localRevision + 1
            WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ?
            """, arguments: entryArguments(context))
        return try Int64.fetchOne(db, sql: """
            SELECT nextSequence FROM pluginDeliveryEntry
            WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ?
            """, arguments: entryArguments(context))!
    }

    @discardableResult
    static func enqueue(context: PluginDeliveryContext, topic: PluginSyncTopic, unitKey: String = "",
                        requestedRead: Bool? = nil, readOrigin: PluginSyncReadOrigin? = nil,
                        now: Date, authorization: PluginSyncAuthorization? = nil, supportUnverified: Bool = false,
                        in db: Database) throws -> Bool {
        guard try isCurrent(context, in: db), try bound(context, in: db),
              try (unitKey.isEmpty || bound(context, unitKey: unitKey, in: db)) else { return false }
        let allowed: Set<PluginSyncTopic>
        if authorization == nil, supportUnverified {
            allowed = try consentedOutboundTopics(context: context, in: db)
        } else {
            allowed = try effectiveTopics(authorization, context: context, inbound: false, in: db)
        }
        guard allowed.contains(topic) else { return false }
        guard (topic == .read) == (requestedRead != nil && readOrigin != nil),
              topic == .read || (requestedRead == nil && readOrigin == nil),
              topic != .page || context.entry.mediaKind == .manga,
              ![PluginSyncTopic.read, .page, .bookmark].contains(topic) || !unitKey.isEmpty else {
            throw PluginDeliveryError.invalidIntent
        }
        if topic == .page, try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM readProgressKey WHERE pluginId = ? AND canonicalMediaId = ?
                AND mediaKind = ? AND chapterKey = ?)
            """, arguments: [context.entry.pluginID, context.canonicalMediaID,
                             context.entry.mediaKind.rawValue, unitKey]) == true { return false }
        if topic == .read, requestedRead == true {
            // Reading the chapter makes any unsent page position for it moot.
            try db.execute(sql: """
                DELETE FROM pluginSyncOutbox WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ?
                    AND mediaKey = ? AND unitKey = ? AND topic = 'page' AND claimToken IS NULL
                """, arguments: [context.entry.pluginID, context.scope.serverScopeId, context.entry.mediaKind.rawValue,
                                 context.entry.mediaKey, unitKey])
        }
        let sequence = try allocateSequence(context: context, in: db)
        let existing = try PluginSyncIntent.fetchOne(db, sql: """
            SELECT * FROM pluginSyncOutbox WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ?
                AND mediaKey = ? AND topic = ? AND unitKey = ?
            """, arguments: [context.entry.pluginID, context.scope.serverScopeId, context.entry.mediaKind.rawValue,
                             context.entry.mediaKey, topic.rawValue, unitKey])
        let deadline = topic == .page
            ? min(now.addingTimeInterval(20), (existing?.createdAt ?? now).addingTimeInterval(120)) : now
        if let existing {
            try db.execute(sql: """
                UPDATE pluginSyncOutbox SET revision = revision + 1, intentSequence = ?, requestedRead = ?,
                    readOrigin = ?, attemptCount = 0, nextAttemptAt = ?, lastErrorCategory = NULL,
                    retireAfterSettlement = 0
                WHERE id = ?
                """, arguments: [sequence, requestedRead, readOrigin?.rawValue, deadline, existing.id])
        } else {
            try db.execute(sql: """
                INSERT INTO pluginSyncOutbox(pluginId, serverScopeId, canonicalMediaId, mediaKind, mediaKey,
                    topic, unitKey, originatingEpoch, intentSequence, requestedRead, readOrigin,
                    status, createdAt, nextAttemptAt)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', ?, ?)
                """, arguments: [context.entry.pluginID, context.scope.serverScopeId, context.canonicalMediaID,
                                 context.entry.mediaKind.rawValue, context.entry.mediaKey, topic.rawValue, unitKey,
                                 context.scope.epoch, sequence, requestedRead, readOrigin?.rawValue, now, deadline])
        }
        return true
    }

    static func flushPages(context: PluginDeliveryContext, now: Date, in db: Database) throws {
        guard try isCurrent(context, in: db) else { return }
        try db.execute(sql: """
            UPDATE pluginSyncOutbox SET nextAttemptAt = ? WHERE pluginId = ? AND serverScopeId = ?
                AND mediaKind = ? AND mediaKey = ? AND topic = 'page' AND status = 'pending'
            """, arguments: [now, context.entry.pluginID, context.scope.serverScopeId,
                             context.entry.mediaKind.rawValue, context.entry.mediaKey])
    }

    /// Discard only undispatched rows; deleting a marker never cancels an in-flight mutation.
    static func discardPending(pluginID: String, topics: Set<PluginSyncTopic>, in db: Database) throws {
        for topic in topics {
            try db.execute(sql: "DELETE FROM pluginSyncOutbox WHERE pluginId = ? AND topic = ? AND claimToken IS NULL",
                           arguments: [pluginID, topic.rawValue])
            try db.execute(sql: """
                UPDATE pluginSyncOutbox SET retireAfterSettlement = 1, revision = revision + 1
                WHERE pluginId = ? AND topic = ? AND claimToken IS NOT NULL
                """, arguments: [pluginID, topic.rawValue])
        }
    }

    static func discardPending(pluginID: String, outboundTopics: PluginSyncOutboundTopics, in db: Database) throws {
        try discardPending(pluginID: pluginID,
                           topics: Set(PluginSyncTopic.allCases.filter { outboundTopics.rawValue & $0.approvalBit != 0 }),
                           in: db)
    }

    /// Outbound topics the plugin's read support does and does not cover.
    private static func outboundTopics(_ authorization: PluginSyncAuthorization, supported: Bool) -> [String] {
        PluginSyncTopic.allCases
            .filter { (authorization.supportedOutbound.rawValue & $0.approvalBit != 0) == supported }
            .map(\.rawValue)
    }

    /// True when queued rows disagree with the support just read: unclaimed pending rows for a topic the
    /// plugin does not support (recorded from approval alone while the cache was cold), or rows an earlier
    /// read paused as unsupported whose topic is supported again.
    static func supportDrifted(_ authorization: PluginSyncAuthorization, in db: Database) throws -> Bool {
        guard try PluginCompletionScope.serverScope(pluginID: authorization.binding.pluginID, in: db)
                == authorization.binding.scope else { return false }
        let arguments: (String) -> StatementArguments = {
            [authorization.binding.pluginID, authorization.binding.scope.serverScopeId, $0]
        }
        for topic in outboundTopics(authorization, supported: false) {
            if try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM pluginSyncOutbox WHERE pluginId = ? AND serverScopeId = ?
                    AND topic = ? AND claimToken IS NULL AND status = 'pending')
                """, arguments: arguments(topic)) == true { return true }
        }
        for topic in outboundTopics(authorization, supported: true) {
            if try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM pluginSyncOutbox AS p WHERE p.pluginId = ? AND p.serverScopeId = ?
                    AND p.topic = ? AND p.claimToken IS NULL AND \(hostPausedUnsupported))
                """, arguments: arguments(topic)) == true { return true }
        }
        return false
    }

    /// Pauses (never deletes) unclaimed pending rows for unsupported topics, so a support read that is
    /// wrong or transient cannot lose a person's change, and resumes rows this paused once support is back.
    /// A claimed row (a request in flight) is never touched; it settles first.
    static func reconcileSupport(_ authorization: PluginSyncAuthorization, now: Date, in db: Database) throws {
        guard try PluginCompletionScope.serverScope(pluginID: authorization.binding.pluginID, in: db)
                == authorization.binding.scope else { return }
        let plugin = authorization.binding.pluginID
        let scopeID = authorization.binding.scope.serverScopeId
        for topic in outboundTopics(authorization, supported: false) {
            try db.execute(sql: """
                UPDATE pluginSyncOutbox SET status = 'paused', pauseReason = 'incompatible', lastErrorCategory = NULL,
                    revision = revision + 1
                WHERE pluginId = ? AND serverScopeId = ? AND topic = ? AND claimToken IS NULL AND status = 'pending'
                """, arguments: [plugin, scopeID, topic])
        }
        for topic in outboundTopics(authorization, supported: true) {
            try db.execute(sql: """
                UPDATE pluginSyncOutbox AS p SET status = 'pending', pauseReason = NULL, attemptCount = 0,
                    nextAttemptAt = ?, revision = revision + 1
                WHERE p.pluginId = ? AND p.serverScopeId = ? AND p.topic = ? AND p.claimToken IS NULL
                    AND \(hostPausedUnsupported)
                """, arguments: [now, plugin, scopeID, topic])
        }
    }

    static func recordRemoval(context: PluginDeliveryContext, now: Date, in db: Database) throws {
        guard try isCurrent(context, in: db), try bound(context, in: db) else { return }
        try db.execute(sql: """
            INSERT INTO pluginSyncTombstone(pluginId, serverScopeId, mediaKind, mediaKey, removedAt)
            VALUES (?, ?, ?, ?, ?) ON CONFLICT DO UPDATE SET removedAt = excluded.removedAt
            """, arguments: [context.entry.pluginID, context.scope.serverScopeId, context.entry.mediaKind.rawValue,
                             context.entry.mediaKey, now])
        try db.execute(sql: """
            DELETE FROM pluginSyncOutbox WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ?
                AND topic = 'categories' AND claimToken IS NULL
            """, arguments: entryArguments(context))
        try db.execute(sql: """
            DELETE FROM pluginSyncTombstone WHERE rowid IN (SELECT rowid FROM pluginSyncTombstone
                WHERE pluginId = ? ORDER BY removedAt DESC, rowid DESC LIMIT -1 OFFSET 10000)
            """, arguments: [context.entry.pluginID])
    }

    static func clearTombstone(context: PluginDeliveryContext, in db: Database) throws {
        guard try isCurrent(context, in: db) else { return }
        try db.execute(sql: """
            DELETE FROM pluginSyncTombstone WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ?
            """, arguments: entryArguments(context))
    }

    static func tombstone(context: PluginDeliveryContext, in db: Database) throws -> Date? {
        guard try isCurrent(context, in: db) else { return nil }
        return try Date.fetchOne(db, sql: """
            SELECT removedAt FROM pluginSyncTombstone WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ?
            """, arguments: entryArguments(context))
    }

    static func baseline(context: PluginDeliveryContext, unitKey: String, field: PluginSyncBaselineField,
                         in db: Database) throws -> Int64? {
        guard try isCurrent(context, in: db) else { return nil }
        return try Int64.fetchOne(db, sql: """
            SELECT value FROM pluginSyncBaseline WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ?
                AND mediaKey = ? AND unitKey = ? AND field = ?
            """, arguments: [context.entry.pluginID, context.scope.serverScopeId, context.entry.mediaKind.rawValue,
                             context.entry.mediaKey, unitKey, field.rawValue])
    }

    static func writeBaseline(context: PluginDeliveryContext, values: [PluginSyncBaselineValue],
                              sequence: Int64, now: Date, in db: Database) throws {
        guard try isCurrent(context, in: db) else { throw PluginDeliveryError.scopeMismatch }
        for value in values {
            try db.execute(sql: """
                INSERT INTO pluginSyncBaseline(pluginId, serverScopeId, mediaKind, mediaKey, unitKey, field,
                    value, acknowledgedSequence, observedAt) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT DO UPDATE SET value = excluded.value,
                    acknowledgedSequence = MAX(acknowledgedSequence, excluded.acknowledgedSequence),
                    observedAt = excluded.observedAt
                WHERE excluded.acknowledgedSequence = 0 OR excluded.acknowledgedSequence >= acknowledgedSequence
                """, arguments: [context.entry.pluginID, context.scope.serverScopeId, context.entry.mediaKind.rawValue,
                                 context.entry.mediaKey, value.unitKey, value.field.rawValue, value.value, sequence, now])
        }
        if !values.isEmpty {
            try db.execute(sql: """
                DELETE FROM pluginSyncBaseline WHERE rowid IN (SELECT rowid FROM pluginSyncBaseline WHERE pluginId = ?
                    ORDER BY observedAt DESC, rowid DESC LIMIT -1 OFFSET 200000)
                """, arguments: [context.entry.pluginID])
        }
    }

    static func cursor(pluginID: String, scope: PluginServerScope, key: String, in db: Database) throws -> String? {
        guard try PluginCompletionScope.serverScope(pluginID: pluginID, in: db) == scope else { return nil }
        return try String.fetchOne(db, sql: """
            SELECT watermark FROM pluginSyncCursor WHERE pluginId = ? AND serverScopeId = ? AND cursorKey = ?
            """, arguments: [pluginID, scope.serverScopeId, key])
    }

    /// Call only after successful complete pagination. A partial run never advances the watermark.
    static func saveCursor(pluginID: String, scope: PluginServerScope, key: String, watermark: String,
                           now: Date, in db: Database) throws {
        guard try PluginCompletionScope.serverScope(pluginID: pluginID, in: db) == scope else {
            throw PluginDeliveryError.scopeMismatch
        }
        try db.execute(sql: """
            INSERT INTO pluginSyncCursor(pluginId, serverScopeId, cursorKey, watermark, updatedAt) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT DO UPDATE SET watermark = excluded.watermark, updatedAt = excluded.updatedAt
            """, arguments: [pluginID, scope.serverScopeId, key, watermark, now])
    }

    static func captureInbound(context: PluginDeliveryContext, authorization: PluginSyncAuthorization? = nil,
                               in db: Database) throws -> PluginInboundFence? {
        guard let authorization, try isCurrent(context, in: db), try bound(context, in: db),
              !(try effectiveTopics(authorization, context: context, inbound: true, in: db)).isEmpty,
              let row = try entryRow(context, in: db), row["mode"] as String == "active",
              !(try hasLease(context, in: db)), !(try hasPending(context, in: db)) else { return nil }
        return .init(context: context, generation: row["generation"], localRevision: row["localRevision"],
                     authorization: authorization)
    }

    /// No-enqueue remote writes run only if they cannot race pending OR transmitted local intent.
    static func applyInbound(_ fence: PluginInboundFence, topics: Set<PluginSyncTopic>, in db: Database,
                             apply: (Database) throws -> Void) throws -> Bool {
        let context = fence.context
        guard try isCurrent(context, in: db), let row = try entryRow(context, in: db),
              row["generation"] as Int64 == fence.generation, row["localRevision"] as Int64 == fence.localRevision,
              row["mode"] as String == "active", !(try hasLease(context, in: db)) else { return false }
        guard topics.isSubset(of: try effectiveTopics(fence.authorization, context: context, inbound: true, in: db)) else {
            return false
        }
        var conflicts = topics
        if !topics.isDisjoint(with: [.read, .page]) { conflicts.formUnion([.read, .page]) }
        if topics.contains(.categories) { conflicts.insert(.library) }
        for topic in conflicts {
            if try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM pluginSyncOutbox AS p WHERE p.pluginId = ? AND p.serverScopeId = ?
                    AND p.mediaKind = ? AND p.mediaKey = ? AND p.topic = ? AND NOT (\(inertMarkerPredicate)))
                """, arguments: [context.entry.pluginID, context.scope.serverScopeId, context.entry.mediaKind.rawValue,
                                 context.entry.mediaKey, topic.rawValue]) == true { return false }
        }
        if !topics.isDisjoint(with: [.read, .page]), try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM pluginCompletionOutbox WHERE pluginId = ? AND serverScopeId = ?
                AND kind = ? AND mediaKey = ?)
            """, arguments: entryArguments(context)) == true { return false }
        try apply(db)
        return true
    }

    private static func hasPending(_ context: PluginDeliveryContext, in db: Database) throws -> Bool {
        let sync = try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM pluginSyncOutbox AS p WHERE p.pluginId = ? AND p.serverScopeId = ?
                AND p.mediaKind = ? AND p.mediaKey = ? AND NOT (\(inertMarkerPredicate)))
            """, arguments: entryArguments(context)) ?? false
        if sync { return true }
        return try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM pluginCompletionOutbox WHERE pluginId = ? AND serverScopeId = ? AND kind = ? AND mediaKey = ?)
            """, arguments: entryArguments(context)) ?? false
    }

    static func entryRow(_ context: PluginDeliveryContext, in db: Database) throws -> GRDB.Row? {
        try Row.fetchOne(db, sql: """
            SELECT * FROM pluginDeliveryEntry WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ?
            """, arguments: entryArguments(context))
    }

    static func hasLease(_ context: PluginDeliveryContext, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM pluginDeliveryLease WHERE pluginId = ? AND serverScopeId = ?
                AND (resourceKey = ? OR resourceKey = 'server'))
            """, arguments: [context.entry.pluginID, context.scope.serverScopeId, context.entry.resourceKey]) ?? false
    }

    func summaries() async throws -> [PluginSyncSummary] {
        try await dbPool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT pluginId, status, pauseReason, COUNT(*) AS count FROM pluginSyncOutbox
                GROUP BY pluginId, status, pauseReason
                """)
            var counts: [String: (pending: Int, paused: Int, unknown: Int, reasons: Set<PluginCompletionPauseReason>)] = [:]
            for row in rows {
                let plugin: String = row["pluginId"]
                let status: String = row["status"]
                let count: Int = row["count"]
                var value = counts[plugin] ?? (0, 0, 0, [])
                if status == "pending" { value.pending += count } else { value.paused += count }
                if let raw: String = row["pauseReason"], let reason = PluginCompletionPauseReason(rawValue: raw) {
                    value.reasons.insert(reason)
                }
                counts[plugin] = value
            }
            for row in try Row.fetchAll(db, sql: """
                SELECT pluginId, COUNT(*) AS count FROM pluginDeliveryEntry WHERE mode = 'blockedUnknown' GROUP BY pluginId
                """) {
                let plugin: String = row["pluginId"]
                var value = counts[plugin] ?? (0, 0, 0, [])
                value.unknown = row["count"]
                counts[plugin] = value
            }
            return counts.keys.sorted().map { plugin in
                let value = counts[plugin]!
                return .init(pluginID: plugin, pendingCount: value.pending, pausedCount: value.paused,
                             blockedUnknownCount: value.unknown, pauseReasons: value.reasons)
            }
        }
    }

    func reauthorizePaused(pluginID: String, now: Date) async throws {
        try await dbPool.write { db in
            guard let scope = try PluginCompletionScope.serverScope(pluginID: pluginID, in: db) else { return }
            try db.execute(sql: """
                UPDATE pluginSyncOutbox SET originatingEpoch = ?, revision = revision + 1, status = 'pending',
                    pauseReason = NULL, attemptCount = 0, nextAttemptAt = ?, lastErrorCategory = NULL
                WHERE pluginId = ? AND serverScopeId = ? AND status = 'paused' AND claimToken IS NULL
                """, arguments: [scope.epoch, now, pluginID, scope.serverScopeId])
        }
    }

    func discardPaused(pluginID: String) async throws {
        try await dbPool.write { db in
            try db.execute(sql: "DELETE FROM pluginSyncOutbox WHERE pluginId = ? AND status = 'paused' AND claimToken IS NULL",
                           arguments: [pluginID])
        }
    }

    func holdForRemoval(pluginID: String) async throws {
        try await dbPool.write { db in try PluginCompletionScope.rotate(pluginID: pluginID, in: db) }
    }

    func purgeRemoved(pluginID: String) async throws {
        try await dbPool.write { db in
            for table in PluginDeliverySchema.installationLocalTableReasons.keys {
                try db.execute(sql: "DELETE FROM \(table) WHERE pluginId = ?", arguments: [pluginID])
            }
        }
    }
}
