import Combine
import Foundation
import GRDB

/// Delivers queued sync markers in the background of the running app. Event-driven like the
/// completion dispatcher: it evaluates when woken (a local write's post-commit wake, a durable queue
/// change, readiness, the network returning, a lane finishing) and when the one durable retry or page
/// debounce deadline arrives. It never polls and uses no sleep as a correctness mechanism.
///
/// Every dispatch goes through the shared `PluginDeliveryGate`: a per-entry lease is claimed against
/// the exact server scope, the immutable rows/revisions/sequences are what get sent, and per-row
/// receipts settle through the gate. An unknown transport outcome keeps the lease uncertain and
/// blocks the entry; nothing here replays it.
@MainActor
final class PluginSyncCoordinator: ObservableObject {
    static let maxConcurrentPlugins = 2
    private static let dueBatchLimit = 32
    private static let repassLimit = 2

    /// Set while the durable queue cannot be read or updated; cleared by the next successful evaluation.
    @Published private(set) var failure: PluginCompletionRecoveryError?

    var scheduledDeadline: Date? { deadline?.date }

    private struct Lane {
        let id: UInt64
        let task: Task<Void, Never>
        /// The lane holds a gate lease. Its request may already be on the wire, so suspending lets it
        /// settle (bounded by the transport's own timeout) instead of cancelling it into an unknown outcome.
        var holdsLease = false
    }

    private struct Deadline {
        let date: Date
        let task: Task<Void, Never>
    }

    private enum Evaluation { case settled, dueWithNothingRunning }

    private struct SettleWaiter {
        let includesAttempts: Bool
        let continuation: CheckedContinuation<Void, Never>
    }

    private let dbPool: DatabasePool
    private let gate: PluginDeliveryGate
    private let authorizations: any PluginSyncAuthorizing
    private let executor: PluginSyncPushExecutor
    private let scheduler: any PluginCompletionScheduling
    private let connectivity: any PluginCompletionConnectivityMonitoring

    private var isStarted = false
    private var generation: UInt64 = 0
    private var observation: PluginDeliveryObservation?
    private var evaluation: Task<Void, Never>?
    private var wakeRequested = false
    private var lanes: [String: Lane] = [:]
    private var nextLaneID: UInt64 = 0
    private var deadline: Deadline?
    private var settleWaiters: [SettleWaiter] = []

    init(
        dbPool: DatabasePool,
        gate: PluginDeliveryGate,
        authorizations: any PluginSyncAuthorizing,
        executor: PluginSyncPushExecutor,
        scheduler: any PluginCompletionScheduling = SystemPluginCompletionScheduler(),
        connectivity: any PluginCompletionConnectivityMonitoring = NetworkPathCompletionMonitor()
    ) {
        self.dbPool = dbPool
        self.gate = gate
        self.authorizations = authorizations
        self.executor = executor
        self.scheduler = scheduler
        self.connectivity = connectivity
    }

    // MARK: - Lifecycle

    func start() {
        if !isStarted {
            isStarted = true
            gate.setDispatchActive(true, for: .sync)
            generation &+= 1
            observation = gate.observeChanges { [weak self] in
                Task { @MainActor in self?.wake() }
            }
            connectivity.start { [weak self] in self?.wake() }
        }
        wake()
    }

    /// Coalesced request to evaluate. Safe from any local-write hook once hopped to the main actor.
    func wake() {
        guard isStarted else { return }
        wakeRequested = true
        guard evaluation == nil else { return }
        let token = generation
        evaluation = Task { [weak self] in await self?.runEvaluations(generation: token) }
    }

