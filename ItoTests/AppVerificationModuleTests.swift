import Foundation
import Security
import Testing
import ito_runner
@testable import Ito

/// A solver the test drives: it records what it was asked, and either answers at once or holds until released.
@MainActor
final class FakeTurnstileSolver: TurnstileSolving {
    enum Outcome {
        case token(String)
        case failure(Error)
        case held
    }

    var outcome = Outcome.token("token-value")
    private(set) var requests: [TurnstileSolveRequest] = []
    private(set) var cancelledSolves = 0
    private var held: [CheckedContinuation<String, Error>] = []
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func solve(
        _ request: TurnstileSolveRequest, context: NetworkOperationContext,
        admission: @escaping @Sendable () throws -> Void
    ) async throws -> String {
        try admission()
        requests.append(request)
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        switch outcome {
        case .token(let token): return token
        case .failure(let error): throw error
        case .held:
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { held.append($0) }
            } onCancel: {
                Task { @MainActor in
                    self.cancelledSolves += 1
                    self.finishHeld(.failure(CancellationError()))
                }
            }
        }
    }

    func waitUntilSolving() async {
        guard requests.isEmpty else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func finishHeld(_ result: Result<String, Error>) {
        let all = held
        held.removeAll()
        all.forEach { $0.resume(with: result) }
    }
}

