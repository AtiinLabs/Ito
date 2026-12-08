import Combine
import Foundation
import Testing
import ito_runner
@testable import Ito

@MainActor
struct PluginManagementViewModelTests {
    @Test func searchDebouncesAndSendsOnlyTheLatestQuery() async throws {
        let env = try Env()
        await env.model.appear()
        await env.model.openEntry("downloads")
        env.model.updateQuery("a")
        env.model.updateQuery("ab")
        await env.clock.waitUntil(started: 2, active: 1)
        #expect(await env.clock.delays == [0.4, 0.4])
        await env.clock.release()
        await env.model.pendingSearch?.value
        #expect(env.loader.requests.compactMap(\.query) == ["ab"])
        #expect(env.model.query == "ab")
    }

    @Test func shortQueryBelowMinimumIsNotSent() async throws {
        let env = try Env()
        env.loader.search = SearchSpec(placeholder: "Search", minChars: 3)
        await env.model.appear()
        await env.model.openEntry("downloads")
        env.model.updateQuery("ab")
        await env.clock.waitUntil(started: 1, active: 1)
        await env.clock.release()
        await env.model.pendingSearch?.value
        #expect(env.loader.requests.compactMap(\.query).isEmpty)
    }

    @Test func pollingUsesClampedIntervalAndPausesAfterThreeFailuresUntilResumed() async throws {
        let env = try Env()
        env.loader.refresh = .poll(intervalS: 1)
        var calls = 0
        env.loader.respond = { [loader = env.loader] request in
            calls += 1
            if calls > 1 { throw TestFailure.refresh }
            return loader.makePage(request)
        }
        await env.model.appear()
        await env.model.openEntry("downloads")
        for round in 1...3 {
            await env.clock.waitUntil(started: round, active: 1)
            await env.clock.release()
        }
        for await paused in env.model.$isRefreshPaused.values where paused { break }
        #expect(await env.clock.delays == [3, 3, 3])
        #expect(env.model.staleFailure == .failed)
        #expect(env.model.page != nil)

        env.loader.respond = { [loader = env.loader] request in loader.makePage(request) }
        await env.model.resumeRefresh()
        #expect(env.model.isRefreshPaused == false)
        #expect(env.model.staleFailure == nil)
        await env.clock.waitUntil(started: 4, active: 1)
    }

    @Test func inactiveAppAndHiddenScreenStopPollingWithoutRequests() async throws {
        let env = try Env()
        env.loader.refresh = .poll(intervalS: 30)
        await env.model.appear()
        await env.model.openEntry("downloads")
        await env.clock.waitUntil(started: 1, active: 1)
        env.model.setActive(false)
        await env.clock.waitUntil(started: 1, active: 0)
        env.model.setActive(true)
        await env.clock.waitUntil(started: 2, active: 1)
        env.model.disappear()
        await env.clock.waitUntil(started: 2, active: 0)
        #expect(env.loader.requests.count == 1)
    }

    @Test func manualAndOnAppearPoliciesNeverSchedulePolling() async throws {
        for policy in [RefreshPolicy.manual, .onAppear, .unknown] {
            let env = try Env()
            env.loader.refresh = policy
            await env.model.appear()
            await env.model.openEntry("downloads")
            #expect(await env.clock.delays.isEmpty)
        }
    }

    @Test func scheduleClampsIntervalAndPausesAfterThirtyMinutes() {
        #expect(PluginManagementRefreshSchedule.interval(for: .poll(intervalS: 1)) == 3)
        #expect(PluginManagementRefreshSchedule.interval(for: .poll(intervalS: 90)) == 90)
        #expect(PluginManagementRefreshSchedule.interval(for: .poll(intervalS: 9_000)) == 300)
        #expect(PluginManagementRefreshSchedule.interval(for: .manual) == nil)
        var schedule = PluginManagementRefreshSchedule()
        #expect(schedule.nextDelay(policy: .poll(intervalS: 10), now: 100) == 10)
        #expect(schedule.nextDelay(policy: .poll(intervalS: 10), now: 100 + 1_799) == 10)
        #expect(schedule.nextDelay(policy: .poll(intervalS: 10), now: 100 + 1_800) == nil)
        #expect(schedule.isPaused)
        schedule.resume(now: 5_000)
        #expect(schedule.nextDelay(policy: .poll(intervalS: 10), now: 5_000) == 10)
        schedule.recordFailure()
        schedule.recordFailure()
        schedule.recordSuccess()
        schedule.recordFailure()
        schedule.recordFailure()
        #expect(schedule.isPaused == false)
        schedule.recordFailure()
        #expect(schedule.isPaused)
    }

