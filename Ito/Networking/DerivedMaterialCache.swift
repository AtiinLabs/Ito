import Foundation
import ito_runner

/// Native authority for short-lived, memory-only protected material shared by all plugin runners.
/// The cache never persists candidate payloads or emits them to diagnostics.
nonisolated final class DerivedMaterialCache: @unchecked Sendable {
    struct Namespace: Hashable, Sendable {
        let pluginID: String
        let artifactIdentity: String
        let authorizationScope: UUID
        let trustGeneration: UUID
    }

    struct Key: Hashable, Sendable {
        let namespace: Namespace
        let site: String
        let resource: String
    }

    struct Candidate: Sendable {
        let buildID: String
        let buildOrder: String?
        let payload: Data
    }

    struct Snapshot: Sendable {
        let generation: String
        let buildID: String
        let buildOrder: String?
        let payload: Data
        let expiresAt: TimeInterval
    }

    struct Lease: Hashable, Sendable {
        let token: String
        let invocation: Invocation
        let key: Key
        let epoch: UInt64
        let expiresAt: TimeInterval
    }

    enum Result: Sendable {
        case ready(Snapshot)
        case lease(Lease)
    }

    struct Invocation: Hashable {
        let sourceID: String
        let scope: UUID
        let operationID: UUID
        let generation: UUID
    }

    private struct Waiting {
        let invocation: Invocation
        let continuation: CheckedContinuation<Void, Error>
    }
    private struct Slot {
        var snapshot: Snapshot?
        var lease: Lease?
        var cooldownUntil: TimeInterval?
        var minimumBuildOrder: String?
        var rejectedGeneration: String?
        var epoch: UInt64 = 0
        var waiters: [UUID: Waiting] = [:]
    }

    private let lock = NSLock()
    private var invocations: Set<Invocation> = []
    private var validations: [Invocation: @Sendable () -> Bool] = [:]
    private var slots: [Key: Slot] = [:]
    private var resourceWaiterCount = 0
    private var clearing = false
    private let now: @Sendable () -> TimeInterval
    private let makeIdentifier: @Sendable () -> String
    private let waitForDuration: @Sendable (TimeInterval) async -> Void
    private let positiveTTL: TimeInterval
    private let cooldown: TimeInterval
    private let leaseLifetime: TimeInterval
    private let waiterLifetime: TimeInterval
    private let sourceCapacity: Int
    private let globalCapacity: Int
    private let resourceWaiterCapacity: Int
    private let globalWaiterCapacity: Int

    init(
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        makeIdentifier: @escaping @Sendable () -> String = DerivedMaterialCache.randomIdentifier,
        waitForDuration: @escaping @Sendable (TimeInterval) async -> Void = { duration in
            try? await Task.sleep(nanoseconds: UInt64(max(0, duration) * 1_000_000_000))
        },
        positiveTTL: TimeInterval = 6 * 60 * 60,
        cooldown: TimeInterval = 60,
        leaseLifetime: TimeInterval = 120,
        waiterLifetime: TimeInterval = 120,
        sourceCapacity: Int = 32,
        globalCapacity: Int = 256,
        resourceWaiterCapacity: Int = 64,
        globalWaiterCapacity: Int = 256
    ) {
        self.now = now
        self.makeIdentifier = makeIdentifier
        self.waitForDuration = waitForDuration
        self.positiveTTL = positiveTTL
        self.cooldown = cooldown
        self.leaseLifetime = leaseLifetime
        self.waiterLifetime = waiterLifetime
        self.sourceCapacity = sourceCapacity
        self.globalCapacity = globalCapacity
        self.resourceWaiterCapacity = resourceWaiterCapacity
        self.globalWaiterCapacity = globalWaiterCapacity
    }
    var currentTime: TimeInterval { now() }

    func beginInvocation(
        sourceID: String, context: NetworkOperationContext,
        isCurrent: @escaping @Sendable () -> Bool = { true }
    ) {
        let invocation = Self.invocation(sourceID: sourceID, context: context)
        lock.lock()
        if !clearing && isCurrent() {
            invocations.insert(invocation)
            validations[invocation] = isCurrent
        }
        lock.unlock()
    }

    func finishInvocation(sourceID: String, context: NetworkOperationContext) {
        let invocation = Self.invocation(sourceID: sourceID, context: context)
        var releasedWaiters: [CheckedContinuation<Void, Error>] = []
        var retiredWaiters: [CheckedContinuation<Void, Error>] = []
        lock.lock()
        validations[invocation] = nil
        invocations.remove(invocation)
        for key in Array(slots.keys) {
            guard var slot = slots[key] else { continue }
            if slot.lease?.invocation == invocation {
                slot.lease = nil
                slot.epoch &+= 1
                slot.cooldownUntil = nil
                releasedWaiters.append(contentsOf: takeWaiters(&slot))
            } else {
                for (waiterID, waiter) in Array(slot.waiters) where waiter.invocation == invocation {
                    slot.waiters[waiterID] = nil
                    resourceWaiterCount -= 1
                    retiredWaiters.append(waiter.continuation)
                }
            }
            slots[key] = slot
        }
        lock.unlock()
        releasedWaiters.forEach { $0.resume() }
        retiredWaiters.forEach { $0.resume(throwing: ProtectedSourceError(code: .staleContext)) }
    }

    private enum AcquireStep {
        case ready(Snapshot)
        case lease(Lease)
        case wait
        case fail(ProtectedSourceError)
    }

    func acquire(_ key: Key, context: NetworkOperationContext) async throws -> Result {
        let invocation = Self.invocation(sourceID: context.sourceID, context: context)
        let deadline = now() + waiterLifetime
        while true {
            try Task.checkCancellation()
            let (step, released) = acquireStep(key, invocation: invocation, deadline: deadline)
            released.forEach { $0.resume() }
            switch step {
            case .ready(let snapshot): return .ready(snapshot)
            case .lease(let lease): return .lease(lease)
            case .fail(let error): throw error
            case .wait:
                try await awaitPublication(for: key, waiterID: UUID(), invocation: invocation, deadline: deadline)
            }
        }
    }

    /// One synchronous inspection of the slot. Waiters released by expiry are returned to be resumed outside the lock.
    private func acquireStep(
        _ key: Key, invocation: Invocation, deadline: TimeInterval
    ) -> (AcquireStep, [CheckedContinuation<Void, Error>]) {
        lock.withLock {
            guard invocations.contains(invocation), !clearing else {
                return (.fail(ProtectedSourceError(code: .staleContext)), [])
            }
            let time = now()
            var released: [CheckedContinuation<Void, Error>] = []
            pruneExpired(at: time, wake: &released)
            var slot = slots[key] ?? Slot()
            if let snapshot = slot.snapshot, snapshot.expiresAt > time {
                slots[key] = slot
                return (.ready(snapshot), released)
            }
            if let lease = slot.lease, lease.expiresAt > time {
                slots[key] = slot
                if lease.invocation == invocation {
                    return (.fail(ProtectedSourceError(code: .leaseReentrant)), released)
                }
                if let until = slot.cooldownUntil, until > time {
                    return (.fail(cooldownError(until: until, now: time)), released)
                }
                guard time < deadline else {
                    return (.fail(ProtectedSourceError(code: .deadlineExceeded)), released)
                }
                return (.wait, released)
            }
            if let until = slot.cooldownUntil, until > time {
                slots[key] = slot
                return (.fail(cooldownError(until: until, now: time)), released)
            }
            guard makeRoom(for: key, now: time) else {
                return (.fail(ProtectedSourceError(code: .capacityExceeded)), released)
            }
            slot.epoch &+= 1
            let lease = Lease(
                token: makeIdentifier(), invocation: invocation, key: key,
                epoch: slot.epoch, expiresAt: time + leaseLifetime
            )
            slot.lease = lease
            slot.snapshot = nil
            slot.cooldownUntil = nil
            slots[key] = slot
            return (.lease(lease), released)
        }
    }

    func commit(_ lease: Lease, candidate: Candidate, context: NetworkOperationContext) throws -> Snapshot {
        var continuations: [CheckedContinuation<Void, Error>] = []
        lock.lock()
        let time = now()
        guard !clearing, isActive(context),
              lease.invocation == Self.invocation(sourceID: context.sourceID, context: context),
              var slot = slots[lease.key], slot.epoch == lease.epoch,
              slot.lease == lease, lease.expiresAt > time else {
            lock.unlock()
            throw ProtectedSourceError(code: .leaseStale)
        }
        guard Self.valid(candidate) else {
            lock.unlock()
            throw ProtectedSourceError(code: .candidateInvalid)
        }
        guard slot.minimumBuildOrder.map({ order(candidate.buildOrder, isAtLeast: $0) }) ?? true else {
            lock.unlock()
            throw ProtectedSourceError(code: .buildTooOld)
        }
        let snapshot = Snapshot(
            generation: makeIdentifier(), buildID: candidate.buildID, buildOrder: candidate.buildOrder,
            payload: candidate.payload, expiresAt: time + positiveTTL
        )
        slot.snapshot = snapshot
        slot.lease = nil
        slot.cooldownUntil = nil
        slot.rejectedGeneration = nil
        continuations = takeWaiters(&slot)
        slots[lease.key] = slot
        lock.unlock()
        continuations.forEach { $0.resume() }
        return snapshot
    }

    func fail(_ lease: Lease, context: NetworkOperationContext, extractionFailed: Bool) throws {
        lock.lock()
        guard !clearing, isActive(context),
              lease.invocation == Self.invocation(sourceID: context.sourceID, context: context),
              var slot = slots[lease.key], slot.epoch == lease.epoch,
              slot.lease == lease, lease.expiresAt > now() else {
            lock.unlock()
            throw ProtectedSourceError(code: .leaseStale)
        }
        slot.lease = nil
        slot.cooldownUntil = extractionFailed ? now() + cooldown : nil
        let continuations = takeWaiters(&slot)
        slots[lease.key] = slot
        lock.unlock()
        continuations.forEach { $0.resume() }
    }

    func invalidate(
        _ key: Key, generation: String, reason: ProtectedInvalidationReasonV1,
        buildID: String?, buildOrder: String?, context: NetworkOperationContext
    ) throws -> Bool {
        lock.lock()
        guard !clearing, isActive(context), var slot = slots[key] else {
            lock.unlock()
            throw ProtectedSourceError(code: .staleContext)
        }
        guard let snapshot = slot.snapshot, snapshot.generation == generation else {
            lock.unlock()
            return false
        }
        switch reason {
        case .rejected:
            guard slot.rejectedGeneration != generation else {
                lock.unlock()
                return false
            }
            slot.rejectedGeneration = generation
        case .newBuild:
            guard let buildID, Self.validBuildID(buildID), let buildOrder,
                  Self.validBuildOrder(buildOrder),
                  snapshot.buildOrder.map({ !order($0, isAtLeast: buildOrder) }) ?? true,
                  slot.minimumBuildOrder.map({ !order($0, isAtLeast: buildOrder) }) ?? true else {
                lock.unlock()
                return false
            }
            slot.minimumBuildOrder = buildOrder
        }
        slot.snapshot = nil
        slot.epoch &+= 1
        slot.lease = nil
        let continuations = takeWaiters(&slot)
        slots[key] = slot
        lock.unlock()
        continuations.forEach { $0.resume() }
        return true
    }

    func beginClearing() {
        lock.lock()
        clearing = true
        invocations.removeAll()
        validations.removeAll()
        var continuations: [CheckedContinuation<Void, Error>] = []
        for key in Array(slots.keys) {
            guard var slot = slots[key] else { continue }
            slot.epoch &+= 1
            slot.snapshot = nil
            slot.lease = nil
            slot.cooldownUntil = nil
            slot.minimumBuildOrder = nil
            slot.rejectedGeneration = nil
            continuations.append(contentsOf: takeWaiters(&slot))
            slots[key] = slot
        }
        lock.unlock()
        continuations.forEach { $0.resume() }
    }

    func endClearing() {
        lock.lock()
        clearing = false
        lock.unlock()
    }
    func retirePlugin(_ pluginID: String) {
        lock.lock()
        invocations = invocations.filter { $0.sourceID != pluginID }
        validations = validations.filter { $0.key.sourceID != pluginID }
        var continuations: [CheckedContinuation<Void, Error>] = []
        for key in Array(slots.keys) where key.namespace.pluginID == pluginID {
            if var slot = slots.removeValue(forKey: key) {
                continuations.append(contentsOf: takeWaiters(&slot))
            }
        }
        lock.unlock()
        continuations.forEach { $0.resume() }
    }

    private func awaitPublication(
        for key: Key, waiterID: UUID, invocation: Invocation, deadline: TimeInterval
    ) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                guard !Task.isCancelled, !clearing, now() < deadline,
                      invocations.contains(invocation), var slot = slots[key] else {
                    lock.unlock()
                    continuation.resume(throwing: ProtectedSourceError(
                        code: Task.isCancelled ? .cancelled : .staleContext
                    ))
                    return
                }
                guard slot.lease != nil else {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                guard slot.waiters.count < resourceWaiterCapacity,
                      resourceWaiterCount < globalWaiterCapacity else {
                    lock.unlock()
                    continuation.resume(throwing: ProtectedSourceError(code: .capacityExceeded))
                    return
                }
                slot.waiters[waiterID] = Waiting(invocation: invocation, continuation: continuation)
                resourceWaiterCount += 1
                slots[key] = slot
                lock.unlock()
                let duration = max(0, deadline - now())
                Task { [waitForDuration, weak self] in
                    await waitForDuration(duration)
                    self?.cancelWaiter(key: key, waiterID: waiterID)
                }
            }
        } onCancel: {
            self.cancelWaiter(key: key, waiterID: waiterID, cancelled: true)
        }
    }

    private func cancelWaiter(key: Key, waiterID: UUID, cancelled: Bool = false) {
        lock.lock()
        guard var slot = slots[key], let waiter = slot.waiters.removeValue(forKey: waiterID) else {
            lock.unlock()
            return
        }
        resourceWaiterCount -= 1
        slots[key] = slot
        lock.unlock()
        if cancelled {
            waiter.continuation.resume(throwing: ProtectedSourceError(code: .cancelled))
        } else {
            waiter.continuation.resume(throwing: ProtectedSourceError(code: .deadlineExceeded))
    }
    }

    private func isActive(_ context: NetworkOperationContext) -> Bool {
        let invocation = Self.invocation(sourceID: context.sourceID, context: context)
        return invocations.contains(invocation) && (validations[invocation]?() ?? false)
    }

    private func takeWaiters(_ slot: inout Slot) -> [CheckedContinuation<Void, Error>] {
        let continuations = slot.waiters.values.map(\.continuation)
        resourceWaiterCount -= slot.waiters.count
        slot.waiters.removeAll()
        return continuations
    }

    private func pruneExpired(at time: TimeInterval, wake: inout [CheckedContinuation<Void, Error>]) {
        for key in Array(slots.keys) {
            guard var slot = slots[key] else { continue }
            if slot.snapshot.map({ $0.expiresAt <= time }) == true { slot.snapshot = nil }
            if slot.lease.map({ $0.expiresAt <= time }) == true {
                slot.lease = nil
                slot.epoch &+= 1
                slot.cooldownUntil = nil
                wake.append(contentsOf: takeWaiters(&slot))
            }
            if slot.cooldownUntil.map({ $0 <= time }) == true { slot.cooldownUntil = nil }
            slots[key] = slot
        }
    }

    private static func invocation(sourceID: String, context: NetworkOperationContext) -> Invocation {
        Invocation(
            sourceID: sourceID, scope: context.authorizationScope,
            operationID: context.operationID, generation: context.generation
        )
    }
    private func makeRoom(for key: Key, now: TimeInterval) -> Bool {
        let sourceKeys = slots.keys.filter { $0.namespace == key.namespace }
        if !slots.keys.contains(key), sourceKeys.count >= sourceCapacity {
            guard let victim = sourceKeys.first(where: { isEvictable(slots[$0], now: now) }) else { return false }
            slots.removeValue(forKey: victim)
        }
        if !slots.keys.contains(key), slots.count >= globalCapacity {
            guard let victim = slots.keys.first(where: { isEvictable(slots[$0], now: now) }) else { return false }
            slots.removeValue(forKey: victim)
        }
        return true
    }

    private func isEvictable(_ slot: Slot?, now: TimeInterval) -> Bool {
        guard let slot else { return true }
        return slot.lease == nil && slot.waiters.isEmpty && slot.minimumBuildOrder == nil
            && (slot.snapshot == nil || slot.snapshot!.expiresAt <= now)
    }

    private func cooldownError(until: TimeInterval, now: TimeInterval) -> ProtectedSourceError {
        ProtectedSourceError(
            code: .cacheCooldown,
            retryAfterMilliseconds: UInt64(max(1, ((until - now) * 1_000).rounded(.up)))
        )
    }

    private static func valid(_ candidate: Candidate) -> Bool {
        validBuildID(candidate.buildID)
            && (candidate.buildOrder.map(validBuildOrder) ?? true)
            && candidate.payload.count <= 8192
    }

    private static func validBuildID(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy { (0x20...0x7e).contains($0) }
    }

    private static func validBuildOrder(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count.isMultiple(of: 2), value.utf8.count <= 64,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return false }
        return value == "00" || !value.hasPrefix("00")
    }

    private func order(_ left: String?, isAtLeast right: String) -> Bool {
        guard let left else { return false }
        if left.utf8.count != right.utf8.count { return left.utf8.count > right.utf8.count }
        return left >= right
    }

    private static func randomIdentifier() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
}
