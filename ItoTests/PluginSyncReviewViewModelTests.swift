import Foundation
import Testing
@testable import Ito

@MainActor
struct PluginSyncReviewViewModelTests {
    private func change(_ id: String, paused: PluginCompletionPauseReason? = nil) -> PluginSyncQueuedChange {
        PluginSyncQueuedChange(id: id, title: "Meadow Atlas", topic: .readState, chapterLabel: "Chapter 9", page: nil,
                               pauseReason: paused, failureCount: 3, nextAttempt: nil)
    }

    private func match(_ kinds: [PluginMatchChangeKind: Int]) -> PluginMatchPreview {
        PluginMatchPreview(
            groups: kinds.map { kind, count in
                PluginMatchChangeGroup(kind: kind, changes: (0..<count).map {
                    PluginMatchChange(id: "\(kind)-\($0)", title: "Title \($0)", chapterLabel: nil)
                })
            },
            revision: "local-1"
        )
    }

    // MARK: Waiting Changes

    @Test func waitingChangesSplitPausedFromWaitingAndNameTheServer() async {
        let services = FakeReviewServices()
        services.changes = [change("a", paused: .retryLimit), change("b"), change("c")]
        let model = PluginWaitingChangesViewModel(pluginID: syncTestPluginID, authority: FakeSyncAuthority(),
                                                  store: FakeSyncStore(), services: services)

        await model.load()

        #expect(model.paused.map(\.id) == ["a"])
        #expect(model.waiting.map(\.id) == ["b", "c"])
        #expect(model.serverAddress == makeSyncTestBinding().base.url.absoluteString)
        #expect(model.phase == .ready)
    }

    @Test func anUnreadableQueueIsAnErrorNeverAnEmptyList() async {
        let services = FakeReviewServices()
        services.changes = [change("a")]
        let model = PluginWaitingChangesViewModel(pluginID: syncTestPluginID, authority: FakeSyncAuthority(),
                                                  store: FakeSyncStore(), services: services)
        await model.load()

        services.changesError = SyncTestFailure()
        await model.load()

        #expect(model.phase == .failed(.loadFailed))
        #expect(model.waiting.isEmpty && model.paused.isEmpty)
    }

    @Test func discardingPausedChangesAsksTheStoreForThisPluginAndRereads() async {
        let services = FakeReviewServices()
        services.changes = [change("a", paused: .credentials)]
        let store = FakeSyncStore()
        let model = PluginWaitingChangesViewModel(pluginID: syncTestPluginID, authority: FakeSyncAuthority(),
                                                  store: store, services: services)
        await model.load()

        services.changes = []
        await model.discardPaused()

        #expect(store.discardCalls == [syncTestPluginID])
        #expect(model.paused.isEmpty)
        #expect(model.phase == .ready)
    }

    @Test func aFailedRetryIsReportedAndTheQueueStillShowsThePausedWork() async {
        let services = FakeReviewServices()
        services.changes = [change("a", paused: .sourceError)]
        let store = FakeSyncStore()
        store.resolveError = SyncTestFailure()
        let model = PluginWaitingChangesViewModel(pluginID: syncTestPluginID, authority: FakeSyncAuthority(),
                                                  store: store, services: services)
        await model.load()

        await model.retryPaused()

        #expect(model.phase == .failed(.retryFailed))
        #expect(model.paused.map(\.id) == ["a"])
    }

    @Test func withoutPausedWorkTheResolveActionsDoNothing() async {
        let store = FakeSyncStore()
        let model = PluginWaitingChangesViewModel(pluginID: syncTestPluginID, authority: FakeSyncAuthority(),
                                                  store: store, services: FakeReviewServices())
        await model.load()

        await model.discardPaused()
        await model.retryPaused()

        #expect(store.discardCalls.isEmpty && store.reauthorizeCalls.isEmpty)
    }

    // MARK: Needs a Check

    private let seriesOutcome = PluginSyncUnknownOutcome(id: "series-1", title: "Meadow Atlas", waitingCount: 3)
    private let serverOutcome = PluginSyncUnknownOutcome(id: "server", title: nil, waitingCount: 0)

    private func waitingModel(_ services: FakeReviewServices,
                              authority: FakeSyncAuthority = FakeSyncAuthority()) -> PluginWaitingChangesViewModel {
        PluginWaitingChangesViewModel(pluginID: syncTestPluginID, authority: authority, store: FakeSyncStore(), services: services)
    }

    @Test func unknownOutcomesLoadWithTheQueueInTheOrderTheServiceReturnsThem() async {
        let services = FakeReviewServices()
        services.changes = [change("a")]
        services.unknown = [seriesOutcome, serverOutcome]
        let model = waitingModel(services)

        await model.load()

        #expect(model.unknown == [seriesOutcome, serverOutcome])
        #expect(model.waiting.map(\.id) == ["a"])
        #expect(model.phase == .ready)
    }

