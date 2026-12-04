import Foundation
import Testing
import ito_runner
@testable import Ito

/// A clock the test moves.
final class VerificationManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 1_000

    var now: TimeInterval { lock.withLock { value } }

    func advance(_ seconds: TimeInterval) {
        lock.withLock { value += seconds }
    }
}

/// Sleeps that last until the test releases them, so a deadline fires exactly when the test says.
actor VerificationHeldSleeps {
    private var durations: [TimeInterval] = []
    private var pending: [Int: CheckedContinuation<Void, Never>] = [:]
    private var arrivals: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    var requested: [TimeInterval] { durations }

    func sleep(_ duration: TimeInterval) async {
        let id = durations.count
        durations.append(duration)
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pending[id] = continuation
                let ready = arrivals.filter { $0.count <= durations.count }
                arrivals.removeAll { $0.count <= durations.count }
                ready.forEach { $0.continuation.resume() }
            }
        } onCancel: {
            Task { await self.release(id) }
        }
    }

    /// Returns once `count` sleeps have been requested.
    func waitForRequests(_ count: Int) async {
        guard durations.count < count else { return }
        await withCheckedContinuation { arrivals.append((count, $0)) }
    }

    func release(_ id: Int) {
        pending.removeValue(forKey: id)?.resume()
    }

    func releaseAll() {
        let all = pending
        pending.removeAll()
        all.values.forEach { $0.resume() }
    }
}

/// Network contexts of one plugin whose operations share an authorization scope, in the foreground.
final class VerificationFixtureContexts: @unchecked Sendable {
    let path = ManualNetworkPathObserver(initial: .init(status: .satisfied))
    let contexts: PluginNetworkContexts
    let pluginID: String

    init(pluginID: String = "plugin.test") {
        self.pluginID = pluginID
        let policy = NetworkPolicyCenter(path: path)
        policy.enterForeground()
        contexts = PluginNetworkContexts(policy: policy)
    }

    func context(purpose: NetworkOperationContext.Purpose = .foregroundReading) -> NetworkOperationContext {
        contexts.context(pluginID: pluginID, PluginNetworkOperation(purpose: purpose, operationID: UUID()))
    }
}

actor VerificationWaitRegistrationGate {
    private var held: CheckedContinuation<Void, Never>?
    private var arrival: CheckedContinuation<Void, Never>?
    private var opened = false

    func pause() async {
        guard !opened else { return }
        await withCheckedContinuation {
            held = $0
            arrival?.resume()
            arrival = nil
        }
    }

    func waitUntilHeld() async {
        if held != nil { return }
        await withCheckedContinuation { arrival = $0 }
    }

    func open() {
        opened = true
        held?.resume()
        held = nil
    }
}

struct SourceVerificationCoordinatorTests {
    private static let site = "https://source.example"