    @Test func rowActionTargetsTheRowThenReloadsAfterAcknowledgement() async throws {
        let env = try Env()
        let remove = ActionDescriptor(id: "remove", title: "Remove", risk: .destructive, inputs: [], enabled: true)
        env.loader.rows = [Row(id: "r1", title: "Chapter 12", badges: [], status: .normal, accessory: .none, actions: [remove])]
        env.actions.result = ActionResult(outcome: .done, effects: [])
        await env.model.appear()
        await env.model.openEntry("downloads")
        await env.model.invoke(remove, row: env.loader.rows[0])
        #expect(env.actions.calls.map(\.actionID) == ["remove"])
        #expect(env.actions.calls.first?.target == .row(pageId: "downloads", rowId: "r1", params: [:]))
        #expect(env.model.result?.tone == .success)
        #expect(env.model.runningActionID == nil)
        #expect(env.loader.requests.count == 2)
    }

    @Test func pageActionTargetsThePageAndStartedIsNotPresentedAsCompletion() async throws {
        let env = try Env()
        let stop = ActionDescriptor(id: "stop", title: "Stop", risk: .stateChanging, inputs: [], enabled: true)
        env.actions.result = ActionResult(outcome: .started, effects: [])
        await env.model.appear()
        await env.model.openEntry("downloads")
        await env.model.invoke(stop)
        #expect(env.actions.calls.first?.target == .page(pageId: "downloads", params: [:]))
        #expect(env.model.result?.tone == .neutral)
    }

    @Test func disabledActionDoesNotReachTheService() async throws {
        let env = try Env()
        let off = ActionDescriptor(id: "off", title: "Off", risk: .safe, inputs: [], enabled: false)
        await env.model.appear()
        await env.model.openEntry("downloads")
        await env.model.invoke(off)
        #expect(env.actions.calls.isEmpty)
    }

    @Test func cancelledActionLeavesNoBannerSpinnerOrReload() async throws {
        let env = try Env()
        let run = ActionDescriptor(id: "run", title: "Run", risk: .safe, inputs: [], enabled: true)
        env.actions.failure = PluginActionFailure.cancelled
        await env.model.appear()
        await env.model.openEntry("downloads")
        await env.model.invoke(run)
        #expect(env.model.result == nil)
        #expect(env.model.runningActionID == nil)
        #expect(env.loader.requests.count == 1)
    }

    @Test func unknownMutationOutcomeIsReportedAndStateIsRefreshed() async throws {
        let env = try Env()
        let run = ActionDescriptor(id: "run", title: "Run", risk: .stateChanging, inputs: [], enabled: true)
        env.actions.failure = PluginActionFailure.unknownMutationOutcome
        await env.model.appear()
        await env.model.openEntry("downloads")
        await env.model.invoke(run)
        #expect(env.model.result?.tone == .warning)
        #expect(env.loader.requests.count == 2)
    }

    @Test func needsCheckComesFromTheDurableStateAndSurvivesADismissedBanner() async throws {
        let env = try Env()
        let start = ActionDescriptor(id: "start", title: "Start", risk: .stateChanging, inputs: [], enabled: true)
        // A fresh model (as after relaunch) learns of the hold without any in-memory result.
        env.actions.barrierUncertain = true
        await env.model.appear()
        #expect(env.model.needsServerCheck)
        #expect(env.model.result == nil)

        await env.model.openEntry("downloads")
        env.actions.result = ActionResult(outcome: .started, effects: [])
        await env.model.invoke(start)
        env.model.dismissResult()
        #expect(env.model.result == nil)
        #expect(env.model.needsServerCheck)
    }

    @Test func actionThatLeavesAHoldMakesTheNeedStateAppearWithoutReopening() async throws {
        let env = try Env()
        let start = ActionDescriptor(id: "start", title: "Start", risk: .stateChanging, inputs: [], enabled: true)
        await env.model.appear()
        await env.model.openEntry("downloads")
        #expect(env.model.needsServerCheck == false)
        env.actions.onInvoke = { $0.barrierUncertain = true }
        await env.model.invoke(start)
        #expect(env.model.needsServerCheck)
    }

