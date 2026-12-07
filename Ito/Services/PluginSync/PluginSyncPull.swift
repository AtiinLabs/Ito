import Foundation
import GRDB
import ito_runner

nonisolated struct PluginSyncPullResult: Equatable, Sendable {
    var report = PluginSyncMergeReport()
    var pages = 0
    /// True when pagination ended cleanly and the plugin's watermark was stored. A partial run is never complete.
    var complete = false
}

/// Fresh, complete, paginated reads. A repeated cursor, an empty cursor or the page cap fails closed.
nonisolated enum PluginSyncPaginator {
    static let maximumPages = 256

    /// Calls `page` for each successful response in order and returns the final response's watermark.
    static func read(
        start: SyncPullRequest,
        fetch: (SyncPullRequest) async throws -> SyncPullResponse?,
        page: (SyncPullResponse) async throws -> Void
    ) async throws -> (pages: Int, watermark: String?) {
        var request = start
        var seen = Set<String>()
        var pages = 0
        while true {
            try Task.checkCancellation()
            guard let response = try await fetch(request) else { throw PluginSyncServiceError.unsupported }
            pages += 1
            guard pages <= maximumPages else { throw PluginSyncServiceError.paginationFailed }
            try await page(response)
            guard let next = response.nextCursor else { return (pages, response.watermark) }
            guard !next.isEmpty, next != request.cursor, seen.insert(next).inserted else {
                throw PluginSyncServiceError.paginationFailed
            }
            request.cursor = next
        }
    }
}

nonisolated enum PluginSyncWire {
    static func topics(_ topics: Set<PluginSyncTopic>) -> [SyncTopic] {
        PluginSyncTopic.allCases.filter { topics.contains($0) }.map { topic in
            switch topic {
            case .library: return .library
            case .categories: return .categories
            case .read: return .readState
            case .page: return .pageProgress
            case .bookmark: return .bookmarks
            }
        }
    }

    static func libraryContext(pluginID: String, scope: PluginServerScope) -> PluginDeliveryContext {
        PluginDeliveryContext(entry: .init(pluginID: pluginID, mediaKind: .manga, mediaKey: ""),
                              canonicalMediaID: "", scope: scope)
    }

    /// The watermark only vouches for the topics it was read with. Keying it by the approved inbound
    /// topic mask means a newly approved topic starts from no watermark and backfills in full, while a
    /// mask seen before resumes from its own still-valid watermark.
    static func cursorKey(library: Bool, kind: PluginCompletionKind? = nil, key: String = "",
                          topics: Set<PluginSyncTopic>) -> String {
        let mask = topics.reduce(0) { $0 | $1.approvalBit }
        return (library ? "library" : "entry:\(kind?.rawValue ?? ""):\(key)") + "#\(mask)"
    }
}