    private final class Fixture: @unchecked Sendable {
        let clock = VerificationManualClock()
        let sleeps = VerificationHeldSleeps()
        let contexts = VerificationFixtureContexts()
        let coordinator: SourceVerificationCoordinator
        let counter = Counter()
        let namespace = SourceVerificationCoordinator.Namespace(
            pluginID: "plugin.test", artifactIdentity: "artifact", authorizationScope: UUID(), trustGeneration: UUID()
        )

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.withLock { value += 1; return value } }
        }

        init(beforeWaitRegistration: (@Sendable () async -> Void)? = nil) {
            let clock = clock, sleeps = sleeps, counter = counter
            coordinator = SourceVerificationCoordinator(
                now: { clock.now },
                makeIdentifier: { String(format: "%032x", counter.next()) },
                waitForDuration: { await sleeps.sleep($0) }, beforeWaitRegistration: beforeWaitRegistration
            )
        }

        func key(_ scope: String = "waf", site: String = SourceVerificationCoordinatorTests.site) -> SourceVerificationCoordinator.Key {
            .init(namespace: namespace, site: site, scope: scope)
        }

        func begin() -> NetworkOperationContext {
            let context = contexts.context()
            coordinator.beginInvocation(context: context)
            return context
        }

        func lease(_ key: SourceVerificationCoordinator.Key, _ context: NetworkOperationContext) async throws -> SourceVerificationCoordinator.Lease {
            guard case .lease(let lease) = try await coordinator.acquire(key, observed: nil, context: context, admission: { nil }) else {
                throw ProtectedSourceError(code: .invalidResult)
            }
            return lease
        }

        func follow(_ key: SourceVerificationCoordinator.Key, _ context: NetworkOperationContext, observed: String? = nil) -> Task<SourceVerificationCoordinator.Access, Error> {
            let coordinator = coordinator
            return Task { try await coordinator.acquire(key, observed: observed, context: context, admission: { nil }) }
        }
    }

    @Test func idsAreThirtyTwoRandomLowercaseHexCharacters() {
        let first = SourceVerificationCoordinator.randomIdentifier(), second = SourceVerificationCoordinator.randomIdentifier()
        for id in [first, second] {
            #expect(id.utf8.count == 32)
            #expect(id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) })
        }
        #expect(first != second)
    }

    @Test func aFollowerWaitsForTheLeaderAndReceivesThePublishedGeneration() async throws {
        let fixture = Fixture()
        let leader = fixture.begin(), follower = fixture.begin()
        let lease = try await fixture.lease(fixture.key(), leader)
        #expect(lease.expiresAt - fixture.clock.now == 300)

        let waiting = fixture.follow(fixture.key(), follower)
        await fixture.sleeps.waitForRequests(1)
        #expect(await fixture.sleeps.requested == [300])
        let generation = try fixture.coordinator.publish(lease, context: leader)

        #expect(try await waiting.value == .verified(generation: generation))
        #expect(try fixture.coordinator.status(fixture.key(), context: follower) == generation)
        await fixture.sleeps.releaseAll()
    }

    @Test func aGenerationDifferentFromTheObservedOneIsReturnedInsteadOfALease() async throws {
        let fixture = Fixture()
        let leader = fixture.begin(), other = fixture.begin()
        let lease = try await fixture.lease(fixture.key(), leader)
        let generation = try fixture.coordinator.publish(lease, context: leader)

        for observed in [nil, String(repeating: "a", count: 32)] {
            let access = try await fixture.coordinator.acquire(fixture.key(), observed: observed, context: other, admission: { nil })
            #expect(access == .verified(generation: generation))
        }
        // The plugin has seen this generation and it was rejected: that is a new verification to lead.
        let renewed = try await fixture.coordinator.acquire(fixture.key(), observed: generation, context: other, admission: { nil })
        guard case .lease = renewed else { Issue.record("Expected a lease"); return }
    }

    @Test func statusNeverCreatesState() throws {
        let fixture = Fixture()
        let context = fixture.begin()
        #expect(try fixture.coordinator.status(fixture.key(), context: context) == nil)
        for index in 0..<20 {
            #expect(try fixture.coordinator.status(fixture.key("scope\(index)"), context: context) == nil)
        }
    }

    @Test func anAcceptedFailureCoolsDownEveryoneForThirtySeconds() async throws {
        let fixture = Fixture()
        let leader = fixture.begin(), follower = fixture.begin(), late = fixture.begin()
        let lease = try await fixture.lease(fixture.key(), leader)
        let waiting = fixture.follow(fixture.key(), follower)
        await fixture.sleeps.waitForRequests(1)

        try fixture.coordinator.fail(lease, context: leader)

        await #expect(throws: ProtectedSourceError(code: .verificationCooldown, retryAfterMilliseconds: 30_000)) {
            try await waiting.value
        }
        fixture.clock.advance(10)
        await #expect(throws: ProtectedSourceError(code: .verificationCooldown, retryAfterMilliseconds: 20_000)) {
            try await fixture.coordinator.acquire(fixture.key(), observed: nil, context: late, admission: { nil })
        }
        fixture.clock.advance(20)
        _ = try await fixture.lease(fixture.key(), late)
        await fixture.sleeps.releaseAll()
    }

    @Test func aDismissedLeaderHandsOverWithoutACooldown() async throws {
        let fixture = Fixture()
        let leader = fixture.begin(), follower = fixture.begin()
        let lease = try await fixture.lease(fixture.key(), leader)
        let waiting = fixture.follow(fixture.key(), follower)
        await fixture.sleeps.waitForRequests(1)

        let revoked = fixture.coordinator.finishInvocation(context: leader)

        #expect(revoked == [lease])
        guard case .lease(let next) = try await waiting.value else { Issue.record("The follower leads next"); return }
        #expect(next.token != lease.token)
        #expect(next.invocation == SourceVerificationCoordinator.invocation(follower))
        await fixture.sleeps.releaseAll()
    }

    @Test func releasingWithoutBlameLeavesNoCooldown() async throws {
        let fixture = Fixture()
        let leader = fixture.begin(), other = fixture.begin()
        let lease = try await fixture.lease(fixture.key(), leader)
        try fixture.coordinator.release(lease, context: leader)
        _ = try await fixture.lease(fixture.key(), other)
    }

    @Test func theSameInvocationCannotAcquireTwice() async throws {
        let fixture = Fixture()
        let context = fixture.begin()
        _ = try await fixture.lease(fixture.key(), context)
        await #expect(throws: ProtectedSourceError(code: .leaseReentrant)) {
            try await fixture.coordinator.acquire(fixture.key(), observed: nil, context: context, admission: { nil })
        }
    }

    @Test func aLeaseIsOnlyUsableByItsOwnLiveInvocationBeforeItExpires() async throws {
        let fixture = Fixture()
        let leader = fixture.begin(), other = fixture.begin()
        let lease = try await fixture.lease(fixture.key(), leader)

        #expect(try fixture.coordinator.lease(token: lease.token, context: leader) == lease)
        #expect(throws: ProtectedSourceError(code: .leaseStale)) { try fixture.coordinator.lease(token: lease.token, context: other) }
        #expect(throws: ProtectedSourceError(code: .leaseStale)) { try fixture.coordinator.lease(token: String(repeating: "f", count: 32), context: leader) }
        #expect(throws: ProtectedSourceError(code: .leaseStale)) { try fixture.coordinator.publish(lease, context: other) }

        fixture.clock.advance(300)
        #expect(throws: ProtectedSourceError(code: .leaseStale)) { try fixture.coordinator.lease(token: lease.token, context: leader) }
        #expect(throws: ProtectedSourceError(code: .leaseStale)) { try fixture.coordinator.publish(lease, context: leader) }
        // The expired leader no longer blocks: the next acquisition leads.
        _ = try await fixture.lease(fixture.key(), other)
    }

    @Test func aRevokedLeaseCannotPublishOrFail() async throws {
        let fixture = Fixture()
        let leader = fixture.begin()
        let lease = try await fixture.lease(fixture.key(), leader)
        fixture.coordinator.finishInvocation(context: leader)

        #expect(throws: ProtectedSourceError(code: .leaseStale)) { try fixture.coordinator.publish(lease, context: leader) }
        #expect(throws: ProtectedSourceError(code: .leaseStale)) { try fixture.coordinator.fail(lease, context: leader) }
        #expect(throws: ProtectedSourceError(code: .leaseStale)) { try fixture.coordinator.lease(token: lease.token, context: leader) }
        let reader = fixture.begin()
        #expect(try fixture.coordinator.status(fixture.key(), context: reader) == nil)
    }

    @Test func aBackgroundOperationLeadsNothingButStillReceivesANewerGeneration() async throws {
        let fixture = Fixture()
        let leader = fixture.begin(), background = fixture.begin()
        let refusal: @Sendable () -> Error? = { HostNetworkPolicyOutcome.foregroundPermissionRequired }

        await #expect(throws: HostNetworkPolicyOutcome.foregroundPermissionRequired) {
            try await fixture.coordinator.acquire(fixture.key(), observed: nil, context: background, admission: refusal)
        }
        let lease = try await fixture.lease(fixture.key(), leader)
        // Nor does it wait behind a leader.
        await #expect(throws: HostNetworkPolicyOutcome.foregroundPermissionRequired) {
            try await fixture.coordinator.acquire(fixture.key(), observed: nil, context: background, admission: refusal)
        }
        let generation = try fixture.coordinator.publish(lease, context: leader)
        let access = try await fixture.coordinator.acquire(fixture.key(), observed: nil, context: background, admission: refusal)
        #expect(access == .verified(generation: generation))
        await #expect(throws: HostNetworkPolicyOutcome.foregroundPermissionRequired) {
            try await fixture.coordinator.acquire(fixture.key(), observed: generation, context: background, admission: refusal)
        }
    }

    @Test func aCancelledFollowerLeavesTheOthersWaiting() async throws {
        let fixture = Fixture()
        let leader = fixture.begin(), cancelled = fixture.begin(), staying = fixture.begin()
        let lease = try await fixture.lease(fixture.key(), leader)
        let first = fixture.follow(fixture.key(), cancelled)
        let second = fixture.follow(fixture.key(), staying)
        await fixture.sleeps.waitForRequests(2)

        first.cancel()
        await #expect(throws: ProtectedSourceError(code: .cancelled)) { try await first.value }
        let generation = try fixture.coordinator.publish(lease, context: leader)

        #expect(try await second.value == .verified(generation: generation))
        await fixture.sleeps.releaseAll()
    }

    @Test func aFollowerWaitsAtMostThreeHundredSeconds() async throws {
        let fixture = Fixture()
        let leader = fixture.begin(), follower = fixture.begin()
        _ = try await fixture.lease(fixture.key(), leader)
        let waiting = fixture.follow(fixture.key(), follower)
        await fixture.sleeps.waitForRequests(1)

        fixture.clock.advance(300)
        await fixture.sleeps.release(0)

        await #expect(throws: ProtectedSourceError(code: .deadlineExceeded)) { try await waiting.value }
        #expect(throws: ProtectedSourceError(code: .leaseStale)) {
            try fixture.coordinator.lease(token: String(format: "%032x", 1), context: leader)
        }
    }

    @Test func scopesAreBoundedAtEightPerPlugin() async throws {
        let fixture = Fixture()
        let context = fixture.begin()
        for index in 0..<8 { _ = try await fixture.lease(fixture.key("scope\(index)"), fixture.begin()) }
        await #expect(throws: ProtectedSourceError(code: .capacityExceeded)) {
            try await fixture.coordinator.acquire(fixture.key("scope8"), observed: nil, context: context, admission: { nil })
        }
        // Another plugin artifact has its own eight.
        let other = SourceVerificationCoordinator.Key(
            namespace: .init(pluginID: "plugin.test", artifactIdentity: "other", authorizationScope: fixture.namespace.authorizationScope, trustGeneration: fixture.namespace.trustGeneration),
            site: Self.site, scope: "scope8"
        )
        _ = try await fixture.lease(other, context)
    }

    @Test func namespacesAndSitesAreIsolated() async throws {
        let fixture = Fixture()
        let first = fixture.begin(), second = fixture.begin()
        let lease = try await fixture.lease(fixture.key(), first)
        _ = try await fixture.lease(fixture.key("other"), second)
        _ = try await fixture.lease(fixture.key(site: "https://other.example"), fixture.begin())
        let rotated = SourceVerificationCoordinator.Key(
            namespace: .init(pluginID: "plugin.test", artifactIdentity: "artifact", authorizationScope: fixture.namespace.authorizationScope, trustGeneration: UUID()),
            site: Self.site, scope: "waf"
        )
        _ = try await fixture.lease(rotated, fixture.begin())
        _ = try fixture.coordinator.publish(lease, context: first)
        #expect(try fixture.coordinator.status(fixture.key("other"), context: second) == nil)
        #expect(try fixture.coordinator.status(rotated, context: second) == nil)
    }

    @Test func clearingRevokesLeasesGenerationsAndWakesFollowers() async throws {
        let fixture = Fixture()
        let leader = fixture.begin(), follower = fixture.begin(), published = fixture.begin()
        let done = try await fixture.lease(fixture.key("done"), published)
        _ = try fixture.coordinator.publish(done, context: published)
        let lease = try await fixture.lease(fixture.key(), leader)
        let waiting = fixture.follow(fixture.key(), follower)
        await fixture.sleeps.waitForRequests(1)

        fixture.coordinator.beginClearing()

        // The woken follower finds its invocation gone.
        await #expect(throws: ProtectedSourceError(code: .staleContext)) { try await waiting.value }
        #expect(throws: ProtectedSourceError(code: .leaseStale)) { try fixture.coordinator.publish(lease, context: leader) }
        fixture.coordinator.endClearing()
        let renewed = fixture.begin()
        #expect(try fixture.coordinator.status(fixture.key("done"), context: renewed) == nil)
        await fixture.sleeps.releaseAll()
    }

    @Test func anUnregisteredInvocationCannotAcquire() async throws {
        let fixture = Fixture()
        let stranger = fixture.contexts.context()
        await #expect(throws: ProtectedSourceError(code: .staleContext)) {
            try await fixture.coordinator.acquire(fixture.key(), observed: nil, context: stranger, admission: { nil })
        }
        #expect(throws: ProtectedSourceError(code: .staleContext)) { try fixture.coordinator.status(fixture.key(), context: stranger) }
    }

    @Test func publicationAndReplacementBeforeWaitRegistrationCannotHideANewerGeneration() async throws {
        let gate = VerificationWaitRegistrationGate()
        let fixture = Fixture(beforeWaitRegistration: { await gate.pause() })
        let leader = fixture.begin(), follower = fixture.begin(), replacement = fixture.begin()
        let lease = try await fixture.lease(fixture.key(), leader)
        let waiting = fixture.follow(fixture.key(), follower)
        await gate.waitUntilHeld()
        let generation = try fixture.coordinator.publish(lease, context: leader)
        guard case .lease(let next) = try await fixture.coordinator.acquire(
            fixture.key(), observed: generation, context: replacement, admission: { nil }
        ) else { Issue.record("Expected a replacement lease"); return }
        await gate.open()
        #expect(try await waiting.value == .verified(generation: generation))
        #expect(try fixture.coordinator.lease(token: next.token, context: replacement) == next)
    }

    @Test func releaseAndReplacementBeforeRegistrationJoinTheNewLeadersExactLease() async throws {
        let gate = VerificationWaitRegistrationGate()
        let fixture = Fixture(beforeWaitRegistration: { await gate.pause() })
        let leader = fixture.begin(), follower = fixture.begin(), replacement = fixture.begin()
        let lease = try await fixture.lease(fixture.key(), leader)
        let waiting = fixture.follow(fixture.key(), follower)
        await gate.waitUntilHeld()
        try fixture.coordinator.release(lease, context: leader)
        let next = try await fixture.lease(fixture.key(), replacement)
        await gate.open()
        await fixture.sleeps.waitForRequests(1)
        let generation = try fixture.coordinator.publish(next, context: replacement)
        #expect(try await waiting.value == .verified(generation: generation))
        await fixture.sleeps.releaseAll()
    }

    @Test func aFollowerJoiningNearExpiryWakesAtTheLeadersExpiryNotItsOwnDeadline() async throws {
        let fixture = Fixture()
        let leader = fixture.begin(), follower = fixture.begin()
        let lease = try await fixture.lease(fixture.key(), leader)
        fixture.clock.advance(299)
        let waiting = fixture.follow(fixture.key(), follower)
        await fixture.sleeps.waitForRequests(1)
        #expect(await fixture.sleeps.requested == [1])
        fixture.clock.advance(1)
        await fixture.sleeps.release(0)
        guard case .lease(let next) = try await waiting.value else { Issue.record("Expired leader must hand over"); return }
        #expect(next.token != lease.token)
        #expect(next.invocation == SourceVerificationCoordinator.invocation(follower))
    }
}
