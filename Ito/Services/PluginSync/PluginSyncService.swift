import Foundation
import GRDB
import ito_runner

/// Where one series stands for the "send read state to server" row. Read-only; never a capture or write.
nonisolated enum PluginSyncEntryStatus: Equatable, Sendable {
    /// No current consented server binding with sync support.
    case notConnected
    /// The series is not tied to the current server.
    case notBound
    case readTopicNotApproved
    case upToDate
    case pending(Int)
    case paused(Set<PluginCompletionPauseReason>)
    /// An earlier change may or may not have reached the server.
    case blockedUnknown
}

nonisolated struct PluginSyncRunResult: Equatable, Sendable {
    /// Nil when no inbound topic is approved and supported.
    let pull: PluginSyncPullResult?
    let queued: Int
    let paused: Int
    let blockedUnknown: Int
    let pauseReasons: Set<PluginCompletionPauseReason>
}

/// What the app and runtime wire to UI triggers. Every method is a real operation over the shared gate,
/// stores and authority; there is no no-op conformer.
nonisolated protocol PluginSyncServing: Sendable {
    /// Coalesced wake of outbound delivery after a committed local write.
    func wake()
    /// Details opened: a rate-limited entry pull. Nil when throttled, unauthorized or the series is unbound.
    func entryOpened(media: MediaIdentity, mediaKey: String) async throws -> PluginSyncPullResult?
    /// A library update finished: a rate-limited library pull. Nil when throttled or unauthorized.
    func libraryUpdated(pluginID: String) async throws -> PluginSyncPullResult?
    @discardableResult func manualSync(pluginID: String) async throws -> PluginSyncRunResult
    func pullEntry(media: MediaIdentity, mediaKey: String) async throws -> PluginSyncPullResult
    func pullLibrary(pluginID: String) async throws -> PluginSyncPullResult
    func matchServerState(media: MediaIdentity, mediaKey: String, topics: Set<PluginSyncTopic>) async throws -> PluginMatchResult
    /// Reader close: release the persisted page debounce so the last position is sent without a timer.
    func flushPageProgress(media: MediaIdentity, mediaKey: String) async throws
    /// Ties a series just loaded from the current server (and its verified chapter keys) to this server scope.
    /// The caller must have read the series from the current server; key equality alone never relinks.
    func bindVerifiedEntry(media: MediaIdentity, mediaKey: String, chapterKeys: [String]) async throws
    func entryStatus(media: MediaIdentity, mediaKey: String) async throws -> PluginSyncEntryStatus
    func boundDeliveryContext(media: MediaIdentity, mediaKey: String) async throws -> PluginDeliveryContext?
}