    @Test func pullToRefreshRereadsTheNeedsCheckState() async throws {
        let env = try Env()
        await env.model.appear()
        await env.model.openEntry("downloads")
        #expect(env.model.needsServerCheck == false)
        env.actions.barrierUncertain = true
        await env.model.refresh()
        #expect(env.model.needsServerCheck)
        env.actions.barrierUncertain = false
        await env.model.refresh()
        #expect(env.model.needsServerCheck == false)
    }

    @Test func checkedReleaseCallsTheServiceThenRereadsTheServer() async throws {
        let env = try Env()
        env.actions.barrierUncertain = true
        await env.model.appear()
        await env.model.openEntry("downloads")
        let reads = env.loader.requests.count

        await env.model.acknowledgeUnknownOutcome()
        #expect(env.actions.acknowledged == [env.model.pluginID])
        #expect(env.model.needsServerCheck == false)
        #expect(env.model.result?.tone == .neutral)
        #expect(env.loader.requests.count == reads + 1)
        #expect(env.model.isReleasingOutcome == false)
    }

    @Test func noReleaseIsPossibleWhenNothingIsHeld() async throws {
        let env = try Env()
        let run = ActionDescriptor(id: "run", title: "Run", risk: .safe, inputs: [], enabled: true)
        env.actions.failure = PluginActionFailure.unknownMutationOutcome
        await env.model.appear()
        await env.model.openEntry("downloads")
        await env.model.invoke(run)
        // An unconfirmed read-only action leaves no lease, so there is nothing to release.
        #expect(env.model.needsServerCheck == false)
        await env.model.acknowledgeUnknownOutcome()
        #expect(env.actions.acknowledged.isEmpty)
    }

    @Test func refusedReleaseReportsTheChangedServerInsteadOfClaimingARelease() async throws {
        let env = try Env()
        env.actions.barrierUncertain = true
        await env.model.appear()
        await env.model.openEntry("downloads")
        env.actions.acknowledgeFailure = PluginActionFailure.scopeChanged
        env.actions.checkFailure = PluginActionFailure.scopeChanged

        await env.model.acknowledgeUnknownOutcome()
        #expect(env.actions.acknowledged.isEmpty)
        #expect(env.model.result?.tone == .warning)
        #expect(env.model.needsServerCheck == false)
    }

    @Test func openPageEffectNavigatesToTheRestoreStatusPage() async throws {
        let env = try Env()
        let restore = ActionDescriptor(id: "restore", title: "Restore", risk: .destructive, inputs: [], enabled: true)
        env.actions.result = ActionResult(outcome: .started, effects: [.openPage(pageId: "restore-status", params: ["job": "1"])])
        await env.model.appear()
        await env.model.openEntry("downloads")
        await env.model.invoke(restore)
        #expect(env.model.page?.title == "restore-status")
        #expect(env.model.depth == 2)
        #expect(env.loader.requests.last?.params == ["job": "1"])
    }

    @Test func serverLinkOpensOnlyAfterHostConfirmationAndAwaitsExplicitRefresh() async throws {
        let env = try Env()
        await env.model.appear()
        await env.model.openEntry("downloads")
        await env.model.select(.serverLink(relativePath: ""))
        #expect(env.browser.opened == 0)
        #expect(env.model.browserConfirmation?.address == "https://server.example/base/")
        #expect(env.model.awaitingStatusRefresh == false)
        env.model.cancelBrowser()
        #expect(env.browser.opened == 0)
        #expect(env.model.browserConfirmation == nil)

        await env.model.select(.serverLink(relativePath: ""))
        env.model.confirmBrowser()
        #expect(env.browser.opened == 1)
        #expect(env.model.awaitingStatusRefresh)
        await env.model.refresh()
        #expect(env.model.awaitingStatusRefresh == false)
    }

    @Test func failedBrowserRevalidationDoesNotClaimAHandoff() async throws {
        let env = try Env()
        env.browser.launchFailure = PluginManagementFailure.staleBinding
        await env.model.appear()
        await env.model.openEntry("downloads")
        await env.model.select(.serverLink(relativePath: "settings"))
        env.model.confirmBrowser()
        #expect(env.browser.opened == 0)
        #expect(env.model.awaitingStatusRefresh == false)
        #expect(env.model.loadState == .failed(.staleBinding))
    }

