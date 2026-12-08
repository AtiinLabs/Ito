import Foundation
import GRDB

/// One injected gate for completion, sync, entry actions and destructive server operations.
/// Durable leases survive process death; cancellation never establishes remote rollback.
actor PluginDeliveryGate {
    private let dbPool: DatabasePool
    private let instanceID = UUID().uuidString
    private var recovered = false
    /// Flights whose owner passed a dispatch permit: a request may have been transmitted.
    private nonisolated let dispatches = PluginDispatchLedger()
    private struct Flight {
        let pluginID: String
        let scopeID: String
        let resourceKey: String
        var cancel: (@Sendable () -> Void)?
        var cancellationRequested = false
        var waiters: [UInt64: CheckedContinuation<Void, Never>] = [:]
    }
    private var flights: [String: Flight] = [:]
    private var nextWaiterID: UInt64 = 0

    init(dbPool: DatabasePool) { self.dbPool = dbPool }

    /// Runs `body` in an unstructured task so the caller's cancellation cannot stop it. Settlement,
    /// abort and claims must reach the database even when their owner was cancelled: a cancelled
    /// caller never leaves a lease or flight behind.
    private nonisolated static func uninterrupted<T: Sendable>(
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await Task { try await body() }.value
    }

    nonisolated func observeChanges(_ onChange: @escaping @Sendable () -> Void) -> PluginDeliveryObservation {
        let observer = PluginDeliveryObservation(onChange: onChange)
        dbPool.add(transactionObserver: observer, extent: .observerLifetime)
        return observer
    }

    func uncertainLeases(pluginID: String) async throws -> [PluginDeliveryLease] {
        try await recoverInterruptedLeases()
        return try await dbPool.read { db in
            guard let scope = try PluginCompletionScope.serverScope(pluginID: pluginID, in: db) else { return [] }
            let rows = try Row.fetchAll(db, sql: """
                SELECT * FROM pluginDeliveryLease WHERE pluginId = ? AND serverScopeId = ? AND state = 'uncertain'
                """, arguments: [pluginID, scope.serverScopeId])
            return try rows.map { row in
                guard let owner = PluginDeliveryOwner(rawValue: row["owner"]) else { throw PluginDeliveryError.invalidState }
                let rawKind: String? = row["mediaKind"]
                let key: String? = row["mediaKey"]
                let entry: PluginDeliveryEntryKey?
                if let rawKind, let kind = PluginCompletionKind(rawValue: rawKind), let key {
                    entry = .init(pluginID: pluginID, mediaKind: kind, mediaKey: key)
                } else {
                    entry = nil
                }
                let captured = PluginServerScope(serverScopeId: scope.serverScopeId, serverIdentity: scope.serverIdentity,
                                                 accountGeneration: scope.accountGeneration, epoch: row["epoch"])
                return PluginDeliveryLease(token: row["token"], pluginID: pluginID, scope: captured,
                                           resourceKey: row["resourceKey"], owner: owner, entry: entry,
                                           entryGeneration: row["entryGeneration"])
            }
        }
    }

    /// Before any dispatch, leases left by a previous process become uncertain, never unlocked. A
    /// Match that died mid-flight is read-only until commit, so its entry simply reopens.
    func recoverInterruptedLeases() async throws {
        guard !recovered else { return }
        let instanceID = instanceID
        try await Self.uninterrupted { [dbPool] in
            try await dbPool.write { db in
                try db.execute(sql: """
                    UPDATE pluginDeliveryLease SET state = 'uncertain' WHERE state = 'active' AND instanceId != ?;
                    UPDATE pluginDeliveryEntry SET mode = 'active', generation = generation + 1, snapshotToken = NULL
                    WHERE mode = 'matching';
                    UPDATE pluginDeliveryEntry SET mode = 'blockedUnknown' WHERE EXISTS(
                        SELECT 1 FROM pluginDeliveryLease l WHERE l.pluginId = pluginDeliveryEntry.pluginId
                            AND l.serverScopeId = pluginDeliveryEntry.serverScopeId AND l.state = 'uncertain'
                            AND (l.resourceKey = 'server' OR
                                (l.mediaKind = pluginDeliveryEntry.mediaKind AND l.mediaKey = pluginDeliveryEntry.mediaKey)));
                    """, arguments: [instanceID])
            }
        }
        recovered = true
    }

    func dueEntries(queue: PluginDeliveryQueue, now: Date, limit: Int = 32,
                    authorizations: [String: PluginSyncAuthorization] = [:]) async throws -> [PluginDeliveryContext] {
        try await recoverInterruptedLeases()
        return try await dbPool.read { db in
            let contexts = try Self.candidateContexts(queue: queue, in: db)
            var result: [PluginDeliveryContext] = []
            for context in contexts {
                let selected = try Self.select(context: context, queue: queue, now: now, limit: 1,
                                               authorization: authorizations[context.entry.pluginID], in: db)
                // A marker that can never be delivered is due for retirement, which claiming performs.
                var retirable = false
                if queue == .sync {
                    retirable = try Bool.fetchOne(db, sql: """
                        SELECT EXISTS(SELECT 1 FROM pluginSyncOutbox AS p WHERE p.pluginId = ? AND p.serverScopeId = ?
                            AND p.mediaKind = ? AND p.mediaKey = ? AND (\(PluginSyncStore.deadMarkerPredicate)))
                        """, arguments: PluginSyncStore.entryArguments(context)) ?? false
                }
                if !selected.completions.isEmpty || !selected.sync.isEmpty || retirable { result.append(context) }
                if result.count >= max(1, limit) { break }
            }
            return result
        }
    }

    /// Only future deadlines. Release/enqueue/authorization changes wake the coordinators directly.
    func nextAttemptDate(queue: PluginDeliveryQueue, after now: Date,
                         authorizations: [String: PluginSyncAuthorization] = [:]) async throws -> Date? {
        try await recoverInterruptedLeases()
        return try await dbPool.read { db in
            var earliest: Date?
            for context in try Self.candidateContexts(queue: queue, in: db) {
                let selected = try Self.select(context: context, queue: queue, now: .distantFuture, limit: 1,
                                               authorization: authorizations[context.entry.pluginID], in: db)
                let date = selected.completions.first?.nextAttemptAt ?? selected.sync.first?.nextAttemptAt
                if let date, date > now, earliest == nil || date < earliest! { earliest = date }
            }
            return earliest
        }
    }

    func claimNext(entry: PluginDeliveryContext, expectedScope: PluginServerScope, queue: PluginDeliveryQueue,
                   now: Date, limit: Int = 64,
                   authorization: PluginSyncAuthorization? = nil) async throws -> PluginDeliveryClaim? {
        try Task.checkCancellation()
        try await recoverInterruptedLeases()
        guard entry.scope == expectedScope else { throw PluginDeliveryError.scopeMismatch }
        let token = UUID().uuidString
        flights[token] = Flight(pluginID: entry.entry.pluginID, scopeID: expectedScope.serverScopeId,
                                resourceKey: entry.entry.resourceKey)
        let instanceID = instanceID
        do {
            let claim = try await Self.uninterrupted { [dbPool] in
                try await dbPool.write { db -> PluginDeliveryClaim? in
                    guard let generation = try Self.availableGeneration(entry, in: db) else { return nil }
                    // No lease exists here: previously transmitted pages already settled definitively.
                    // Retire unclaimed markers that can never be delivered; never delete an active request.
                    try Self.retireDeadMarkers(entry, in: db)
                    let selected = try Self.select(context: entry, queue: queue, now: now,
                                                   limit: queue == .completion ? 1 : min(64, max(1, limit)),
                                                   authorization: authorization, in: db)
                    guard !selected.completions.isEmpty || !selected.sync.isEmpty else { return nil }
                    let lease = PluginDeliveryLease(token: token, pluginID: entry.entry.pluginID, scope: expectedScope,
                                                    resourceKey: entry.entry.resourceKey,
                                                    owner: queue == .completion ? .completion : .sync,
                                                    entry: entry.entry, entryGeneration: generation,
                                                    authorization: queue == .sync ? authorization : nil)
                    try Self.insertLease(lease, instanceID: instanceID, in: db)
                    for row in selected.completions {
                        try db.execute(sql: "UPDATE pluginCompletionOutbox SET claimToken = ?, lastAttemptAt = ? WHERE id = ?",
                                       arguments: [token, now, row.id])
                    }
                    for row in selected.sync {
                        try db.execute(sql: "UPDATE pluginSyncOutbox SET claimToken = ?, lastAttemptAt = ? WHERE id = ?",
                                       arguments: [token, now, row.id])
                    }
                    return .init(lease: lease, completions: selected.completions, sync: selected.sync)
                }
            }
            if claim == nil { finishFlight(token) }
            return claim
        } catch {
            finishFlight(token)
            throw error
        }
    }

    func claimEntry(entry: PluginDeliveryContext, expectedScope: PluginServerScope,
                    owner: PluginDeliveryOwner = .action) async throws -> PluginDeliveryLease? {
        try Task.checkCancellation()
        try await recoverInterruptedLeases()
        guard entry.scope == expectedScope, owner == .action else { throw PluginDeliveryError.invalidIntent }
        let token = UUID().uuidString
        flights[token] = Flight(pluginID: entry.entry.pluginID, scopeID: expectedScope.serverScopeId,
                                resourceKey: entry.entry.resourceKey)
        let instanceID = instanceID
        do {
            let lease = try await Self.uninterrupted { [dbPool] in
                try await dbPool.write { db -> PluginDeliveryLease? in
                    guard let generation = try Self.availableGeneration(entry, in: db) else { return nil }
                    try db.execute(sql: """
                        UPDATE pluginDeliveryEntry SET generation = generation + 1
                        WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ?
                        """, arguments: PluginSyncStore.entryArguments(entry))
                    let lease = PluginDeliveryLease(token: token, pluginID: entry.entry.pluginID, scope: expectedScope,
                                                    resourceKey: entry.entry.resourceKey, owner: owner,
                                                    entry: entry.entry, entryGeneration: generation + 1)
                    try Self.insertLease(lease, instanceID: instanceID, in: db)
                    return lease
                }
            }
            if lease == nil { finishFlight(token) }
            return lease
        } catch {
            finishFlight(token)
            throw error
        }
    }

    /// Fail-fast acquisition; every active OR uncertain entry lease excludes the server barrier.
    func claimBarrier(pluginID: String, expectedScope: PluginServerScope,
                      owner: PluginDeliveryOwner = .barrier) async throws -> PluginDeliveryLease? {
        try Task.checkCancellation()
        try await recoverInterruptedLeases()
        guard owner == .barrier else { throw PluginDeliveryError.invalidIntent }
        let token = UUID().uuidString
        flights[token] = Flight(pluginID: pluginID, scopeID: expectedScope.serverScopeId, resourceKey: "server")
        let instanceID = instanceID
        do {
            let lease = try await Self.uninterrupted { [dbPool] in
                try await dbPool.write { db -> PluginDeliveryLease? in
                    guard try PluginCompletionScope.serverScope(pluginID: pluginID, in: db) == expectedScope else {
                        throw PluginDeliveryError.scopeMismatch
                    }
                    guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pluginDeliveryLease WHERE pluginId = ? AND serverScopeId = ?",
                                           arguments: [pluginID, expectedScope.serverScopeId]) == 0,
                          try Int.fetchOne(db, sql: """
                            SELECT COUNT(*) FROM pluginDeliveryEntry WHERE pluginId = ? AND serverScopeId = ? AND mode != 'active'
                            """, arguments: [pluginID, expectedScope.serverScopeId]) == 0 else { return nil }
                    // Fence pre-action pulls even after the exclusive operation has settled.
                    try db.execute(sql: """
                        UPDATE pluginDeliveryEntry SET generation = generation + 1 WHERE pluginId = ? AND serverScopeId = ?
                        """, arguments: [pluginID, expectedScope.serverScopeId])
                    let lease = PluginDeliveryLease(token: token, pluginID: pluginID, scope: expectedScope,
                                                    resourceKey: "server", owner: owner, entry: nil, entryGeneration: 0)
                    try Self.insertLease(lease, instanceID: instanceID, in: db)
                    return lease
                }
            }
            if lease == nil { finishFlight(token) }
            return lease
        } catch {
            finishFlight(token)
            throw error
        }
    }

    func registerCancellation(lease: PluginDeliveryLease, cancel: @escaping @Sendable () -> Void) {
        guard var flight = flights[lease.token] else { return }
        flight.cancel = cancel
        flights[lease.token] = flight
        if flight.cancellationRequested { cancel() }
    }

    /// The owner of `token` ended without settling (or its settlement could not be written). The
    /// in-memory flight is removed and drainers resume at once. A flight still live here never learned
    /// how its transport ended, so its durable lease becomes uncertain: never released, never replayed.
    /// Idempotent; a flight already settled is a no-op. The durable write runs uninterrupted, so a
    /// cancelled caller still leaves the lease recorded as uncertain.
    func cancelFlight(_ token: String) async {
        guard flights[token] != nil else { return }
        finishFlight(token)
        let pool = dbPool
        _ = try? await Self.uninterrupted { try await Self.markAbandoned(token, in: pool) }
    }

    /// Receipts are eligible for publication only after all durable optimistic identities match.
    /// Even stale receipts settle the old transport; unknown transport NEVER releases its lease. The
    /// write runs uninterrupted and the flight ends on every exit, so a cancelled owner leaks nothing.
    func settle(lease: PluginDeliveryLease, receipts: [PluginDeliveryReceipt] = [],
                transport: PluginTransportSettlement, now: Date) async throws -> PluginDeliverySettlement {
        defer { finishFlight(lease.token) }
        do {
            return try await Self.uninterrupted { [dbPool] in
                try await self.recoverInterruptedLeases()
                return try await dbPool.write { db -> PluginDeliverySettlement in
                    guard let stored = try Row.fetchOne(db, sql: "SELECT * FROM pluginDeliveryLease WHERE token = ?",
                                                        arguments: [lease.token]),
                          stored["pluginId"] as String == lease.pluginID,
                          stored["serverScopeId"] as String == lease.scope.serverScopeId,
                          stored["resourceKey"] as String == lease.resourceKey,
                          stored["epoch"] as String == lease.scope.epoch,
                          stored["entryGeneration"] as Int64 == lease.entryGeneration else { return .stale }
                    if case .unknown = transport {
                        try db.execute(sql: "UPDATE pluginDeliveryLease SET state = 'uncertain' WHERE token = ?",
                                       arguments: [lease.token])
                        try Self.blockUnknown(lease, in: db)
                        return .blockedUnknown
                    }
                    guard stored["state"] as String == "active" else { return .blockedUnknown }
                    var current = try PluginCompletionScope.serverScope(pluginID: lease.pluginID, in: db) == lease.scope
                    if let entry = lease.entry {
                        let context = PluginDeliveryContext(entry: entry, canonicalMediaID: "", scope: lease.scope)
                        let row = try PluginSyncStore.entryRow(context, in: db)
                        let generation: Int64? = row?["generation"]
                        let mode: String? = row?["mode"]
                        current = current && generation == lease.entryGeneration && mode == "active"
                        if lease.owner == .sync {
                            let allowed = try PluginSyncStore.effectiveTopics(lease.authorization, context: context,
                                                                              inbound: false, in: db)
                            current = current && !allowed.isEmpty
                        }
                    }
                    var acknowledged = 0
                    var stale = 0
                    var seen = Set<PluginDeliveryRowReference>()
                    if current {
                        for receipt in receipts {
                            guard seen.insert(receipt.row).inserted else { continue }
                            let applied = try Self.apply(receipt, lease: lease, now: now, in: db)
                            if applied {
                                if case .acknowledged = receipt.outcome { acknowledged += 1 }
                            } else { stale += 1 }
                        }
                    }
                    try Self.release(lease, in: db)
                    return current ? .settled(acknowledged: acknowledged, stale: stale) : .stale
                }
            }
        } catch {
            // The outcome could not be recorded, so it is not known to be definitive.
            let pool = dbPool
            let token = lease.token
            _ = try? await Self.uninterrupted { try await Self.markAbandoned(token, in: pool) }
            throw error
        }
    }

    /// Only terminal evidence tied to this exact lease can resolve an unknown result. A caller
    /// supplies `.definitive` after obtaining a server fence/terminal job result, NEVER a reread.
    func resolveUncertain(lease: PluginDeliveryLease, terminalEvidence: PluginTransportSettlement) async throws {
        guard case .definitive = terminalEvidence else { throw PluginDeliveryError.invalidEvidence }
        try await Self.uninterrupted { [dbPool] in
            try await self.recoverInterruptedLeases()
            try await dbPool.write { db in
                guard try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM pluginDeliveryLease WHERE token = ? AND pluginId = ? AND serverScopeId = ?
                        AND resourceKey = ? AND epoch = ? AND entryGeneration = ? AND state = 'uncertain')
                    """, arguments: [lease.token, lease.pluginID, lease.scope.serverScopeId, lease.resourceKey,
                                     lease.scope.epoch, lease.entryGeneration]) == true else { throw PluginDeliveryError.invalidState }
                try Self.release(lease, in: db)
                // Advance generation: delayed acknowledgments still cannot publish after resolution.
                if let entry = lease.entry {
                    try Self.reopenEntry(pluginID: entry.pluginID, scopeID: lease.scope.serverScopeId,
                                         kind: entry.mediaKind.rawValue, key: entry.mediaKey, in: db)
                } else {
                    try Self.unblockEntries(pluginID: lease.pluginID, scopeID: lease.scope.serverScopeId, in: db)
                }
            }
        }
        finishFlight(lease.token)
    }

    // MARK: - Person-attested release of unknown outcomes

    /// Every uncertain lease of the scope in grant order, with how many changes wait behind it.
    func unknownLeases(pluginID: String, expectedScope: PluginServerScope) async throws -> [PluginUnknownLease] {
        try await recoverInterruptedLeases()
        return try await dbPool.read { db in
            guard try PluginCompletionScope.serverScope(pluginID: pluginID, in: db) == expectedScope else {
                throw PluginOriginError.staleBinding
            }
            let rows = try Row.fetchAll(db, sql: """
                SELECT token, mediaKind, mediaKey FROM pluginDeliveryLease
                WHERE pluginId = ? AND serverScopeId = ? AND state = 'uncertain' ORDER BY rowid
                """, arguments: [pluginID, expectedScope.serverScopeId])
            return try rows.map { row in
                let token: String = row["token"]
                guard let rawKind: String = row["mediaKind"], let kind = PluginCompletionKind(rawValue: rawKind),
                      let key: String = row["mediaKey"] else {
                    return PluginUnknownLease(token: token, entry: nil, canonicalMediaID: nil, waitingCount: 0)
                }
                let arguments: StatementArguments = [pluginID, expectedScope.serverScopeId, rawKind, key]
                let canonical = try String.fetchOne(db, sql: """
                    SELECT canonicalMediaId FROM pluginSyncEntryBinding
                    WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ? AND unitKey = ''
                    """, arguments: arguments)
                let sync = try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM pluginSyncOutbox WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ?
                    """, arguments: arguments) ?? 0
                let completion = try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM pluginCompletionOutbox WHERE pluginId = ? AND serverScopeId = ? AND kind = ? AND mediaKey = ?
                    """, arguments: arguments) ?? 0
                return PluginUnknownLease(token: token, entry: .init(pluginID: pluginID, mediaKind: kind, mediaKey: key),
                                          canonicalMediaID: canonical, waitingCount: sync + completion)
            }
        }
    }

    /// The person checked the server and released this uncertain lease. One transaction: scope, token and
    /// state are verified, then the series' waiting changes are kept (`keepWaiting`) or dropped as they
    /// exist at this instant, so later local edits survive. The generation advances so no delayed
    /// acknowledgment publishes. A server-wide lease ignores `keepWaiting`. Never implies the earlier
    /// request was undone.
    func resolveUnknownLease(pluginID: String, expectedScope: PluginServerScope, token: String,
                             keepWaiting: Bool) async throws {
        try await Self.uninterrupted { [dbPool] in
            try await self.recoverInterruptedLeases()
            try await dbPool.write { db in
                guard try PluginCompletionScope.serverScope(pluginID: pluginID, in: db) == expectedScope,
                      let row = try Row.fetchOne(db, sql: """
                        SELECT mediaKind, mediaKey FROM pluginDeliveryLease
                        WHERE token = ? AND pluginId = ? AND serverScopeId = ? AND state = 'uncertain'
                        """, arguments: [token, pluginID, expectedScope.serverScopeId]) else {
                    throw PluginOriginError.staleBinding
                }
                let scopeID = expectedScope.serverScopeId
                if let kind: String = row["mediaKind"], let key: String = row["mediaKey"] {
                    if !keepWaiting {
                        try db.execute(sql: """
                            DELETE FROM pluginSyncOutbox WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ?
                            """, arguments: [pluginID, scopeID, kind, key])
                        try db.execute(sql: """
                            DELETE FROM pluginCompletionOutbox WHERE pluginId = ? AND serverScopeId = ? AND kind = ? AND mediaKey = ?
                            """, arguments: [pluginID, scopeID, kind, key])
                    }
                    try Self.release(token: token, in: db)
                    try Self.reopenEntry(pluginID: pluginID, scopeID: scopeID, kind: kind, key: key, in: db)
                } else {
                    try Self.release(token: token, in: db)
                    try Self.unblockEntries(pluginID: pluginID, scopeID: scopeID, in: db)
                }
            }
        }
        finishFlight(token)
    }

    /// Person-attested release of an uncertain server-wide barrier lease. Entries blocked by their own
    /// uncertain leases stay blocked. No-op when there is none; `staleBinding` when the scope changed.
    func releaseUncertainBarrier(pluginID: String, expectedScope: PluginServerScope) async throws {
        let tokens: [String] = try await Self.uninterrupted { [dbPool] in
            try await self.recoverInterruptedLeases()
            return try await dbPool.write { db in
                guard try PluginCompletionScope.serverScope(pluginID: pluginID, in: db) == expectedScope else {
                    throw PluginOriginError.staleBinding
                }
                let tokens = try String.fetchAll(db, sql: """
                    SELECT token FROM pluginDeliveryLease
                    WHERE pluginId = ? AND serverScopeId = ? AND resourceKey = 'server' AND state = 'uncertain'
                    """, arguments: [pluginID, expectedScope.serverScopeId])
                for token in tokens { try Self.release(token: token, in: db) }
                if !tokens.isEmpty { try Self.unblockEntries(pluginID: pluginID, scopeID: expectedScope.serverScopeId, in: db) }
                return tokens
            }
        }
        for token in tokens { finishFlight(token) }
    }

    /// Closes dispatch for the entry: the generation advances and `permitsDispatch` refuses every request
    /// not yet started. Only unsent work is cancelled; a flight that may have transmitted is awaited by
    /// `drainMatch` until it settles, never cancelled to make room.
    func beginMatch(entry: PluginDeliveryContext, expectedScope: PluginServerScope,
                    authorization: PluginSyncAuthorization? = nil) async throws -> PluginMatchHandle {
        try Task.checkCancellation()
        try await recoverInterruptedLeases()
        guard entry.scope == expectedScope, let authorization else { throw PluginDeliveryError.scopeMismatch }
        let handle = try await Self.uninterrupted { [dbPool] in
            try await dbPool.write { db -> PluginMatchHandle in
                guard try PluginSyncStore.isCurrent(entry, in: db), try PluginSyncStore.bound(entry, in: db),
                      let row = try PluginSyncStore.entryRow(entry, in: db), row["mode"] as String != "matching" else {
                    throw PluginDeliveryError.invalidState
                }
                guard !(try PluginSyncStore.effectiveTopics(authorization, context: entry, inbound: true, in: db)).isEmpty else {
                    throw PluginDeliveryError.scopeMismatch
                }
                // A server barrier must settle before any authoritative Match read can begin.
                guard try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM pluginDeliveryLease WHERE pluginId = ? AND serverScopeId = ? AND resourceKey = 'server')
                    """, arguments: [entry.entry.pluginID, expectedScope.serverScopeId]) != true else {
                    throw PluginDeliveryError.invalidState
                }
                let generation: Int64 = row["generation"]
                try db.execute(sql: """
                    UPDATE pluginDeliveryEntry SET generation = generation + 1, snapshotToken = NULL,
                        mode = CASE WHEN mode = 'blockedUnknown' THEN mode ELSE 'matching' END
                    WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ?
                    """, arguments: PluginSyncStore.entryArguments(entry))
                return .init(context: entry, generation: generation + 1, localRevision: row["localRevision"],
                             authorization: authorization)
            }
        }
        requestCancellation(pluginID: entry.entry.pluginID, scopeID: expectedScope.serverScopeId,
                            resourceKey: entry.entry.resourceKey, onlyUnsent: true)
        return handle
    }

    /// Waits for every flight of the entry to settle, then re-evaluates durable state: only a lease that
    /// genuinely stayed uncertain blocks Match.
    func drainMatch(_ handle: PluginMatchHandle) async throws -> PluginMatchDrain {
        await drain(pluginID: handle.context.entry.pluginID, scopeID: handle.context.scope.serverScopeId,
                    resourceKey: handle.context.entry.resourceKey)
        return try await dbPool.write { db in
            guard try PluginSyncStore.isCurrent(handle.context, in: db),
                  let row = try PluginSyncStore.entryRow(handle.context, in: db),
                  row["generation"] as Int64 == handle.generation else { throw PluginDeliveryError.scopeMismatch }
            if try PluginSyncStore.hasLease(handle.context, in: db) || row["mode"] as String == "blockedUnknown" {
                try db.execute(sql: """
                    UPDATE pluginDeliveryEntry SET mode = 'blockedUnknown'
                    WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ?
                    """, arguments: PluginSyncStore.entryArguments(handle.context))
                return .blockedUnknown
            }
            return .drained
        }
    }

    /// Call after drain, BEFORE beginning the fresh paginated remote read. A pre-drain/cached
    /// response has no usable fence and cannot be committed as authoritative server state.
    func beginMatchRead(_ handle: PluginMatchHandle) async throws -> PluginMatchReadFence {
        let token = UUID().uuidString
        return try await dbPool.write { db in
            guard try PluginSyncStore.isCurrent(handle.context, in: db),
                  let row = try PluginSyncStore.entryRow(handle.context, in: db),
                  row["generation"] as Int64 == handle.generation, row["mode"] as String == "matching",
                  row["localRevision"] as Int64 == handle.localRevision,
                  !(try PluginSyncStore.effectiveTopics(handle.authorization, context: handle.context, inbound: true, in: db)).isEmpty,
                  !(try PluginSyncStore.hasLease(handle.context, in: db)) else { throw PluginDeliveryError.invalidState }
            try db.execute(sql: """
                UPDATE pluginDeliveryEntry SET snapshotToken = ?
                WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ?
                """, arguments: [token, handle.context.entry.pluginID, handle.context.scope.serverScopeId,
                                 handle.context.entry.mediaKind.rawValue, handle.context.entry.mediaKey])
            return PluginMatchReadFence(handle: handle, token: token)
        }
    }

    func commitMatch(_ handle: PluginMatchHandle, snapshot: PluginMatchSnapshot, expectedLocalRevision: Int64,
                     topics: Set<PluginSyncTopic> = Set(PluginSyncTopic.allCases),
                     now: Date = Date(), apply: @escaping @Sendable (Database) throws -> Void) async throws -> Bool {
        try await recoverInterruptedLeases()
        return try await dbPool.write { db in
            let context = handle.context
            guard try PluginSyncStore.isCurrent(context, in: db), let row = try PluginSyncStore.entryRow(context, in: db),
                  row["generation"] as Int64 == handle.generation, row["mode"] as String == "matching" else { return false }
            guard snapshot.fence.handle == handle, row["snapshotToken"] as String? == snapshot.fence.token,
                  topics.isSubset(of: try PluginSyncStore.effectiveTopics(handle.authorization, context: context, inbound: true, in: db)),
                  expectedLocalRevision == handle.localRevision,
                  row["localRevision"] as Int64 == expectedLocalRevision,
                  !(try PluginSyncStore.hasLease(context, in: db)) else {
                try Self.reopen(handle, in: db)
                return false
            }
            try apply(db)
            for topic in topics {
                try db.execute(sql: """
                    DELETE FROM pluginSyncOutbox WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ?
                        AND mediaKey = ? AND topic = ?
                    """, arguments: [context.entry.pluginID, context.scope.serverScopeId, context.entry.mediaKind.rawValue,
                                     context.entry.mediaKey, topic.rawValue])
            }
            if topics.contains(.read) {
                try db.execute(sql: """
                    DELETE FROM pluginCompletionOutbox WHERE pluginId = ? AND serverScopeId = ? AND kind = ? AND mediaKey = ?
                    """, arguments: PluginSyncStore.entryArguments(context))
            }
            try PluginSyncStore.writeBaseline(context: context, values: snapshot.baselines, sequence: 0, now: now, in: db)
            try Self.reopen(handle, in: db)
            return true
        }
    }

    /// Reopens the entry. Runs uninterrupted: a cancelled Match must never leave its entry `matching`.
    func abortMatch(_ handle: PluginMatchHandle) async throws {
        try await Self.uninterrupted { [dbPool] in
            try await dbPool.write { db in try Self.reopen(handle, in: db) }
        }
    }

    func invalidateScope(expected old: PluginServerScope, replacement: PluginServerScope,
                         cleanup: @escaping @Sendable (Database, PluginServerScope) throws -> Void) async throws -> PluginScopeQuiescence {
        try await recoverInterruptedLeases()
        guard old.serverScopeId != replacement.serverScopeId else { throw PluginDeliveryError.invalidIntent }
        let pluginID = try await dbPool.read { db -> String in
            guard let plugin = try String.fetchOne(db, sql: "SELECT pluginId FROM pluginCompletionScope WHERE serverScopeId = ?",
                                                  arguments: [replacement.serverScopeId]) else {
                throw PluginDeliveryError.scopeMismatch
            }
            return plugin
        }
        requestCancellation(pluginID: pluginID, scopeID: old.serverScopeId, resourceKey: nil, onlyUnsent: false)
        await drain(pluginID: pluginID, scopeID: old.serverScopeId, resourceKey: nil)
        return try await dbPool.write { db in
            guard try PluginCompletionScope.serverScope(pluginID: pluginID, in: db) == replacement else {
                throw PluginDeliveryError.scopeMismatch
            }
            let unknown = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pluginDeliveryLease WHERE pluginId = ? AND serverScopeId = ?",
                                           arguments: [pluginID, old.serverScopeId]) ?? 0
            for table in PluginDeliverySchema.installationLocalTableReasons.keys {
                try db.execute(sql: "DELETE FROM \(table) WHERE pluginId = ? AND serverScopeId = ?",
                               arguments: [pluginID, old.serverScopeId])
            }
            try db.execute(sql: "DELETE FROM pluginCompletionOutbox WHERE pluginId = ? AND serverScopeId = ?",
                           arguments: [pluginID, old.serverScopeId])
            try cleanup(db, old)
            return unknown == 0 ? .drained : .unknownOutcome(unknown)
        }
    }

    // MARK: - In-memory drain bookkeeping (not authorization)

    private func matchingTokens(pluginID: String, scopeID: String, resourceKey: String?) -> [String] {
        flights.keys.filter { token in
            guard let flight = flights[token] else { return false }
            return flight.pluginID == pluginID && flight.scopeID == scopeID
                && (resourceKey == nil || flight.resourceKey == resourceKey)
        }
    }

    private func requestCancellation(pluginID: String, scopeID: String, resourceKey: String?, onlyUnsent: Bool) {
        for token in matchingTokens(pluginID: pluginID, scopeID: scopeID, resourceKey: resourceKey) {
            if onlyUnsent, dispatches.isPermitted(token) { continue }
            flights[token]?.cancellationRequested = true
            flights[token]?.cancel?()
        }
    }

    /// Returns when every matching flight has ended or the caller is cancelled. A flight whose durable
    /// lease is already gone or uncertain has nothing left to settle and is dropped rather than awaited.
    private func drain(pluginID: String, scopeID: String, resourceKey: String?) async {
        for token in matchingTokens(pluginID: pluginID, scopeID: scopeID, resourceKey: resourceKey) {
            guard !Task.isCancelled, flights[token] != nil else { continue }
            let pool = dbPool
            let active = (try? await pool.read { db in
                try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM pluginDeliveryLease WHERE token = ? AND state = 'active')",
                                  arguments: [token])
            }) ?? true
            if !active { finishFlight(token); continue }
            await awaitFlight(token)
        }
    }

    private func awaitFlight(_ token: String) async {
        nextWaiterID &+= 1
        let id = nextWaiterID
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled || flights[token] == nil {
                    continuation.resume()
                } else {
                    flights[token]?.waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(token: token, id: id) }
        }
    }

    private func cancelWaiter(token: String, id: UInt64) {
        flights[token]?.waiters.removeValue(forKey: id)?.resume()
    }

    private func finishFlight(_ token: String) {
        dispatches.forget(token)
        guard let flight = flights.removeValue(forKey: token) else { return }
        for waiter in flight.waiters.values { waiter.resume() }
    }

    // MARK: - Transactional lease and ordering authority

    private static func candidateContexts(queue: PluginDeliveryQueue, in db: Database) throws -> [PluginDeliveryContext] {
        let table = queue == .completion ? "pluginCompletionOutbox" : "pluginSyncOutbox"
        let kind = queue == .completion ? "kind" : "mediaKind"
        let rows = try Row.fetchAll(db, sql: """
            SELECT DISTINCT o.pluginId, o.serverScopeId, o.\(kind) AS mediaKind, o.mediaKey, o.canonicalMediaId
            FROM \(table) o JOIN pluginCompletionScope s ON s.pluginId = o.pluginId
                AND s.serverScopeId = o.serverScopeId AND s.epoch = o.originatingEpoch
            JOIN pluginDeliveryEntry e ON e.pluginId = o.pluginId AND e.serverScopeId = o.serverScopeId
                AND e.mediaKind = o.\(kind) AND e.mediaKey = o.mediaKey AND e.mode = 'active'
            WHERE o.status = 'pending'
            """)
        return try rows.compactMap { row in
            let plugin: String = row["pluginId"]
            guard let scope = try PluginCompletionScope.serverScope(pluginID: plugin, in: db),
                  let mediaKind = PluginCompletionKind(rawValue: row["mediaKind"]) else { return nil }
            let context = PluginDeliveryContext(entry: .init(pluginID: plugin, mediaKind: mediaKind, mediaKey: row["mediaKey"]),
                                                canonicalMediaID: row["canonicalMediaId"], scope: scope)
            return try PluginSyncStore.bound(context, in: db) && !PluginSyncStore.hasLease(context, in: db) ? context : nil
        }
    }

    private static func availableGeneration(_ context: PluginDeliveryContext, in db: Database) throws -> Int64? {
        guard try PluginSyncStore.isCurrent(context, in: db), try PluginSyncStore.bound(context, in: db) else { return nil }
        guard let row = try PluginSyncStore.entryRow(context, in: db), row["mode"] as String == "active",
              !(try PluginSyncStore.hasLease(context, in: db)) else { return nil }
        return row["generation"]
    }

    private static func insertLease(_ lease: PluginDeliveryLease, instanceID: String, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO pluginDeliveryLease(pluginId, serverScopeId, resourceKey, token, owner, epoch,
                entryGeneration, state, instanceId, mediaKind, mediaKey) VALUES (?, ?, ?, ?, ?, ?, ?, 'active', ?, ?, ?)
            """, arguments: [lease.pluginID, lease.scope.serverScopeId, lease.resourceKey, lease.token, lease.owner.rawValue,
                             lease.scope.epoch, lease.entryGeneration, instanceID, lease.entry?.mediaKind.rawValue, lease.entry?.mediaKey])
    }

    private static func select(context: PluginDeliveryContext, queue: PluginDeliveryQueue, now: Date, limit: Int,
                               authorization: PluginSyncAuthorization?,
                               in db: Database) throws -> (completions: [PluginCompletionIntent], sync: [PluginSyncIntent]) {
        let completions = try PluginCompletionIntent.fetchAll(db, sql: """
            SELECT * FROM pluginCompletionOutbox WHERE pluginId = ? AND serverScopeId = ? AND kind = ? AND mediaKey = ?
            ORDER BY intentSequence
            """, arguments: PluginSyncStore.entryArguments(context))
        let sync = try PluginSyncIntent.fetchAll(db, sql: """
            SELECT * FROM pluginSyncOutbox WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ?
            ORDER BY intentSequence
            """, arguments: PluginSyncStore.entryArguments(context))
        var firstCompletion: [String: Int64] = [:]
        var firstRead: [String: Int64] = [:]
        for row in completions where firstCompletion[row.unitKey] == nil {
            firstCompletion[row.unitKey] = row.intentSequence ?? 0
        }
        // A paused read marker is not deliverable, so it never holds back a later completion.
        for row in sync where row.topic == .read && row.status == .pending && firstRead[row.unitKey] == nil {
            firstRead[row.unitKey] = row.intentSequence
        }
        func completionBlocks(_ unit: String, _ sequence: Int64) -> Bool {
            firstCompletion[unit].map { $0 < sequence } ?? false
        }
        func syncBlocks(_ unit: String, _ sequence: Int64) -> Bool {
            firstRead[unit].map { $0 < sequence } ?? false
        }
        if queue == .completion {
            var selected: [PluginCompletionIntent] = []
            for row in completions {
                guard row.status == .pending, row.originatingEpoch == context.scope.epoch,
                      row.nextAttemptAt <= now, let sequence = row.intentSequence,
                      !syncBlocks(row.unitKey, sequence) else { continue }
                selected.append(row)
                if selected.count >= limit { break }
            }
            return (selected, [])
        }
        let allowed = try PluginSyncStore.effectiveTopics(authorization, context: context, inbound: false, in: db)
        var selected: [PluginSyncIntent] = []
        for row in sync {
            guard row.status == .pending, row.originatingEpoch == context.scope.epoch,
                  allowed.contains(row.topic), row.nextAttemptAt <= now else { continue }
            if row.topic == .page {
                if completions.contains(where: { $0.unitKey == row.unitKey }) { continue }
                if try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM readProgressKey WHERE pluginId = ? AND canonicalMediaId = ?
                        AND mediaKind = ? AND chapterKey = ?)
                    """, arguments: [context.entry.pluginID, context.canonicalMediaID,
                                     context.entry.mediaKind.rawValue, row.unitKey]) == true { continue }
            }
            if [.read, .page].contains(row.topic), completionBlocks(row.unitKey, row.intentSequence) { continue }
            // Categories require acknowledged membership (not merely an earlier envelope in a
            // partially successful push). Other chapter dependencies preserve explicit intent order.
            let blocked = sync.contains { earlier in
                if row.topic == .categories && earlier.topic == .library { return true }
                guard row.topic != .library, earlier.intentSequence < row.intentSequence else { return false }
                if earlier.topic == .page || earlier.unitKey != row.unitKey { return false }
                return !selected.contains { $0.id == earlier.id }
            }
            if !blocked { selected.append(row) }
            if selected.count >= limit { break }
        }
        return ([], selected)
    }

    private static func release(_ lease: PluginDeliveryLease, in db: Database) throws {
        try release(token: lease.token, in: db)
    }

    private static func release(token: String, in db: Database) throws {
        for table in ["pluginCompletionOutbox", "pluginSyncOutbox"] {
            try db.execute(sql: "DELETE FROM \(table) WHERE claimToken = ? AND retireAfterSettlement = 1", arguments: [token])
            try db.execute(sql: "UPDATE \(table) SET claimToken = NULL WHERE claimToken = ?", arguments: [token])
        }
        try db.execute(sql: "DELETE FROM pluginDeliveryLease WHERE token = ?", arguments: [token])
    }

    private static func blockUnknown(_ lease: PluginDeliveryLease, in db: Database) throws {
        try blockUnknown(pluginID: lease.pluginID, scopeID: lease.scope.serverScopeId,
                         kind: lease.entry?.mediaKind.rawValue, key: lease.entry?.mediaKey, in: db)
    }

    private static func blockUnknown(pluginID: String, scopeID: String, kind: String?, key: String?,
                                     in db: Database) throws {
        if let kind, let key {
            try db.execute(sql: """
                UPDATE pluginDeliveryEntry SET mode = 'blockedUnknown'
                WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ?
                """, arguments: [pluginID, scopeID, kind, key])
        } else {
            try db.execute(sql: "UPDATE pluginDeliveryEntry SET mode = 'blockedUnknown' WHERE pluginId = ? AND serverScopeId = ?",
                           arguments: [pluginID, scopeID])
        }
    }

    /// The owner vanished without a settlement: the transport's outcome is unknown.
    private nonisolated static func markAbandoned(_ token: String, in pool: DatabasePool) async throws {
        try await pool.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM pluginDeliveryLease WHERE token = ? AND state = 'active'",
                                             arguments: [token]) else { return }
            try db.execute(sql: "UPDATE pluginDeliveryLease SET state = 'uncertain' WHERE token = ?", arguments: [token])
            try blockUnknown(pluginID: row["pluginId"], scopeID: row["serverScopeId"],
                             kind: row["mediaKind"], key: row["mediaKey"], in: db)
        }
    }

    /// Returns one entry to `active` after its own uncertain lease was released. The generation advances.
    private static func reopenEntry(pluginID: String, scopeID: String, kind: String, key: String,
                                    in db: Database) throws {
        try db.execute(sql: """
            UPDATE pluginDeliveryEntry SET generation = generation + 1, mode = 'active', snapshotToken = NULL
            WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ? AND mediaKey = ?
            """, arguments: [pluginID, scopeID, kind, key])
    }

    /// Reopens every blocked entry that no remaining uncertain lease still covers.
    private static func unblockEntries(pluginID: String, scopeID: String, in db: Database) throws {
        try db.execute(sql: """
            UPDATE pluginDeliveryEntry SET generation = generation + 1, mode = 'active', snapshotToken = NULL
            WHERE pluginId = ? AND serverScopeId = ? AND mode = 'blockedUnknown' AND NOT EXISTS(
                SELECT 1 FROM pluginDeliveryLease l WHERE l.pluginId = pluginDeliveryEntry.pluginId
                    AND l.serverScopeId = pluginDeliveryEntry.serverScopeId AND l.state = 'uncertain'
                    AND (l.resourceKey = 'server' OR
                        (l.mediaKind = pluginDeliveryEntry.mediaKind AND l.mediaKey = pluginDeliveryEntry.mediaKey)))
            """, arguments: [pluginID, scopeID])
    }

    /// Deletes unclaimed markers that can never be delivered (see `PluginSyncStore.deadMarkerPredicate`).
    private static func retireDeadMarkers(_ context: PluginDeliveryContext, in db: Database) throws {
        try db.execute(sql: """
            DELETE FROM pluginSyncOutbox AS p WHERE p.pluginId = ? AND p.serverScopeId = ? AND p.mediaKind = ?
                AND p.mediaKey = ? AND (\(PluginSyncStore.deadMarkerPredicate))
            """, arguments: PluginSyncStore.entryArguments(context))
    }

    private static func reopen(_ handle: PluginMatchHandle, in db: Database) throws {
        try db.execute(sql: """
            UPDATE pluginDeliveryEntry SET mode = 'active', snapshotToken = NULL WHERE pluginId = ? AND serverScopeId = ?
                AND mediaKind = ? AND mediaKey = ? AND generation = ? AND mode = 'matching'
            """, arguments: [handle.context.entry.pluginID, handle.context.scope.serverScopeId,
                             handle.context.entry.mediaKind.rawValue, handle.context.entry.mediaKey, handle.generation])
    }

    private static func apply(_ receipt: PluginDeliveryReceipt, lease: PluginDeliveryLease, now: Date, in db: Database) throws -> Bool {
        let table = receipt.row.queue == .completion ? "pluginCompletionOutbox" : "pluginSyncOutbox"
        guard let row = try Row.fetchOne(db, sql: """
            SELECT * FROM \(table) WHERE id = ? AND revision = ? AND intentSequence = ? AND claimToken = ?
                AND pluginId = ? AND serverScopeId = ? AND originatingEpoch = ? AND status = 'pending'
            """, arguments: [receipt.row.id, receipt.row.revision, receipt.row.intentSequence, lease.token,
                             lease.pluginID, lease.scope.serverScopeId, lease.scope.epoch]) else { return false }
        if lease.owner == .sync {
            guard let entry = lease.entry, let topic = PluginSyncTopic(rawValue: row["topic"]) else { return false }
            let context = PluginDeliveryContext(entry: entry, canonicalMediaID: row["canonicalMediaId"], scope: lease.scope)
            guard try PluginSyncStore.effectiveTopics(lease.authorization, context: context, inbound: false, in: db)
                .contains(topic) else { return false }
        }
        switch receipt.outcome {
        case .acknowledged:
            guard let entry = lease.entry else { return false }
            let context = PluginDeliveryContext(entry: entry, canonicalMediaID: row["canonicalMediaId"], scope: lease.scope)
            var baselines = receipt.baselines
            let unit: String = row["unitKey"]
            if receipt.row.queue == .completion {
                baselines.removeAll { $0.field == .read && $0.unitKey == unit }
                baselines.append(.init(unitKey: unit, field: .read, value: 1))
            } else if row["topic"] as String == "read" {
                let read: Bool = row["requestedRead"]
                baselines.removeAll { ($0.field == .read || (!read && $0.field == .page)) && $0.unitKey == unit }
                baselines.append(.init(unitKey: unit, field: .read, value: read ? 1 : 0))
                if !read { baselines.append(.init(unitKey: unit, field: .page, value: 0)) }
            }
            try PluginSyncStore.writeBaseline(context: context, values: baselines, sequence: receipt.row.intentSequence, now: now, in: db)
            try db.execute(sql: "DELETE FROM \(table) WHERE id = ?", arguments: [receipt.row.id])
        case .unsupported:
            try db.execute(sql: "DELETE FROM \(table) WHERE id = ?", arguments: [receipt.row.id])
        case .cancelled:
            break
        case .retryable(let category):
            let failures: Int = row["attemptCount"] + 1
            if let delay = PluginCompletionRetryPolicy.delay(afterCompletedFailures: failures) {
                try db.execute(sql: """
                    UPDATE \(table) SET attemptCount = ?, lastErrorCategory = ?, nextAttemptAt = ? WHERE id = ?
                    """, arguments: [failures, category.rawValue, now.addingTimeInterval(delay), receipt.row.id])
            } else {
                try pause(table: table, id: receipt.row.id, failures: failures, reason: .retryLimit, category: category, in: db)
            }
        case .paused(let reason, let category):
            let failures: Int = row["attemptCount"] + 1
            try pause(table: table, id: receipt.row.id, failures: failures, reason: reason, category: category, in: db)
        }
        return true
    }

    private static func pause(table: String, id: Int64, failures: Int, reason: PluginCompletionPauseReason,
                              category: PluginCompletionFailureCategory?, in db: Database) throws {
        try db.execute(sql: """
            UPDATE \(table) SET status = 'paused', pauseReason = ?, attemptCount = ?, lastErrorCategory = ? WHERE id = ?
            """, arguments: [reason.rawValue, failures, category?.rawValue, id])
    }
}

