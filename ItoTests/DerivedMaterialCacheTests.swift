import Foundation
import Testing
import ito_runner
@testable import Ito

struct DerivedMaterialCacheTests {
    @Test func committedMaterialIsSharedOnlyWithinItsNativeNamespace() async throws {
        let contexts = PluginNetworkContexts(policy: NetworkPolicyCenter())
        let first = contexts.context(pluginID: "plugin.test", makeTestNetworkOperation())
        let second = contexts.context(pluginID: "plugin.test", makeTestNetworkOperation())
        let cache = DerivedMaterialCache()
        let namespace = DerivedMaterialCache.Namespace(
            pluginID: "plugin.test", artifactIdentity: "artifact-a",
            authorizationScope: first.authorizationScope, trustGeneration: UUID()
        )
        let key = DerivedMaterialCache.Key(namespace: namespace, site: "https://source.example", resource: "key.v1")
        cache.beginInvocation(sourceID: first.sourceID, context: first)
        guard case .lease(let lease) = try await cache.acquire(key, context: first) else {
            Issue.record("The empty slot should grant a refresh lease")
            return
        }
        let snapshot = try cache.commit(
            lease,
            candidate: .init(buildID: "b1", buildOrder: "01", payload: Data([1, 2, 3])),
            context: first
        )

        cache.beginInvocation(sourceID: second.sourceID, context: second)
        guard case .ready(let shared) = try await cache.acquire(key, context: second) else {
            Issue.record("A committed snapshot should be available to a same-namespace caller")
            return
        }
        #expect(shared.generation == snapshot.generation)
        #expect(shared.payload == Data([1, 2, 3]))

        let otherArtifact = DerivedMaterialCache.Key(
            namespace: .init(
                pluginID: "plugin.test", artifactIdentity: "artifact-b",
                authorizationScope: first.authorizationScope, trustGeneration: namespace.trustGeneration
            ),
            site: key.site,
            resource: key.resource
        )
        guard case .lease = try await cache.acquire(otherArtifact, context: first) else {
            Issue.record("A different installed artifact must not reuse prior material")
            return
        }
    }

    @Test func newerBuildInvalidationRetainsItsHighWaterMark() async throws {
        let contexts = PluginNetworkContexts(policy: NetworkPolicyCenter())
        let context = contexts.context(pluginID: "plugin.test", makeTestNetworkOperation())
        let cache = DerivedMaterialCache()
        let key = Self.key(for: context)
        cache.beginInvocation(sourceID: context.sourceID, context: context)
        guard case .lease(let lease) = try await cache.acquire(key, context: context) else {
            Issue.record("The empty slot should grant a refresh lease")
            return
        }
        let published = try cache.commit(
            lease,
            candidate: .init(buildID: "b1", buildOrder: "01", payload: Data([1])),
            context: context
        )
        #expect(try cache.invalidate(
            key, generation: published.generation, reason: .newBuild,
            buildID: "b2", buildOrder: "02", context: context
        ))
        guard case .lease(let refresh) = try await cache.acquire(key, context: context) else {
            Issue.record("Invalidating the current snapshot should allow a new lease")
            return
        }
        #expect(throws: ProtectedSourceError(code: .buildTooOld)) {
            try cache.commit(
                refresh,
                candidate: .init(buildID: "b1", buildOrder: "01", payload: Data([2])),
                context: context
            )
        }
        #expect(throws: ProtectedSourceError(code: .candidateInvalid)) {
            try cache.commit(
                refresh,
                candidate: .init(buildID: "b2", buildOrder: "02", payload: Data(repeating: 0, count: 8193)),
                context: context
            )
        }
    }

    @Test func clearSynchronouslyRevokesOutstandingLeases() async throws {
        let contexts = PluginNetworkContexts(policy: NetworkPolicyCenter())
        let context = contexts.context(pluginID: "plugin.test", makeTestNetworkOperation())
        let cache = DerivedMaterialCache()
        let key = Self.key(for: context)
        cache.beginInvocation(sourceID: context.sourceID, context: context)
        guard case .lease(let lease) = try await cache.acquire(key, context: context) else {
            Issue.record("The empty slot should grant a refresh lease")
            return
        }
        cache.beginClearing()
        #expect(throws: ProtectedSourceError(code: .leaseStale)) {
            try cache.commit(
                lease,
                candidate: .init(buildID: "b1", buildOrder: nil, payload: Data([1])),
                context: context
            )
        }
        await #expect(throws: ProtectedSourceError(code: .staleContext)) {
            try await cache.acquire(key, context: context)
        }
        cache.endClearing()
    }

    @Test func cancellingFollowerDoesNotCancelLeaderLease() async throws {
        let clock = SuspendedCacheWait()
        let contexts = PluginNetworkContexts(policy: NetworkPolicyCenter())
        let leader = contexts.context(pluginID: "plugin.test", makeTestNetworkOperation())
        let follower = contexts.context(pluginID: "plugin.test", makeTestNetworkOperation())
        let cache = DerivedMaterialCache(waitForDuration: { _ in await clock.suspend() })
        let key = Self.key(for: leader)
        cache.beginInvocation(sourceID: leader.sourceID, context: leader)
        cache.beginInvocation(sourceID: follower.sourceID, context: follower)
        guard case .lease(let lease) = try await cache.acquire(key, context: leader) else {
            Issue.record("The empty slot should grant the leader a lease")
            return
        }

        let waiting = Task { try await cache.acquire(key, context: follower) }
        await clock.waitUntilSuspended()
        waiting.cancel()
        await #expect(throws: ProtectedSourceError(code: .cancelled)) {
            _ = try await waiting.value
        }
        await clock.resumeAll()
        #expect(lease.expiresAt > cache.currentTime)
        #expect(try cache.commit(
            lease,
            candidate: .init(buildID: "b1", buildOrder: nil, payload: Data([7])),
            context: leader
        ).payload == Data([7]))
    }

    private static func key(for context: NetworkOperationContext) -> DerivedMaterialCache.Key {
        DerivedMaterialCache.Key(
            namespace: .init(
                pluginID: context.sourceID, artifactIdentity: "artifact",
                authorizationScope: context.authorizationScope, trustGeneration: UUID()
            ),
            site: "https://source.example",
            resource: "key.v1"
        )
    }
}

private actor SuspendedCacheWait {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var started: [CheckedContinuation<Void, Never>] = []

    func suspend() async {
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
            let starts = started
            started.removeAll()
            starts.forEach { $0.resume() }
        }
    }

    func waitUntilSuspended() async {
        if !waiters.isEmpty { return }
        await withCheckedContinuation { started.append($0) }
    }

    func resumeAll() {
        let continuations = waiters
        waiters.removeAll()
        continuations.forEach { $0.resume() }
    }

    private func resume() {
        let continuations = waiters
        waiters.removeAll()
        continuations.forEach { $0.resume() }
    }
}