    @Test func replacedScopeClearsStaleContentInsteadOfShowingIt() async throws {
        let env = try Env()
        await env.model.appear()
        await env.model.openEntry("downloads")
        env.loader.binding.declarationGeneration = UUID()
        await env.model.refresh()
        #expect(env.model.loadState == .failed(.staleBinding))
        #expect(env.model.hasContent == false)
        #expect(env.model.page == nil)
    }

    @Test func refreshFailureKeepsEarlierContentAndMarksItStale() async throws {
        let env = try Env()
        await env.model.appear()
        await env.model.openEntry("downloads")
        env.loader.respond = { _ in throw TestFailure.refresh }
        await env.model.refresh()
        #expect(env.model.page != nil)
        #expect(env.model.staleFailure == .failed)
    }

    @Test func backFromFirstPageReturnsToIndexAndStopsPageWork() async throws {
        let env = try Env()
        env.loader.refresh = .poll(intervalS: 30)
        await env.model.appear()
        await env.model.openEntry("downloads")
        await env.clock.waitUntil(started: 1, active: 1)
        env.model.back()
        #expect(env.model.page == nil)
        #expect(env.model.depth == 0)
        #expect(env.model.selectedEntryID == nil)
        #expect(env.model.index != nil)
        await env.clock.waitUntil(started: 1, active: 0)
    }

    @Test func filterSelectionIsSentAndClearedExplicitly() async throws {
        let env = try Env()
        env.loader.filters = [.choice(id: "kind", title: "Kind",
                                      options: [ActionChoiceOption(value: "opaque:book", label: "Book")], selected: nil)]
        await env.model.appear()
        await env.model.openEntry("downloads")
        await env.model.selectFilter(id: "kind", value: "opaque:book")
        #expect(env.loader.requests.last?.filters == ["kind": "opaque:book"])
        await env.model.selectFilter(id: "kind", value: nil)
        #expect(env.loader.requests.last?.filters.isEmpty == true)
    }

    @Test func entryNavigationIsInertWithoutAnOwner() async throws {
        let env = try Env()
        #expect(env.model.canActivate(.entry(entry: EntryRef(kind: .manga, key: "k"))) == false)
        #expect(env.model.canActivate(.page(pageId: "p", params: [:])))
        #expect(env.model.canActivate(.unknown) == false)
        #expect(env.model.canActivate(nil) == false)
    }

    @Test func nativePopRestoresEarlierLevelsThroughTheSessionAndIsIdempotent() async throws {
        let env = try Env()
        await env.model.appear()
        await env.model.openEntry("downloads")
        await env.model.select(.page(pageId: "child", params: [:]))
        #expect(env.model.levels.map { $0.page?.title } == ["downloads", "child"])
        #expect(env.model.depth == 2)
        env.model.pop(to: 1)
        #expect(env.model.depth == 1)
        #expect(env.model.page?.title == "downloads")
        env.model.pop(to: 1)
        #expect(env.model.depth == 1)
        env.model.pop(to: 0)
        #expect(env.model.depth == 0)
        #expect(env.model.index != nil)
        #expect(env.loader.requests.count == 2)
    }

    @Test func repeatedAppearanceWhileVisibleDoesNotRefetch() async throws {
        let env = try Env()
        await env.model.appear()
        await env.model.openEntry("downloads")
        await env.model.appear()
        await env.model.appear()
        #expect(env.loader.requests.count == 1)
        env.model.disappear()
        await env.model.appear()
        #expect(env.loader.requests.count == 2)
    }

    // MARK: Fixtures

    private enum TestFailure: Error { case refresh }

    @MainActor private final class Env {
        let loader: ManagementLoader
        let actions = FakeActions()
        let browser = FakeBrowser()
        let clock = ManualClock()
        let model: PluginManagementViewModel

        init() throws {
            loader = try ManagementLoader()
            let clock = clock
            model = PluginManagementViewModel(
                session: loader.session(), actions: actions, browser: browser.launcher,
                header: nil, openEntry: nil, now: { 0 }, sleep: { try await clock.sleep($0) })
        }
    }

    @MainActor private final class ManagementLoader: PluginManagementLoading {
        var binding: PluginOriginBinding
        var refresh: RefreshPolicy = .manual
        var search: SearchSpec? = SearchSpec(placeholder: "Search", minChars: 1)
        var filters: [FilterSpec] = []
        var rows: [Row] = []
        var respond: ((PageRequest) async throws -> ManagementPage?)?
        private(set) var requests: [PageRequest] = []

