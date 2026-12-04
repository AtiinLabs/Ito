import Foundation
import ito_runner

/// Binds protected-source calls to one installed plugin artifact and its host-owned site partitions.
/// Invocation identity, authorization scope and operation purpose always come from the native runner context.
nonisolated final class AppProtectedSourceModule: ProtectedSourceModule, @unchecked Sendable {
    private typealias Invocation = DerivedMaterialCache.Invocation

    private let trustGeneration: UUID
    private let pluginID: String
    private let artifactIdentity: String
    private let allowedSites: Set<String>
    private let contexts: PluginNetworkContexts
    private let trustIsCurrent: @Sendable () -> Bool
    private let cache: DerivedMaterialCache
    private let lock = NSLock()
    private var invocations: Set<Invocation> = []
    private var leases: [String: DerivedMaterialCache.Lease] = [:]

    init(
        pluginID: String,
        artifactIdentity: String,
        websiteURL: String?,
        trustGeneration: UUID,
        contexts: PluginNetworkContexts,
        trustIsCurrent: @escaping @Sendable () -> Bool,
        cache: DerivedMaterialCache
    ) {
        self.pluginID = pluginID
        self.artifactIdentity = artifactIdentity
        self.allowedSites = websiteURL.flatMap(Self.declaredOrigin(from:)).map { [$0] }.map(Set.init) ?? []
        self.trustGeneration = trustGeneration
        self.contexts = contexts
        self.trustIsCurrent = trustIsCurrent
        self.cache = cache
    }

    func beginInvocation(context: NetworkOperationContext) {
        guard context.sourceID == pluginID,
              contexts.liveScope(pluginID: pluginID) == context.authorizationScope,
              trustIsCurrent() else { return }
        let invocation = Self.invocation(context)
        lock.lock()
        invocations.insert(invocation)
        let contexts = self.contexts
        let pluginID = self.pluginID
        let trustIsCurrent = self.trustIsCurrent
        cache.beginInvocation(sourceID: pluginID, context: context) {
            contexts.liveScope(pluginID: pluginID) == context.authorizationScope && trustIsCurrent()
        }
        lock.unlock()
    }

    func finishInvocation(context: NetworkOperationContext) {
        let invocation = Self.invocation(context)
        lock.lock()
        invocations.remove(invocation)
        leases = leases.filter { $0.value.invocation != invocation }
        cache.finishInvocation(sourceID: pluginID, context: context)
        lock.unlock()
    }

    func call(request: ProtectedRequestV1, context: NetworkOperationContext) async throws -> ProtectedValueV1 {
        try check(context)
        switch request {
        case .capabilities:
            return .capabilities(features: allowedSites.isEmpty ? [] : [.derivedCacheV1])
        case let .acquire(site, resource):
            let key = try makeKey(site: site, resource: resource, context: context)
            let result = try await cache.acquire(key, context: context)
            try check(context)
            switch result {
            case let .ready(snapshot):
                return .ready(snapshot: Self.wire(snapshot, now: cache.currentTime))
            case let .lease(lease):
                storeLease(lease)
                return .lease(id: lease.token, expiresInMilliseconds: Self.remaining(lease.expiresAt, now: cache.currentTime))
            }
        case let .commit(token, candidate):
            let lease = try lease(token, context: context)
            guard candidate.payloadBase64.utf8.count <= 10_924,
                  let payload = Data(base64Encoded: candidate.payloadBase64),
                  payload.base64EncodedString() == candidate.payloadBase64 else {
                throw ProtectedSourceError(code: .candidateInvalid)
            }
            let snapshot = try cache.commit(
                lease,
                candidate: .init(
                    buildID: candidate.buildID, buildOrder: candidate.buildOrder, payload: payload
                ),
                context: context
            )
            removeLease(token)
            return .ready(snapshot: Self.wire(snapshot, now: cache.currentTime))
        case let .fail(token, reason):
            let lease = try lease(token, context: context)
            try cache.fail(lease, context: context, extractionFailed: true)
            removeLease(token)
            _ = reason
            return .released
        case let .invalidate(site, resource, generation, reason, buildID, buildOrder):
            let key = try makeKey(site: site, resource: resource, context: context)
            let changed = try cache.invalidate(
                key, generation: generation, reason: reason, buildID: buildID,
                buildOrder: buildOrder, context: context
            )
            return .invalidated(changed: changed)
        }
    }

    private func check(_ context: NetworkOperationContext) throws {
        guard context.sourceID == pluginID else {
            throw ProtectedSourceError(code: .missingContext)
        }
        guard contexts.liveScope(pluginID: pluginID) == context.authorizationScope,
              trustIsCurrent() else {
            throw ProtectedSourceError(code: .staleContext)
        }
        lock.lock()
        let active = invocations.contains(Self.invocation(context))
        lock.unlock()
        guard active else { throw ProtectedSourceError(code: .staleContext) }
        try Task.checkCancellation()
    }

    private func makeKey(site: String, resource: String, context: NetworkOperationContext) throws -> DerivedMaterialCache.Key {
        guard let origin = Self.origin(from: site), origin == site, allowedSites.contains(origin),
              (1...64).contains(resource.utf8.count),
              resource.utf8.allSatisfy({
                  (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
                      || [45, 46, 95].contains($0)
              }) else {
            throw ProtectedSourceError(code: .invalidRequest)
        }
        return DerivedMaterialCache.Key(
            namespace: .init(
                pluginID: pluginID, artifactIdentity: artifactIdentity,
                authorizationScope: context.authorizationScope,
                trustGeneration: trustGeneration
            ),
            site: origin,
            resource: resource
        )
    }

    private func lease(_ token: String, context: NetworkOperationContext) throws -> DerivedMaterialCache.Lease {
        lock.lock()
        let lease = leases[token]
        lock.unlock()
        guard let lease,
              lease.invocation.sourceID == context.sourceID,
              lease.invocation.scope == context.authorizationScope,
              lease.invocation.operationID == context.operationID,
              lease.invocation.generation == context.generation,
              lease.expiresAt > cache.currentTime else {
            throw ProtectedSourceError(code: .leaseStale)
        }
        return lease
    }

    private func storeLease(_ lease: DerivedMaterialCache.Lease) {
        lock.lock()
        leases[lease.token] = lease
        lock.unlock()
    }

    private func removeLease(_ token: String) {
        lock.lock()
        leases[token] = nil
        lock.unlock()
    }

    private static func invocation(_ context: NetworkOperationContext) -> Invocation {
        Invocation(
            sourceID: context.sourceID, scope: context.authorizationScope,
            operationID: context.operationID, generation: context.generation
        )
    }

    private static func declaredOrigin(from value: String) -> String? {
        guard let components = URLComponents(string: value),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        return "https://\(host)" + (components.port == nil || components.port == 443 ? "" : ":\(components.port!)")
    }

    private static func origin(from value: String) -> String? {
        guard let components = URLComponents(string: value),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              components.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        return "https://\(host)" + (components.port == nil || components.port == 443 ? "" : ":\(components.port!)")
    }

    private static func wire(_ snapshot: DerivedMaterialCache.Snapshot, now: TimeInterval) -> ProtectedSnapshotV1 {
        ProtectedSnapshotV1(
            generation: snapshot.generation,
            buildID: snapshot.buildID,
            buildOrder: snapshot.buildOrder,
            payloadBase64: snapshot.payload.base64EncodedString(),
            expiresInMilliseconds: remaining(snapshot.expiresAt, now: now)
        )
    }

    private static func remaining(_ expiry: TimeInterval, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> UInt64 {
        UInt64(max(0, ((expiry - now) * 1_000).rounded(.down)))
    }
}