/// Both coordinators observe this same set; releasing either queue's lease wakes the other.
nonisolated final class PluginDeliveryObservation: TransactionObserver, @unchecked Sendable {
    private let onChange: @Sendable () -> Void
    private let lock = NSLock()
    private var changed = false

    init(onChange: @escaping @Sendable () -> Void) { self.onChange = onChange }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
        PluginDeliverySchema.installationLocalTableReasons[eventKind.tableName] != nil
            || ["pluginCompletionScope", "pluginCompletionOutbox", "pluginOriginConsent", "pluginSyncConfig"]
                .contains(eventKind.tableName)
    }

    func databaseDidChange() { markChanged() }
    func databaseDidChange(with event: DatabaseEvent) { markChanged() }

    private func markChanged() {
        lock.lock()
        changed = true
        lock.unlock()
        stopObservingDatabaseChangesUntilNextTransaction()
    }

    func databaseDidCommit(_ db: Database) {
        lock.lock()
        let notify = changed
        changed = false
        lock.unlock()
        if notify { onChange() }
    }

    func databaseDidRollback(_ db: Database) {
        lock.lock()
        changed = false
        lock.unlock()
    }
}

/// Which flights passed a dispatch permit. A permitted flight may have transmitted a request.
nonisolated final class PluginDispatchLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var permitted = Set<String>()
    private var inactiveOwners = Set<PluginDeliveryOwner>()

    /// `check` runs under the lock, so a concurrent `isPermitted` observes either the whole permit or none.
    /// While the owner's queue is inactive a flight that has not yet been permitted is refused. The
    /// exemption is per flight, not per request: once any request of a flight was permitted (even a read),
    /// the flight may send further requests, so one that may be on the wire can settle undisturbed.
    func permit(_ token: String, owner: PluginDeliveryOwner, if check: () -> Bool) -> Bool {
        lock.withLock {
            guard permitted.contains(token) || !inactiveOwners.contains(owner) else { return false }
            guard check() else { return false }
            permitted.insert(token)
            return true
        }
    }

    func setActive(_ active: Bool, for owner: PluginDeliveryOwner) {
        lock.withLock {
            if active {
                _ = inactiveOwners.remove(owner)
            } else {
                _ = inactiveOwners.insert(owner)
            }
        }
    }

    func isPermitted(_ token: String) -> Bool { lock.withLock { permitted.contains(token) } }
    func forget(_ token: String) { lock.withLock { _ = permitted.remove(token) } }
}

