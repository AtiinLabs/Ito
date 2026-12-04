import Foundation
import ito_runner

/// Native authority over "who is solving a site's verification, and has someone already". It is a state machine
/// only: it never loads a page, reads a cookie or touches the network, so the leader/follower, lease, cooldown and
/// cancellation rules are deterministic under an injected clock.
///
/// One verification slot exists per (plugin, installed artifact, authorization scope, trust generation, site,
/// scope). At most one invocation leads a slot (it holds the lease); the others wait for the leader to publish a
/// new generation or release the lease. Generations and lease tokens are 32 lowercase hex characters from a random
/// source, never derived from credentials, and no state here holds a token, cookie or header.
nonisolated final class SourceVerificationCoordinator: @unchecked Sendable {
    struct Namespace: Hashable, Sendable {
        let pluginID: String
        let artifactIdentity: String
        let authorizationScope: UUID
        let trustGeneration: UUID
    }

    struct Key: Hashable, Sendable {
        let namespace: Namespace
        /// `https://host[:port]` of the declared site partition.
        let site: String
        /// The plugin's own name for what it verifies: `[a-z0-9._-]{1,32}`.
        let scope: String
    }

    struct Invocation: Hashable, Sendable {
        let sourceID: String
        let scope: UUID
        let operationID: UUID
        let generation: UUID
    }

    struct Lease: Hashable, Sendable {
        let token: String
        let invocation: Invocation
        let key: Key
        let epoch: UInt64
        let expiresAt: TimeInterval
    }

    enum Access: Sendable, Equatable {
        case verified(generation: String)
        case lease(Lease)
    }

    /// Why a slot's lease ended without a generation; decides the cooldown.
    private enum Ending {
        /// An accepted `fail`: the scope cools down.
        case failed
        /// A dismissal, cancellation, expiry or clear: nothing is blamed on the site.
        case released
    }

    private struct Waiting {
        let invocation: Invocation
        let continuation: CheckedContinuation<Void, Error>
        let timer: Task<Void, Never>?
    }

    private struct Slot {
        var generation: String?
        var lease: Lease?
        var window: SourceCookieCoordinator.WatchWindow?
        var cooldownUntil: TimeInterval?
        var epoch: UInt64 = 0
        var waiters: [UUID: Waiting] = [:]

        var isEmpty: Bool { generation == nil && lease == nil && cooldownUntil == nil && waiters.isEmpty }
    }

    static let leaseLifetime: TimeInterval = 300
    static let followerLifetime: TimeInterval = 300
    static let cooldown: TimeInterval = 30
    static let scopesPerPlugin = 8
    static let globalCapacity = 256

    private let lock = NSLock()
    private var invocations: Set<Invocation> = []
    private var validations: [Invocation: @Sendable () -> Bool] = [:]
    private var slots: [Key: Slot] = [:]
    private var clearing = false
    private let now: @Sendable () -> TimeInterval
    private let makeIdentifier: @Sendable () -> String
    private let waitForDuration: @Sendable (TimeInterval) async -> Void
    private let beforeWaitRegistration: (@Sendable () async -> Void)?

    init(
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        makeIdentifier: @escaping @Sendable () -> String = SourceVerificationCoordinator.randomIdentifier,
        waitForDuration: @escaping @Sendable (TimeInterval) async -> Void = { duration in
            try? await Task.sleep(nanoseconds: UInt64(max(0, duration) * 1_000_000_000))
        },
        beforeWaitRegistration: (@Sendable () async -> Void)? = nil
    ) {
        self.now = now
        self.makeIdentifier = makeIdentifier
        self.waitForDuration = waitForDuration
        self.beforeWaitRegistration = beforeWaitRegistration
    }

    var currentTime: TimeInterval { now() }

    // MARK: Invocations

    static func invocation(_ context: NetworkOperationContext) -> Invocation {
        Invocation(
            sourceID: context.sourceID, scope: context.authorizationScope,
            operationID: context.operationID, generation: context.generation
        )
    }

    func beginInvocation(context: NetworkOperationContext, isCurrent: @escaping @Sendable () -> Bool = { true }) {
        let invocation = Self.invocation(context)
        lock.lock()
        if !clearing && isCurrent() {
            invocations.insert(invocation)
            validations[invocation] = isCurrent
        }
        lock.unlock()
    }

    func isActive(_ context: NetworkOperationContext) -> Bool {
        lock.withLock { isActive(Self.invocation(context)) }
    }

    /// Ends the invocation: it stops leading and waiting. A lease it held is revoked here, synchronously, so that no
    /// late token or completion of its own can publish; followers of that lease wake and one of them leads next.
    /// Returns the revoked leases so the caller can stop the work they authorized.
    @discardableResult
    func finishInvocation(context: NetworkOperationContext) -> [Lease] {
        let invocation = Self.invocation(context)
        var wake: [Waiting] = []
        var revoked: [Lease] = []
        lock.lock()
        validations[invocation] = nil
        invocations.remove(invocation)
        for key in Array(slots.keys) {
            guard var slot = slots[key] else { continue }
            if let lease = slot.lease, lease.invocation == invocation {
                revoked.append(lease)
                wake.append(contentsOf: end(&slot, as: .released))
            }
            for (id, waiter) in slot.waiters where waiter.invocation == invocation {
                slot.waiters[id] = nil
                wake.append(waiter)
            }
            store(slot, for: key)
        }
        lock.unlock()
        resume(wake, throwing: ProtectedSourceError(code: .staleContext), onlyThoseOf: invocation)
        return revoked
    }

    // MARK: Operations

    /// The slot's current generation, or nil when none exists. Never creates state.
    func status(_ key: Key, context: NetworkOperationContext) throws -> String? {
        try lock.withLock {
            guard !clearing, isActive(Self.invocation(context)) else {
                throw ProtectedSourceError(code: .staleContext)
            }
            return slots[key]?.generation
        }
    }

    /// A newer generation than `observed` if one exists, otherwise a lease, waiting for the current leader when
    /// there is one. `admission` is asked, outside the lock and each time a lease would be granted or waited for,
    /// whether this operation may lead a verification now; its error is what a background operation gets.
    func acquire(
        _ key: Key, observed: String?, context: NetworkOperationContext,
        admission: @Sendable () -> Error?
    ) async throws -> Access {
        let invocation = Self.invocation(context)
        let deadline = now() + Self.followerLifetime
        while true {
            try Task.checkCancellation()
            let refusal = admission()
            switch acquireStep(key, observed: observed, invocation: invocation, deadline: deadline, refusal: refusal) {
            case .access(let access): return access
            case .fail(let error): throw error
            case .wait(let lease, let generation):
                await beforeWaitRegistration?()
                try await awaitChange(of: key, lease: lease, generation: generation, invocation: invocation, deadline: deadline)
            }
        }
    }

    /// The lease `token` names, if this invocation still holds it. Anything else, including a lease that expired,
    /// was revoked by a cancellation or clear, or belongs to another invocation, is `lease_stale`.
    func lease(token: String, context: NetworkOperationContext) throws -> Lease {
        try lock.withLock {
            let invocation = Self.invocation(context)
            guard !clearing, isActive(invocation) else { throw ProtectedSourceError(code: .leaseStale) }
            for (key, slot) in slots {
                guard let lease = slot.lease, lease.token == token else { continue }
                guard lease.invocation == invocation, lease.key == key, lease.epoch == slot.epoch,
                      lease.expiresAt > now() else { throw ProtectedSourceError(code: .leaseStale) }
                return lease
            }
            throw ProtectedSourceError(code: .leaseStale)
        }
    }

    /// Records where the cookie watch of a lease began. It must be attached before the lease is returned to the
    /// plugin, so that no write the plugin causes precedes it.
    func attach(_ window: SourceCookieCoordinator.WatchWindow, to lease: Lease, context: NetworkOperationContext) throws {
        try lock.withLock {
            try requireCurrent(lease, context: context)
            slots[lease.key]?.window = window
        }
    }

    func window(of lease: Lease, context: NetworkOperationContext) throws -> SourceCookieCoordinator.WatchWindow {
        try lock.withLock {
            try requireCurrent(lease, context: context)
            guard let window = slots[lease.key]?.window else { throw ProtectedSourceError(code: .leaseStale) }
            return window
        }
    }

    /// Publishes a new generation for the lease's slot and ends the lease. The lease is validated again here, so a
    /// completion that was waiting on a cookie observation when the invocation was cancelled cannot publish.
    func publish(_ lease: Lease, context: NetworkOperationContext) throws -> String {
        var wake: [Waiting] = []
        let generation: String
        lock.lock()
        do { try requireCurrent(lease, context: context) } catch { lock.unlock(); throw error }
        guard var slot = slots[lease.key] else { lock.unlock(); throw ProtectedSourceError(code: .leaseStale) }
        generation = makeIdentifier()
        wake = end(&slot, as: .released)
        slot.generation = generation
        slots[lease.key] = slot
        lock.unlock()
        resume(wake)
        return generation
    }

    /// Ends the lease without blaming the site (the host could not even start): no cooldown.
    func release(_ lease: Lease, context: NetworkOperationContext) throws {
        var wake: [Waiting] = []
        lock.lock()
        do { try requireCurrent(lease, context: context) } catch { lock.unlock(); throw error }
        guard var slot = slots[lease.key] else { lock.unlock(); throw ProtectedSourceError(code: .leaseStale) }
        wake = end(&slot, as: .released)
        store(slot, for: lease.key)
        lock.unlock()
        resume(wake)
    }

    /// An accepted `fail`: the lease ends and the scope cools down.
    func fail(_ lease: Lease, context: NetworkOperationContext) throws {
        var wake: [Waiting] = []
        lock.lock()
        do { try requireCurrent(lease, context: context) } catch { lock.unlock(); throw error }
        guard var slot = slots[lease.key] else { lock.unlock(); throw ProtectedSourceError(code: .leaseStale) }
        wake = end(&slot, as: .failed)
        slots[lease.key] = slot
        lock.unlock()
        resume(wake)
    }

    /// Revokes everything: leases, generations, cooldowns, invocations and waiters. While clearing, nothing begins.
    func beginClearing() {
        var wake: [Waiting] = []
        lock.lock()
        clearing = true
        invocations.removeAll()
        validations.removeAll()
        for key in Array(slots.keys) {
            guard var slot = slots[key] else { continue }
            wake.append(contentsOf: takeWaiters(&slot))
        }
        slots.removeAll()
        lock.unlock()
        resume(wake)
    }

    func endClearing() {
        lock.lock()
        clearing = false
        lock.unlock()
    }

    /// Forgets one plugin, as on uninstall: its generations, leases and invocations are gone.
    func retirePlugin(_ pluginID: String) {
        var wake: [Waiting] = []
        lock.lock()
        invocations = invocations.filter { $0.sourceID != pluginID }
        validations = validations.filter { $0.key.sourceID != pluginID }
        for key in Array(slots.keys) where key.namespace.pluginID == pluginID {
            if var slot = slots.removeValue(forKey: key) { wake.append(contentsOf: takeWaiters(&slot)) }
        }
        lock.unlock()
        resume(wake)
    }

    // MARK: Acquire

    private enum Step {
        case access(Access)
        case fail(Error)
        case wait(Lease, String?)
    }

    private func acquireStep(
        _ key: Key, observed: String?, invocation: Invocation, deadline: TimeInterval, refusal: Error?
    ) -> Step {
        var wake: [Waiting] = []
        let step: Step = lock.withLock {
            guard !clearing, isActive(invocation) else { return .fail(ProtectedSourceError(code: .staleContext)) }
            let time = now()
            wake.append(contentsOf: pruneExpired(at: time))
            var slot = slots[key] ?? Slot()
            if let generation = slot.generation, generation != observed {
                store(slot, for: key)
                return .access(.verified(generation: generation))
            }
            // Past here a verification would have to be led or waited for: only the foreground does that.
            if let refusal {
                store(slot, for: key)
                return .fail(refusal)
            }
            if let lease = slot.lease {
                store(slot, for: key)
                if lease.invocation == invocation { return .fail(ProtectedSourceError(code: .leaseReentrant)) }
                guard time < deadline else { return .fail(ProtectedSourceError(code: .deadlineExceeded)) }
                return .wait(lease, slot.generation)
            }
            if let until = slot.cooldownUntil, until > time {
                store(slot, for: key)
                return .fail(ProtectedSourceError(
                    code: .verificationCooldown,
                    retryAfterMilliseconds: UInt64(max(1, ((until - time) * 1_000).rounded(.up)))
                ))
            }
            guard time < deadline else { return .fail(ProtectedSourceError(code: .deadlineExceeded)) }
            guard makeRoom(for: key, now: time) else { return .fail(ProtectedSourceError(code: .capacityExceeded)) }
            slot.epoch &+= 1
            slot.cooldownUntil = nil
            slot.window = nil
            let lease = Lease(
                token: makeIdentifier(), invocation: invocation, key: key,
                epoch: slot.epoch, expiresAt: time + Self.leaseLifetime
            )
            slot.lease = lease
            slots[key] = slot
            return .access(.lease(lease))
        }
        resume(wake)
        return step
    }

    private func awaitChange(of key: Key, lease: Lease, generation: String?, invocation: Invocation, deadline: TimeInterval) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                guard !Task.isCancelled, !clearing, isActive(invocation) else {
                    lock.unlock()
                    continuation.resume(throwing: ProtectedSourceError(code: Task.isCancelled ? .cancelled : .staleContext))
                    return
                }
                guard now() < deadline else {
                    lock.unlock()
                    continuation.resume(throwing: ProtectedSourceError(code: .deadlineExceeded))
                    return
                }
                // Publication, release or replacement between inspection and registration means this waiter must
                // inspect again, never join the replacement leader with an outdated observed generation.
                guard var slot = slots[key], slot.lease == lease, slot.epoch == lease.epoch,
                      slot.generation == generation, lease.expiresAt > now() else {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                let duration = max(0, min(deadline, lease.expiresAt) - now())
                let timer = Task { [waitForDuration, weak self] in
                    await waitForDuration(duration)
                    guard !Task.isCancelled else { return }
                    self?.wakeWaiter(key: key, waiterID: waiterID, deadline: deadline)
                }
                slot.waiters[waiterID] = Waiting(invocation: invocation, continuation: continuation, timer: timer)
                slots[key] = slot
                lock.unlock()
            }
        } onCancel: {
            self.cancelWaiter(key: key, waiterID: waiterID, cancelled: true)
        }
    }

    /// Removes only this waiter: the leader and the other followers are untouched.
    private func cancelWaiter(key: Key, waiterID: UUID, cancelled: Bool) {
        lock.lock()
        guard var slot = slots[key], let waiter = slot.waiters.removeValue(forKey: waiterID) else {
            lock.unlock()
            return
        }
        slots[key] = slot
        lock.unlock()
        waiter.timer?.cancel()
        waiter.continuation.resume(throwing: ProtectedSourceError(code: cancelled ? .cancelled : .deadlineExceeded))
    }

    private func wakeWaiter(key: Key, waiterID: UUID, deadline: TimeInterval) {
        let waiter = lock.withLock { () -> Waiting? in
            guard var slot = slots[key], let waiter = slot.waiters.removeValue(forKey: waiterID) else { return nil }
            slots[key] = slot
            return waiter
        }
        guard let waiter else { return }
        if now() >= deadline {
            waiter.continuation.resume(throwing: ProtectedSourceError(code: .deadlineExceeded))
        } else {
            // The leader's lease expired first: re-evaluate and elect its successor.
            waiter.continuation.resume()
        }
    }

    // MARK: Helpers (callers hold `lock`)

    private func isActive(_ invocation: Invocation) -> Bool {
        invocations.contains(invocation) && (validations[invocation]?() ?? false)
    }

    private func requireCurrent(_ lease: Lease, context: NetworkOperationContext) throws {
        let invocation = Self.invocation(context)
        guard !clearing, isActive(invocation), lease.invocation == invocation,
              let slot = slots[lease.key], slot.epoch == lease.epoch, slot.lease == lease,
              lease.expiresAt > now() else { throw ProtectedSourceError(code: .leaseStale) }
    }

    /// Ends a slot's lease and returns the followers to wake.
    private func end(_ slot: inout Slot, as ending: Ending) -> [Waiting] {
        slot.lease = nil
        slot.window = nil
        slot.epoch &+= 1
        switch ending {
        case .failed: slot.cooldownUntil = now() + Self.cooldown
        case .released: slot.cooldownUntil = nil
        }
        return takeWaiters(&slot)
    }

    private func takeWaiters(_ slot: inout Slot) -> [Waiting] {
        let waiters = Array(slot.waiters.values)
        slot.waiters.removeAll()
        return waiters
    }

    private func pruneExpired(at time: TimeInterval) -> [Waiting] {
        var wake: [Waiting] = []
        for key in Array(slots.keys) {
            guard var slot = slots[key] else { continue }
            if let lease = slot.lease, lease.expiresAt <= time {
                wake.append(contentsOf: end(&slot, as: .released))
            }
            if let until = slot.cooldownUntil, until <= time { slot.cooldownUntil = nil }
            store(slot, for: key)
        }
        return wake
    }

    /// An empty slot is not kept: it carries no state a later call could need.
    private func store(_ slot: Slot, for key: Key) {
        slots[key] = slot.isEmpty ? nil : slot
    }

    private func makeRoom(for key: Key, now: TimeInterval) -> Bool {
        guard slots[key] == nil else { return true }
        let siblings = slots.keys.filter { $0.namespace == key.namespace }
        if siblings.count >= Self.scopesPerPlugin { return false }
        if slots.count >= Self.globalCapacity {
            guard let victim = slots.first(where: { $0.value.lease == nil && $0.value.waiters.isEmpty })?.key else {
                return false
            }
            slots.removeValue(forKey: victim)
        }
        return true
    }

    private func resume(_ waiters: [Waiting]) {
        for waiter in waiters {
            waiter.timer?.cancel()
            waiter.continuation.resume()
        }
    }

    /// Followers of an invocation that ended hear `stale_context`; every other waiter simply wakes.
    private func resume(_ waiters: [Waiting], throwing error: Error, onlyThoseOf invocation: Invocation) {
        for waiter in waiters {
            waiter.timer?.cancel()
            if waiter.invocation == invocation {
                waiter.continuation.resume(throwing: error)
            } else {
                waiter.continuation.resume()
            }
        }
    }

    static func randomIdentifier() -> String {
        var generator = SystemRandomNumberGenerator()
        let high = generator.next(), low = generator.next()
        return String(format: "%016llx%016llx", high, low)
    }
}