    /// Cancels attempts that have not claimed a lease and the deadline wait, and starts nothing until
    /// `start()`. A lane already holding a lease is left to settle on its own; a transmitted request is
    /// never treated as rolled back. Cancelled attempts leave their rows pending.
    func suspend() {
        isStarted = false
        // A lane that already holds a lease keeps running, but may not begin a request it has not sent yet.
        gate.setDispatchActive(false, for: .sync)
        generation &+= 1
        wakeRequested = false
        observation = nil
        connectivity.stop()
        evaluation?.cancel()
        evaluation = nil
        cancelDeadline()
        for lane in lanes.values where !lane.holdsLease { lane.task.cancel() }
        notifySettled()
    }

    func cancel(for pluginID: String?) {
        if let pluginID { lanes[pluginID]?.task.cancel() } else { for lane in lanes.values { lane.task.cancel() } }
    }

    // MARK: - Quiescence

    func waitUntilIdle() async { await wait(includingAttempts: true) }
    func waitUntilEvaluated() async { await wait(includingAttempts: false) }

    private func wait(includingAttempts: Bool) async {
        guard !isSettled(includingAttempts: includingAttempts) else { return }
        await withCheckedContinuation {
            settleWaiters.append(SettleWaiter(includesAttempts: includingAttempts, continuation: $0))
        }
    }

    private func isSettled(includingAttempts: Bool) -> Bool {
        evaluation == nil && !wakeRequested && !deadlineIsDue && (!includingAttempts || lanes.isEmpty)
    }

    private var deadlineIsDue: Bool {
        guard let deadline else { return false }
        return deadline.date <= scheduler.now()
    }

    private func notifySettled() {
        guard !settleWaiters.isEmpty else { return }
        let ready = settleWaiters.filter { isSettled(includingAttempts: $0.includesAttempts) }
        guard !ready.isEmpty else { return }
        settleWaiters.removeAll { isSettled(includingAttempts: $0.includesAttempts) }
        for waiter in ready { waiter.continuation.resume() }
    }

    // MARK: - Evaluation

    private func isCurrent(_ token: UInt64) -> Bool { isStarted && generation == token }

    private func setFailure(_ newValue: PluginCompletionRecoveryError?) {
        if failure != newValue { failure = newValue }
    }

    private func runEvaluations(generation token: UInt64) async {
        var repasses = 0
        while wakeRequested, isCurrent(token) {
            wakeRequested = false
            let result = await evaluate(generation: token)
            guard isCurrent(token) else { return }
            if result == .dueWithNothingRunning, repasses < Self.repassLimit {
                repasses += 1
                wakeRequested = true
            } else if result == .settled {
                repasses = 0
            }
        }
        guard isCurrent(token) else { return }
        evaluation = nil
        notifySettled()
    }

    private func outstandingPlugins() async throws -> [String] {
        try await dbPool.read { db in
            // Plugins with rows the host paused as unsupported are included so they resume when support returns.
            try String.fetchAll(db, sql: """
                SELECT DISTINCT pluginId FROM pluginSyncOutbox WHERE status = 'pending'
                    OR (status = 'paused' AND pauseReason = 'incompatible' AND lastErrorCategory IS NULL)
                """)
        }
    }

    private func evaluate(generation token: UInt64) async -> Evaluation {
        do {
            guard connectivity.isReachable else {
                cancelDeadline()
                setFailure(nil)
                return .settled
            }
            var authorized: [String: PluginSyncAuthorization] = [:]
            for pluginID in try await outstandingPlugins() {
                if let authorization = try? await authorizations.authorization(pluginID: pluginID) {
                    authorized[pluginID] = authorization
                }
            }
            let now = scheduler.now()
            // Support is now read: rows recorded from approval alone for a topic the plugin does not support
            // are paused (visible in Waiting Changes, never deleted), and resume when support returns.
            for authorization in authorized.values {
                let drifted = try await dbPool.read { db in
                    try PluginSyncStore.supportDrifted(authorization, in: db)
                }
                if drifted {
                    try await dbPool.write { db in
                        try PluginSyncStore.reconcileSupport(authorization, now: now, in: db)
                    }
                }
            }
            let due = try await gate.dueEntries(queue: .sync, now: now, limit: Self.dueBatchLimit,
                                                authorizations: authorized)
            guard isCurrent(token) else { return .settled }
            var started = false
            for context in due where lanes.count < Self.maxConcurrentPlugins && lanes[context.entry.pluginID] == nil {
                guard let authorization = authorized[context.entry.pluginID] else { continue }
                startLane(context, authorization: authorization)
                started = true
            }
            let next = try await gate.nextAttemptDate(queue: .sync, after: now, authorizations: authorized)
            guard isCurrent(token) else { return .settled }
            setFailure(nil)
            return arm(next, started: started)
        } catch is CancellationError {
            return .settled
        } catch {
            if isCurrent(token) { setFailure(.queueUnavailable) }
            return .settled
        }
    }

