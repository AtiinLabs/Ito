import Foundation
import GRDB
import Testing
import ito_runner
@testable import Ito

/// Runs the real action service against a real `PluginDeliveryGate` and database. Only the WASM guest is scripted.
@MainActor
struct PluginActionServiceTests {
    // MARK: Host-step loop

    @Test func hostStepLoopConfirmsEachStepOnceThenReleasesTheBarrier() async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        env.guests.offers = [Fixtures.mutation]
        env.guests.script = { request, _ in
            guard request.continuation != nil else {
                return ActionResult(outcome: .needsHostStep(token: SecretValue("step-one"),
                    step: .confirm(confirmation: Fixtures.confirmation, risk: .stateChanging)), effects: [])
            }
            return ActionResult(outcome: .done, effects: [])
        }
        let result = try await env.invoke()
        #expect(result.outcome == .done)
        #expect(env.presenter.stepConfirmations == 1)
        let requests = env.guests.requests
        #expect(requests.count == 2)
        #expect(requests[1].continuation?.step == 1)
        #expect(requests[1].continuation?.token == SecretValue("step-one"))
        #expect(requests[1].continuation?.result == .confirmed)
        #expect(requests[1].inputs.isEmpty)
        #expect(try await env.leases().isEmpty)
        #expect(env.recorder.events == [.terminal(.done)])
    }

    // MARK: Started (B1.3)

    @Test func startedLeavesTheBarrierUncertainUntilThePersonReleasesIt() async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        env.guests.offers = [Fixtures.mutation]
        env.guests.script = { _, _ in ActionResult(outcome: .started, effects: []) }
        #expect(try await env.invoke().outcome == .started)
        #expect(try await env.leases() == [Lease(key: "server", state: "uncertain")])
        // Waiting can't help here, so the refusal must not read as "another action is running".
        await #expect(throws: PluginActionFailure.awaitingCheck) { try await env.invoke() }

        try await env.service.acknowledgeUnknownOutcome(pluginID: env.id)
        #expect(try await env.leases().isEmpty)
        env.guests.script = { _, _ in ActionResult(outcome: .done, effects: []) }
        #expect(try await env.invoke().outcome == .done)
    }

    @Test func releasingTheBarrierDoesNotReleaseAnEntrysUncertainLease() async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        env.guests.offers = [Fixtures.mutation]
        env.guests.script = { _, _ in ActionResult(outcome: .started, effects: []) }
        _ = try await env.invoke(onEntry: true)
        let held = Lease(key: env.entry.entry.resourceKey, state: "uncertain")
        #expect(try await env.leases() == [held])
        // Every entry lease, certain or not, excludes the server-wide barrier. Only Waiting Changes can release
        // it, so the refusal must not send the person to Manage Server (which shows nothing for an entry lease).
        await #expect(throws: PluginActionFailure.awaitingEntryCheck) { try await env.invoke() }
        #expect(try await env.service.serverNeedsCheck(pluginID: env.id) == false)

        try await env.service.acknowledgeUnknownOutcome(pluginID: env.id)
        #expect(try await env.leases() == [held])
    }

    @Test func releaseAfterServerChangeIsRefusedAndKeepsTheHold() async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        env.guests.offers = [Fixtures.mutation]
        env.guests.script = { _, _ in ActionResult(outcome: .started, effects: []) }
        _ = try await env.invoke()
        #expect(env.settings.setByUser(pluginId: env.id, key: "server", value: "https://server.example/server-b"))
        await #expect(throws: PluginActionFailure.scopeChanged) {
            try await env.service.acknowledgeUnknownOutcome(pluginID: env.id)
        }
        #expect(try await env.leases() == [Lease(key: "server", state: "uncertain")])
    }

    // MARK: Persistent "needs a check" state (N1)

    @Test func needsCheckIsDurableStateNotTheLastResult() async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        #expect(try await env.service.serverNeedsCheck(pluginID: env.id) == false)
        env.guests.offers = [Fixtures.mutation]
        env.guests.script = { _, _ in ActionResult(outcome: .started, effects: []) }
        _ = try await env.invoke()
        // Nothing in memory (banner, result) is consulted: a fresh read of the gate says the hold remains.
        #expect(try await env.service.serverNeedsCheck(pluginID: env.id))

        try await env.service.acknowledgeUnknownOutcome(pluginID: env.id)
        #expect(try await env.service.serverNeedsCheck(pluginID: env.id) == false)
    }

    @Test func needsCheckSurvivesRelaunchRecoveryOfAnInterruptedAction() async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        let entered = EnteredSignal()
        env.guests.offers = [Fixtures.mutation]
        env.guests.script = { _, _ in
            await entered.fire()
            return try await Fixtures.parkUntilCancelled()
        }
        let task = Task { try await env.invoke() }
        await entered.wait()
        // A new process owns a new gate instance; the previous instance's active lease is now uncertain.
        let relaunched = try env.relaunchedService()
        #expect(try await relaunched.serverNeedsCheck(pluginID: env.id))
        try await relaunched.acknowledgeUnknownOutcome(pluginID: env.id)
        #expect(try await relaunched.serverNeedsCheck(pluginID: env.id) == false)
        await env.service.retire(pluginID: env.id)
        _ = await task.failure
    }

    @Test func refusalWordingNamesOnlyTheSurfaceThatCanRelease() async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        env.guests.offers = [Fixtures.mutation]
        env.guests.script = { _, _ in ActionResult(outcome: .started, effects: []) }
        // The same entry's own uncertain lease blocks that entry: released from Waiting Changes.
        _ = try await env.invoke(onEntry: true)
        await #expect(throws: PluginActionFailure.awaitingEntryCheck) { try await env.invoke(onEntry: true) }

        // An uncertain server barrier blocks everything: released from Manage Server.
        let barrier = try await Env.make()
        defer { barrier.cleanup() }
        barrier.guests.offers = [Fixtures.mutation]
        barrier.guests.script = { _, _ in ActionResult(outcome: .started, effects: []) }
        _ = try await barrier.invoke()
        await #expect(throws: PluginActionFailure.awaitingCheck) { try await barrier.invoke(onEntry: true) }
    }

    @Test func anEntrysUncertainLeaseIsNotTheServerBarrier() async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        env.guests.offers = [Fixtures.mutation]
        env.guests.script = { _, _ in ActionResult(outcome: .started, effects: []) }
        _ = try await env.invoke(onEntry: true)
        #expect(try await env.service.serverNeedsCheck(pluginID: env.id) == false)
    }

    @Test func aLiveActionIsBusyNotAwaitingACheck() async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        let entered = EnteredSignal()
        env.guests.offers = [Fixtures.mutation]
        env.guests.script = { _, _ in
            await entered.fire()
            return try await Fixtures.parkUntilCancelled()
        }
        let task = Task { try await env.invoke() }
        await entered.wait()
        await #expect(throws: PluginActionFailure.busy) { try await env.invoke() }
        await env.service.retire(pluginID: env.id)
        _ = await task.failure
    }

    @Test func unconfirmedReadOnlyOutcomeHoldsNothingToRelease() async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        env.guests.offers = [Fixtures.read]
        env.guests.script = { _, _ in ActionResult(outcome: .unknown, effects: []) }
        await #expect(throws: PluginActionFailure.unknownMutationOutcome) { try await env.invoke(actionID: Fixtures.read.id) }
        #expect(try await env.leases().isEmpty)
        #expect(try await env.service.serverNeedsCheck(pluginID: env.id) == false)
    }

    // MARK: Cancel and retire after the claim (B2)

    @Test(arguments: [false, true])
    func retireAfterClaimBeforeDispatchReleasesTheLeaseAndTheFlight(onEntry: Bool) async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        let entered = EnteredSignal()
        env.guests.offers = [Fixtures.mutation]
        env.guests.script = { _, _ in
            await entered.fire()
            return try await Fixtures.parkUntilCancelled()
        }
        let task = Task { try await env.invoke(onEntry: onEntry) }
        await entered.wait()
        #expect(try await env.leases().count == 1)

        await env.service.retire(pluginID: env.id)
        let failure = await task.failure
        #expect(failure is CancellationError || failure as? PluginActionFailure == .cancelled)
        #expect(try await env.leases().isEmpty)
        // A leaked in-memory flight would make this drain wait forever.
        #expect(try await env.drainScope() == .drained)
        #expect(env.recorder.events == [.stopped(.notSent)])
    }

    @Test(arguments: [false, true])
    func retireAfterDispatchIsUnknownAndKeepsTheLeaseUncertain(onEntry: Bool) async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        let entered = EnteredSignal()
        env.guests.offers = [Fixtures.mutation]
        env.guests.script = { _, guest in
            guest.dispatchedRequest(unknown: false)
            await entered.fire()
            return try await Fixtures.parkUntilCancelled()
        }
        let task = Task { try await env.invoke(onEntry: onEntry) }
        await entered.wait()

        await env.service.retire(pluginID: env.id)
        // A transmitted request is never reported as cancelled, not sent, or safe to try again.
        #expect(await task.failure as? PluginActionFailure == .unknownMutationOutcome)
        let key = onEntry ? env.entry.entry.resourceKey : "server"
        #expect(try await env.leases() == [Lease(key: key, state: "uncertain")])
        #expect(try await env.drainScope() == .unknownOutcome(1))
        #expect(env.recorder.events == [.stopped(.unknown)])
    }

    @Test func transmittedRequestThatFailsWithoutAnOutcomeIsUnknownNotTheTransportError() async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        env.guests.offers = [Fixtures.mutation]
        env.guests.script = { _, guest in
            guest.dispatchedRequest(unknown: true)
            throw URLError(.timedOut)
        }
        await #expect(throws: PluginActionFailure.unknownMutationOutcome) { try await env.invoke() }
        #expect(try await env.leases() == [Lease(key: "server", state: "uncertain")])
        #expect(env.recorder.events == [.stopped(.unknown)])
    }

    @Test func aReadThatFailsWithoutAnOutcomeNeverMakesTheActionUnknown() async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        env.guests.offers = [Fixtures.mutation]
        env.guests.script = { _, guest in
            guest.dispatchedRequest(mutation: false, unknown: true)
            throw Fixtures.Boom()
        }
        await #expect(throws: Fixtures.Boom.self) { try await env.invoke() }
        #expect(try await env.leases().isEmpty)
        #expect(env.recorder.events == [.stopped(.notSent)])
    }

    @Test func failureBeforeAnyRequestRethrowsAndReleasesTheLease() async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        env.guests.offers = [Fixtures.mutation]
        env.guests.script = { _, _ in throw Fixtures.Boom() }
        await #expect(throws: Fixtures.Boom.self) { try await env.invoke() }
        #expect(try await env.leases().isEmpty)
        #expect(env.recorder.events == [.stopped(.notSent)])
    }

    @Test func confirmedDoneThenScopeChangeReportsMayHaveBeenAppliedNotNotSent() async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        let settings = env.settings
        let id = env.id
        env.guests.offers = [Fixtures.mutation]
        env.guests.script = { _, guest in
            // The scope moves after the plugin confirmed, before the host can publish.
            guest.afterNextCheck { _ = settings.setByUser(pluginId: id, key: "theme", value: "compact") }
            return ActionResult(outcome: .done, effects: [])
        }
        await #expect(throws: PluginActionFailure.confirmedResultNotShown) { try await env.invoke() }
        #expect(try await env.leases().isEmpty)
        #expect(env.recorder.events == [.stopped(.unknown)])
    }

    // MARK: Safe actions (m6)

    @Test func safeActionTakesNoLeaseAndLeavesGenerationsAlone() async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        // An uncertain barrier excludes every mutation, but a read-only action never needed the lane.
        env.guests.offers = [Fixtures.mutation, Fixtures.read]
        env.guests.script = { _, _ in ActionResult(outcome: .started, effects: []) }
        _ = try await env.invoke()
        let before = try await env.generation()

        let probe = Probe()
        let pool = env.database.dbPool
        env.guests.script = { _, _ in
            await probe.record(try await pool.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pluginDeliveryLease WHERE state = 'active'")
            })
            return ActionResult(outcome: .done, effects: [])
        }
        #expect(try await env.invoke(actionID: Fixtures.read.id).outcome == .done)
        #expect(await probe.values == [0])
        #expect(try await env.generation() == before)
        #expect(try await env.leases() == [Lease(key: "server", state: "uncertain")])
    }

    @Test func safeActionTakesTheLeaseOnlyWhenTheGuestAsksForAnUpload() async throws {
        let env = try await Env.make()
        defer { env.cleanup() }
        env.guests.offers = [Fixtures.read]
        let probe = Probe()
        let pool = env.database.dbPool
        env.guests.script = { request, _ in
            await probe.record(try await pool.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pluginDeliveryLease") })
            guard request.continuation != nil else {
                // An invalid media type fails before any request is built, so nothing is sent.
                return ActionResult(outcome: .needsHostStep(token: SecretValue("upload"), step: .multipartUpload(
                    request: ServerRequest(url: SecretValue("https://server.example/server-a/upload"), headers: [:]),
                    fields: [], file: MultipartFile(name: "file", fileHandle: "none", filename: "a.bin", mediaType: "invalid"))),
                    effects: [])
            }
            return ActionResult(outcome: .noChange, effects: [])
        }
        #expect(try await env.invoke(actionID: Fixtures.read.id).outcome == .noChange)
        #expect(await probe.values == [0, 1])
        #expect(env.presenter.actionConfirmations == 1)
        #expect(env.guests.requests[1].continuation?.result == .failed(code: .policyDenied, httpStatus: nil, remote: .notSent))
        #expect(try await env.leases().isEmpty)
    }
}