@MainActor
struct AppVerificationModuleTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let site = "https://source.example"
    private static let pageURL = "https://source.example/@waf/challenge"

    @MainActor
    private final class Fixture {
        let contexts = VerificationFixtureContexts()
        let clock = VerificationManualClock()
        let keychain = InMemoryPluginSecretKeychain()
        let jar: PluginCookieJar
        let store = ScriptedCookieStore()
        let cookies: SourceCookieCoordinator
        let coordinator: SourceVerificationCoordinator
        let solver = FakeTurnstileSolver()
        let websites = SourceWebsiteContexts()
        let trust = VerificationTrustFlag()
        let pins = VerificationTrustFlag(false)
        let tlsKeychain: InMemoryPluginSecretKeychain
        let tls: PluginTrustStore
        let module: AppVerificationModule

        init(usesWebKitSolver: Bool = false, initialPinnedHost: String? = nil) throws {
            let now = AppVerificationModuleTests.now
            let jar = PluginCookieJar(keychain: keychain, now: { now })
            self.jar = jar
            guard let cookies = SourceCookieCoordinator(
                pluginID: "plugin.test", site: AppVerificationModuleTests.site, cookieJar: jar, store: store,
                now: { now }
            ) else { throw ProtectedSourceError(code: .invalidResult) }
            self.cookies = cookies
            let clock = clock
            let counter = SourceVerificationCoordinatorCounter()
            coordinator = SourceVerificationCoordinator(
                now: { clock.now }, makeIdentifier: { String(format: "%032x", counter.next()) }
            )
            let trust = trust, pins = pins
            let tlsKeychain = InMemoryPluginSecretKeychain()
            self.tlsKeychain = tlsKeychain
            let tls = PluginTrustStore(keychain: tlsKeychain)
            self.tls = tls
            if let initialPinnedHost {
                try tls.trust(fingerprint: "AA11", host: initialPinnedHost, pluginID: "plugin.test")
            }
            let trustGeneration = tls.transportGeneration(for: "plugin.test")
            let selectedSolver: any TurnstileSolving
            if usesWebKitSolver {
                selectedSolver = WebKitTurnstileSolver(websites: websites, cookieCoordinator: { _, _ in cookies })
            } else {
                selectedSolver = solver
            }
            module = AppVerificationModule(
                pluginID: "plugin.test", artifactIdentity: "artifact", declaredSites: .manifest(AppVerificationModuleTests.site + "/home"),
                trustGeneration: trustGeneration, contexts: contexts.contexts,
                trustIsCurrent: { trust.value && tls.transportGeneration(for: "plugin.test") == trustGeneration },
                coordinator: coordinator, cookieCoordinator: { _, _ in cookies }, solver: selectedSolver,
                hasActivePins: { if pins.value { return true }; return try tls.hasActivePins(pluginID: "plugin.test") },
                observeTrustChanges: { changed in tls.observeTrustChanges(pluginID: "plugin.test", onChange: changed).observation }
            )
        }

        func begin() -> NetworkOperationContext {
            let context = contexts.context()
            module.beginInvocation(context: context)
            return context
        }

        func call(_ request: VerificationRequestV1, _ context: NetworkOperationContext) async throws -> VerificationValueV1 {
            try await module.call(request: request, context: context)
        }

        func acquireLease(_ context: NetworkOperationContext, scope: String = "waf", observed: String? = nil) async throws -> String {
            guard case .lease(let id, _) = try await call(.acquire(site: AppVerificationModuleTests.site, scope: scope, observed: observed), context) else {
                throw ProtectedSourceError(code: .invalidResult)
            }
            return id
        }

        func solve(_ lease: String, _ context: NetworkOperationContext, url: String = AppVerificationModuleTests.pageURL) async throws -> VerificationValueV1 {
            try await call(.solveTurnstile(lease: lease, challengeURL: url, siteKey: "1x00000000000000000000AA", action: nil, cdata: nil), context)
        }

        func complete(_ lease: String, _ context: NetworkOperationContext, cookie: String = "waf_pass") async throws -> VerificationValueV1 {
            try await call(.complete(
                lease: lease, ack: VerificationAckV1(status: 200, success: true),
                requireCookie: CookieRequirementV1(url: AppVerificationModuleTests.site + "/", name: cookie)
            ), context)
        }

        func writeCookie(_ name: String, value: String = "v") throws {
            guard let cookie = HTTPCookie(properties: [
                .name: name, .value: value, .domain: ".source.example", .path: "/", .secure: "TRUE"
            ]) else { throw ProtectedSourceError(code: .invalidResult) }
            try jar.store([cookie], pluginID: "plugin.test")
        }
    }

    @Test func aLeaseIsGrantedForFiveMinutesWithAThirtyTwoHexId() async throws {
        let fixture = try Fixture()
        let context = fixture.begin()
        #expect(try await fixture.call(.status(site: Self.site, scope: "waf"), context) == .status(generation: nil))

        guard case .lease(let id, let expires) = try await fixture.call(.acquire(site: Self.site, scope: "waf", observed: nil), context) else {
            Issue.record("Expected a lease"); return
        }
        #expect(id.utf8.count == 32)
        #expect((1...300_000).contains(expires))
        #expect(expires == 300_000)
    }

    @Test func completingRequiresACookieWrittenSinceTheLeaseWasGranted() async throws {
        let fixture = try Fixture()
        // The cookie is already there when verification starts: it proves nothing.
        try fixture.writeCookie("waf_pass", value: "old")
        let context = fixture.begin()
        let lease = try await fixture.acquireLease(context)

        await #expect(throws: ProtectedSourceError(code: .cookieRequirementUnmet)) { try await fixture.complete(lease, context) }
        #expect(try await fixture.call(.status(site: Self.site, scope: "waf"), context) == .status(generation: nil))
        // Another cookie does not satisfy it either.
        try fixture.writeCookie("other_cookie")
        await #expect(throws: ProtectedSourceError(code: .cookieRequirementUnmet)) { try await fixture.complete(lease, context) }

        try fixture.writeCookie("waf_pass", value: "new")
        guard case .verified(let generation, let persisted) = try await fixture.complete(lease, context) else {
            Issue.record("Expected a verification"); return
        }
        #expect(generation.utf8.count == 32)
        #expect(persisted == true)
        #expect(try await fixture.call(.status(site: Self.site, scope: "waf"), context) == .status(generation: generation))
    }

    @Test func anIdenticalRewriteOfTheCookieCountsAsWritten() async throws {
        let fixture = try Fixture()
        try fixture.writeCookie("waf_pass", value: "same")
        let context = fixture.begin()
        let lease = try await fixture.acquireLease(context)

        try fixture.writeCookie("waf_pass", value: "same")

        guard case .verified = try await fixture.complete(lease, context) else { Issue.record("Expected a verification"); return }
    }

    @Test func aFailedAcknowledgementIsNotAccepted() async throws {
        let fixture = try Fixture()
        let context = fixture.begin()
        let lease = try await fixture.acquireLease(context)
        try fixture.writeCookie("waf_pass")

        for ack in [VerificationAckV1(status: 403, success: true), VerificationAckV1(status: 200, success: false), VerificationAckV1(status: 302, success: true)] {
            await #expect(throws: ProtectedSourceError(code: .invalidRequest)) {
                try await fixture.call(.complete(lease: lease, ack: ack, requireCookie: CookieRequirementV1(url: Self.site + "/", name: "waf_pass")), context)
            }
        }
        #expect(try await fixture.call(.status(site: Self.site, scope: "waf"), context) == .status(generation: nil))
    }

    @Test func theRequiredCookieMustBelongToTheLeasesSite() async throws {
        let fixture = try Fixture()
        let context = fixture.begin()
        let lease = try await fixture.acquireLease(context)

        await #expect(throws: ProtectedSourceError(code: .siteNotPermitted)) {
            try await fixture.call(.complete(
                lease: lease, ack: VerificationAckV1(status: 200, success: true),
                requireCookie: CookieRequirementV1(url: "https://elsewhere.example/", name: "waf_pass")
            ), context)
        }
    }

    @Test func publishedGenerationsReachWaitingFollowersAndLaterAcquirers() async throws {
        let fixture = try Fixture()
        let leader = fixture.begin(), follower = fixture.begin(), late = fixture.begin()
        let lease = try await fixture.acquireLease(leader)
        let waiting = Task { try await fixture.call(.acquire(site: Self.site, scope: "waf", observed: nil), follower) }

        try fixture.writeCookie("waf_pass")
        guard case .verified(let generation, _) = try await fixture.complete(lease, leader) else { Issue.record("Expected a verification"); return }

        #expect(try await waiting.value == .verified(generation: generation, persisted: nil))
        #expect(try await fixture.call(.acquire(site: Self.site, scope: "waf", observed: nil), late) == .verified(generation: generation, persisted: nil))
        // Having seen it, a plugin that is challenged again leads a new verification.
        guard case .lease = try await fixture.call(.acquire(site: Self.site, scope: "waf", observed: generation), late) else {
            Issue.record("Expected a lease"); return
        }
    }

    @Test func aBackgroundOperationGetsForegroundRequiredUnlessAGenerationExists() async throws {
        let fixture = try Fixture()
        let policy = fixture.contexts.contexts.policy
        policy.enterBackground()
        let background = fixture.begin()
        await #expect(throws: HostNetworkPolicyOutcome.foregroundPermissionRequired) {
            try await fixture.call(.acquire(site: Self.site, scope: "waf", observed: nil), background)
        }

        policy.enterForeground()
        let leader = fixture.begin()
        let lease = try await fixture.acquireLease(leader)
        try fixture.writeCookie("waf_pass")
        guard case .verified(let generation, _) = try await fixture.complete(lease, leader) else { Issue.record("Expected a verification"); return }

        policy.enterBackground()
        let backgrounded = fixture.begin()
        #expect(try await fixture.call(.acquire(site: Self.site, scope: "waf", observed: nil), backgrounded) == .verified(generation: generation, persisted: nil))
        await #expect(throws: HostNetworkPolicyOutcome.foregroundPermissionRequired) {
            try await fixture.call(.acquire(site: Self.site, scope: "waf", observed: generation), backgrounded)
        }
    }

    @Test func anExplicitFailureCoolsTheScopeDownButADismissalDoesNot() async throws {
        let fixture = try Fixture()
        let first = fixture.begin()
        let lease = try await fixture.acquireLease(first)
        #expect(try await fixture.call(.fail(lease: lease, reason: .verifyRejected), first) == .released)

        let second = fixture.begin()
        await #expect(throws: ProtectedSourceError(code: .verificationCooldown, retryAfterMilliseconds: 30_000)) {
            try await fixture.acquireLease(second)
        }
        fixture.clock.advance(30)
        let dismissedLease = try await fixture.acquireLease(second)
        fixture.solver.outcome = .failure(ProtectedSourceError(code: .interactionDismissed))
        await #expect(throws: ProtectedSourceError(code: .interactionDismissed)) { try await fixture.solve(dismissedLease, second) }
        fixture.module.finishInvocation(context: second)

        _ = try await fixture.acquireLease(fixture.begin())
    }

    @Test func aStaleOrForeignLeaseIsRefused() async throws {
        let fixture = try Fixture()
        let owner = fixture.begin(), other = fixture.begin()
        let lease = try await fixture.acquireLease(owner)

        await #expect(throws: ProtectedSourceError(code: .leaseStale)) { try await fixture.solve(lease, other) }
        await #expect(throws: ProtectedSourceError(code: .leaseStale)) { try await fixture.complete(lease, other) }
        await #expect(throws: ProtectedSourceError(code: .leaseStale)) { try await fixture.call(.fail(lease: lease, reason: .cookieMissing), other) }
        await #expect(throws: ProtectedSourceError(code: .leaseStale)) { try await fixture.solve(String(repeating: "0", count: 32), owner) }
        #expect(fixture.solver.requests.isEmpty)
        // The same invocation cannot lead twice.
        await #expect(throws: ProtectedSourceError(code: .leaseReentrant)) { try await fixture.acquireLease(owner) }
    }

    @Test func aPinnedSourceNeverLoadsAWebPage() async throws {
        let fixture = try Fixture()
        let context = fixture.begin()
        let lease = try await fixture.acquireLease(context)
        fixture.pins.value = true

        await #expect(throws: ProtectedSourceError(code: .verificationUnavailablePinned)) { try await fixture.solve(lease, context) }
        #expect(fixture.solver.requests.isEmpty)
    }

    @Test func theChallengePageMustBeOnTheSourcesOwnSite() async throws {
        let fixture = try Fixture()
        let context = fixture.begin()
        let lease = try await fixture.acquireLease(context)

        for url in ["https://other.example/@waf/challenge", "https://source.example:8443/x", "http://source.example/x",
                    "https://user:pw@source.example/x", "https://source.example.evil.example/x", "not a url"] {
            await #expect(throws: ProtectedSourceError(code: .invalidRequest), "\(url)") { try await fixture.solve(lease, context, url: url) }
        }
        #expect(fixture.solver.requests.isEmpty)
        let bad: [(String, String?, String?)] = [("key with space", nil, nil), ("key", "a b", nil), ("key", nil, String(repeating: "c", count: 256))]
        for (key, action, cdata) in bad {
            await #expect(throws: ProtectedSourceError(code: .invalidRequest)) {
                try await fixture.call(.solveTurnstile(lease: lease, challengeURL: Self.pageURL, siteKey: key, action: action, cdata: cdata), context)
            }
        }
        #expect(fixture.solver.requests.isEmpty)
    }

    @Test func aSolveHandsTheSolverTheRequestAndReturnsItsTokenOnce() async throws {
        let fixture = try Fixture()
        let context = fixture.begin()
        let lease = try await fixture.acquireLease(context)
        fixture.solver.outcome = .token("one-use-token")

        let value = try await fixture.call(
            .solveTurnstile(lease: lease, challengeURL: Self.pageURL, siteKey: "0x4AAAA-key_1", action: "login", cdata: "c-data_1"), context
        )

        #expect(value == .turnstileToken(token: "one-use-token"))
        let request = try #require(fixture.solver.requests.first)
        #expect(request.site == Self.site)
        #expect(request.challengeURL == URL(string: Self.pageURL))
        #expect(request.siteKey == "0x4AAAA-key_1")
        #expect(request.action == "login")
        #expect(request.cdata == "c-data_1")
        // Nothing of the token is kept by the host: the lease is unchanged and unaffected.
        #expect(!"\(request)".contains("0x4AAAA"))
    }

    @Test func everySolveFailureCodeReachesThePluginAndKeepsTheLease() async throws {
        let fixture = try Fixture()
        let context = fixture.begin()
        let lease = try await fixture.acquireLease(context)
        for code in [ProtectedSourceErrorCode.solveTimeout, .solveFailed, .rendererCrashed, .navigationRefused, .interactionDismissed] {
            fixture.solver.outcome = .failure(ProtectedSourceError(code: code))
            await #expect(throws: ProtectedSourceError(code: code)) { try await fixture.solve(lease, context) }
        }
        fixture.solver.outcome = .token("retry-token")
        #expect(try await fixture.solve(lease, context) == .turnstileToken(token: "retry-token"))
    }

    @Test func cancellingTheInvocationDismissesThePageAndRevokesTheLeaseSynchronously() async throws {
        let fixture = try Fixture()
        let leader = fixture.begin(), follower = fixture.begin()
        let lease = try await fixture.acquireLease(leader)
        fixture.solver.outcome = .held
        let solving = Task { try await fixture.solve(lease, leader) }
        await fixture.solver.waitUntilSolving()
        let waiting = Task { try await fixture.call(.acquire(site: Self.site, scope: "waf", observed: nil), follower) }

        // The runner calls this the moment the call is cancelled.
        fixture.module.finishInvocation(context: leader)

        await #expect(throws: (any Error).self) { try await solving.value }
        #expect(fixture.solver.cancelledSolves == 1)
        // A completion that was already on its way cannot publish.
        await #expect(throws: ProtectedSourceError.self) { try await fixture.complete(lease, leader) }
        // The follower took over the lease and nothing was published.
        guard case .lease(let next, _) = try await waiting.value else { Issue.record("The follower leads next"); return }
        #expect(next != lease)
        #expect(try await fixture.call(.status(site: Self.site, scope: "waf"), follower) == .status(generation: nil))
    }

    @Test func aTokenThatArrivesAfterTheLeaseExpiredIsDropped() async throws {
        let fixture = try Fixture()
        let context = fixture.begin()
        let lease = try await fixture.acquireLease(context)
        fixture.solver.outcome = .held
        let solving = Task { try await fixture.solve(lease, context) }
        await fixture.solver.waitUntilSolving()

        fixture.clock.advance(301)
        fixture.solver.finishHeld(.success("late-token"))

        await #expect(throws: ProtectedSourceError(code: .leaseStale)) { try await solving.value }
    }

    @Test func aCompletionThatWaitsOnCookiesCannotPublishAfterCancellation() async throws {
        let fixture = try Fixture()
        let context = fixture.begin()
        let lease = try await fixture.acquireLease(context)
        try fixture.writeCookie("waf_pass")
        // Hold the cookie observation so the cancellation lands while the completion waits on it.
        fixture.store.holdsReads = true
        let completing = Task { try await fixture.complete(lease, context) }
        await fixture.store.waitForHeldRead()

        fixture.module.finishInvocation(context: context)
        fixture.store.holdsReads = false
        fixture.store.releaseReads()

        await #expect(throws: ProtectedSourceError.self) { try await completing.value }
        let reader = fixture.begin()
        #expect(try await fixture.call(.status(site: Self.site, scope: "waf"), reader) == .status(generation: nil))
    }

    @Test func finishingAnInvocationReleasesItsLease() async throws {
        let fixture = try Fixture()
        let first = fixture.begin(), second = fixture.begin()
        _ = try await fixture.acquireLease(first)
        let waiting = Task { try await fixture.acquireLease(second) }
        fixture.module.finishInvocation(context: first)
        _ = try await waiting.value
    }

    @Test func requestsAreBoundToTheDeclaredSiteAndScopeLimits() async throws {
        let fixture = try Fixture()
        let context = fixture.begin()

        await #expect(throws: ProtectedSourceError(code: .siteNotPermitted)) {
            try await fixture.call(.status(site: "https://other.example", scope: "waf"), context)
        }
        for scope in ["", "UPPER", "has space", String(repeating: "a", count: 33)] {
            await #expect(throws: ProtectedSourceError(code: .invalidRequest)) {
                try await fixture.call(.status(site: Self.site, scope: scope), context)
            }
        }
        for index in 0..<8 { _ = try await fixture.acquireLease(fixture.begin(), scope: "scope\(index)") }
        await #expect(throws: ProtectedSourceError(code: .capacityExceeded)) {
            try await fixture.acquireLease(fixture.begin(), scope: "scope8")
        }
    }

    @Test func anInvocationTheModuleNeverAcceptedIsStale() async throws {
        let fixture = try Fixture()
        fixture.trust.value = false
        let context = fixture.begin()
        await #expect(throws: ProtectedSourceError(code: .staleContext)) {
            try await fixture.call(.status(site: Self.site, scope: "waf"), context)
        }
        fixture.trust.value = true
        let foreign = fixture.contexts.contexts.context(pluginID: "other.plugin", PluginNetworkOperation(purpose: .foregroundReading, operationID: UUID()))
        fixture.module.beginInvocation(context: foreign)
        await #expect(throws: ProtectedSourceError(code: .missingContext)) {
            try await fixture.call(.status(site: Self.site, scope: "waf"), foreign)
        }
    }

    @Test func aCookieStoreThatCannotBeReadRefusesToStartAVerification() async throws {
        let fixture = try Fixture()
        fixture.store.readsFail = true
        let context = fixture.begin()

        await #expect(throws: ProtectedSourceError(code: .cookieStoreUnavailable)) { try await fixture.acquireLease(context) }
        // The lease was not kept: another invocation may lead once the store reads again.
        fixture.store.readsFail = false
        _ = try await fixture.acquireLease(fixture.begin())
    }

    @Test func unreadablePinsNeverReachTheSolver() async throws {
        let fixture = try Fixture()
        let context = fixture.begin()
        let lease = try await fixture.acquireLease(context)
        fixture.tlsKeychain.failingStatus = errSecInteractionNotAllowed
        await #expect(throws: ProtectedSourceError(code: .verificationUnavailablePinned)) { try await fixture.solve(lease, context) }
        #expect(fixture.solver.requests.isEmpty)
    }

    @Test func aPinOnAnotherHostStillRefusesVerification() async throws {
        let fixture = try Fixture(initialPinnedHost: "unrelated.example")
        let context = fixture.begin()
        let lease = try await fixture.acquireLease(context)
        await #expect(throws: ProtectedSourceError(code: .verificationUnavailablePinned)) { try await fixture.solve(lease, context) }
        #expect(fixture.solver.requests.isEmpty)
    }

    @Test func corruptPinStorageRefusesVerification() async throws {
        let fixture = try Fixture()
        let context = fixture.begin()
        let lease = try await fixture.acquireLease(context)
        #expect(fixture.tlsKeychain.setData(Data("corrupt".utf8), account: "plugin.test") == errSecSuccess)
        await #expect(throws: ProtectedSourceError(code: .verificationUnavailablePinned)) { try await fixture.solve(lease, context) }
        #expect(fixture.solver.requests.isEmpty)
    }

    @Test func trustRotationCancelsASolverAndRevokesItsLeaseImmediately() async throws {
        let fixture = try Fixture()
        let context = fixture.begin()
        let lease = try await fixture.acquireLease(context)
        fixture.solver.outcome = .held
        let solving = Task { try await fixture.solve(lease, context) }
        await fixture.solver.waitUntilSolving()
        // Even a pin for a completely different host invalidates the captured trust generation.
        try fixture.tls.trust(fingerprint: "AA11", host: "unrelated.example", pluginID: "plugin.test")
        #expect(throws: ProtectedSourceError(code: .leaseStale)) {
            try fixture.coordinator.lease(token: lease, context: context)
        }
        await #expect(throws: ProtectedSourceError(code: .staleContext)) { try await solving.value }
        #expect(fixture.solver.cancelledSolves == 1)
    }

    @Test func scopeRotationCancelsAnActiveSolverButTransientBackgroundingDoesNot() async throws {
        let fixture = try Fixture()
        let context = fixture.begin()
        let lease = try await fixture.acquireLease(context)
        fixture.solver.outcome = .held
        let solving = Task { try await fixture.solve(lease, context) }
        await fixture.solver.waitUntilSolving()
        fixture.contexts.contexts.policy.enterBackground()
        fixture.contexts.path.set(.init(status: .unsatisfied))
        #expect(try fixture.coordinator.lease(token: lease, context: context).token == lease)
        fixture.contexts.contexts.replaceEpochs(["plugin.test": String(repeating: "b", count: 32)])
        #expect(throws: ProtectedSourceError(code: .leaseStale)) {
            try fixture.coordinator.lease(token: lease, context: context)
        }
        await #expect(throws: ProtectedSourceError(code: .staleContext)) { try await solving.value }
        #expect(fixture.solver.cancelledSolves == 1)
    }

    @Test func authorityChangesDuringAcquireHydrationCannotLeaveALease() async throws {
        for rotatesTrust in [false, true] {
            let fixture = try Fixture()
            let context = fixture.begin()
            fixture.store.holdsReads = true
            let acquiring = Task { try await fixture.acquireLease(context) }
            await fixture.store.waitForHeldRead()
            if rotatesTrust {
                try fixture.tls.trust(fingerprint: "AA11", host: "other.example", pluginID: "plugin.test")
            } else {
                fixture.contexts.contexts.replaceEpochs(["plugin.test": String(repeating: "c", count: 32)])
            }
            #expect(!fixture.coordinator.isActive(context))
            fixture.store.holdsReads = false
            fixture.store.releaseReads()
            await #expect(throws: ProtectedSourceError(code: .staleContext)) { try await acquiring.value }
            #expect(fixture.solver.requests.isEmpty)
        }
    }

    @Test func revocationDuringRealSolverHydrationStopsBeforeAnyPageLoads() async throws {
        for rotatesTrust in [false, true] {
            let fixture = try Fixture(usesWebKitSolver: true)
            let context = fixture.begin()
            let lease = try await fixture.acquireLease(context)
            fixture.store.holdsReads = true
            let solving = Task { try await fixture.solve(lease, context) }
            await fixture.store.waitForHeldRead()
            if rotatesTrust {
                try fixture.tls.trust(fingerprint: "AA11", host: "other.example", pluginID: "plugin.test")
            } else {
                fixture.contexts.contexts.replaceEpochs(["plugin.test": String(repeating: "d", count: 32)])
            }
            #expect(throws: ProtectedSourceError(code: .leaseStale)) {
                try fixture.coordinator.lease(token: lease, context: context)
            }
            fixture.store.holdsReads = false
            fixture.store.releaseReads()
            await #expect(throws: ProtectedSourceError(code: .staleContext)) { try await solving.value }
        }
    }

    @Test func publicationRetirementCancelsAHeldRealSolverWithoutWaitingForCookies() async throws {
        let fixture = try Fixture(usesWebKitSolver: true)
        let context = fixture.begin()
        let lease = try await fixture.acquireLease(context)
        fixture.store.holdsReads = true
        let solving = Task { try await fixture.solve(lease, context) }
        await fixture.store.waitForHeldRead()

        // Publication changes the mirror first, then revokes leases and retires the exact page store.
        fixture.trust.value = false
        fixture.coordinator.retirePlugin("plugin.test")
        fixture.websites.retire(pluginID: "plugin.test")
        await #expect(throws: CancellationError.self) { try await solving.value }
        #expect(throws: ProtectedSourceError(code: .leaseStale)) {
            try fixture.coordinator.lease(token: lease, context: context)
        }
        fixture.store.holdsReads = false
        fixture.store.releaseReads()
    }
}

/// A flag a `@Sendable` closure reads and a test flips.
final class VerificationTrustFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag: Bool
    init(_ value: Bool = true) { flag = value }
    var value: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
}

/// A counter for deterministic identifiers.
final class SourceVerificationCoordinatorCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}