    private func arm(_ next: Date?, started: Bool) -> Evaluation {
        guard let next else {
            cancelDeadline()
            return .settled
        }
        if next > scheduler.now() {
            scheduleDeadline(at: next)
            return .settled
        }
        return started || !lanes.isEmpty ? .settled : .dueWithNothingRunning
    }

    // MARK: - Deadline

    private func scheduleDeadline(at date: Date) {
        if deadline?.date == date { return }
        cancelDeadline()
        let scheduler = scheduler
        let token = generation
        let task = Task { [weak self] in
            do { try await scheduler.sleep(until: date) } catch { return }
            self?.deadlineElapsed(generation: token, date: date)
        }
        deadline = Deadline(date: date, task: task)
    }

    private func cancelDeadline() {
        deadline?.task.cancel()
        deadline = nil
    }

    private func deadlineElapsed(generation token: UInt64, date: Date) {
        guard isCurrent(token), deadline?.date == date else { return }
        deadline = nil
        wake()
    }

    // MARK: - Lanes

    private func startLane(_ context: PluginDeliveryContext, authorization: PluginSyncAuthorization) {
        nextLaneID &+= 1
        let laneID = nextLaneID
        let task = Task<Void, Never> { [weak self] in
            await self?.runLane(context, authorization: authorization, laneID: laneID)
        }
        lanes[context.entry.pluginID] = Lane(id: laneID, task: task)
    }

    private func runLane(_ context: PluginDeliveryContext, authorization: PluginSyncAuthorization,
                         laneID: UInt64) async {
        let storeFailed = await deliver(context, authorization: authorization, laneID: laneID)
        if lanes[context.entry.pluginID]?.id == laneID { lanes[context.entry.pluginID] = nil }
        if storeFailed { setFailure(.queueUnavailable) } else { wake() }
        notifySettled()
    }

    /// True when the durable queue or gate could not be read or updated.
    private func deliver(_ context: PluginDeliveryContext, authorization: PluginSyncAuthorization,
                         laneID: UInt64) async -> Bool {
        let pluginID = context.entry.pluginID
        guard let support = authorizations.cachedSupport(pluginID: pluginID) else { return false }
        let now = scheduler.now()
        let claim: PluginDeliveryClaim?
        do {
            claim = try await gate.claimNext(entry: context, expectedScope: context.scope, queue: .sync, now: now,
                                             limit: support.maxEventsPerPush, authorization: authorization)
        } catch is CancellationError {
            return false
        } catch {
            return true
        }
        // Superseded or no longer eligible between being listed and being claimed.
        guard let claim, !claim.sync.isEmpty else { return false }
        if lanes[pluginID]?.id == laneID { lanes[pluginID]?.holdsLease = true }
        let settlement = await executor.run(claim: claim, context: context, support: support, authorization: authorization)
        // Settle even when this lane was cancelled: the lease must learn how the transport ended.
        let gate = gate
        let clock = scheduler
        do {
            _ = try await Task {
                try await gate.settle(lease: claim.lease, receipts: settlement.receipts,
                                      transport: settlement.transport, now: clock.now())
            }.value
            return false
        } catch {
            return true
        }
    }
}