/// Inbound merge: captures per-entry fences before each request, applies only successful pages after it,
/// and stores a watermark only when pagination completed. It owns no tracker, completion or outbound
/// dependency, so an import can never be sent anywhere.
nonisolated final class PluginSyncPullService: Sendable {
    private let dbPool: DatabasePool
    private let transport: any PluginSyncTransport
    private let authorizations: any PluginSyncAuthorizing
    private let authority: any PluginSyncBindingAuthority
    private let now: @Sendable () -> Date
    /// Told after a merge changed a series so the observable managers can reload. Never triggers delivery.
    private let didMerge: @Sendable (MediaIdentity) -> Void

    init(dbPool: DatabasePool, transport: any PluginSyncTransport, authorizations: any PluginSyncAuthorizing,
         authority: any PluginSyncBindingAuthority, now: @escaping @Sendable () -> Date,
         didMerge: @escaping @Sendable (MediaIdentity) -> Void) {
        self.dbPool = dbPool
        self.transport = transport
        self.authorizations = authorizations
        self.authority = authority
        self.now = now
        self.didMerge = didMerge
    }

    // MARK: - Entry

    func pullEntry(media: MediaIdentity, mediaKey: String,
                   purpose: NetworkOperationContext.Purpose = .seriesMetadata) async throws -> PluginSyncPullResult {
        guard let authorization = try await authorizations.authorization(pluginID: media.pluginId),
              let support = authorizations.cachedSupport(pluginID: media.pluginId),
              support.pullScopes.contains(.entry),
              let kind = PluginCompletionKind(rawValue: media.mediaKind.rawValue) else {
            throw PluginSyncServiceError.notAuthorized
        }
        let binding = authorization.binding
        let started = try await dbPool.read { db -> (PluginDeliveryContext, PluginInboundFence?, Set<PluginSyncTopic>, String, String?)? in
            guard let context = try PluginSyncStore.captureContext(media: media, mediaKey: mediaKey, in: db) else { return nil }
            let topics = try PluginSyncStore.effectiveTopics(authorization, context: context, inbound: true, in: db)
            guard !topics.isEmpty else { return nil }
            let key = PluginSyncWire.cursorKey(library: false, kind: kind, key: mediaKey, topics: topics)
            // A user-forced refresh reads everything again.
            let stored: String? = try purpose == .manualCatalogRefresh
                ? nil : PluginSyncStore.cursor(pluginID: media.pluginId, scope: context.scope, key: key, in: db)
            return (context, try PluginSyncStore.captureInbound(context: context, authorization: authorization, in: db),
                    topics, key, stored)
        }
        guard let (context, fence, topics, key, watermark) = started else { throw PluginSyncServiceError.unboundEntry }
        let request = SyncPullRequest(
            nowMs: PluginSyncLocalState.milliseconds(now()), scope: .entry,
            entry: EntryRef(kind: PluginSyncLocalState.wireKind(kind), key: mediaKey),
            topics: PluginSyncWire.topics(topics), limit: 200, watermark: watermark)
        var result = PluginSyncPullResult()
        let outcome = try await PluginSyncPaginator.read(
            start: request,
            fetch: { try await self.transport.pull($0, binding: binding, purpose: purpose, permit: { try self.authority.checkBinding(binding) }) },
            page: { response in
                // Only the requested entry may be applied from an entry-scope answer.
                let own = response.entries.filter { $0.entry.key == mediaKey && PluginSyncMerge.wireKind($0.entry.kind) == kind }
                result.report.ignoredEntries += response.entries.count - own.count
                for entry in own {
                    let fences = fence.map { [PluginSyncEntryID(kind: kind, key: mediaKey): $0] } ?? [:]
                    result.report.formUnion(try await self.apply(entry, pluginID: media.pluginId, scope: context.scope,
                        authorization: authorization, fences: fences, topics: topics))
                }
            })
        result.pages = outcome.pages
        try await finish(watermark: outcome.watermark, pluginID: media.pluginId, scope: context.scope, key: key,
                         binding: binding, result: &result)
        return result
    }

    // MARK: - Library

    func pullLibrary(pluginID: String,
                     purpose: NetworkOperationContext.Purpose = .automaticLibraryUpdate) async throws -> PluginSyncPullResult {
        guard let authorization = try await authorizations.authorization(pluginID: pluginID),
              let support = authorizations.cachedSupport(pluginID: pluginID),
              support.pullScopes.contains(.library) else { throw PluginSyncServiceError.notAuthorized }
        let binding = authorization.binding
        let scope = binding.scope
        let (topics, key, watermark) = try await dbPool.read { db -> (Set<PluginSyncTopic>, String, String?) in
            let context = PluginSyncWire.libraryContext(pluginID: pluginID, scope: scope)
            let topics = try PluginSyncStore.effectiveTopics(authorization, context: context, inbound: true, in: db)
            let key = PluginSyncWire.cursorKey(library: true, topics: topics)
            // A user-forced refresh reads everything again.
            let stored: String? = try purpose == .manualCatalogRefresh
                ? nil : PluginSyncStore.cursor(pluginID: pluginID, scope: scope, key: key, in: db)
            return (topics, key, stored)
        }
        guard !topics.isEmpty else { throw PluginSyncServiceError.notAuthorized }
        var result = PluginSyncPullResult()
        let request = SyncPullRequest(nowMs: PluginSyncLocalState.milliseconds(now()), scope: .library,
                                      topics: PluginSyncWire.topics(topics), limit: 200, watermark: watermark)
        let box = FenceBox()
        let outcome = try await PluginSyncPaginator.read(
            start: request,
            fetch: { request in
                // Fences are captured before each request so a local edit made while it runs is detected.
                box.value = try await self.captureFences(pluginID: pluginID, scope: scope, authorization: authorization)
                return try await self.transport.pull(request, binding: binding, purpose: purpose,
                                                     permit: { try self.authority.checkBinding(binding) })
            },
            page: { response in
                let fences = box.value
                for entry in response.entries {
                    result.report.formUnion(try await self.apply(entry, pluginID: pluginID, scope: scope,
                        authorization: authorization, fences: fences, topics: topics))
                }
            })
        result.pages = outcome.pages
        try await finish(watermark: outcome.watermark, pluginID: pluginID, scope: scope, key: key,
                         binding: binding, result: &result)
        return result
    }

    // MARK: - Shared

    private func finish(watermark: String?, pluginID: String, scope: PluginServerScope, key: String,
                        binding: PluginOriginBinding, result: inout PluginSyncPullResult) async throws {
        // A complete run must still be under the binding it started with before it is recorded.
        try authority.checkBinding(binding)
        result.complete = true
        guard let watermark else { return }
        let now = now()
        try await dbPool.write { db in
            try PluginSyncStore.saveCursor(pluginID: pluginID, scope: scope, key: key, watermark: watermark, now: now, in: db)
        }
    }

    private func captureFences(pluginID: String, scope: PluginServerScope,
                               authorization: PluginSyncAuthorization) async throws -> [PluginSyncEntryID: PluginInboundFence] {
        try await dbPool.read { db in
            var fences: [PluginSyncEntryID: PluginInboundFence] = [:]
            let rows = try Row.fetchAll(db, sql: """
                SELECT mediaKind, mediaKey, canonicalMediaId FROM pluginSyncEntryBinding
                WHERE pluginId = ? AND serverScopeId = ? AND unitKey = ''
                """, arguments: [pluginID, scope.serverScopeId])
            for row in rows {
                guard let kind = PluginCompletionKind(rawValue: row["mediaKind"]) else { continue }
                let key: String = row["mediaKey"]
                let context = PluginDeliveryContext(entry: .init(pluginID: pluginID, mediaKind: kind, mediaKey: key),
                                                    canonicalMediaID: row["canonicalMediaId"], scope: scope)
                if let fence = try PluginSyncStore.captureInbound(context: context, authorization: authorization, in: db) {
                    fences[PluginSyncEntryID(kind: kind, key: key)] = fence
                }
            }
            return fences
        }
    }

    /// One remote entry in one transaction. Bound series need a fence captured before the request; a
    /// missing fence means local work was pending, in flight or blocked, and local intent wins.
    func apply(_ remote: RemoteEntryState, pluginID: String, scope: PluginServerScope,
               authorization: PluginSyncAuthorization, fences: [PluginSyncEntryID: PluginInboundFence],
               topics: Set<PluginSyncTopic>) async throws -> PluginSyncMergeReport {
        guard let kind = PluginSyncMerge.wireKind(remote.entry.kind) else {
            var report = PluginSyncMergeReport()
            report.ignoredEntries = 1
            return report
        }
        let now = now()
        let id = PluginSyncEntryID(kind: kind, key: remote.entry.key)
        let fence = fences[id]
        let (report, merged) = try await dbPool.write { db -> (PluginSyncMergeReport, MediaIdentity?) in
            var report = PluginSyncMergeReport()
            let canonical = try String.fetchOne(db, sql: """
                SELECT canonicalMediaId FROM pluginSyncEntryBinding WHERE pluginId = ? AND serverScopeId = ?
                    AND mediaKind = ? AND mediaKey = ? AND unitKey = ''
                """, arguments: [pluginID, scope.serverScopeId, kind.rawValue, remote.entry.key])
            let mediaKind = PluginSyncMerge.mediaKind(kind)
            if let canonical {
                let media = MediaIdentity(pluginId: pluginID, canonicalMediaId: canonical, mediaKind: mediaKind)
                let context = PluginDeliveryContext(entry: .init(pluginID: pluginID, mediaKind: kind, mediaKey: remote.entry.key),
                                                    canonicalMediaID: canonical, scope: scope)
                if let item = try PluginSyncLocalState.item(media: media, in: db) {
                    guard let fence else { report.deferredEntries += 1; return (report, nil) }
                    let applied = try PluginSyncStore.applyInbound(fence, topics: topics, in: db) { db in
                        report = try PluginSyncMerge.merge(remote: remote, context: context, item: item,
                                                           topics: topics, now: now, in: db)
                    }
                    if !applied { report = PluginSyncMergeReport(); report.deferredEntries = 1; return (report, nil) }
                    return (report, report.changedAnything ? media : nil)
                }
            } else if try PluginSyncLocalState.item(
                media: MediaIdentity(pluginId: pluginID, itemId: remote.entry.key, mediaKind: mediaKind), in: db) != nil {
                // The key matches a saved series only by equality: never relinked automatically.
                report.unboundEntries = 1
                return (report, nil)
            }
            guard let (context, item) = try PluginSyncMerge.addMissingEntry(
                remote: remote, kind: kind, pluginID: pluginID, scope: scope, authorization: authorization,
                now: now, in: db) else { return (report, nil) }
            report.libraryAdded = 1
            report.formUnion(try PluginSyncMerge.merge(remote: remote, context: context, item: item,
                                                       topics: topics, now: now, in: db))
            return (report, try PluginSyncLocalState.media(context))
        }
        if let merged { didMerge(merged) }
        return report
    }
}

nonisolated struct PluginSyncEntryID: Hashable, Sendable {
    let kind: PluginCompletionKind
    let key: String
}

nonisolated final class FenceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [PluginSyncEntryID: PluginInboundFence] = [:]
    var value: [PluginSyncEntryID: PluginInboundFence] {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Coalesces and rate-limits the automatic pulls. Not an authority: durable fences decide correctness,
/// this only avoids redundant server traffic. An explicit user action bypasses the interval.
actor PluginSyncPullScheduler {
    private var inflight: [String: Task<PluginSyncPullResult, Error>] = [:]
    private var lastStarted: [String: Date] = [:]

    func run(key: String, minimumInterval: TimeInterval, now: Date, force: Bool,
             work: @escaping @Sendable () async throws -> PluginSyncPullResult) async throws -> PluginSyncPullResult? {
        if let running = inflight[key] { return try await running.value }
        if !force, let last = lastStarted[key], now.timeIntervalSince(last) < minimumInterval { return nil }
        lastStarted[key] = now
        let task = Task { try await work() }
        inflight[key] = task
        defer { inflight[key] = nil }
        return try await task.value
    }
}