// MARK: - Fixtures

private nonisolated enum Fixtures {
    struct Boom: Error {}

    static let confirmation = Confirmation(title: "Continue", message: "Continue?", confirmLabel: "Continue")
    static let mutation = ActionDescriptor(id: "mutate", title: "Mutate", risk: .stateChanging, inputs: [], enabled: true)
    static let read = ActionDescriptor(id: "read", title: "Read", risk: .safe, inputs: [], enabled: true)

    /// Terminates only by cancellation; there is no elapsed time anything depends on.
    static func parkUntilCancelled() async throws -> ActionResult {
        try await Task.sleep(nanoseconds: 86_400_000_000_000)
        throw Boom()
    }
}

private struct Lease: Equatable {
    let key: String
    let state: String
}

private actor EnteredSignal {
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fire() {
        fired = true
        waiters.forEach { $0.resume() }
        waiters = []
    }

    func wait() async {
        if fired { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private actor Probe {
    private(set) var values: [Int] = []
    func record(_ value: Int?) { values.append(value ?? -1) }
}

private extension Task where Failure == Error {
    /// The thrown error, or nil when the task succeeded.
    var failure: Error? {
        get async {
            if case .failure(let error) = await result { return error }
            return nil
        }
    }
}

private nonisolated final class ScriptedGuest: PluginActionGuest, @unchecked Sendable {
    private let lock = NSLock()
    private let validate: @Sendable () throws -> Void
    private let owner: ScriptedGuests
    private var dispatched = false
    private var dispatchedMutation = false
    private var unknownTransport = false
    private var hook: (@Sendable () -> Void)?

    init(owner: ScriptedGuests, validate: @escaping @Sendable () throws -> Void) {
        self.owner = owner
        self.validate = validate
    }

    /// `mutation: false` models a read (GET): it leaves the transport but can never change the server.
    func dispatchedRequest(mutation: Bool = true, unknown: Bool) {
        lock.withLock {
            dispatched = true
            dispatchedMutation = dispatchedMutation || mutation
            unknownTransport = unknown && mutation
        }
    }

    /// Runs once, right after the next successful currency check (that is, after the guest produced its result).
    func afterNextCheck(_ run: @escaping @Sendable () -> Void) { lock.withLock { hook = run } }

    func features() async -> PluginFeatures { [.actions, .actionHostSteps, .actionInputs] }
    func offeredActions(_ query: ActionsQuery) async throws -> ActionsResponse? {
        try checkCurrent()
        return ActionsResponse(actions: owner.offers)
    }

    func runAction(_ request: ActionRequest) async throws -> ActionResult? {
        try checkCurrent()
        owner.record(request)
        return try await owner.script(request, self)
    }

    func checkCurrent() throws {
        try Task.checkCancellation()
        try validate()
        let run = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { hook = nil }
            return hook
        }
        run?()
    }

    func retire() {}
    var didDispatchRequest: Bool { lock.withLock { dispatched } }
    var didDispatchMutation: Bool { lock.withLock { dispatchedMutation } }
    var transportSettlement: PluginTransportSettlement { lock.withLock { unknownTransport ? .unknown : .definitive } }
}

private nonisolated final class ScriptedGuests: PluginActionGuestProviding, @unchecked Sendable {
    typealias Script = @Sendable (ActionRequest, ScriptedGuest) async throws -> ActionResult

    private let lock = NSLock()
    private let authority: PluginSiteAuthority
    private var storedOffers: [ActionDescriptor] = []
    private var storedScript: Script = { _, _ in ActionResult(outcome: .done, effects: []) }
    private var storedRequests: [ActionRequest] = []

    init(authority: PluginSiteAuthority) { self.authority = authority }

    var offers: [ActionDescriptor] {
        get { lock.withLock { storedOffers } }
        set { lock.withLock { storedOffers = newValue } }
    }

    var script: Script {
        get { lock.withLock { storedScript } }
        set { lock.withLock { storedScript = newValue } }
    }

    var requests: [ActionRequest] { lock.withLock { storedRequests } }
    func record(_ request: ActionRequest) { lock.withLock { storedRequests.append(request) } }

    func makeGuest(binding: PluginOriginBinding, operation: PluginNetworkOperation,
                   validateDispatch: @escaping @Sendable () throws -> Void) async throws -> any PluginActionGuest {
        let authority = authority
        let check: @Sendable () throws -> Void = {
            try authority.checkBinding(binding)
            try validateDispatch()
        }
        try check()
        return ScriptedGuest(owner: self, validate: check)
    }
}

@MainActor private final class RecordingPresenter: PluginActionPresenter {
    private(set) var actionConfirmations = 0
    private(set) var stepConfirmations = 0

    func collectInputs(for action: ActionDescriptor, scope: PluginActionPresentationScope) async throws -> PluginActionInputSubmission {
        PluginActionInputSubmission(values: [:], fileInputIDs: [])
    }

    func confirm(action: ActionDescriptor, scope: PluginActionPresentationScope) async throws -> Bool {
        actionConfirmations += 1
        return true
    }

    func confirm(step: ito_runner.Confirmation, risk: ActionRisk, scope: PluginActionPresentationScope) async throws -> Bool {
        stepConfirmations += 1
        return true
    }

    func pickFile(selection: FileSelection, scope: PluginActionPresentationScope) async throws -> PluginActionSelectedDocument {
        throw PluginActionFailure.unavailable
    }

    func shareFile(at url: URL, scope: PluginActionPresentationScope) async throws -> Bool { throw PluginActionFailure.unavailable }
    func authorize(request: OAuthRequest, scope: PluginActionPresentationScope) async throws -> SecretValue {
        throw PluginActionFailure.unavailable
    }

    func cancel(invocationID: UUID) {}
}

@MainActor private final class ReconciliationRecorder {
    enum Event: Equatable {
        case terminal(ActionOutcome)
        case stopped(RemoteDisposition)
    }

    private(set) var events: [Event] = []

    func record(_ value: PluginActionReconciliation) {
        switch value {
        case .terminal(_, _, _, let outcome): events.append(.terminal(outcome))
        case .stopped(_, _, _, let remote): events.append(.stopped(remote))
        }
    }
}

@MainActor private final class Env {
    let id = "action.service.test"
    let database: TestDatabase
    let settings: PluginSettingsStore
    let authority: PluginSiteAuthority
    let gate: PluginDeliveryGate
    private let quiescence: QuiescenceBox
    let guests: ScriptedGuests
    let presenter = RecordingPresenter()
    let recorder = ReconciliationRecorder()
    let entry: PluginDeliveryContext
    let service: PluginActionService
    private let scope: PluginServerScope
    private let root: URL

    private init(database: TestDatabase, settings: PluginSettingsStore, authority: PluginSiteAuthority,
                 gate: PluginDeliveryGate, quiescence: QuiescenceBox,
                 entry: PluginDeliveryContext, scope: PluginServerScope, root: URL) throws {
        self.database = database
        self.settings = settings
        self.authority = authority
        self.entry = entry
        self.scope = scope
        self.root = root
        self.gate = gate
        self.quiescence = quiescence
        guests = ScriptedGuests(authority: authority)
        let files = try PluginActionFileStore(root: root)
        let recorder = recorder
        service = PluginActionService(
            site: authority, gate: gate, factory: guests, contexts: settings.networkContexts, files: files,
            transfer: PluginActionTransfer(files: files, trust: settings.trust, cookies: settings.cookies),
            presenter: presenter, permitsActivity: { true }, reconciliation: { recorder.record($0) })
    }

    static func make() async throws -> Env {
        let id = "action.service.test"
        let database = try TestDatabase()
        let settings = PluginSettingsStore(dbPool: database.dbPool, domainFactory: { ActionTestDomain(domainName: $0) },
            secrets: PluginSecretStore(keychain: InMemoryPluginSecretKeychain()),
            cookies: PluginCookieJar(keychain: InMemoryPluginSecretKeychain()),
            tokens: PluginSecretStore(keychain: InMemoryPluginSecretKeychain()),
            trust: PluginTrustStore(keychain: InMemoryPluginSecretKeychain()), networkPolicy: NetworkPolicyCenter())
        try settings.registerInstalledPlugin(manifestId: id, filenameId: id)
        try settings.prepare(pluginId: id)
        #expect(settings.set(pluginId: id, key: "server", value: "https://server.example/server-a"))
        #expect(settings.set(pluginId: id, key: "account", value: "Reader"))
        let plugin = InstalledPlugin(url: URL(fileURLWithPath: "/fixture.ito"),
            info: PluginInfo(id: id, name: "Actions", version: "1", minAppVersion: "1.9.0",
                             url: "https://documentation.example/project", features: ["user_origin"]),
            iconData: nil,
            binary: PluginBinaryInterface(abiVersion: 3, imports: [], kinds: [.manga],
                                          features: [.userOrigin, .syncPush, .syncPull, .actions, .pages]))
        let controls: [Control] = [
            .init(id: "server", title: "Server", kind: .text(.init(defaultValue: "", flags: [.url]))),
            .init(id: "account", title: "Account", kind: .text(.init(defaultValue: ""))),
            .init(id: "password", title: "Password", kind: .secret(.init()))
        ]
        let surface = SettingsSurface.form(SettingsForm(sections: [.init(id: "main", title: "", controls: controls)]))
        let wire = SiteDeclaration(userOrigin: UserOrigin(settingId: "server", http: .privateNetworkOnly,
            uses: [.sync, .actions, .pages, .images, .linkHandling, .signIn], accountSettingIds: ["account", "password"],
            accountLabelSettingId: "account"))
        let gate = PluginDeliveryGate(dbPool: database.dbPool)
        let quiescence = QuiescenceBox()
        // The same wiring production uses: the authority's cleanup drains the gate for the old scope.
        let authority = PluginSiteAuthority(settings: settings, consents: PluginOriginConsentStore(dbPool: database.dbPool),
            declarationLoader: { _ in (wire, surface) }, invalidateDelivery: { _, old, replacement in
                await quiescence.set(try await gate.invalidateScope(expected: old, replacement: replacement) { _, _ in })
            })
        authority.register([id: plugin], onChange: { _ in })
        try await authority.prepare(plugin: plugin)
        let request = try #require(try authority.pendingConsent(pluginID: id))
        try await authority.grant(request, acknowledgeInsecureHTTP: false)
        let scope = try authority.captureBinding(pluginID: id, use: .actions).scope
        let context = PluginDeliveryContext(entry: .init(pluginID: id, mediaKind: .manga, mediaKey: "remote-entry"),
                                            canonicalMediaID: "canonical", scope: scope)
        try await database.dbPool.write { db in
            try PluginSyncStore.bindEntry(context: context, unitKeys: ["one"], now: Date(timeIntervalSince1970: 1_800_000_000), in: db)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ActionServiceTests-\(UUID().uuidString)")
        return try Env(database: database, settings: settings, authority: authority, gate: gate, quiescence: quiescence,
                       entry: context, scope: scope, root: root)
    }

    /// A second service over the same database with a new gate instance, as after a relaunch.
    func relaunchedService() throws -> PluginActionService {
        let files = try PluginActionFileStore(root: root.appendingPathComponent("relaunched"))
        return PluginActionService(
            site: authority, gate: PluginDeliveryGate(dbPool: database.dbPool), factory: guests,
            contexts: settings.networkContexts, files: files,
            transfer: PluginActionTransfer(files: files, trust: settings.trust, cookies: settings.cookies),
            presenter: presenter, permitsActivity: { true }, reconciliation: { _ in })
    }

    func cleanup() {
        database.cleanup()
        try? FileManager.default.removeItem(at: root)
    }

    /// A server-wide action by default; `onEntry` targets the bound entry (entry lease).
    func invoke(actionID: String = Fixtures.mutation.id, onEntry: Bool = false) async throws -> ActionResult {
        let target: ActionTarget = onEntry ? .entry(entry: EntryRef(kind: .manga, key: entry.entry.mediaKey)) : .source
        return try await service.invoke(pluginID: id, query: ActionsQuery(target: target), actionID: actionID,
                                        entry: onEntry ? entry : nil)
    }

    func leases() async throws -> [Lease] {
        try await database.dbPool.read { db in
            try GRDB.Row.fetchAll(db, sql: "SELECT resourceKey, state FROM pluginDeliveryLease ORDER BY resourceKey")
                .map { Lease(key: $0["resourceKey"], state: $0["state"]) }
        }
    }

    func generation() async throws -> Int64? {
        try await database.dbPool.read { db in try Int64.fetchOne(db, sql: "SELECT generation FROM pluginDeliveryEntry") }
    }

    /// Moves the plugin to another server the way a user does, then runs the authority's cleanup, which waits for
    /// every in-memory flight of the old scope (as an account or server change does) and reports what remained.
    func drainScope() async throws -> PluginScopeQuiescence {
        #expect(settings.setByUser(pluginId: id, key: "server", value: "https://other.example/server-b"))
        try await authority.cleanup(pluginID: id)
        return try #require(await quiescence.value)
    }
}

private actor QuiescenceBox {
    private(set) var value: PluginScopeQuiescence?
    func set(_ value: PluginScopeQuiescence) { self.value = value }
}

private struct ActionTestDomain: LegacyDefaultsDomain {
    let domainName: String
    func persistentDomain() -> [String: Any] { [:] }
    func removeObject(forKey key: String) {}
}
