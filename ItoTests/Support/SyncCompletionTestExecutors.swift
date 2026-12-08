import Foundation
@testable import Ito

/// Holds every delivery until released and records whether its task was ever cancelled.
nonisolated final class SyncGatedCompletion: PluginCompletionExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancelled = false

    var sawCancellation: Bool { lock.withLock { cancelled } }

    func execute(intent: PluginCompletionIntent) async -> PluginCompletionOutcome { .acknowledged }

    func executeDelivery(intent: PluginCompletionIntent,
                         permit: @escaping @Sendable () throws -> Void) async -> PluginCompletionDelivery {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            started = true
            defer { startWaiters = [] }
            return startWaiters
        }
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let open = lock.withLock { () -> Bool in
                if released { return true }
                releaseWaiters.append(continuation)
                return false
            }
            if open { continuation.resume() }
        }
        let wasCancelled = Task.isCancelled
        lock.withLock { cancelled = wasCancelled }
        return .init(outcome: wasCancelled ? .cancelled : .acknowledged, transport: .definitive)
    }

    func waitUntilStarted() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock { () -> Bool in
                if started { return true }
                startWaiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func release() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            released = true
            defer { releaseWaiters = [] }
            return releaseWaiters
        }
        for waiter in waiters { waiter.resume() }
    }
}

/// Runs a hook after the lane claimed its lease, then checks the permit like a real source would and
/// reports a refused host call as an ordinary network failure.
nonisolated final class SyncPermitCompletion: PluginCompletionExecuting, @unchecked Sendable {
    var beforePermit: (@Sendable () async -> Void)?
    /// Replaces the whole delivery: the script drives the permit itself and returns the delivery's result.
    var script: (@Sendable (@escaping @Sendable () throws -> Void) async -> PluginCompletionDelivery)?

    func execute(intent: PluginCompletionIntent) async -> PluginCompletionOutcome { .acknowledged }

    func executeDelivery(intent: PluginCompletionIntent,
                         permit: @escaping @Sendable () throws -> Void) async -> PluginCompletionDelivery {
        if let beforePermit { await beforePermit() }
        if let script { return await script(permit) }
        do {
            try permit()
            return .init(outcome: .acknowledged, transport: .definitive)
        } catch {
            return .init(outcome: .retryable(.network), transport: .definitive)
        }
    }
}

/// What a scripted lane saw from its permit: refused first, then permitted once its owner resumed.
nonisolated final class SyncPermitProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var first = false
    private var second = false
    var firstRefused: Bool { lock.withLock { first } }
    var secondPermitted: Bool { lock.withLock { second } }
    func recordFirst(refused: Bool) { lock.withLock { first = refused } }
    func recordSecond(permitted: Bool) { lock.withLock { second = permitted } }
}
