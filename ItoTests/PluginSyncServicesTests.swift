import Foundation
import GRDB
import Testing
import ito_runner
@testable import Ito

// MARK: - Spies (observe the real services; nothing here replaces production logic)

/// The fixture's fixed clock. A deadline after it is never reached; its wait ends only by cancellation.
private nonisolated struct FixtureClockScheduler: PluginCompletionScheduling {
    let date: Date
    func now() -> Date { date }
    func sleep(until date: Date) async throws {
        try await Task.sleep(nanoseconds: .max)
    }
}

private nonisolated final class SyncSpyTransport: PluginSyncTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _pushes: [SyncPushRequest] = []
    private var _pulls: [SyncPullRequest] = []
    var onPush: @Sendable (SyncPushRequest) -> PluginSyncPushResult = { request in
        .init(response: SyncPushResponse(results: request.events.map { SyncEventResult(id: $0.id, outcome: .ok) }),
              failure: nil, transport: .definitive)
    }
    var onPull: @Sendable (SyncPullRequest) async throws -> SyncPullResponse? = { _ in SyncPullResponse(entries: []) }

    var pushes: [SyncPushRequest] { lock.withLock { _pushes } }
    var pulls: [SyncPullRequest] { lock.withLock { _pulls } }

    var infoValue: SyncInfo?
    /// Runs once the lane holds its lease and is about to push, before any permit check.
    var prePush: (@Sendable () async -> Void)?
    /// Behaves like the runner: a refused host call surfaces as the guest's own network failure.
    var enforcePermit = false
    /// Replaces the whole push: the script drives the permit itself and returns the transport's result.
    var pushScript: (@Sendable (@escaping @Sendable () throws -> Void) async -> PluginSyncPushResult)?
    func info(binding: PluginOriginBinding) async throws -> SyncInfo? { infoValue }
    func categories(binding: PluginOriginBinding) async throws -> [RemoteCategory]? { nil }

    func push(_ request: SyncPushRequest, binding: PluginOriginBinding,
              permit: @escaping @Sendable () throws -> Void) async -> PluginSyncPushResult {
        lock.withLock { _pushes.append(request) }
        if let prePush { await prePush() }
        if let pushScript { return await pushScript(permit) }
        if enforcePermit {
            do { try permit() } catch {
                return .init(response: nil, failure: URLError(.networkConnectionLost), transport: .definitive)
            }
        }
        return onPush(request)
    }

    func pull(_ request: SyncPullRequest, binding: PluginOriginBinding, purpose: NetworkOperationContext.Purpose,
              permit: @escaping @Sendable () throws -> Void) async throws -> SyncPullResponse? {
        lock.withLock { _pulls.append(request) }
        return try await onPull(request)
    }
}

private nonisolated final class SyncSpyAuthority: PluginSyncAuthorizing, PluginSyncBindingAuthority, @unchecked Sendable {
    private let lock = NSLock()
    private var current: PluginSyncAuthorization
    let support: PluginSyncSupport

    init(_ authorization: PluginSyncAuthorization, support: PluginSyncSupport) {
        current = authorization
        self.support = support
    }

    var authorizationValue: PluginSyncAuthorization {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    func authorization(pluginID: String) async throws -> PluginSyncAuthorization? { authorizationValue }
    func cachedAuthorization(pluginID: String) -> PluginSyncAuthorization? { authorizationValue }
    func cachedSupport(pluginID: String) -> PluginSyncSupport? { support }
    func captureBinding(pluginID: String, use: OriginUse) throws -> PluginOriginBinding { authorizationValue.binding }
    func checkBinding(_ binding: PluginOriginBinding) throws {
        guard authorizationValue.binding == binding else { throw PluginOriginError.staleBinding }
    }
}

private nonisolated final class SyncMergeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [MediaIdentity] = []
    func add(_ media: MediaIdentity) { lock.withLock { values.append(media) } }
    var media: [MediaIdentity] { lock.withLock { values } }
}

@MainActor
private final class SyncReachable: PluginCompletionConnectivityMonitoring {
    var isReachable: Bool { true }
    func start(onChange: @escaping @MainActor () -> Void) {}
    func stop() {}
}

private nonisolated final class SyncScriptedCompletion: PluginCompletionExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    let delivery: PluginCompletionDelivery
    init(_ delivery: PluginCompletionDelivery) { self.delivery = delivery }
    var calls: Int { lock.withLock { _calls } }
    func execute(intent: PluginCompletionIntent) async -> PluginCompletionOutcome { delivery.outcome }
    func executeDelivery(intent: PluginCompletionIntent,
                         permit: @escaping @Sendable () throws -> Void) async -> PluginCompletionDelivery {
        lock.withLock { _calls += 1 }
        return delivery
    }
}

// MARK: - Fixture