/// Set when a flight's permit was refused before it sent anything.
nonisolated final class PluginDispatchRefusal: @unchecked Sendable {
    private let lock = NSLock()
    private var refused = false
    func note() { lock.withLock { refused = true } }
    var wasRefused: Bool { lock.withLock { refused } }
}

extension PluginDeliveryGate {
    /// The coordinator (or runtime) that delivers for `owner` is running (`true`) or suspended, restore-blocked
    /// or torn down (`false`). While inactive, a flight of that owner that has not yet dispatched is
    /// refused at its permit and stays queued; a flight that already dispatched is never interrupted.
    /// Everything is active by default.
    nonisolated func setDispatchActive(_ active: Bool, for owner: PluginDeliveryOwner) {
        dispatches.setActive(active, for: owner)
    }

    /// Whether any request of this flight was ever permitted, so it may have transmitted something.
    nonisolated func hasDispatched(lease: PluginDeliveryLease) -> Bool {
        dispatches.isPermitted(lease.token)
    }

    /// The permit closure a lane hands its transport. A refusal made before the flight dispatched anything
    /// is noted in `refusal`, so the lane can settle it as a definitive cancel instead of the failure the
    /// guest reports when a host call is refused. A refusal after a dispatch is not noted: that flight
    /// may have sent, and its outcome comes from the transport.
    nonisolated func dispatchPermit(for lease: PluginDeliveryLease,
                                    refusal: PluginDispatchRefusal) -> @Sendable () throws -> Void {
        { [self] in
            guard permitsDispatch(lease: lease) else {
                if !hasDispatched(lease: lease) { refusal.note() }
                throw CancellationError()
            }
        }
    }

