import Foundation
import GRDB
import Testing
import ito_runner
@testable import Ito

@MainActor
struct PluginDeliveryStoreTests {
    @Test func completionAndSyncShareOneEntryLease() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueRead(false, unit: "two")
        try await fixture.enqueueCompletion(unit: "one")
        let completion = try #require(try await fixture.claim(.completion))
        #expect(try await fixture.claim(.sync) == nil)
        #expect(try await fixture.gate.claimEntry(entry: fixture.context, expectedScope: fixture.context.scope) == nil)
        _ = try await fixture.acknowledge(completion)
        let sync = try #require(try await fixture.claim(.sync))
        #expect(sync.sync.first?.unitKey == "two")
        _ = try await fixture.acknowledge(sync)
        #expect(try await fixture.syncRows().isEmpty)
    }

    @Test func coalescedUnreadMovesAfterCompletionNotOriginalCreationTime() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        for _ in 0..<10 { try await fixture.enqueueRead(false) }
        try await fixture.enqueueCompletion()
        try await fixture.enqueueRead(false, origin: .markPrevious)
        let row = try #require(try await fixture.syncRows().first)
        #expect(row.intentSequence == 12)
        #expect(row.revision == 11)
        #expect(row.requestedRead == false)
        #expect(row.readOrigin == .markPrevious)
        #expect(try await fixture.claim(.sync) == nil)
        let completion = try #require(try await fixture.claim(.completion))
        #expect(completion.completions.first?.intentSequence == 11)
        _ = try await fixture.acknowledge(completion)
        let unread = try #require(try await fixture.claim(.sync))
        _ = try await fixture.acknowledge(unread)
        #expect(try await fixture.baseline(.read) == 0)
        #expect(try await fixture.baseline(.page) == 0)
    }

    @Test func coalescedCompletionMovesAfterExplicitUnread() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueCompletion()
        try await fixture.enqueueRead(false)
        try await fixture.enqueueCompletion()
        #expect(try await fixture.claim(.completion) == nil)
        let unread = try #require(try await fixture.claim(.sync))
        #expect(unread.sync.first?.intentSequence == 2)
        _ = try await fixture.acknowledge(unread)
        let completion = try #require(try await fixture.claim(.completion))
        #expect(completion.completions.first?.intentSequence == 3)
        _ = try await fixture.acknowledge(completion)
        #expect(try await fixture.baseline(.read) == 1)
    }

    @Test func completionRetiresUnsentPageWithoutWaitingForDebounce() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueue(.page)
        #expect(try await fixture.claim(.sync) == nil)
        #expect(try await fixture.syncRows().first?.nextAttemptAt == fixture.now.addingTimeInterval(20))
        try await fixture.enqueueCompletion()
        #expect(try await fixture.syncRows().isEmpty)
        let completion = try #require(try await fixture.claim(.completion))
        _ = try await fixture.acknowledge(completion)
        #expect(try await fixture.baseline(.read) == 1)
    }

    @Test func dispatchedPageMustSettleBeforeCompletionCanClaim() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueue(.page)
        let page = try #require(try await fixture.claim(.sync, at: fixture.now.addingTimeInterval(20)))
        try await fixture.enqueueCompletion()
        #expect(try await fixture.syncRows().count == 1)
        #expect(try await fixture.claim(.completion) == nil)
        _ = try await fixture.acknowledge(page)
        let completion = try #require(try await fixture.claim(.completion))
        _ = try await fixture.acknowledge(completion)
    }

    @Test func staleRevisionAckReleasesTransportButCannotDeleteOrWriteBaseline() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueRead(true)
        let old = try #require(try await fixture.claim(.sync))
        try await fixture.enqueueRead(false)
        let result = try await fixture.acknowledge(old)
        #expect(result == .settled(acknowledged: 0, stale: 1))
        #expect(try await fixture.baseline(.read) == nil)
        #expect(try await fixture.syncRows().first?.requestedRead == false)
        let current = try #require(try await fixture.claim(.sync))
        _ = try await fixture.acknowledge(current)
        #expect(try await fixture.baseline(.read) == 0)
    }

    @Test func oldLeaseTokenCannotAcknowledgeNewAttempt() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueRead(true)
        let first = try #require(try await fixture.claim(.sync))
        _ = try await fixture.gate.settle(lease: first.lease, transport: .definitive, now: fixture.now)
        let second = try #require(try await fixture.claim(.sync))
        #expect(first.lease.token != second.lease.token)
        #expect(try await fixture.acknowledge(first) == .stale)
        #expect(try await fixture.syncRows().count == 1)
        _ = try await fixture.acknowledge(second)
        #expect(try await fixture.syncRows().isEmpty)
    }

    @Test func restartPreservesUncertaintyUntilDefinitiveTerminalEvidence() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueRead(false)
        _ = try #require(try await fixture.claim(.sync))
        let restarted = PluginDeliveryGate(dbPool: fixture.database.dbPool)
        #expect(try await restarted.claimNext(entry: fixture.context, expectedScope: fixture.context.scope,
                                             queue: .sync, now: fixture.now.addingTimeInterval(9_000_000),
                                             authorization: fixture.authorization) == nil)
        let lease = try #require(try await restarted.uncertainLeases(pluginID: "delivery").first)
        #expect(try await fixture.entryMode() == "blockedUnknown")
        await #expect(throws: PluginDeliveryError.invalidEvidence) {
            try await restarted.resolveUncertain(lease: lease, terminalEvidence: .unknown)
        }
        try await restarted.resolveUncertain(lease: lease, terminalEvidence: .definitive)
        #expect(try await fixture.entryMode() == "active")
        #expect(try await restarted.claimNext(entry: fixture.context, expectedScope: fixture.context.scope,
                                             queue: .sync, now: fixture.now, authorization: fixture.authorization) != nil)
    }

    @Test func serverBarrierExcludesEveryEntryLeaseAndViceVersa() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        let action = try #require(try await fixture.gate.claimEntry(entry: fixture.context, expectedScope: fixture.context.scope))
        #expect(try await fixture.gate.claimBarrier(pluginID: "delivery", expectedScope: fixture.context.scope) == nil)
        _ = try await fixture.gate.settle(lease: action, transport: .definitive, now: fixture.now)
        let barrier = try #require(try await fixture.gate.claimBarrier(pluginID: "delivery", expectedScope: fixture.context.scope))
        try await fixture.enqueueRead(false)
        #expect(try await fixture.claim(.sync) == nil)
        #expect(try await fixture.gate.claimEntry(entry: fixture.context, expectedScope: fixture.context.scope) == nil)
        _ = try await fixture.gate.settle(lease: barrier, transport: .definitive, now: fixture.now)
        #expect(try await fixture.claim(.sync) != nil)
    }

    @Test func matchClosesGateAndRejectsPreDrainReadThenFencesOldAcknowledgment() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueRead(true)
        let flight = try #require(try await fixture.claim(.sync))
        #expect(fixture.gate.permitsDispatch(lease: flight.lease))
        let handle = try await fixture.beginMatch()
        #expect(!fixture.gate.permitsDispatch(lease: flight.lease))
        #expect(try await fixture.claim(.sync) == nil)
        await #expect(throws: PluginDeliveryError.invalidState) { _ = try await fixture.gate.beginMatchRead(handle) }
        #expect(try await fixture.acknowledge(flight) == .stale)
        #expect(try await fixture.baseline(.read) == nil)
        #expect(try await fixture.gate.drainMatch(handle) == .drained)
        let fence = try await fixture.gate.beginMatchRead(handle)
        let snapshot = try #require(PluginMatchSnapshot(fence: fence, completePagination: true, chaptersComplete: true,
                                                       identitiesUnambiguous: true, allSelectedValuesKnown: true,
                                                       baselines: [.init(unitKey: "one", field: .read, value: 0)]))
        let committed = try await fixture.gate.commitMatch(handle, snapshot: snapshot, expectedLocalRevision: handle.localRevision,
                                                          topics: [.read], now: fixture.now) { db in
            try db.execute(sql: """
                INSERT INTO chapterBookmark(pluginId, canonicalMediaId, mediaKind, chapterKey, createdAt)
                VALUES ('delivery', 'canonical', 'manga', 'one', '2026-01-01')
                """)
        }
        #expect(committed)
        #expect(try await fixture.syncRows().isEmpty)
        #expect(try await fixture.baseline(.read) == 0)
        #expect(try await fixture.database.dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM chapterBookmark WHERE pluginId = 'delivery'")
        } == 1)
    }

    @Test func localEditAfterFreshMatchReadAbortsWithoutApplyingSnapshot() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        let handle = try await fixture.beginMatch()
        #expect(try await fixture.gate.drainMatch(handle) == .drained)
        let fence = try await fixture.gate.beginMatchRead(handle)
        let snapshot = try #require(PluginMatchSnapshot(fence: fence, completePagination: true, chaptersComplete: true,
                                                       identitiesUnambiguous: true, allSelectedValuesKnown: true, baselines: []))
        try await fixture.enqueueRead(false)
        let applied = try await fixture.gate.commitMatch(handle, snapshot: snapshot, expectedLocalRevision: handle.localRevision,
                                                        topics: [.read]) { _ in throw DeliveryTestError.mustNotApply }
        #expect(!applied)
        #expect(try await fixture.entryMode() == "active")
        #expect(try await fixture.syncRows().first?.requestedRead == false)
        #expect(try await fixture.claim(.sync) != nil)
    }

    @Test func unknownTransportBlocksMatchEvenAfterCancellationAndAbort() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueRead(false)
        let flight = try #require(try await fixture.claim(.sync))
        let handle = try await fixture.beginMatch()
        #expect(try await fixture.gate.settle(lease: flight.lease, transport: .unknown, now: fixture.now) == .blockedUnknown)
        #expect(try await fixture.gate.drainMatch(handle) == .blockedUnknown)
        await #expect(throws: PluginDeliveryError.invalidState) { _ = try await fixture.gate.beginMatchRead(handle) }
        try await fixture.gate.abortMatch(handle)
        #expect(try await fixture.entryMode() == "blockedUnknown")
        #expect(try await fixture.claim(.sync) == nil)
    }

    @Test(arguments: [false, true]) func basePathOrAccountReplacementNeverReauthorizesOldIDs(account: Bool) async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueRead(false)
        try await fixture.enqueueCompletion(unit: "two")
        let flight = try #require(try await fixture.claim(.sync))
        let replacement = try await fixture.database.dbPool.write { db in
            try PluginCompletionScope.bindServer(pluginID: "delivery",
                serverIdentity: account ? "https://server.test/server-a" : "https://server.test/server-b",
                rotateAccountGeneration: account, in: db)
        }
        #expect(replacement.serverScopeId != fixture.context.scope.serverScopeId)
        #expect((replacement.accountGeneration != fixture.context.scope.accountGeneration) == account)
        #expect(try await fixture.acknowledge(flight) == .stale)
        _ = try await fixture.gate.invalidateScope(expected: fixture.context.scope, replacement: replacement) { db, _ in
            try db.execute(sql: "DELETE FROM pluginSyncConfig WHERE pluginId = 'delivery'")
        }
        try await fixture.completionStore.reauthorizePaused(pluginID: "delivery", now: fixture.now)
        #expect(try await fixture.syncRows().isEmpty)
        #expect(try await fixture.completionRows().isEmpty)
        let context = fixture.context
        #expect(try await fixture.database.dbPool.read { db in
            try PluginSyncStore.captureContext(media: MediaIdentity(pluginId: "delivery", canonicalMediaId: "canonical", mediaKind: .manga),
                                               mediaKey: context.entry.mediaKey, in: db)
        } == nil)
    }

    @Test func consentRevisionAndTopicApprovalsAreCheckedInsideClaimAndAcknowledgment() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueRead(false)
        let flight = try #require(try await fixture.claim(.sync))
        try await fixture.database.dbPool.write { db in
            try db.execute(sql: "UPDATE pluginOriginConsent SET revision = 'replaced', approvedOutboundMask = 0 WHERE pluginId = 'delivery'")
        }
        #expect(try await fixture.acknowledge(flight) == .stale)
        #expect(try await fixture.baseline(.read) == nil)
        #expect(try await fixture.claim(.sync) == nil)
        #expect(try await fixture.syncRows().count == 1)
    }

    @Test func generalConnectAndStoredPreferencesDoNotApproveSyncTopics() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.database.dbPool.write { db in
            try db.execute(sql: "UPDATE pluginOriginConsent SET approvedOutboundMask = 0, approvedInboundMask = 0")
        }
        try await fixture.enqueueRead(false)
        #expect(try await fixture.syncRows().isEmpty)
        let context = fixture.context
        let authorization = fixture.authorization
        #expect(try await fixture.database.dbPool.read { db in
            try PluginSyncStore.captureInbound(context: context, authorization: authorization, in: db)
        } == nil)
    }

    @Test func additiveInboundCannotRacePendingOrInflightLocalIntent() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        let context = fixture.context
        let authorization = fixture.authorization
        let fence = try #require(try await fixture.database.dbPool.read { db in
            try PluginSyncStore.captureInbound(context: context, authorization: authorization, in: db)
        })
        try await fixture.enqueueRead(false)
        let flight = try #require(try await fixture.claim(.sync))
        #expect(try await fixture.database.dbPool.write { db in
            try PluginSyncStore.applyInbound(fence, topics: [.read], in: db) { _ in throw DeliveryTestError.mustNotApply }
        } == false)
        _ = try await fixture.acknowledge(flight)
        #expect(try await fixture.database.dbPool.write { db in
            try PluginSyncStore.applyInbound(fence, topics: [.read], in: db) { _ in throw DeliveryTestError.mustNotApply }
        } == false)
    }

    @Test func legacyQueueKeepsCreationOrderRetryAndExplicitReauthorization() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        let media = MediaIdentity(pluginId: "legacy", canonicalMediaId: "legacy-canonical", mediaKind: .manga)
        let context = fixture.completionStore.captureContext(media: media, mediaKey: "legacy-entry")
        let now = fixture.now
        #expect(context.serverScopeId == nil)
        try await fixture.database.dbPool.write { db in
            try PluginCompletionStore.enqueue(context: context, unitKey: "one", now: now, in: db)
            try PluginCompletionStore.enqueue(context: context, unitKey: "two", now: now.addingTimeInterval(1), in: db)
        }
        let due = try await fixture.completionStore.dueIntents(now: now.addingTimeInterval(2))
        #expect(due.map(\.unitKey) == ["one"])
        let intent = try #require(due.first)
        let attempt = try #require(try await fixture.completionStore.beginAttempt(intent, now: now))
        try await fixture.completionStore.finish(attempt, outcome: .retryable(.network), now: now)
        #expect(try await fixture.completionStore.dueIntents(now: now.addingTimeInterval(2)).isEmpty)
        try await fixture.database.dbPool.write { db in try PluginCompletionScope.rotate(pluginID: "legacy", in: db) }
        try await fixture.completionStore.reauthorizePaused(pluginID: "legacy", now: now)
        #expect(try await fixture.completionStore.dueIntents(now: now).first?.unitKey == "one")
    }

    @Test func disablingInFlightTopicRetiresOnlyAfterTransportSettlesAndDoesNotBackfillOnEnable() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueRead(false)
        let flight = try #require(try await fixture.claim(.sync))
        let now = fixture.now
        try await fixture.database.dbPool.write { db in
            let change = try PluginSyncConfigurationStore.setOutbound(.readState, enabled: false,
                                                                       pluginId: "delivery", now: now, in: db)
            try PluginSyncStore.discardPending(pluginID: "delivery", outboundTopics: change.disabledOutbound, in: db)
        }
        #expect(try await fixture.syncRows().count == 1)
        _ = try await fixture.acknowledge(flight)
        #expect(try await fixture.syncRows().isEmpty)
        try await fixture.database.dbPool.write { db in
            _ = try PluginSyncConfigurationStore.setOutbound(.readState, enabled: true, pluginId: "delivery", now: now, in: db)
        }
        #expect(try await fixture.claim(.sync) == nil)
    }

    @Test func pageDebounceHasBoundedCeilingAndReaderCloseFlushesIt() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        let context = fixture.context
        let authorization = fixture.authorization
        let now = fixture.now
        try await fixture.database.dbPool.write { db in
            for seconds in stride(from: 0, through: 110, by: 10) {
                _ = try PluginSyncStore.enqueue(context: context, topic: .page, unitKey: "one",
                                                 now: now.addingTimeInterval(Double(seconds)),
                                                 authorization: authorization, in: db)
            }
        }
        #expect(try await fixture.syncRows().first?.nextAttemptAt == now.addingTimeInterval(120))
        #expect(try await fixture.claim(.sync, at: now.addingTimeInterval(110)) == nil)
        try await fixture.database.dbPool.write { db in
            try PluginSyncStore.flushPages(context: context, now: now.addingTimeInterval(110), in: db)
        }
        #expect(try await fixture.claim(.sync, at: now.addingTimeInterval(110)) != nil)
    }

    @Test func completedLocalChapterNeverQueuesAutomaticPageWrite() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.database.dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO readProgressKey(pluginId, canonicalMediaId, mediaKind, chapterKey, provenance)
                VALUES ('delivery', 'canonical', 'manga', 'one', 'runtime')
                """)
        }
        try await fixture.enqueue(.page)
        #expect(try await fixture.syncRows().isEmpty)
    }

    @Test func membershipIsAcknowledgedBeforeCategoryChangesEvenWhenCoalescedLater() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        let context = fixture.context
        let authorization = fixture.authorization
        let now = fixture.now
        try await fixture.database.dbPool.write { db in
            _ = try PluginSyncStore.enqueue(context: context, topic: .library, now: now, authorization: authorization, in: db)
            _ = try PluginSyncStore.enqueue(context: context, topic: .categories, now: now, authorization: authorization, in: db)
            _ = try PluginSyncStore.enqueue(context: context, topic: .library, now: now, authorization: authorization, in: db)
        }
        let membership = try #require(try await fixture.claim(.sync))
        #expect(membership.sync.map(\.topic) == [.library])
        _ = try await fixture.acknowledge(membership)
        let categories = try #require(try await fixture.claim(.sync))
        #expect(categories.sync.map(\.topic) == [.categories])
        _ = try await fixture.acknowledge(categories)
    }

    @Test func cancellationRequestDoesNotDrainOrUnlockTransmittedMutation() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueRead(false)
        let flight = try #require(try await fixture.claim(.sync))
        let cancellation = DeliveryCancellationLatch()
        await fixture.gate.registerCancellation(lease: flight.lease) { cancellation.mark() }
        let handle = try await fixture.beginMatch()
        #expect(cancellation.count == 1)
        #expect(try await fixture.claim(.sync) == nil)
        let gate = fixture.gate
        let draining = Task { try await gate.drainMatch(handle) }
        _ = try await gate.settle(lease: flight.lease, transport: .unknown, now: fixture.now)
        #expect(try await draining.value == .blockedUnknown)
    }

    @Test func scopeReplacementInvalidatesBaselinesTombstonesCursorsAndRemoteBindingsTogether() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        let context = fixture.context
        let now = fixture.now
        try await fixture.database.dbPool.write { db in
            try PluginSyncStore.writeBaseline(context: context, values: [.init(unitKey: "one", field: .page, value: 7)],
                                               sequence: 1, now: now, in: db)
            try PluginSyncStore.recordRemoval(context: context, now: now, in: db)
            try PluginSyncStore.saveCursor(pluginID: "delivery", scope: context.scope, key: "library",
                                            watermark: "watermark", now: now, in: db)
        }
        let replacement = try await fixture.database.dbPool.write { db in
            try PluginCompletionScope.bindServer(pluginID: "delivery", serverIdentity: "https://server.test/server-b",
                                                  rotateAccountGeneration: false, in: db)
        }
        _ = try await fixture.gate.invalidateScope(expected: context.scope, replacement: replacement) { _, _ in }
        let counts = try await fixture.database.dbPool.read { db in
            try ["pluginSyncBaseline", "pluginSyncTombstone", "pluginSyncCursor", "pluginSyncEntryBinding"].map { table in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE pluginId = 'delivery'") ?? 0
            }
        }
        #expect(counts == [0, 0, 0, 0])
        #expect(try await fixture.database.dbPool.read { db in
            try PluginSyncStore.captureContext(media: .init(pluginId: "delivery", canonicalMediaId: "canonical", mediaKind: .manga),
                                               mediaKey: context.entry.mediaKey, in: db)
        } == nil)
    }

    @Test(arguments: [false, true]) func entryActionAndBarrierFencePullsEvenAfterDefinitiveSettlement(barrier: Bool) async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        let context = fixture.context
        let authorization = fixture.authorization
        let fence = try #require(try await fixture.database.dbPool.read { db in
            try PluginSyncStore.captureInbound(context: context, authorization: authorization, in: db)
        })
        let lease: PluginDeliveryLease
        if barrier {
            lease = try #require(try await fixture.gate.claimBarrier(pluginID: "delivery", expectedScope: context.scope))
        } else {
            lease = try #require(try await fixture.gate.claimEntry(entry: context, expectedScope: context.scope))
        }
        #expect(try await fixture.database.dbPool.read { db in
            try PluginSyncStore.captureInbound(context: context, authorization: authorization, in: db)
        } == nil)
        _ = try await fixture.gate.settle(lease: lease, transport: .definitive, now: fixture.now)
        #expect(try await fixture.database.dbPool.write { db in
            try PluginSyncStore.applyInbound(fence, topics: [.read], in: db) { _ in throw DeliveryTestError.mustNotApply }
        } == false)
    }

    @Test func configurationEpochRejectsOldAckWithoutReplacingAccountOrScope() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueRead(false)
        let flight = try #require(try await fixture.claim(.sync))
        let scope = try await fixture.database.dbPool.write { db in
            try PluginCompletionScope.rotate(pluginID: "delivery", in: db)
            return try PluginCompletionScope.serverScope(pluginID: "delivery", in: db)
        }
        let current = try #require(scope)
        let context = PluginDeliveryContext(entry: fixture.context.entry, canonicalMediaID: "canonical", scope: current)
        #expect(current.serverScopeId == fixture.context.scope.serverScopeId)
        #expect(current.accountGeneration == fixture.context.scope.accountGeneration)
        #expect(current.epoch != fixture.context.scope.epoch)
        #expect(try await fixture.acknowledge(flight) == .stale)
        #expect(try await fixture.database.dbPool.read { db in
            try PluginSyncStore.baseline(context: context, unitKey: "one", field: .read, in: db)
        } == nil)
        #expect(try await fixture.syncRows().first?.status == .paused)
        let store = PluginSyncStore(dbPool: fixture.database.dbPool)
        try await store.reauthorizePaused(pluginID: "delivery", now: fixture.now)
        let binding = PluginOriginBinding(pluginID: "delivery", scope: current, base: fixture.authorization.binding.base,
                                          consentRevision: fixture.authorization.binding.consentRevision)
        let authorization = PluginSyncAuthorization(binding: binding, supportedOutbound: .supported, supportedInbound: .supported)
        let claimed = try await fixture.gate.claimNext(entry: context, expectedScope: current, queue: .sync,
                                                       now: fixture.now, authorization: authorization)
        #expect(claimed?.sync.first?.requestedRead == false)
    }

    @Test func bindingQuarantinesUnprovenLegacyRowsInsteadOfAdoptingCurrentServer() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        let media = MediaIdentity(pluginId: "unproven", canonicalMediaId: "old", mediaKind: .manga)
        let context = fixture.completionStore.captureContext(media: media, mediaKey: "42")
        let now = fixture.now
        try await fixture.database.dbPool.write { db in
            try PluginCompletionStore.enqueue(context: context, unitKey: "1", now: now, in: db)
            _ = try PluginCompletionScope.bindServer(pluginID: "unproven", serverIdentity: "https://new.test/base",
                                                      rotateAccountGeneration: false, in: db)
        }
        try await fixture.completionStore.reauthorizePaused(pluginID: "unproven", now: now)
        let row = try #require(try await fixture.database.dbPool.read { db in
            try PluginCompletionIntent.fetchOne(db, sql: "SELECT * FROM pluginCompletionOutbox WHERE pluginId = 'unproven'")
        })
        #expect(row.serverScopeId == nil)
        #expect(row.status == .paused)
        #expect(row.pauseReason == .unknownOrigin)
        #expect(try await fixture.completionStore.dueIntents(now: now).isEmpty)
    }

    // MARK: - Cancellation, recovery and retirement

    private func leaseCount(_ fixture: DeliveryFixture) async throws -> Int {
        try await fixture.database.dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pluginDeliveryLease") ?? 0
        }
    }

    @Test func cancelledOwnerStillSettlesSoNeitherLeaseNorFlightSurvives() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueRead(true)
        let flight = try #require(try await fixture.claim(.sync))
        let gate = fixture.gate
        let now = fixture.now
        let owner = Task { () -> PluginDeliverySettlement in
            // Returns as soon as the task is cancelled, so settlement runs inside a cancelled task.
            try? await Task.sleep(nanoseconds: UInt64.max)
            return try await gate.settle(lease: flight.lease, transport: .definitive, now: now)
        }
        owner.cancel()
        #expect(try await owner.value == .settled(acknowledged: 0, stale: 0))
        #expect(try await leaseCount(fixture) == 0)
        let claimed = try await fixture.database.dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pluginSyncOutbox WHERE claimToken IS NOT NULL")
        }
        #expect(claimed == 0)
        // No flight is left for Match to wait on: this returns instead of hanging.
        let handle = try await fixture.beginMatch()
        #expect(try await gate.drainMatch(handle) == .drained)
    }

    @Test func cancelledTaskNeverLeavesAClaimBehind() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueRead(true)
        let gate = fixture.gate
        let context = fixture.context
        let authorization = fixture.authorization
        let now = fixture.now
        let claimer = Task { () -> PluginDeliveryClaim? in
            try? await Task.sleep(nanoseconds: UInt64.max)
            return try await gate.claimNext(entry: context, expectedScope: context.scope, queue: .sync, now: now,
                                            authorization: authorization)
        }
        claimer.cancel()
        await #expect(throws: CancellationError.self) { _ = try await claimer.value }
        #expect(try await leaseCount(fixture) == 0)
        #expect(try await fixture.claim(.sync) != nil)
    }

    @Test func cancelledMatchStillReopensItsEntry() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        let handle = try await fixture.beginMatch()
        #expect(try await fixture.entryMode() == "matching")
        let gate = fixture.gate
        let aborting = Task {
            try? await Task.sleep(nanoseconds: UInt64.max)
            try await gate.abortMatch(handle)
        }
        aborting.cancel()
        try await aborting.value
        #expect(try await fixture.entryMode() == "active")
        #expect(try await fixture.claim(.sync) == nil)
        _ = try await fixture.beginMatch()
    }

    @Test func launchRecoveryReopensAMatchThatDiedMidFlight() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        let handle = try await fixture.beginMatch()
        let context = fixture.context
        let before: Int64 = try await fixture.database.dbPool.read { db in
            try #require(try PluginSyncStore.entryRow(context, in: db))["generation"]
        }
        let restarted = PluginDeliveryGate(dbPool: fixture.database.dbPool)
        _ = try await restarted.uncertainLeases(pluginID: "delivery")
        #expect(try await fixture.entryMode() == "active")
        let after: Int64 = try await fixture.database.dbPool.read { db in
            try #require(try PluginSyncStore.entryRow(context, in: db))["generation"]
        }
        #expect(after > before)
        // The dead Match's handle is fenced out, and the entry can match and deliver again.
        await #expect(throws: PluginDeliveryError.scopeMismatch) { _ = try await restarted.drainMatch(handle) }
        _ = try await restarted.beginMatch(entry: context, expectedScope: context.scope, authorization: fixture.authorization)
    }

    @Test func matchAwaitsATransmittedFlightInsteadOfCancellingItAndThenReevaluates() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueRead(false)
        let flight = try #require(try await fixture.claim(.sync))
        let cancellation = DeliveryCancellationLatch()
        await fixture.gate.registerCancellation(lease: flight.lease) { cancellation.mark() }
        #expect(fixture.gate.permitsDispatch(lease: flight.lease)) // the request may now be on the wire
        let handle = try await fixture.beginMatch()
        #expect(cancellation.count == 0)
        let gate = fixture.gate
        let draining = Task { try await gate.drainMatch(handle) }
        // A definitive settlement releases the lease, so Match is not blocked by an unknown outcome.
        _ = try await gate.settle(lease: flight.lease, transport: .definitive, now: fixture.now)
        #expect(try await draining.value == .drained)
    }

    @Test func abandonedFlightEndsWithoutHangingDrainersAndStaysUncertain() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueRead(true)
        let flight = try #require(try await fixture.claim(.sync))
        await fixture.gate.cancelFlight(flight.lease.token)
        await fixture.gate.cancelFlight(flight.lease.token)
        let handle = try await fixture.beginMatch()
        #expect(try await fixture.gate.drainMatch(handle) == .blockedUnknown)
        #expect(try await fixture.entryMode() == "blockedUnknown")
    }

    @Test func personAttestedBarrierReleaseIsScopedAndLeavesEntryLeasesBlocked() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        let scope = fixture.context.scope
        let barrier = try #require(try await fixture.gate.claimBarrier(pluginID: "delivery", expectedScope: scope))
        _ = try await fixture.gate.settle(lease: barrier, transport: .unknown, now: fixture.now)
        #expect(try await fixture.entryMode() == "blockedUnknown")
        let other = PluginServerScope(serverScopeId: "other", serverIdentity: scope.serverIdentity,
                                      accountGeneration: scope.accountGeneration, epoch: scope.epoch)
        await #expect(throws: PluginOriginError.staleBinding) {
            try await fixture.gate.releaseUncertainBarrier(pluginID: "delivery", expectedScope: other)
        }
        #expect(try await fixture.entryMode() == "blockedUnknown")
        try await fixture.gate.releaseUncertainBarrier(pluginID: "delivery", expectedScope: scope)
        #expect(try await fixture.entryMode() == "active")
        try await fixture.gate.releaseUncertainBarrier(pluginID: "delivery", expectedScope: scope)
        #expect(try await fixture.gate.claimEntry(entry: fixture.context, expectedScope: scope) != nil)
    }

    @Test func readChapterRetiresItsStuckPageMarkerSoItNeitherWaitsNorBlocksInboundMerge() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueue(.page)
        let now = fixture.now
        // An earlier attempt failed, and the chapter was then read locally with no completion queued.
        try await fixture.database.dbPool.write { db in
            try db.execute(sql: "UPDATE pluginSyncOutbox SET lastAttemptAt = ?", arguments: [now])
            try ReadProgressKeyRecord(pluginId: "delivery", canonicalMediaId: "canonical", mediaKind: .manga,
                                      chapterKey: "one", markedAt: now, provenance: .runtime).save(db)
        }
        let context = fixture.context
        let authorization = fixture.authorization
        let fence = try await fixture.database.dbPool.read { db in
            try PluginSyncStore.captureInbound(context: context, authorization: authorization, in: db)
        }
        #expect(fence != nil)
        #expect(try await fixture.gate.dueEntries(queue: .sync, now: now).count == 1)
        #expect(try await fixture.claim(.sync) == nil)
        #expect(try await fixture.syncRows().isEmpty)
    }

    @Test func pausedReadMarkerNeitherBlocksNorSurvivesALaterCompletionForTheChapter() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueRead(false)
        try await fixture.database.dbPool.write { db in
            try db.execute(sql: "UPDATE pluginSyncOutbox SET status = 'paused', pauseReason = 'credentials'")
        }
        try await fixture.enqueueCompletion()
        let completion = try #require(try await fixture.claim(.completion))
        #expect(completion.completions.first?.unitKey == "one")
        #expect(try await fixture.syncRows().isEmpty)
        _ = try await fixture.acknowledge(completion)
        #expect(try await fixture.baseline(.read) == 1)
    }

    @Test func inactiveOwnerRefusesUnsentFlightsButNeverInterruptsOneThatAlreadyDispatched() async throws {
        let fixture = try DeliveryFixture()
        defer { fixture.database.cleanup() }
        try await fixture.enqueueRead(true)
        let flight = try #require(try await fixture.claim(.sync))
        let gate = fixture.gate
        gate.setDispatchActive(false, for: .sync)
        #expect(!gate.permitsDispatch(lease: flight.lease)) // nothing sent yet: stays queued
        gate.setDispatchActive(true, for: .sync)
        #expect(gate.permitsDispatch(lease: flight.lease)) // now it may be on the wire
        gate.setDispatchActive(false, for: .sync)
        #expect(gate.permitsDispatch(lease: flight.lease)) // a dispatched flight is never cut off
        _ = try await fixture.acknowledge(flight)
        // The flag is per owner: the completion queue is unaffected by an inactive sync queue.
        try await fixture.enqueueCompletion(unit: "two")
        let completion = try #require(try await fixture.claim(.completion))
        #expect(gate.permitsDispatch(lease: completion.lease))
    }
}

private enum DeliveryTestError: Error { case mustNotApply }

@MainActor
private final class DeliveryFixture {
    let database: TestDatabase
    let gate: PluginDeliveryGate
    let context: PluginDeliveryContext
    let authorization: PluginSyncAuthorization
    let completionStore: PluginCompletionStore
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        let database = try TestDatabase()
        self.database = database
        let now = now
        let values = try database.dbPool.write { db in
            let scope = try PluginCompletionScope.bindServer(pluginID: "delivery", serverIdentity: "https://server.test/server-a",
                                                             rotateAccountGeneration: false, in: db)
            let context = PluginDeliveryContext(entry: .init(pluginID: "delivery", mediaKind: .manga, mediaKey: "remote-entry"),
                                                canonicalMediaID: "canonical", scope: scope)
            try PluginSyncStore.bindEntry(context: context, unitKeys: ["one", "two"], now: now, in: db)
            _ = try PluginSyncConfigurationStore.replace(.init(pluginId: "delivery", outbound: .supported, inbound: .supported), now: now, in: db)
            try db.execute(sql: """
                INSERT INTO pluginOriginConsent(pluginId, serverScopeId, serverIdentity, accountGeneration,
                    usesMask, insecureAcknowledged, revision, approvedOutboundMask, approvedInboundMask)
                VALUES ('delivery', ?, ?, ?, 1, 0, 'consent', 31, 29)
                """, arguments: [scope.serverScopeId, scope.serverIdentity, scope.accountGeneration])
            let binding = PluginOriginBinding(pluginID: "delivery", scope: scope,
                                               base: try PluginServerBase.normalize("https://server.test/server-a"),
                                               consentRevision: "consent")
            return (context, PluginSyncAuthorization(binding: binding, supportedOutbound: .supported, supportedInbound: .supported))
        }
        context = values.0
        authorization = values.1
        gate = PluginDeliveryGate(dbPool: database.dbPool)
        completionStore = PluginCompletionStore(dbPool: database.dbPool,
            secrets: PluginSecretStore(keychain: InMemoryPluginSecretKeychain()),
            tokens: PluginSecretStore(keychain: InMemoryPluginSecretKeychain()))
    }

    func enqueueRead(_ read: Bool, unit: String = "one", origin: PluginSyncReadOrigin = .manual) async throws {
        let context = context
        let now = now
        let authorization = authorization
        try await database.dbPool.write { db in
            _ = try PluginSyncStore.enqueue(context: context, topic: .read, unitKey: unit, requestedRead: read,
                                             readOrigin: origin, now: now, authorization: authorization, in: db)
        }
    }

    func enqueue(_ topic: PluginSyncTopic) async throws {
        let context = context
        let now = now
        let authorization = authorization
        try await database.dbPool.write { db in
            _ = try PluginSyncStore.enqueue(context: context, topic: topic, unitKey: "one", now: now,
                                             authorization: authorization, in: db)
        }
    }

    func enqueueCompletion(unit: String = "one") async throws {
        let context = PluginCompletionContext(media: .init(pluginId: "delivery", canonicalMediaId: "canonical", mediaKind: .manga),
                                              mediaKey: context.entry.mediaKey, originatingEpoch: context.scope.epoch,
                                              serverScopeId: context.scope.serverScopeId)
        let now = now
        try await database.dbPool.write { db in
            try PluginCompletionStore.enqueue(context: context, unitKey: unit, now: now, in: db)
        }
    }

    func claim(_ queue: PluginDeliveryQueue, at date: Date? = nil) async throws -> PluginDeliveryClaim? {
        try await gate.claimNext(entry: context, expectedScope: context.scope, queue: queue, now: date ?? now,
                                 authorization: authorization)
    }

    func acknowledge(_ claim: PluginDeliveryClaim) async throws -> PluginDeliverySettlement {
        let references = claim.sync.map(\.deliveryReference) + claim.completions.compactMap(\.deliveryReference)
        return try await gate.settle(lease: claim.lease, receipts: references.map { .init(row: $0, outcome: .acknowledged) },
                                     transport: .definitive, now: now)
    }

    func beginMatch() async throws -> PluginMatchHandle {
        try await gate.beginMatch(entry: context, expectedScope: context.scope, authorization: authorization)
    }

    func syncRows() async throws -> [PluginSyncIntent] {
        try await database.dbPool.read { db in try PluginSyncIntent.fetchAll(db, sql: "SELECT * FROM pluginSyncOutbox ORDER BY id") }
    }

    func completionRows() async throws -> [PluginCompletionIntent] {
        try await database.dbPool.read { db in try PluginCompletionIntent.fetchAll(db, sql: "SELECT * FROM pluginCompletionOutbox ORDER BY id") }
    }

    func baseline(_ field: PluginSyncBaselineField) async throws -> Int64? {
        let context = context
        return try await database.dbPool.read { db in try PluginSyncStore.baseline(context: context, unitKey: "one", field: field, in: db) }
    }

    func entryMode() async throws -> String? {
        let context = context
        return try await database.dbPool.read { db in try PluginSyncStore.entryRow(context, in: db)?["mode"] }
    }
}

nonisolated private final class DeliveryCancellationLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    func mark() {
        lock.lock()
        value += 1
        lock.unlock()
    }
}