@MainActor
private final class SyncFixture {
    let database: TestDatabase
    let gate: PluginDeliveryGate
    let scope: PluginServerScope
    let media = MediaIdentity(pluginId: "synctest", canonicalMediaId: "series", mediaKind: .manga)
    let mediaKey = "remote-series"
    let context: PluginDeliveryContext
    let catalog = [ChapterRef(key: "c1", number: 1), ChapterRef(key: "c2", number: 2), ChapterRef(key: "c3", number: 3)]
    let transport = SyncSpyTransport()
    let authority: SyncSpyAuthority
    let builder: PluginSyncIntentBuilder
    let service: PluginSyncService
    let merges = SyncMergeLog()
    let support: PluginSyncSupport
    let authorization: PluginSyncAuthorization
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        let database = try TestDatabase()
        self.database = database
        let now = now
        let media = media
        let mediaKey = mediaKey
        let info = SyncInfo(pushTopics: [.library, .categories, .readState, .pageProgress, .bookmarks],
                            pullTopics: [.library, .readState, .pageProgress, .bookmarks],
                            pullScopes: [.entry, .library], kinds: [.manga], categories: .remote)
        let support = PluginSyncSupport(features: [.syncPush, .syncPull, .syncCategoriesScoped], info: info)
        self.support = support
        let values = try database.dbPool.write { db -> (PluginServerScope, PluginDeliveryContext, PluginSyncAuthorization) in
            let scope = try PluginCompletionScope.bindServer(pluginID: "synctest", serverIdentity: "https://server.test/a",
                                                             rotateAccountGeneration: false, in: db)
            let manga = Manga(key: mediaKey, title: "Series", chapters: [
                Chapter(key: "c1", chapter: 1), Chapter(key: "c2", chapter: 2), Chapter(key: "c3", chapter: 3)])
            try LibraryItem(id: "series", title: "Series", coverUrl: nil, pluginId: "synctest", isAnime: false,
                            pluginType: .manga, rawPayload: try JSONEncoder().encode(manga), anilistId: nil,
                            knownChapterCount: 3, knownChapterCountBasis: nil).insert(db)
            let context = PluginDeliveryContext(entry: .init(pluginID: "synctest", mediaKind: .manga, mediaKey: mediaKey),
                                                canonicalMediaID: media.canonicalMediaId, scope: scope)
            try PluginSyncStore.bindEntry(context: context, unitKeys: ["c1", "c2", "c3"], now: now, in: db)
            _ = try PluginSyncConfigurationStore.replace(.init(pluginId: "synctest", outbound: .supported, inbound: .supported),
                                                         now: now, in: db)
            try db.execute(sql: """
                INSERT INTO pluginOriginConsent(pluginId, serverScopeId, serverIdentity, accountGeneration,
                    usesMask, insecureAcknowledged, revision, approvedOutboundMask, approvedInboundMask)
                VALUES ('synctest', ?, ?, ?, 1, 0, 'consent', 31, 29)
                """, arguments: [scope.serverScopeId, scope.serverIdentity, scope.accountGeneration])
            let binding = PluginOriginBinding(pluginID: "synctest", scope: scope,
                                              base: try PluginServerBase.normalize("https://server.test/a"),
                                              consentRevision: "consent")
            return (scope, context, PluginSyncAuthorization(binding: binding, supportedOutbound: support.outbound,
                                                            supportedInbound: support.inbound))
        }
        scope = values.0
        context = values.1
        authorization = values.2
        authority = SyncSpyAuthority(values.2, support: support)
        let authority = authority
        builder = PluginSyncIntentBuilder(authorization: { _ in authority.authorizationValue }, wake: {})
        gate = PluginDeliveryGate(dbPool: database.dbPool)
        let merges = merges
        service = PluginSyncService(
            dbPool: database.dbPool, gate: gate, transport: transport, authorizations: authority, authority: authority,
            store: PluginSyncStore(dbPool: database.dbPool), now: { now }, wake: {}, didMerge: { merges.add($0) })
    }

    var executor: PluginSyncPushExecutor {
        let now = now
        return PluginSyncPushExecutor(dbPool: database.dbPool, gate: gate, transport: transport, now: { now })
    }

    func record(_ topic: PluginSyncTopic, unit: String = "", read: Bool? = nil,
                origin: PluginSyncReadOrigin? = nil) async throws -> Bool {
        let builder = builder
        let media = media
        let key = mediaKey
        let now = now
        return try await database.dbPool.write { db in
            try builder.record(media: media, mediaKey: key, topic: topic, unitKey: unit, requestedRead: read,
                               readOrigin: origin, now: now, in: db)
        }
    }

    func syncRows() async throws -> [PluginSyncIntent] {
        try await database.dbPool.read { db in
            try PluginSyncIntent.fetchAll(db, sql: "SELECT * FROM pluginSyncOutbox ORDER BY intentSequence")
        }
    }

    func completionRows() async throws -> [PluginCompletionIntent] {
        try await database.dbPool.read { db in
            try PluginCompletionIntent.fetchAll(db, sql: "SELECT * FROM pluginCompletionOutbox ORDER BY id")
        }
    }

    func readKeys() async throws -> Set<String> {
        let media = media
        return try await database.dbPool.read { db in
            Set(try ReadProgressKeyRecord.filter(Column("pluginId") == media.pluginId).fetchAll(db).map(\.chapterKey))
        }
    }

    func markRead(_ key: String) async throws {
        let media = media
        let now = now
        try await database.dbPool.write { db in
            try ReadProgressKeyRecord(pluginId: media.pluginId, canonicalMediaId: media.canonicalMediaId,
                mediaKind: media.mediaKind, chapterKey: key, markedAt: now, provenance: .runtime).save(db)
        }
    }

    func setPage(_ chapter: String, _ page: Double) async throws {
        let media = media
        let now = now
        try await database.dbPool.write { db in
            try MediaReadProgressRecord(pluginId: media.pluginId, canonicalMediaId: media.canonicalMediaId,
                mediaKind: media.mediaKind, lastReadChapterKey: chapter, updatedAt: now, provenance: .runtime,
                lastReadPosition: page, readerViewer: nil).save(db)
        }
    }

    func baseline(_ field: PluginSyncBaselineField, unit: String) async throws -> Int64? {
        let context = context
        return try await database.dbPool.read { db in
            try PluginSyncStore.baseline(context: context, unitKey: unit, field: field, in: db)
        }
    }

    func entryMode() async throws -> String? {
        let context = context
        return try await database.dbPool.read { db in try PluginSyncStore.entryRow(context, in: db)?["mode"] }
    }

    func claimSync(at date: Date? = nil) async throws -> PluginDeliveryClaim? {
        try await gate.claimNext(entry: context, expectedScope: scope, queue: .sync, now: date ?? now,
                                 authorization: authorization)
    }

    func remoteEntry(inLibrary: Bool? = true, chapters: [RemoteChapterState], key: String? = nil,
                     stub: RemoteEntryStub? = nil) -> RemoteEntryState {
        RemoteEntryState(entry: EntryRef(kind: .manga, key: key ?? mediaKey), stub: stub, inLibrary: inLibrary,
                         chapters: chapters, chaptersComplete: true)
    }
}

private func readEvents(_ request: SyncPushRequest) -> [(key: String, read: Bool, origin: ReadOrigin)] {
    request.events.compactMap { envelope in
        guard case .chapterRead(let chapter, let read, _, let origin) = envelope.event else { return nil }
        return (chapter.key, read, origin)
    }
}

// MARK: - Outbound

@MainActor
struct PluginSyncOutboundTests {
    @Test func explicitReadIntentsCoalesceAndAreSentInCatalogOrderWithOrigins() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        let progress = ReadProgressManager(dbPool: fixture.database.dbPool)
        progress.configureSync(intents: fixture.builder)
        let context = PluginCompletionContext(media: fixture.media, mediaKey: fixture.mediaKey,
                                              originatingEpoch: fixture.scope.epoch, serverScopeId: fixture.scope.serverScopeId)
        try await progress.setRead(true, context: context, chapterKey: "c3", knownChapters: fixture.catalog)
        try await progress.setRead(false, context: context, chapterKey: "c3", knownChapters: fixture.catalog)
        try await progress.markPreviousRead(context: context, before: "c3", orderedKnownChapters: fixture.catalog)

        let rows = try await fixture.syncRows()
        #expect(rows.map(\.unitKey) == ["c3", "c1", "c2"])
        #expect(rows[0].requestedRead == false)
        #expect(rows[1].readOrigin == .markPrevious)