    @Test func unreadableOutcomesAreAnErrorNeverAnEmptyNeedsACheckList() async {
        let services = FakeReviewServices()
        services.unknown = [seriesOutcome]
        let model = waitingModel(services)
        await model.load()

        services.unknownError = SyncTestFailure()
        await model.load()

        #expect(model.phase == .failed(.loadFailed))
        #expect(model.unknown.isEmpty)
        #expect(!model.canResolveUnknown(seriesOutcome))
    }

    @Test func sendAgainNamesTheLoadedOutcomeAndBindingThenReloadsWithoutIt() async {
        let services = FakeReviewServices()
        services.unknown = [seriesOutcome, serverOutcome]
        let model = waitingModel(services)
        await model.load()

        await model.resolveUnknown(seriesOutcome, .sendAgain)

        #expect(services.resolveCalls == [.init(consentRevision: "rev-1", outcomeID: "series-1", resolution: .sendAgain)])
        #expect(model.unknown == [serverOutcome])
        #expect(model.phase == .ready)
    }

    @Test func discardingWaitingChangesAsksForTheDiscardResolutionOfThatSeriesOnly() async {
        let services = FakeReviewServices()
        services.unknown = [seriesOutcome, serverOutcome]
        let model = waitingModel(services)
        await model.load()

        await model.resolveUnknown(seriesOutcome, .discard)

        #expect(services.resolveCalls.map(\.outcomeID) == ["series-1"])
        #expect(services.resolveCalls.map(\.resolution) == [.discard])
        #expect(model.unknown == [serverOutcome])
    }

    @Test func theServerWideOutcomeIsReleasedByItsOwnAction() async {
        let services = FakeReviewServices()
        services.unknown = [seriesOutcome, serverOutcome]
        let model = waitingModel(services)
        await model.load()

        await model.resolveUnknown(serverOutcome, .discard)

        #expect(services.resolveCalls.map(\.outcomeID) == ["server"])
        #expect(model.unknown == [seriesOutcome])
    }

    @Test func aResolutionNamesTheBindingTheScreenLoadedNeverAFreshCapture() async {
        let services = FakeReviewServices()
        services.unknown = [seriesOutcome]
        let authority = FakeSyncAuthority()
        let model = waitingModel(services, authority: authority)
        await model.load()

        authority.rotate(revision: "rev-2")
        await model.resolveUnknown(seriesOutcome, .sendAgain)

        #expect(services.resolveCalls.map(\.consentRevision) == ["rev-1"])
    }

    @Test func aStaleResolutionIsReportedAndTheListIsReread() async {
        let services = FakeReviewServices()
        services.unknown = [seriesOutcome]
        services.rejectNextResolveAsStale = true
        let model = waitingModel(services)
        await model.load()

        await model.resolveUnknown(seriesOutcome, .discard)

        #expect(model.phase == .failed(.outcomeChanged))
        #expect(model.unknown == [seriesOutcome])
    }

    @Test func aFailedResolutionIsReportedAndTheOutcomeStaysListedAsNeedingACheck() async {
        let services = FakeReviewServices()
        services.unknown = [seriesOutcome]
        services.resolveError = SyncTestFailure()
        let model = waitingModel(services)
        await model.load()

        await model.resolveUnknown(seriesOutcome, .sendAgain)

        #expect(model.phase == .failed(.resolveFailed))
        #expect(model.unknown == [seriesOutcome])
    }

    @Test func anOutcomeThatIsNotListedIsNeverResolved() async {
        let services = FakeReviewServices()
        services.unknown = [seriesOutcome]
        let model = waitingModel(services)
        await model.load()

        await model.resolveUnknown(serverOutcome, .discard)

        #expect(services.resolveCalls.isEmpty)
    }

    // MARK: Send My Library

    @Test func sendQueuesExactlyThePreviewedLibraryOnTheLoadedBinding() async {
        let services = FakeReviewServices()
        let model = PluginSendLibraryViewModel(pluginID: syncTestPluginID, authority: FakeSyncAuthority(), services: services)
        await model.load()

        let queued = await model.send()

        #expect(queued)
        #expect(services.sendCalls == [services.sendPreview])
    }

    @Test func sendIsUnavailableWhenNothingWouldBeAdded() async {
        let services = FakeReviewServices()
        services.sendPreview = PluginSendLibraryPreview(addCount: 0, alreadyOnServerCount: 5, revision: "lib-1")
        let model = PluginSendLibraryViewModel(pluginID: syncTestPluginID, authority: FakeSyncAuthority(), services: services)
        await model.load()

        #expect(model.canSend == false)
        #expect(await model.send() == false)
        #expect(services.sendCalls.isEmpty)
    }

