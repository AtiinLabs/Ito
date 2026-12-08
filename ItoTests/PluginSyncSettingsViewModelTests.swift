import Foundation
import Testing
@testable import Ito

@MainActor
struct PluginSyncSettingsViewModelTests {
    private func makeModel(
        authority: FakeSyncAuthority,
        store: FakeSyncStore = FakeSyncStore(),
        recorder: SyncRecorder = SyncRecorder(),
        services: FakeReviewServices = FakeReviewServices(),
        inbound: PluginSyncInboundTopics = .supported
    ) -> PluginSyncSettingsViewModel {
        PluginSyncSettingsViewModel(
            pluginID: syncTestPluginID,
            pluginName: "Suwayomi",
            supportedOutbound: .supported,
            supportedInbound: inbound,
            authority: authority,
            store: store,
            services: services,
            mappings: FakeMappingStore(),
            localCategories: FakeLocalCategories(),
            runManualSync: { id in try recorder.record(id) }
        )
    }

    @Test func turningLibraryOnApprovesOnlyThatTopicOnTheCurrentBinding() async {
        let authority = FakeSyncAuthority()
        let model = makeModel(authority: authority)

        await model.load()
        await model.setSend(.library, on: true)

        #expect(authority.writes == [FakeSyncAuthority.Write(expectedRevision: "rev-1", outbound: [.library], inbound: [], approved: true)])
        #expect(model.sendOn == [.library])
        #expect(model.phase == .ready)
    }

    @Test func aStaleWriteReloadsTheNewBindingAndReportsTheFailure() async {
        let authority = FakeSyncAuthority()
        let model = makeModel(authority: authority)
        await model.load()

        authority.rejectNextWriteAsStale = true
        await model.setSend(.library, on: true)

        #expect(model.phase == .failed(.updateFailed))
        #expect(model.binding?.consentRevision == "rev-2")
        #expect(model.sendOn.isEmpty)

        await model.setSend(.readState, on: true)

        #expect(authority.writes.last?.expectedRevision == "rev-2")
        #expect(model.phase == .ready)
        #expect(model.sendOn == [.readState])
    }

    @Test func syncNowStaysDisabledWithoutAnyTopicAndNeverRunsTheSync() async {
        let recorder = SyncRecorder()
        let model = makeModel(authority: FakeSyncAuthority(), recorder: recorder)
        await model.load()

        #expect(model.canSyncNow == false)
        await model.syncNow()

        #expect(recorder.calls.isEmpty)
    }

    @Test func syncNowRunsOnlyWhenATopicIsOnAndReturnsToReady() async {
        let recorder = SyncRecorder()
        let authority = FakeSyncAuthority()
        authority.outbound = [.library]
        let model = makeModel(authority: authority, recorder: recorder)
        await model.load()

        #expect(model.canSyncNow)
        await model.syncNow()

        #expect(recorder.calls == [syncTestPluginID])
        #expect(model.phase == .ready)
    }

    @Test func aFailedManualSyncIsReportedAndStateIsReread() async {
        let recorder = SyncRecorder()
        recorder.failure = SyncTestFailure()
        let authority = FakeSyncAuthority()
        authority.outbound = [.library]
        let model = makeModel(authority: authority, recorder: recorder)
        await model.load()

        await model.syncNow()

        #expect(model.phase == .failed(.syncFailed))
        #expect(model.binding?.consentRevision == "rev-1")
    }

    @Test func anUnreadableBindingShowsUnavailableAndTurnsNothingOn() async {
        let authority = FakeSyncAuthority()
        authority.captureError = PluginOriginError.consentRequired
        authority.outbound = [.library]
        let model = makeModel(authority: authority)

        await model.load()

        #expect(model.phase == .unavailable)
        #expect(model.binding == nil)
        #expect(model.accountLabel == nil)
        #expect(model.sendOn.isEmpty)
        #expect(model.canSyncNow == false)
    }

    @Test func receiveRowsHideTopicsThePluginDoesNotSupport() async {
        let model = makeModel(authority: FakeSyncAuthority(), inbound: [.readState])
        await model.load()

        #expect(model.receiveRows == [.readState])
    }

    @Test func theHeaderCarriesTheFullServerBaseAndTheAccountLabel() async {
        let authority = FakeSyncAuthority()
        authority.label = "reader@home"
        let model = makeModel(authority: authority)

        await model.load()

        #expect(model.binding?.base.url.absoluteString == makeSyncTestBinding().base.url.absoluteString)
        #expect(model.accountLabel == "reader@home")
    }

    @Test func sendMyLibraryNeedsLibraryDeliveryApproved() async {
        let authority = FakeSyncAuthority()
        let model = makeModel(authority: authority)
        await model.load()
        #expect(model.canSendLibrary == false)

        await model.setSend(.library, on: true)

        #expect(model.canSendLibrary)
    }

    @Test func categoryMappingIsOfferedOnlyWhenCategoriesTravel() async {
        let withCategories = makeModel(authority: FakeSyncAuthority())
        #expect(withCategories.offersCategoryMapping)

        let noCategories = PluginSyncSettingsViewModel(
            pluginID: syncTestPluginID, pluginName: "Suwayomi",
            supportedOutbound: [.library, .readState], supportedInbound: [.readState],
            authority: FakeSyncAuthority(), store: FakeSyncStore(), services: FakeReviewServices(),
            mappings: FakeMappingStore(), localCategories: FakeLocalCategories(),
            runManualSync: { _ in }
        )
        #expect(noCategories.offersCategoryMapping == false)
    }

    @Test func theUnknownOutcomeCountIsShownSoThePersonCanFindThemAndClearsOnceResolved() async {
        let services = FakeReviewServices()
        services.unknown = [PluginSyncUnknownOutcome(id: "series-1", title: "Meadow Atlas", waitingCount: 2),
                            PluginSyncUnknownOutcome(id: "server", title: nil, waitingCount: 0)]
        let model = makeModel(authority: FakeSyncAuthority(), services: services)

        await model.load()
        #expect(model.unknownCount == 2)

        services.unknown = []
        await model.load()
        #expect(model.unknownCount == 0)
    }

    @Test func anUnreadableBindingLeavesNoStaleUnknownCount() async {
        let services = FakeReviewServices()
        services.unknown = [PluginSyncUnknownOutcome(id: "server", title: nil, waitingCount: 0)]
        let authority = FakeSyncAuthority()
        let model = makeModel(authority: authority, services: services)
        await model.load()

        authority.captureError = SyncTestFailure()
        await model.load()

        #expect(model.phase == .unavailable)
        #expect(model.unknownCount == 0)
    }
}