        let claim = try #require(try await fixture.claimSync())
        let settlement = await fixture.executor.run(claim: claim, context: fixture.context, support: fixture.support,
                                                    authorization: fixture.authorization)
        #expect(fixture.transport.pushes.count == 1)
        let events = readEvents(try #require(fixture.transport.pushes.first))
        #expect(events.map(\.key) == ["c3", "c1", "c2"])
        #expect(events.map(\.read) == [false, true, true])
        #expect(events.map(\.origin) == [.manual, .markPrevious, .markPrevious])
        _ = try await fixture.gate.settle(lease: claim.lease, receipts: settlement.receipts,
                                          transport: settlement.transport, now: fixture.now)
        #expect(try await fixture.syncRows().isEmpty)
        #expect(try await fixture.baseline(.read, unit: "c1") == 1)
        #expect(try await fixture.baseline(.read, unit: "c3") == 0)
    }

    @Test func unreadOfAChapterReadOnlyByNumberChangesExactlyThatUpload() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        let media = fixture.media
        let now = fixture.now
        try await fixture.database.dbPool.write { db in
            try ReadProgressNumberRecord(pluginId: media.pluginId, canonicalMediaId: media.canonicalMediaId,
                mediaKind: media.mediaKind, chapterNumber: 2, markedAt: now, provenance: .runtime).save(db)
        }
        let progress = ReadProgressManager(dbPool: fixture.database.dbPool)
        progress.configureSync(intents: fixture.builder)
        let context = PluginCompletionContext(media: media, mediaKey: fixture.mediaKey,
                                              originatingEpoch: fixture.scope.epoch, serverScopeId: fixture.scope.serverScopeId)
        let uploads = [ChapterRef(key: "c2a", number: 2), ChapterRef(key: "c2b", number: 2)]
        try await progress.setRead(false, context: context, chapterKey: "c2a", knownChapters: uploads)
        #expect(try await fixture.readKeys() == ["c2b"])
        let numbers = try await fixture.database.dbPool.read { db in try ReadProgressNumberRecord.fetchAll(db) }
        #expect(numbers.isEmpty)
    }

    @Test func approvalNotStoredPreferenceDecidesWhatIsQueued() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        try await fixture.database.dbPool.write { db in
            try db.execute(sql: "UPDATE pluginOriginConsent SET approvedOutboundMask = 0 WHERE pluginId = 'synctest'")
        }
        let queued = try await fixture.record(.read, unit: "c1", read: true, origin: .manual)
        #expect(queued == false)
        #expect(try await fixture.syncRows().isEmpty)
        // The local edit is still revisioned, so an inbound fence can see it.
        let revision = try await fixture.database.dbPool.read { db in
            try PluginSyncStore.entryRow(fixture.context, in: db)?["localRevision"] as Int64?
        }
        #expect((revision ?? 0) > 0)
    }

    @Test func partialAcknowledgementsSettleEveryRowIndependently() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        try await fixture.setPage("c3", 2)
        let media = fixture.media
        let now = fixture.now
        try await fixture.database.dbPool.write { db in
            _ = try ChapterBookmarkStore.setLocal(ChapterBookmarkID(media: media, chapterKey: "c2"),
                                                  bookmarked: true, now: now, in: db)
        }
        _ = try await fixture.record(.read, unit: "c1", read: true, origin: .manual)
        _ = try await fixture.record(.bookmark, unit: "c2")
        _ = try await fixture.record(.page, unit: "c3")
        let rows = try await fixture.syncRows()
        let readID = UInt64(try #require(rows.first { $0.topic == .read }).id)
        let bookmarkID = UInt64(try #require(rows.first { $0.topic == .bookmark }).id)
        fixture.transport.onPush = { _ in
            // The page id is deliberately missing from the answer.
            .init(response: SyncPushResponse(results: [
                SyncEventResult(id: readID, outcome: .ok),
                SyncEventResult(id: bookmarkID, outcome: .error, category: .network)
            ]), failure: nil, transport: .definitive)
        }
        let claim = try #require(try await fixture.claimSync(at: fixture.now.addingTimeInterval(30)))
        let settlement = await fixture.executor.run(claim: claim, context: fixture.context, support: fixture.support,
                                                    authorization: fixture.authorization)
        let result = try await fixture.gate.settle(lease: claim.lease, receipts: settlement.receipts,
                                                   transport: settlement.transport, now: fixture.now.addingTimeInterval(30))
        #expect(result == .settled(acknowledged: 1, stale: 0))
        let remaining = try await fixture.syncRows()
        #expect(remaining.map(\.topic).sorted { $0.rawValue < $1.rawValue } == [.bookmark, .page])
        let bookmark = try #require(remaining.first { $0.topic == .bookmark })
        #expect(bookmark.status == .pending && bookmark.attemptCount == 1 && bookmark.lastErrorCategory == .network)
        #expect(bookmark.nextAttemptAt > fixture.now.addingTimeInterval(30))
        let page = try #require(remaining.first { $0.topic == .page })
        #expect(page.status == .paused && page.pauseReason == .sourceError)
        #expect(try await fixture.baseline(.read, unit: "c1") == 1)
        #expect(try await fixture.baseline(.bookmark, unit: "c2") == nil)
    }

    @Test func unknownTransportBlocksTheEntryAndIsNeverReplayed() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        _ = try await fixture.record(.read, unit: "c1", read: true, origin: .manual)
        fixture.transport.onPush = { _ in
            .init(response: nil, failure: ItoError.exportTimedOut(function: "sync_push_v1"), transport: .unknown)
        }
        let claim = try #require(try await fixture.claimSync())
        let settlement = await fixture.executor.run(claim: claim, context: fixture.context, support: fixture.support,
                                                    authorization: fixture.authorization)
        let result = try await fixture.gate.settle(lease: claim.lease, receipts: settlement.receipts,
                                                   transport: settlement.transport, now: fixture.now)
        #expect(result == .blockedUnknown)
        #expect(try await fixture.entryMode() == "blockedUnknown")
        #expect(try await fixture.claimSync(at: fixture.now.addingTimeInterval(86_400)) == nil)
        #expect(fixture.transport.pushes.count == 1)
    }

    @Test func pageProgressNeverFallsBelowWhatTheServerKnows() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        try await fixture.setPage("c3", 3)
        _ = try await fixture.record(.page, unit: "c3")
        let context = fixture.context
        let known = fixture.now
        try await fixture.database.dbPool.write { db in
            try PluginSyncStore.writeBaseline(context: context, values: [.init(unitKey: "c3", field: .page, value: 5)],
                                              sequence: 0, now: known, in: db)
        }
        let rows = try await fixture.syncRows()
        let support = fixture.support
        let plan = try await fixture.database.dbPool.read { db in
            try PluginSyncPushPlan.build(rows: rows, context: context, support: support, in: db)
        }
        #expect(plan.items.first?.event == nil)
        #expect(plan.envelopes.isEmpty)
    }

    @Test func coordinatorWakesDurablyAndDeliversThroughTheSharedGate() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        let coordinator = PluginSyncCoordinator(
            dbPool: fixture.database.dbPool, gate: fixture.gate, authorizations: fixture.authority,
            executor: fixture.executor, scheduler: FixtureClockScheduler(date: fixture.now), connectivity: SyncReachable())
        _ = try await fixture.record(.read, unit: "c1", read: true, origin: .manual)
        coordinator.start()
        await coordinator.waitUntilIdle()
        #expect(fixture.transport.pushes.count == 1)
        #expect(try await fixture.syncRows().isEmpty)
        _ = try await fixture.record(.read, unit: "c2", read: true, origin: .manual)
        coordinator.wake()
        await coordinator.waitUntilIdle()
        #expect(fixture.transport.pushes.count == 2)
        coordinator.suspend()
    }

    @Test func scopedCompletionDrainsThroughTheGateAndAnUnknownOutcomeBlocksWithoutReplay() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        let scope = fixture.scope
        let media = fixture.media
        let key = fixture.mediaKey
        try await fixture.database.dbPool.write { db in
            try PluginCompletionStore.enqueue(
                context: PluginCompletionContext(media: media, mediaKey: key, originatingEpoch: scope.epoch,
                                                 serverScopeId: scope.serverScopeId),
                unitKey: "c1", now: Date(), in: db)
        }
        let store = PluginCompletionStore(dbPool: fixture.database.dbPool,
                                          secrets: PluginSecretStore(keychain: InMemoryPluginSecretKeychain()),
                                          tokens: PluginSecretStore(keychain: InMemoryPluginSecretKeychain()))
        let unknown = SyncScriptedCompletion(.init(outcome: .paused(.sourceError, .sourceError), transport: .unknown))
        let coordinator = PluginCompletionCoordinator(
            store: store, executor: unknown, scheduler: SystemPluginCompletionScheduler(),
            connectivity: SyncReachable(), gate: fixture.gate)
        coordinator.start()
        await coordinator.waitUntilIdle()
        #expect(unknown.calls == 1)
        #expect(try await fixture.entryMode() == "blockedUnknown")
        coordinator.wake()
        await coordinator.waitUntilIdle()
        #expect(unknown.calls == 1)
        coordinator.suspend()
    }

    @Test func scopedCompletionAcknowledgementWritesItsBaseline() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        let scope = fixture.scope
        let media = fixture.media
        let key = fixture.mediaKey
        try await fixture.database.dbPool.write { db in
            try PluginCompletionStore.enqueue(
                context: PluginCompletionContext(media: media, mediaKey: key, originatingEpoch: scope.epoch,
                                                 serverScopeId: scope.serverScopeId),
                unitKey: "c1", now: Date(), in: db)
        }
        let store = PluginCompletionStore(dbPool: fixture.database.dbPool,
                                          secrets: PluginSecretStore(keychain: InMemoryPluginSecretKeychain()),
                                          tokens: PluginSecretStore(keychain: InMemoryPluginSecretKeychain()))
        let executor = SyncScriptedCompletion(.init(outcome: .acknowledged, transport: .definitive))
        let coordinator = PluginCompletionCoordinator(
            store: store, executor: executor, scheduler: SystemPluginCompletionScheduler(),
            connectivity: SyncReachable(), gate: fixture.gate)
        coordinator.start()
        await coordinator.waitUntilIdle()
        #expect(executor.calls == 1)
        #expect(try await fixture.completionRows().isEmpty)
        #expect(try await fixture.baseline(.read, unit: "c1") == 1)
        coordinator.suspend()
    }
}