    @Test func aFailedSendKeepsTheScreenOpenWithAFreshPreview() async {
        let services = FakeReviewServices()
        services.sendError = SyncTestFailure()
        let model = PluginSendLibraryViewModel(pluginID: syncTestPluginID, authority: FakeSyncAuthority(), services: services)
        await model.load()

        services.sendPreview = PluginSendLibraryPreview(addCount: 17, alreadyOnServerCount: 41, revision: "lib-2")
        let queued = await model.send()

        #expect(queued == false)
        #expect(model.phase == .failed(.sendFailed))
        #expect(model.preview?.revision == "lib-2")
    }

    @Test func aStaleSendIsReportedAsAChangedServer() async {
        let services = FakeReviewServices()
        services.sendError = PluginOriginError.staleBinding
        let model = PluginSendLibraryViewModel(pluginID: syncTestPluginID, authority: FakeSyncAuthority(), services: services)
        await model.load()

        _ = await model.send()

        #expect(model.phase == .failed(.serverChanged))
    }

    // MARK: Match Server State

    @Test func applyIsOfferedOnlyForACompletePreviewWithChanges() async {
        let services = FakeReviewServices()
        services.matchResult = .ready(match([.markUnread: 5]))
        let model = PluginMatchServerStateViewModel(pluginID: syncTestPluginID, authority: FakeSyncAuthority(), services: services)
        await model.load()
        #expect(model.canApply)

        services.matchResult = .ready(PluginMatchPreview(groups: [], revision: "local-2"))
        await model.load()

        #expect(model.canApply == false)
    }

    @Test func groupsListLoweringChangesBeforeAdditionsInTheBoardsOrder() async {
        let services = FakeReviewServices()
        services.matchResult = .ready(match([.addToLibrary: 4, .removeFromLibrary: 2, .lowerPagePosition: 3]))
        let model = PluginMatchServerStateViewModel(pluginID: syncTestPluginID, authority: FakeSyncAuthority(), services: services)

        await model.load()

        #expect(model.groups.map(\.kind) == [.removeFromLibrary, .lowerPagePosition, .addToLibrary])
        #expect(model.count(of: .removeFromLibrary) == 2)
    }

    @Test func anUnknownEarlierDeliveryBlocksMatchAndOffersNoApply() async {
        let services = FakeReviewServices()
        services.matchResult = .blockedUnknown
        let model = PluginMatchServerStateViewModel(pluginID: syncTestPluginID, authority: FakeSyncAuthority(), services: services)

        await model.load()

        #expect(model.phase == .blockedUnknown)
        #expect(model.preview == nil)
        #expect(model.canApply == false)
        #expect(await model.apply() == false)
        #expect(services.applyCalls.isEmpty)
    }

    @Test func applyConfirmsThePreviewedChangesAndReportsSuccessOnlyWhenApplied() async {
        let services = FakeReviewServices()
        let preview = match([.markUnread: 5])
        services.matchResult = .ready(preview)
        let model = PluginMatchServerStateViewModel(pluginID: syncTestPluginID, authority: FakeSyncAuthority(), services: services)
        await model.load()

        let applied = await model.apply()

        #expect(applied)
        #expect(services.applyCalls == [preview])
    }

    @Test func aSupersededApplyIsNeverReportedAsApplied() async {
        let services = FakeReviewServices()
        services.matchResult = .ready(match([.markUnread: 1]))
        services.applyResult = .superseded
        let model = PluginMatchServerStateViewModel(pluginID: syncTestPluginID, authority: FakeSyncAuthority(), services: services)
        await model.load()

        #expect(await model.apply() == false)
        #expect(model.phase == .failed(.superseded))
    }

    @Test func aFailedApplyIsUnconfirmedRatherThanRolledBack() async {
        let services = FakeReviewServices()
        services.matchResult = .ready(match([.markUnread: 1]))
        services.applyError = SyncTestFailure()
        let model = PluginMatchServerStateViewModel(pluginID: syncTestPluginID, authority: FakeSyncAuthority(), services: services)
        await model.load()

        #expect(await model.apply() == false)
        #expect(model.phase == .failed(.applyUnconfirmed))
    }

    @Test func anUnreadableServerStateOffersNoApply() async {
        let services = FakeReviewServices()
        let model = PluginMatchServerStateViewModel(pluginID: syncTestPluginID, authority: FakeSyncAuthority(), services: services)

        await model.load()

        #expect(model.phase == .failed(.previewFailed))
        #expect(model.canApply == false)
    }
}