        init() throws {
            let base = try PluginServerBase.normalize("https://server.example/base")
            binding = PluginOriginBinding(pluginID: "plugin", scope: PluginServerScope(
                serverScopeId: "scope", serverIdentity: base.identity, accountGeneration: "session", epoch: "epoch"),
                base: base, consentRevision: "consent")
        }

        func session() -> PluginManagementSession { PluginManagementSession(pluginID: binding.pluginID, loader: self) }
        func capture(pluginID: String) throws -> PluginOriginBinding { binding }
        func check(_ binding: PluginOriginBinding) throws {
            guard binding == self.binding else { throw PluginManagementFailure.staleBinding }
        }
        func index(binding: PluginOriginBinding) async throws -> ManagementIndex? {
            ManagementIndex(entries: [ManagementEntry(id: "downloads", title: "Downloads")])
        }
        func page(_ request: PageRequest, binding: PluginOriginBinding) async throws -> ManagementPage? {
            requests.append(request)
            if let respond { return try await respond(request) }
            return makePage(request)
        }

        func makePage(_ request: PageRequest) -> ManagementPage {
            ManagementPage(
                title: request.pageId,
                sections: [Section(id: "main", layout: .list, rows: rows, actions: [])],
                search: search, filters: filters, actions: [], refresh: refresh)
        }
    }

    @MainActor private final class FakeActions: PluginActionServicing {
        struct Call { let actionID: String; let target: ActionTarget }
        private(set) var calls: [Call] = []
        var result = ActionResult(outcome: .done, effects: [])
        var failure: Error?

        func offeredActions(pluginID: String, query: ActionsQuery) async throws -> [ActionDescriptor] { [] }
        func invoke(pluginID: String, query: ActionsQuery, actionID: String,
                    entry: PluginDeliveryContext?) async throws -> ActionResult {
            calls.append(Call(actionID: actionID, target: query.target))
            onInvoke?(self)
            if let failure { throw failure }
            return result
        }
        func retire(pluginID: String) async {}
        func cancelAll() async {}
        private(set) var acknowledged: [String] = []
        var acknowledgeFailure: Error?
        var barrierUncertain = false
        var checkFailure: Error?
        var onInvoke: (@MainActor (FakeActions) -> Void)?
        func serverNeedsCheck(pluginID: String) async throws -> Bool {
            if let checkFailure { throw checkFailure }
            return barrierUncertain
        }
        func acknowledgeUnknownOutcome(pluginID: String) async throws {
            if let acknowledgeFailure { throw acknowledgeFailure }
            acknowledged.append(pluginID)
            barrierUncertain = false
        }
    }

    @MainActor private final class FakeBrowser {
        private(set) var opened = 0
        var launchFailure: Error?

        var launcher: PluginManagementBrowserLauncher {
            PluginManagementBrowserLauncher(
                server: { [unowned self] _ in
                    PluginManagementBrowserConfirmation(
                        address: "https://server.example/base/", requiresInsecureTransportConfirmation: false) {
                            if let failure = self.launchFailure { throw failure }
                            self.opened += 1
                        }
                },
                external: { _ in throw PluginManagementFailure.invalidRequest })
        }
    }

    /// Deterministic replacement for `Task.sleep`: nothing elapses until the test releases it.
    private actor ManualClock {
        private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        private var cancelled: Set<UUID> = []
        private var observers: [CheckedContinuation<Void, Never>] = []
        private(set) var delays: [TimeInterval] = []

        func sleep(_ delay: TimeInterval) async throws {
            let id = UUID()
            delays.append(delay)
            notify()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if cancelled.contains(id) {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        waiters[id] = continuation
                    }
                    notify()
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
        }

        func release() {
            let pending = waiters
            waiters = [:]
            pending.values.forEach { $0.resume() }
            notify()
        }

        func waitUntil(started: Int, active: Int) async {
            while delays.count < started || waiters.count != active {
                await withCheckedContinuation { observers.append($0) }
            }
        }

        private func cancel(_ id: UUID) {
            cancelled.insert(id)
            waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            notify()
        }

        private func notify() {
            let pending = observers
            observers = []
            pending.forEach { $0.resume() }
        }
    }
}