// MARK: - Inbound

@MainActor
struct PluginSyncInboundTests {
    @Test func mergeIsAdditiveKeepsPageIndexZeroAndEnqueuesNothing() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        try await fixture.markRead("c2")
        fixture.transport.onPull = { [fixture] _ in
            SyncPullResponse(entries: [await fixture.remoteEntry(chapters: [
                RemoteChapterState(key: "c1", read: true),
                RemoteChapterState(key: "c2", read: false, bookmarked: true),
                RemoteChapterState(key: "c3", read: false, lastPage: 0)
            ])])
        }
        let result = try await fixture.service.pullEntry(media: fixture.media, mediaKey: fixture.mediaKey)
        #expect(result.complete)
        #expect(result.report.chaptersMarkedRead == 1)
        #expect(result.report.pagesApplied == 1)
        #expect(result.report.bookmarksAdded == 1)
        // c2 stays read although the server said false: unread is never applied automatically.
        #expect(try await fixture.readKeys() == ["c1", "c2"])
        let media = fixture.media
        let progress = try await fixture.database.dbPool.read { db in try PluginSyncLocalState.progress(media: media, in: db) }
        #expect(progress?.lastReadChapterKey == "c3")
        #expect(progress?.lastReadPosition == 0)
        let bookmarked = try await fixture.database.dbPool.read { db in
            try ChapterBookmarkStore.bookmarkedChapterKeys(for: media, in: db)
        }
        #expect(bookmarked == ["c2"])
        #expect(try await fixture.syncRows().isEmpty)
        #expect(try await fixture.completionRows().isEmpty)
        #expect(try await fixture.baseline(.page, unit: "c3") == 0)
        #expect(fixture.merges.media == [fixture.media])
    }

    @Test func pendingLocalIntentWinsOverAnInboundRead() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        _ = try await fixture.record(.read, unit: "c1", read: false, origin: .manual)
        fixture.transport.onPull = { [fixture] _ in
            SyncPullResponse(entries: [await fixture.remoteEntry(chapters: [RemoteChapterState(key: "c1", read: true)])])
        }
        let result = try await fixture.service.pullEntry(media: fixture.media, mediaKey: fixture.mediaKey)
        #expect(result.report.deferredEntries == 1)
        #expect(try await fixture.readKeys().isEmpty)
        #expect(fixture.merges.media.isEmpty)
    }

    @Test func aRepeatedCursorFailsClosedAndStoresNoWatermark() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        fixture.transport.onPull = { _ in SyncPullResponse(entries: [], nextCursor: "loop", watermark: "w") }
        await #expect(throws: PluginSyncServiceError.paginationFailed) {
            try await fixture.service.pullLibrary(pluginID: "synctest")
        }
        let scope = fixture.scope
        let stored = try await fixture.database.dbPool.read { db in
            try PluginSyncStore.cursor(pluginID: "synctest", scope: scope, key: "library", in: db)
        }
        #expect(stored == nil)
    }

    @Test func aCompleteRunStoresTheWatermarkAndTheNextRunSendsIt() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        fixture.transport.onPull = { request in
            request.cursor == nil
                ? SyncPullResponse(entries: [], nextCursor: "page2", watermark: "ignored")
                : SyncPullResponse(entries: [], watermark: "w1")
        }
        // An automatic pull resumes from the stored watermark; a user-forced one always reads everything.
        let first = try await fixture.service.pull.pullLibrary(pluginID: "synctest", purpose: .automaticLibraryUpdate)
        #expect(first.complete && first.pages == 2)
        _ = try await fixture.service.pull.pullLibrary(pluginID: "synctest", purpose: .automaticLibraryUpdate)
        #expect(fixture.transport.pulls.last?.watermark == "w1")
        _ = try await fixture.service.pullLibrary(pluginID: "synctest")
        #expect(fixture.transport.pulls.last?.watermark == nil)
    }

    @Test func libraryPullAddsRemoteStubsWithoutEchoNeverRelinksByKeyAndHonoursTombstones() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        // A saved series that only matches the server's key by equality.
        try await fixture.database.dbPool.write { db in
            try LibraryItem(id: "old-1", title: "Old", coverUrl: nil, pluginId: "synctest", isAnime: false,
                            pluginType: .manga, rawPayload: Data(), anilistId: nil, knownChapterCount: 0,
                            knownChapterCountBasis: nil).insert(db)
        }
        fixture.transport.onPull = { [fixture] _ in
            SyncPullResponse(entries: [
                await fixture.remoteEntry(chapters: [], key: "new-1", stub: RemoteEntryStub(title: "New One", status: .ongoing)),
                await fixture.remoteEntry(chapters: [], key: "old-1", stub: RemoteEntryStub(title: "Old", status: .ongoing))
            ])
        }
        let first = try await fixture.service.pullLibrary(pluginID: "synctest")
        #expect(first.report.libraryAdded == 1)
        #expect(first.report.unboundEntries == 1)
        let newMedia = MediaIdentity(pluginId: "synctest", itemId: "new-1", mediaKind: .manga)
        let oldMedia = MediaIdentity(pluginId: "synctest", itemId: "old-1", mediaKind: .manga)
        let state = try await fixture.database.dbPool.read { db in
            (try PluginSyncLocalState.item(media: newMedia, in: db)?.title,
             try PluginSyncStore.captureContext(media: newMedia, mediaKey: "new-1", in: db) != nil,
             try PluginSyncStore.captureContext(media: oldMedia, mediaKey: "old-1", in: db) != nil)
        }
        #expect(state.0 == "New One")
        #expect(state.1)
        #expect(state.2 == false)
        #expect(try await fixture.syncRows().isEmpty)
        #expect(try await fixture.completionRows().isEmpty)

        // The user removes it; a later pull must not bring it back.
        let scope = fixture.scope
        let now = fixture.now
        try await fixture.database.dbPool.write { db in
            let context = try #require(try PluginSyncStore.captureContext(media: newMedia, mediaKey: "new-1", in: db))
            let item = try #require(try PluginSyncLocalState.item(media: newMedia, in: db))
            try LibraryManager.deleteLibraryRecords(item, in: db)
            try PluginSyncStore.recordRemoval(context: context, now: now, in: db)
            _ = scope
        }
        let second = try await fixture.service.pullLibrary(pluginID: "synctest")
        #expect(second.report.libraryAdded == 0)
    }
}