nonisolated final class PluginSyncService: PluginSyncServing, Sendable {
    static let entryPullInterval: TimeInterval = 120
    static let libraryPullInterval: TimeInterval = 900

    let dbPool: DatabasePool
    let gate: PluginDeliveryGate
    let transport: any PluginSyncTransport
    let authorizations: any PluginSyncAuthorizing
    let authority: any PluginSyncBindingAuthority
    let store: PluginSyncStore
    let now: @Sendable () -> Date
    let pull: PluginSyncPullService
    let match: PluginSyncMatchService
    private let scheduler = PluginSyncPullScheduler()
    private let wakeDelivery: @Sendable () -> Void

    /// `wake` runs outbound delivery (the coordinator's `wake`, hopped to the main actor by the caller).
    /// `didMerge` lets observable managers reload after an inbound merge; it never triggers delivery.
    init(dbPool: DatabasePool, gate: PluginDeliveryGate, transport: any PluginSyncTransport,
         authorizations: any PluginSyncAuthorizing, authority: any PluginSyncBindingAuthority,
         store: PluginSyncStore, now: @escaping @Sendable () -> Date = Date.init,
         wake: @escaping @Sendable () -> Void, didMerge: @escaping @Sendable (MediaIdentity) -> Void) {
        self.dbPool = dbPool
        self.gate = gate
        self.transport = transport
        self.authorizations = authorizations
        self.authority = authority
        self.store = store
        self.now = now
        wakeDelivery = wake
        pull = PluginSyncPullService(dbPool: dbPool, transport: transport, authorizations: authorizations,
                                     authority: authority, now: now, didMerge: didMerge)
        match = PluginSyncMatchService(dbPool: dbPool, gate: gate, transport: transport, authorizations: authorizations,
                                       authority: authority, now: now, didMerge: didMerge)
    }

    func wake() { wakeDelivery() }

    // MARK: - Triggers

    func entryOpened(media: MediaIdentity, mediaKey: String) async throws -> PluginSyncPullResult? {
        let key = "entry:\(media.pluginId):\(media.mediaKind.rawValue):\(media.canonicalMediaId)"
        return try await throttled(key, Self.entryPullInterval, force: false) {
            try await self.pull.pullEntry(media: media, mediaKey: mediaKey)
        }
    }

    func libraryUpdated(pluginID: String) async throws -> PluginSyncPullResult? {
        try await throttled("library:\(pluginID)", Self.libraryPullInterval, force: false) {
            try await self.pull.pullLibrary(pluginID: pluginID)
        }
    }

    @discardableResult
    func manualSync(pluginID: String) async throws -> PluginSyncRunResult {
        guard let authorization = try await authorizations.authorization(pluginID: pluginID) else {
            throw PluginSyncServiceError.notAuthorized
        }
        // Queued outbound work goes first through the shared gate; the pull then merges additively.
        wakeDelivery()
        let scope = authorization.binding.scope
        let inbound = try await dbPool.read { db in
            try PluginSyncStore.effectiveTopics(authorization, context: PluginSyncWire.libraryContext(pluginID: pluginID, scope: scope),
                                                inbound: true, in: db)
        }
        var result: PluginSyncPullResult?
        if !inbound.isEmpty, authorizations.cachedSupport(pluginID: pluginID)?.pullScopes.contains(.library) == true {
            result = try await throttled("library:\(pluginID)", 0, force: true) {
                try await self.pull.pullLibrary(pluginID: pluginID, purpose: .manualCatalogRefresh)
            }
        }
        let summary = try await store.summaries().first { $0.pluginID == pluginID }
        return PluginSyncRunResult(pull: result, queued: summary?.pendingCount ?? 0, paused: summary?.pausedCount ?? 0,
                                   blockedUnknown: summary?.blockedUnknownCount ?? 0,
                                   pauseReasons: summary?.pauseReasons ?? [])
    }

    private func throttled(_ key: String, _ interval: TimeInterval, force: Bool,
                           work: @escaping @Sendable () async throws -> PluginSyncPullResult) async throws -> PluginSyncPullResult? {
        do {
            return try await scheduler.run(key: key, minimumInterval: interval, now: now(), force: force, work: work)
        } catch PluginSyncServiceError.notAuthorized where !force {
            // Not consented or not approved is a normal state for an automatic trigger, not a failure.
            return nil
        } catch PluginSyncServiceError.unboundEntry where !force {
            return nil
        }
    }

    // MARK: - Direct operations

    func pullEntry(media: MediaIdentity, mediaKey: String) async throws -> PluginSyncPullResult {
        try await pull.pullEntry(media: media, mediaKey: mediaKey, purpose: .manualCatalogRefresh)
    }

    func pullLibrary(pluginID: String) async throws -> PluginSyncPullResult {
        try await pull.pullLibrary(pluginID: pluginID, purpose: .manualCatalogRefresh)
    }

    func matchServerState(media: MediaIdentity, mediaKey: String, topics: Set<PluginSyncTopic>) async throws -> PluginMatchResult {
        try await match.match(media: media, mediaKey: mediaKey, topics: topics)
    }

    func flushPageProgress(media: MediaIdentity, mediaKey: String) async throws {
        let at = now()
        try await dbPool.write { db in
            guard let context = try PluginSyncStore.captureContext(media: media, mediaKey: mediaKey, in: db) else { return }
            try PluginSyncStore.flushPages(context: context, now: at, in: db)
        }
        wakeDelivery()
    }

    func bindVerifiedEntry(media: MediaIdentity, mediaKey: String, chapterKeys: [String]) async throws {
        let binding = try authority.captureBinding(pluginID: media.pluginId, use: .sync)
        guard let kind = PluginCompletionKind(rawValue: media.mediaKind.rawValue) else { throw PluginSyncServiceError.notAuthorized }
        let context = PluginDeliveryContext(entry: .init(pluginID: media.pluginId, mediaKind: kind, mediaKey: mediaKey),
                                            canonicalMediaID: media.canonicalMediaId, scope: binding.scope)
        let at = now()
        try await dbPool.write { db in
            try PluginSyncStore.bindEntry(context: context, unitKeys: chapterKeys, now: at, in: db)
        }
    }

    func boundDeliveryContext(media: MediaIdentity, mediaKey: String) async throws -> PluginDeliveryContext? {
        try await dbPool.read { db in try PluginSyncStore.captureContext(media: media, mediaKey: mediaKey, in: db) }
    }

    func entryStatus(media: MediaIdentity, mediaKey: String) async throws -> PluginSyncEntryStatus {
        let authorization = authorizations.cachedAuthorization(pluginID: media.pluginId)
        return try await dbPool.read { db in
            guard let authorization else { return .notConnected }
            guard let context = try PluginSyncStore.captureContext(media: media, mediaKey: mediaKey, in: db),
                  context.scope == authorization.binding.scope else { return .notBound }
            guard try PluginSyncStore.effectiveTopics(authorization, context: context, inbound: false, in: db)
                .contains(.read) else { return .readTopicNotApproved }
            if let row = try PluginSyncStore.entryRow(context, in: db), row["mode"] as String == "blockedUnknown" {
                return .blockedUnknown
            }
            let sync = try PluginSyncIntent.fetchAll(db, sql: """
                SELECT * FROM pluginSyncOutbox WHERE pluginId = ? AND serverScopeId = ? AND mediaKind = ?
                    AND mediaKey = ? AND topic = 'read'
                """, arguments: PluginSyncStore.entryArguments(context))
            let completion = try PluginCompletionIntent.fetchAll(db, sql: """
                SELECT * FROM pluginCompletionOutbox WHERE pluginId = ? AND serverScopeId = ? AND kind = ? AND mediaKey = ?
                """, arguments: PluginSyncStore.entryArguments(context))
            var reasons = Set<PluginCompletionPauseReason>()
            var pending = 0
            for status in sync.map({ ($0.status, $0.pauseReason) }) + completion.map({ ($0.status, $0.pauseReason) }) {
                if status.0 == .paused { if let reason = status.1 { reasons.insert(reason) } } else { pending += 1 }
            }
            if !reasons.isEmpty { return .paused(reasons) }
            return pending > 0 ? .pending(pending) : .upToDate
        }
    }
}