    /// Install alongside the transport's origin/trust validator. A reservation is not permission
    /// to start more requests after Match closes its entry or a scope/consent changes.
    /// A false result cancels unsent work; it does NOT prove previously sent work rolled back.
    /// A true result records that the flight may transmit, so Match awaits it instead of cancelling it.
    nonisolated func permitsDispatch(lease: PluginDeliveryLease) -> Bool {
        dispatches.permit(lease.token, owner: lease.owner) { currentForDispatch(lease) }
    }

    private nonisolated func currentForDispatch(_ lease: PluginDeliveryLease) -> Bool {
        (try? dbPool.read { db in
            guard try PluginCompletionScope.serverScope(pluginID: lease.pluginID, in: db) == lease.scope,
                  try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM pluginDeliveryLease WHERE token = ? AND pluginId = ?
                        AND serverScopeId = ? AND resourceKey = ? AND owner = ? AND epoch = ?
                        AND entryGeneration = ? AND state = 'active')
                    """, arguments: [lease.token, lease.pluginID, lease.scope.serverScopeId, lease.resourceKey,
                                     lease.owner.rawValue, lease.scope.epoch, lease.entryGeneration]) == true else { return false }
            if let entry = lease.entry {
                let context = PluginDeliveryContext(entry: entry, canonicalMediaID: "", scope: lease.scope)
                guard let row = try PluginSyncStore.entryRow(context, in: db),
                      row["generation"] as Int64 == lease.entryGeneration, row["mode"] as String == "active" else { return false }
                if lease.owner == .sync {
                    let allowed = try PluginSyncStore.effectiveTopics(lease.authorization, context: context, inbound: false, in: db)
                    let topics = try String.fetchAll(db, sql: "SELECT DISTINCT topic FROM pluginSyncOutbox WHERE claimToken = ?",
                                                     arguments: [lease.token])
                    return !topics.isEmpty && topics.allSatisfy { raw in
                        PluginSyncTopic(rawValue: raw).map { allowed.contains($0) } ?? false
                    }
                }
            }
            return true
        }) ?? false
    }
}