// MARK: - Match

@MainActor
struct PluginSyncMatchTests {
    @Test func anUnknownEarlierOutcomeBlocksMatchWithoutReadingTheServer() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        _ = try await fixture.record(.read, unit: "c1", read: true, origin: .manual)
        let claim = try #require(try await fixture.claimSync())
        _ = try await fixture.gate.settle(lease: claim.lease, transport: .unknown, now: fixture.now)
        let result = try await fixture.service.matchServerState(media: fixture.media, mediaKey: fixture.mediaKey, topics: [.read])
        #expect(result == .blockedUnknown)
        #expect(fixture.transport.pulls.isEmpty)
        let status = try await fixture.service.entryStatus(media: fixture.media, mediaKey: fixture.mediaKey)
        #expect(status == .blockedUnknown)
    }

    @Test func aFreshCompleteSnapshotIsAppliedWithoutEnqueueingAnything() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        try await fixture.markRead("c1")
        try await fixture.setPage("c3", 5)
        let media = fixture.media
        let now = fixture.now
        try await fixture.database.dbPool.write { db in
            _ = try ChapterBookmarkStore.setLocal(ChapterBookmarkID(media: media, chapterKey: "c1"),
                                                  bookmarked: true, now: now, in: db)
        }
        fixture.transport.onPull = { [fixture] _ in
            SyncPullResponse(entries: [await fixture.remoteEntry(chapters: [
                RemoteChapterState(key: "c1", read: false, bookmarked: false),
                RemoteChapterState(key: "c2", read: false, bookmarked: false),
                RemoteChapterState(key: "c3", read: false, lastPage: 1, bookmarked: false)
            ])])
        }
        let result = try await fixture.service.matchServerState(
            media: fixture.media, mediaKey: fixture.mediaKey, topics: [.read, .page, .bookmark])
        guard case .applied(let applied) = result else {
            Issue.record("Match did not apply: \(result)")
            return
        }
        #expect(applied.markedUnread == 1 && applied.bookmarksRemoved == 1 && applied.pagesLowered == 1)
        #expect(try await fixture.readKeys().isEmpty)
        let page = try await fixture.database.dbPool.read { db in try PluginSyncLocalState.page(media: media, chapterKey: "c3", in: db) }
        #expect(page == 1)
        #expect(try await fixture.syncRows().isEmpty)
        #expect(try await fixture.completionRows().isEmpty)
        #expect(try await fixture.baseline(.read, unit: "c1") == 0)
        #expect(try await fixture.entryMode() == "active")
    }

    @Test func aLocalEditMadeDuringTheFreshReadSupersedesTheMatch() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        try await fixture.markRead("c1")
        fixture.transport.onPull = { [fixture] _ in
            // The user edits another chapter while the server is being read.
            _ = try await fixture.record(.read, unit: "c2", read: true, origin: .manual)
            return SyncPullResponse(entries: [await fixture.remoteEntry(chapters: [
                RemoteChapterState(key: "c1", read: false), RemoteChapterState(key: "c2", read: false),
                RemoteChapterState(key: "c3", read: false)
            ])])
        }
        let result = try await fixture.service.matchServerState(media: fixture.media, mediaKey: fixture.mediaKey, topics: [.read])
        #expect(result == .superseded)
        #expect(try await fixture.readKeys() == ["c1"])
        #expect(try await fixture.entryMode() == "active")
    }

    @Test func anIncompleteSnapshotAppliesNothing() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        try await fixture.markRead("c1")
        fixture.transport.onPull = { [fixture] _ in
            // `None` for a chapter's read state is unknown, not false.
            SyncPullResponse(entries: [await fixture.remoteEntry(chapters: [RemoteChapterState(key: "c1", read: nil)])])
        }
        await #expect(throws: PluginSyncServiceError.incompleteSnapshot) {
            _ = try await fixture.service.matchServerState(media: fixture.media, mediaKey: fixture.mediaKey, topics: [.read])
        }
        #expect(try await fixture.readKeys() == ["c1"])
        #expect(try await fixture.entryMode() == "active")
    }
}

