import Foundation
import GRDB
import ito_runner

/// One claimed marker and what to send for it. A marker is a dirty flag: the event is built from local
/// truth at delivery time, so a stale payload cannot exist. `event == nil` means local truth already
/// matches the server (or nothing can be said), and the marker is retired without a request.
nonisolated struct PluginSyncPushItem: Sendable {
    let row: PluginSyncIntent
    let event: SyncEvent?
    let baselines: [PluginSyncBaselineValue]
}

nonisolated struct PluginSyncPushPlan: Sendable {
    let items: [PluginSyncPushItem]

    var envelopes: [SyncEventEnvelope] {
        items.compactMap { item in item.event.map { SyncEventEnvelope(id: UInt64(item.row.id), event: $0) } }
    }

    /// Reads local truth in one read transaction. Per-row immutable identity comes from the claim.
    static func build(rows: [PluginSyncIntent], context: PluginDeliveryContext, support: PluginSyncSupport,
                      in db: Database) throws -> PluginSyncPushPlan {
        let media = try PluginSyncLocalState.media(context)
        let item = try PluginSyncLocalState.item(media: media, in: db)
        let catalog = Dictionary(PluginSyncLocalState.chapters(item: item).map { ($0.key, $0) },
                                 uniquingKeysWith: { first, _ in first })
        func chapter(_ key: String) -> ChapterRef { catalog[key] ?? ChapterRef(key: key) }
        var items: [PluginSyncPushItem] = []
        for row in rows {
            let created = PluginSyncLocalState.milliseconds(row.createdAt)
            switch row.topic {
            case .library:
                let desired: Int64 = item == nil ? 0 : 1
                let baseline = try PluginSyncStore.baseline(context: context, unitKey: "", field: .library, in: db)
                let event: SyncEvent? = baseline == desired ? nil
                    : (desired == 1 ? .libraryAdded(atMs: created) : .libraryRemoved(atMs: created))
                items.append(.init(row: row, event: event, baselines: [.init(unitKey: "", field: .library, value: desired)]))
            case .categories:
                guard support.remoteCategories, let item else {
                    items.append(.init(row: row, event: nil, baselines: []))
                    continue
                }
                let mappings = try PluginCategoryMappingStore.boundMappings(
                    pluginId: media.pluginId, serverScopeId: context.scope.serverScopeId, in: db)
                let linked = Set(try ItemCategoryLink.filter(Column("itemId") == item.id).fetchAll(db).map(\.categoryId))
                let names = Dictionary(uniqueKeysWithValues: try LibraryCategory.fetchAll(db).map { ($0.id, $0.name) })
                // M = every mapped remote id, D = those whose Ito category holds this series. The plugin
                // adds D - R, removes (R ∩ M) - D, and preserves everything it does not manage.
                var seen = Set<String>()
                let managed = mappings.map(\.remoteCategoryId).filter { seen.insert($0).inserted }
                let desired = mappings.filter { linked.contains($0.itoCategoryId) }.map {
                    EventCategory(itoName: names[$0.itoCategoryId] ?? "", remoteId: $0.remoteCategoryId)
                }
                items.append(.init(row: row, event: .categoriesChanged(categories: desired, managedRemoteIds: managed),
                                   baselines: []))
            case .read:
                guard let read = row.requestedRead, let origin = row.readOrigin else {
                    items.append(.init(row: row, event: nil, baselines: []))
                    continue
                }
                let marked = try PluginSyncLocalState.readRecord(media: media, key: row.unitKey, in: db)?.markedAt
                let at = PluginSyncLocalState.milliseconds(read ? (marked ?? row.createdAt) : row.createdAt)
                let wire: ReadOrigin = origin == .manual ? .manual : .markPrevious
                items.append(.init(row: row, event: .chapterRead(chapter: chapter(row.unitKey), read: read,
                                                                  atMs: at, origin: wire), baselines: []))
            case .page:
                // Never for a completed chapter, and never below what the server is known to hold.
                guard context.entry.mediaKind == .manga,
                      !(try PluginSyncLocalState.isRead(media: media, key: row.unitKey, in: db)),
                      let page = try PluginSyncLocalState.page(media: media, chapterKey: row.unitKey, in: db),
                      page <= Int64(UInt32.max) else {
                    items.append(.init(row: row, event: nil, baselines: []))
                    continue
                }
                let known = try PluginSyncStore.baseline(context: context, unitKey: row.unitKey, field: .page, in: db)
                if let known, page <= known {
                    items.append(.init(row: row, event: nil, baselines: []))
                    continue
                }
                let updated = try PluginSyncLocalState.progress(media: media, in: db)?.updatedAt
                items.append(.init(row: row, event: .pageProgress(
                    chapter: chapter(row.unitKey), page: UInt32(page), pageCount: nil,
                    atMs: PluginSyncLocalState.milliseconds(updated ?? row.createdAt)),
                    baselines: [.init(unitKey: row.unitKey, field: .page, value: page)]))
            case .bookmark:
                let id = ChapterBookmarkID(media: media, chapterKey: row.unitKey)
                let bookmarked = try ChapterBookmarkStore.isBookmarked(id, in: db)
                items.append(.init(row: row, event: .bookmark(chapter: chapter(row.unitKey), bookmarked: bookmarked,
                                                              atMs: created),
                                   baselines: [.init(unitKey: row.unitKey, field: .bookmark, value: bookmarked ? 1 : 0)]))
            }
        }
        return .init(items: items)
    }

    /// Maps the plugin's per-id results onto immutable per-row receipts. A missing id never counts as
    /// delivered, and a plugin that did not answer an id leaves that row paused rather than lost.
    func receipts(for response: SyncPushResponse) -> [PluginDeliveryReceipt] {
        let results = Dictionary(response.results.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return items.map { item in
            guard item.event != nil else { return .init(row: item.row.deliveryReference, outcome: .unsupported) }
            guard let result = results[UInt64(item.row.id)] else {
                return .init(row: item.row.deliveryReference, outcome: .paused(.sourceError, .sourceError))
            }
            switch result.outcome {
            case .ok, .alreadyApplied:
                return .init(row: item.row.deliveryReference, outcome: .acknowledged, baselines: item.baselines)
            case .unsupported:
                return .init(row: item.row.deliveryReference, outcome: .unsupported)
            case .error, .unknown:
                return .init(row: item.row.deliveryReference, outcome: Self.outcome(for: result.category))
            }
        }
    }

    func receipts(forFailure error: any Error) -> [PluginDeliveryReceipt] {
        let outcome = PluginDeliveryOutcomeMapper.outcome(forFailure: error)
        return items.map { .init(row: $0.row.deliveryReference, outcome: outcome) }
    }

    func receiptsForMissingExport() -> [PluginDeliveryReceipt] {
        items.map { .init(row: $0.row.deliveryReference, outcome: .paused(.incompatible, .incompatible)) }
    }

    private static func outcome(for category: ErrorCategoryWire?) -> PluginCompletionOutcome {
        switch category {
        case .needsSetup: return .paused(.configurationChanged, .configurationChanged)
        case .unauthorized: return .paused(.credentials, .credentials)
        case .network: return .retryable(.network)
        case .server: return .retryable(.server)
        case .notFound: return .paused(.missingRemote, .missingRemote)
        case .other, .unknown, nil: return .paused(.sourceError, .sourceError)
        }
    }
}

/// What a claimed delivery produced, ready for `PluginDeliveryGate.settle`.
nonisolated struct PluginSyncPushSettlement: Sendable {
    let receipts: [PluginDeliveryReceipt]
    let transport: PluginTransportSettlement
}

nonisolated final class PluginSyncPushExecutor: Sendable {
    private let dbPool: DatabasePool
    private let gate: PluginDeliveryGate
    private let transport: any PluginSyncTransport
    private let now: @Sendable () -> Date

    init(dbPool: DatabasePool, gate: PluginDeliveryGate, transport: any PluginSyncTransport,
         now: @escaping @Sendable () -> Date) {
        self.dbPool = dbPool
        self.gate = gate
        self.transport = transport
        self.now = now
    }

    func run(claim: PluginDeliveryClaim, context: PluginDeliveryContext, support: PluginSyncSupport,
             authorization: PluginSyncAuthorization) async -> PluginSyncPushSettlement {
        let rows = claim.sync
        let plan: PluginSyncPushPlan
        do {
            plan = try await dbPool.read { db in
                try PluginSyncPushPlan.build(rows: rows, context: context, support: support, in: db)
            }
        } catch {
            // Local truth could not be read, so nothing was sent.
            let outcome = PluginDeliveryOutcomeMapper.outcome(forFailure: error)
            return .init(receipts: rows.map { .init(row: $0.deliveryReference, outcome: outcome) },
                         transport: .definitive)
        }
        guard !plan.envelopes.isEmpty else {
            return .init(receipts: plan.receipts(for: SyncPushResponse(results: [])), transport: .definitive)
        }
        let request = SyncPushRequest(
            nowMs: PluginSyncLocalState.milliseconds(now()),
            entry: EntryRef(kind: PluginSyncLocalState.wireKind(context.entry.mediaKind), key: context.entry.mediaKey),
            events: plan.envelopes
        )
        let gate = gate
        let lease = claim.lease
        let transport = transport
        let binding = authorization.binding
        // A permit refused before anything was sent (suspend, restore, Match) ends the run as a cancel: the
        // guest reports its own network failure for a refused host call, and counting that as a failed
        // attempt would back the rows off or pause them for something that never reached the server.
        let refusal = PluginDispatchRefusal()
        let permit = gate.dispatchPermit(for: lease, refusal: refusal)
        let task = Task { await transport.push(request, binding: binding, permit: permit) }
        await gate.registerCancellation(lease: lease) { task.cancel() }
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        // Only a flight that never dispatched may be cancelled: if a later request was permitted (the owner
        // resumed) and sent, its outcome comes from the transport, never from the earlier refusal. The
        // ledger still holds the token here; settlement forgets it.
        if refusal.wasRefused, !gate.hasDispatched(lease: lease) {
            return .init(receipts: plan.items.map { .init(row: $0.row.deliveryReference, outcome: .cancelled) },
                         transport: .definitive)
        }
        if let failure = result.failure {
            return .init(receipts: plan.receipts(forFailure: failure), transport: result.transport)
        }
        guard let response = result.response else {
            return .init(receipts: plan.receiptsForMissingExport(), transport: result.transport)
        }
        return .init(receipts: plan.receipts(for: response), transport: result.transport)
    }
}