// MARK: - Review services

@MainActor
struct PluginSyncReviewTests {
    @Test func sendLibraryQueuesOnlyMembershipAndStaleBindingsAreRejected() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        let binding = fixture.authorization.binding
        let preview = try await fixture.service.sendLibraryPreview(expected: binding)
        #expect(preview.addCount == 1 && preview.alreadyOnServerCount == 0)
        try await fixture.service.sendLibrary(expected: binding, preview: preview)
        #expect(try await fixture.syncRows().map(\.topic) == [.library])

        let replaced = PluginOriginBinding(pluginID: "synctest", scope: fixture.scope, base: binding.base,
                                           consentRevision: "other")
        await #expect(throws: PluginOriginError.staleBinding) {
            _ = try await fixture.service.sendLibraryPreview(expected: replaced)
        }
        // A changed library invalidates the confirmation instead of being sent.
        await #expect(throws: PluginSyncServiceError.previewSuperseded) {
            try await fixture.service.sendLibrary(expected: binding, preview: .init(addCount: 9, alreadyOnServerCount: 0, revision: "x"))
        }
    }

    @Test func waitingChangesCarryTitlesLabelsAndPauseReasons() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        _ = try await fixture.record(.read, unit: "c2", read: true, origin: .manual)
        let claim = try #require(try await fixture.claimSync())
        _ = try await fixture.gate.settle(
            lease: claim.lease,
            receipts: claim.sync.map { .init(row: $0.deliveryReference, outcome: .paused(.credentials, .credentials)) },
            transport: .definitive, now: fixture.now)
        let changes = try await fixture.service.queuedChanges(expected: fixture.authorization.binding)
        #expect(changes.count == 1)
        #expect(changes.first?.title == "Series")
        #expect(changes.first?.topic == .readState)
        #expect(changes.first?.pauseReason == .credentials)
        #expect(changes.first?.failureCount == 1)
        #expect(changes.first?.nextAttempt == nil)
    }

    @Test func entryStatusDistinguishesUnapprovedPendingAndPaused() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        #expect(try await fixture.service.entryStatus(media: fixture.media, mediaKey: fixture.mediaKey) == .upToDate)
        _ = try await fixture.record(.read, unit: "c1", read: true, origin: .manual)
        #expect(try await fixture.service.entryStatus(media: fixture.media, mediaKey: fixture.mediaKey) == .pending(1))
        try await fixture.database.dbPool.write { db in
            try db.execute(sql: "UPDATE pluginOriginConsent SET approvedOutboundMask = 0 WHERE pluginId = 'synctest'")
        }
        #expect(try await fixture.service.entryStatus(media: fixture.media, mediaKey: fixture.mediaKey) == .readTopicNotApproved)
        let unbound = MediaIdentity(pluginId: "synctest", canonicalMediaId: "elsewhere", mediaKind: .manga)
        #expect(try await fixture.service.entryStatus(media: unbound, mediaKey: "elsewhere") == .notBound)
        #expect(try await fixture.service.boundDeliveryContext(media: unbound, mediaKey: "elsewhere") == nil)
    }
}

// MARK: - Recovery and cold-start behaviour

@MainActor
struct PluginSyncRecoveryTests {
    private func unknownEntryOutcome(_ fixture: SyncFixture) async throws {
        _ = try await fixture.record(.read, unit: "c1", read: true, origin: .manual)
        let claim = try #require(try await fixture.claimSync())
        #expect(try await fixture.gate.settle(lease: claim.lease, transport: .unknown, now: fixture.now) == .blockedUnknown)
    }

    /// A store holding one scoped completion for chapter c1, ready for a coordinator to deliver.
    private func queuedCompletionStore(_ fixture: SyncFixture) async throws -> PluginCompletionStore {
        let scope = fixture.scope
        let media = fixture.media
        let key = fixture.mediaKey
        try await fixture.database.dbPool.write { db in
            try PluginCompletionStore.enqueue(
                context: PluginCompletionContext(media: media, mediaKey: key, originatingEpoch: scope.epoch,
                                                 serverScopeId: scope.serverScopeId),
                unitKey: "c1", now: Date(), in: db)
        }
        return PluginCompletionStore(dbPool: fixture.database.dbPool,
                                     secrets: PluginSecretStore(keychain: InMemoryPluginSecretKeychain()),
                                     tokens: PluginSecretStore(keychain: InMemoryPluginSecretKeychain()))
    }

    @Test func coldSupportCacheStillRecordsTheEditAndDeliveryRechecksSupport() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        let cold = PluginSyncIntentBuilder(authorization: { _ in nil }, wake: {})
        let media = fixture.media
        let key = fixture.mediaKey
        let now = fixture.now
        let queued = try await fixture.database.dbPool.write { db in
            try cold.record(media: media, mediaKey: key, topic: .read, unitKey: "c1", requestedRead: true,
                            readOrigin: .manual, now: now, in: db)
        }
        #expect(queued)
        #expect(try await fixture.syncRows().count == 1)
        // Delivery never sends on an unverified support: nothing is due or claimable until support is known.
        #expect(try await fixture.gate.dueEntries(queue: .sync, now: now).isEmpty)
        #expect(try await fixture.gate.claimNext(entry: fixture.context, expectedScope: fixture.scope, queue: .sync,
                                                 now: now, authorization: nil) == nil)
        let unsupported = PluginSyncAuthorization(binding: fixture.authorization.binding,
                                                  supportedOutbound: [], supportedInbound: [])
        #expect(try await fixture.gate.claimNext(entry: fixture.context, expectedScope: fixture.scope, queue: .sync,
                                                 now: now, authorization: unsupported) == nil)
        #expect(try await fixture.claimSync() != nil)
        // A revoked approval is still honoured while the cache is cold.
        try await fixture.database.dbPool.write { db in
            try db.execute(sql: "UPDATE pluginOriginConsent SET approvedOutboundMask = 0 WHERE pluginId = 'synctest'")
        }
        let revoked = try await fixture.database.dbPool.write { db in
            try cold.record(media: media, mediaKey: key, topic: .read, unitKey: "c2", requestedRead: true,
                            readOrigin: .manual, now: now, in: db)
        }
        #expect(revoked == false)
    }

    @Test func warmingReadsSupportSoLocalWritesSeeAWarmCache() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        fixture.transport.infoValue = SyncInfo(pushTopics: [.readState], pullTopics: [], pullScopes: [], kinds: [.manga],
                                               categories: .none)
        let authorizations = PluginSyncAuthorizations(
            authority: fixture.authority, transport: fixture.transport,
            features: { _ in [.syncPush, .syncPull] })
        #expect(authorizations.cachedAuthorization(pluginID: "synctest") == nil)
        await authorizations.warm(pluginIDs: ["synctest"])
        let warm = try #require(authorizations.cachedAuthorization(pluginID: "synctest"))
        #expect(warm.supportedOutbound == .readState)
    }

    @Test func newlyApprovedInboundTopicsBackfillInsteadOfResumingTheOldWatermark() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        fixture.transport.onPull = { request in
            SyncPullResponse(entries: [], watermark: "w-\(request.topics.count)")
        }
        try await fixture.database.dbPool.write { db in
            try db.execute(sql: "UPDATE pluginOriginConsent SET approvedInboundMask = 1 WHERE pluginId = 'synctest'")
        }
        _ = try await fixture.service.pull.pullLibrary(pluginID: "synctest", purpose: .automaticLibraryUpdate)
        let narrow = try #require(fixture.transport.pulls.last)
        #expect(narrow.watermark == nil)
        _ = try await fixture.service.pull.pullLibrary(pluginID: "synctest", purpose: .automaticLibraryUpdate)
        #expect(fixture.transport.pulls.last?.watermark == "w-\(narrow.topics.count)")
        // Approving read state widens the topics: older entries' read state must be read, not skipped.
        try await fixture.database.dbPool.write { db in
            try db.execute(sql: "UPDATE pluginOriginConsent SET approvedInboundMask = 5 WHERE pluginId = 'synctest'")
        }
        _ = try await fixture.service.pull.pullLibrary(pluginID: "synctest", purpose: .automaticLibraryUpdate)
        let wide = try #require(fixture.transport.pulls.last)
        #expect(wide.topics.count > narrow.topics.count)
        #expect(wide.watermark == nil)
    }

    @Test func unknownOutcomeSendAgainKeepsTheWaitingChangesAndMakesThemDeliverable() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        let binding = fixture.authorization.binding
        try await unknownEntryOutcome(fixture)
        let outcomes = try await fixture.service.unknownOutcomes(expected: binding)
        let outcome = try #require(outcomes.first)
        #expect(outcomes.count == 1)
        #expect(outcome.title == "Series")
        #expect(outcome.waitingCount == 1)
        #expect(try await fixture.claimSync() == nil)
        try await fixture.service.resolveUnknown(expected: binding, outcomeID: outcome.id, resolution: .sendAgain)
        #expect(try await fixture.service.unknownOutcomes(expected: binding).isEmpty)
        #expect(try await fixture.syncRows().count == 1)
        #expect(try await fixture.entryMode() == "active")
        #expect(try await fixture.claimSync() != nil)
    }

    @Test func unknownOutcomeDiscardDropsWhatWaitedAtResolutionButKeepsLaterEdits() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        let binding = fixture.authorization.binding
        try await unknownEntryOutcome(fixture)
        _ = try await fixture.record(.read, unit: "c2", read: true, origin: .manual)
        let outcome = try #require(try await fixture.service.unknownOutcomes(expected: binding).first)
        #expect(outcome.waitingCount == 2)
        try await fixture.service.resolveUnknown(expected: binding, outcomeID: outcome.id, resolution: .discard)
        #expect(try await fixture.syncRows().isEmpty)
        #expect(try await fixture.entryMode() == "active")
        _ = try await fixture.record(.read, unit: "c3", read: true, origin: .manual)
        let kept = try await fixture.syncRows()
        #expect(kept.map(\.unitKey) == ["c3"])
        #expect(try await fixture.claimSync() != nil)
    }

    @Test func unknownOutcomeResolutionRejectsStaleBindingAndStaleOutcome() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        let binding = fixture.authorization.binding
        try await unknownEntryOutcome(fixture)
        let outcome = try #require(try await fixture.service.unknownOutcomes(expected: binding).first)
        let other = PluginOriginBinding(pluginID: "synctest", scope: fixture.scope, base: binding.base,
                                        consentRevision: "changed")
        await #expect(throws: PluginOriginError.staleBinding) {
            try await fixture.service.resolveUnknown(expected: other, outcomeID: outcome.id, resolution: .discard)
        }
        await #expect(throws: PluginOriginError.staleBinding) {
            try await fixture.service.resolveUnknown(expected: binding, outcomeID: "no-such-outcome", resolution: .discard)
        }
        #expect(try await fixture.syncRows().count == 1)
        try await fixture.service.resolveUnknown(expected: binding, outcomeID: outcome.id, resolution: .sendAgain)
        await #expect(throws: PluginOriginError.staleBinding) {
            try await fixture.service.resolveUnknown(expected: binding, outcomeID: outcome.id, resolution: .discard)
        }
        #expect(try await fixture.syncRows().count == 1)
    }

    @Test func serverWideUnknownOutcomeOnlyReleasesTheBarrierWhateverTheResolution() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        let binding = fixture.authorization.binding
        _ = try await fixture.record(.read, unit: "c1", read: true, origin: .manual)
        let barrier = try #require(try await fixture.gate.claimBarrier(pluginID: "synctest", expectedScope: fixture.scope))
        _ = try await fixture.gate.settle(lease: barrier, transport: .unknown, now: fixture.now)
        let outcome = try #require(try await fixture.service.unknownOutcomes(expected: binding).first)
        #expect(outcome.title == nil)
        #expect(outcome.waitingCount == 0)
        try await fixture.service.resolveUnknown(expected: binding, outcomeID: outcome.id, resolution: .discard)
        #expect(try await fixture.syncRows().count == 1)
        #expect(try await fixture.entryMode() == "active")
        #expect(try await fixture.claimSync() != nil)
    }

    @Test func suspendLetsALeaseHoldingCompletionLaneSettleInsteadOfCancellingIt() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        let store = try await queuedCompletionStore(fixture)
        let executor = SyncGatedCompletion()
        let coordinator = PluginCompletionCoordinator(
            store: store, executor: executor, scheduler: SystemPluginCompletionScheduler(),
            connectivity: SyncReachable(), gate: fixture.gate)
        coordinator.start()
        await executor.waitUntilStarted()
        coordinator.suspend()
        executor.release()
        await coordinator.waitUntilIdle()
        #expect(executor.sawCancellation == false)
        #expect(try await fixture.completionRows().isEmpty)
        #expect(try await fixture.baseline(.read, unit: "c1") == 1)
        #expect(try await fixture.entryMode() == "active")
    }

    @Test func suspendedCoordinatorRefusesLeaseHoldingLanesThatHaveNotDispatched() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        let coordinator = PluginSyncCoordinator(
            dbPool: fixture.database.dbPool, gate: fixture.gate, authorizations: fixture.authority,
            executor: fixture.executor, scheduler: FixtureClockScheduler(date: fixture.now), connectivity: SyncReachable())
        coordinator.start()
        await coordinator.waitUntilIdle()
        coordinator.suspend()
        _ = try await fixture.record(.read, unit: "c1", read: true, origin: .manual)
        let claim = try #require(try await fixture.claimSync())
        #expect(!fixture.gate.permitsDispatch(lease: claim.lease))
        coordinator.start()
        #expect(fixture.gate.permitsDispatch(lease: claim.lease))
        coordinator.suspend()
    }

    @Test func readingSupportPausesMarkersForUnsupportedTopicsAndResumesThemWhenSupportReturns() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        _ = try await fixture.record(.bookmark, unit: "c2")
        _ = try await fixture.record(.read, unit: "c1", read: true, origin: .manual)
        // Support, now read, covers read state only.
        fixture.authority.authorizationValue = PluginSyncAuthorization(
            binding: fixture.authorization.binding, supportedOutbound: .readState,
            supportedInbound: fixture.authorization.supportedInbound)
        let coordinator = PluginSyncCoordinator(
            dbPool: fixture.database.dbPool, gate: fixture.gate, authorizations: fixture.authority,
            executor: fixture.executor, scheduler: FixtureClockScheduler(date: fixture.now), connectivity: SyncReachable())
        coordinator.start()
        await coordinator.waitUntilIdle()
        // The unsupported change is kept, visible and discardable, and no longer defers inbound merges.
        let rows = try await fixture.syncRows()
        let kept = try #require(rows.first)
        #expect(rows.count == 1)
        #expect(kept.topic == .bookmark)
        #expect(kept.status == .paused)
        #expect(kept.pauseReason == .incompatible)
        #expect(fixture.transport.pushes.count == 1)
        #expect(try #require(fixture.transport.pushes.first).events.count == 1)
        let queued = try await fixture.service.queuedChanges(expected: fixture.authorization.binding)
        #expect(queued.count == 1)
        #expect(queued.first?.pauseReason == .incompatible)
        let context = fixture.context
        let authorization = fixture.authorization
        let fence = try await fixture.database.dbPool.read { db in
            try PluginSyncStore.captureInbound(context: context, authorization: authorization, in: db)
        }
        #expect(fence != nil)
        // Support returns: the paused change goes out without any user action.
        fixture.authority.authorizationValue = fixture.authorization
        coordinator.wake()
        await coordinator.waitUntilIdle()
        coordinator.suspend()
        #expect(try await fixture.syncRows().isEmpty)
        #expect(fixture.transport.pushes.count == 2)
    }

    @Test func aLaneRefusedBySuspendBeforeItsFirstRequestIsACancelNotAFailedAttempt() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        _ = try await fixture.record(.read, unit: "c1", read: true, origin: .manual)
        let coordinator = PluginSyncCoordinator(
            dbPool: fixture.database.dbPool, gate: fixture.gate, authorizations: fixture.authority,
            executor: fixture.executor, scheduler: FixtureClockScheduler(date: fixture.now), connectivity: SyncReachable())
        fixture.transport.enforcePermit = true
        // The lane already holds its lease when the app is suspended, before it sends anything.
        fixture.transport.prePush = { await MainActor.run { coordinator.suspend() } }
        coordinator.start()
        await coordinator.waitUntilIdle()
        let row = try #require(try await fixture.syncRows().first)
        #expect(row.attemptCount == 0)
        #expect(row.status == .pending)
        #expect(row.pauseReason == nil)
        #expect(row.lastErrorCategory == nil)
        #expect(try await fixture.entryMode() == "active")
        #expect(try await fixture.claimSync() != nil)
    }

    @Test func aRefusalFollowedByASentRequestKeepsTheTransportsAmbiguousOutcome() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        _ = try await fixture.record(.read, unit: "c1", read: true, origin: .manual)
        let coordinator = PluginSyncCoordinator(
            dbPool: fixture.database.dbPool, gate: fixture.gate, authorizations: fixture.authority,
            executor: fixture.executor, scheduler: FixtureClockScheduler(date: fixture.now), connectivity: SyncReachable())
        let probe = SyncPermitProbe()
        fixture.transport.pushScript = { permit in
            await MainActor.run { coordinator.suspend() }
            probe.recordFirst(refused: (try? permit()) == nil)
            await MainActor.run { coordinator.start() }
            // The owner resumed: this request is permitted, so it may have reached the server.
            probe.recordSecond(permitted: (try? permit()) != nil)
            return .init(response: nil, failure: URLError(.networkConnectionLost), transport: .unknown)
        }
        coordinator.start()
        await coordinator.waitUntilIdle()
        coordinator.suspend()
        #expect(probe.firstRefused)
        #expect(probe.secondPermitted)
        // Not a definitive cancel: the possibly sent request leaves the entry waiting on a person's check.
        #expect(try await fixture.entryMode() == "blockedUnknown")
        #expect(try await fixture.syncRows().count == 1)
    }

    @Test func aCompletionRefusalFollowedBySentRequestKeepsTheTransportsAmbiguousOutcome() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        let store = try await queuedCompletionStore(fixture)
        let executor = SyncPermitCompletion()
        let coordinator = PluginCompletionCoordinator(
            store: store, executor: executor, scheduler: SystemPluginCompletionScheduler(),
            connectivity: SyncReachable(), gate: fixture.gate)
        let probe = SyncPermitProbe()
        executor.script = { permit in
            await MainActor.run { coordinator.suspend() }
            probe.recordFirst(refused: (try? permit()) == nil)
            await MainActor.run { coordinator.start() }
            probe.recordSecond(permitted: (try? permit()) != nil)
            return .init(outcome: .retryable(.network), transport: .unknown)
        }
        coordinator.start()
        await coordinator.waitUntilIdle()
        coordinator.suspend()
        #expect(probe.firstRefused)
        #expect(probe.secondPermitted)
        #expect(try await fixture.entryMode() == "blockedUnknown")
        #expect(try await fixture.completionRows().count == 1)
    }

    @Test func aCompletionLaneRefusedBySuspendBeforeItsFirstRequestIsACancelNotAFailedAttempt() async throws {
        let fixture = try SyncFixture()
        defer { fixture.database.cleanup() }
        let store = try await queuedCompletionStore(fixture)
        let executor = SyncPermitCompletion()
        let coordinator = PluginCompletionCoordinator(
            store: store, executor: executor, scheduler: SystemPluginCompletionScheduler(),
            connectivity: SyncReachable(), gate: fixture.gate)
        executor.beforePermit = { await MainActor.run { coordinator.suspend() } }
        coordinator.start()
        await coordinator.waitUntilIdle()
        let row = try #require(try await fixture.completionRows().first)
        #expect(row.attemptCount == 0)
        #expect(row.status == .pending)
        #expect(try await fixture.entryMode() == "active")
    }
}
