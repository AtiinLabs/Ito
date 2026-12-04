import Foundation

/// The queue a request waits in: one per actual host and port. A plugin never names its own bucket.
nonisolated struct HostKey: Hashable, Sendable {
    let host: String
    let port: Int

    init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    /// Nil unless `url` is http(s) with a host. The default port of the scheme is made explicit.
    init?(url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        self.init(host: host, port: url.port ?? (scheme == "https" ? 443 : 80))
    }
}

/// What one request asks of its host's queue: at most `permits` dispatches in any `windowMs`, and at least
/// `minGapMs` plus a jitter sampled once in `0...jitterMs` after the host's previous dispatch.
nonisolated struct HostPacingPolicy: Equatable, Sendable {
    let permits: Int
    let windowMs: Int64
    let minGapMs: Int64
    let jitterMs: UInt32
}

nonisolated struct HostGrant: Equatable, Sendable {
    /// How long the request waited in the queue.
    let waitedMs: Int64
}

/// The request could not be dispatched within its queue-wait budget.
nonisolated struct HostQueueDeadline: Error, Equatable, Sendable {
    let waitedMs: Int64
}

/// A request's place in its host's queue. `enqueue` returns it at once, so the order of arrival is decided
/// before anything is awaited; `granted()` then waits for the dispatch.
nonisolated final class HostTicket: @unchecked Sendable {
    private enum State {
        case pending
        case waiting(CheckedContinuation<HostGrant, any Error>)
        case finished(Result<HostGrant, any Error>)
    }

    let key: HostKey
    fileprivate let id: UInt64
    private let scheduler: HostRequestScheduler
    private let lock = NSLock()
    private var state = State.pending

    fileprivate init(key: HostKey, id: UInt64, scheduler: HostRequestScheduler) {
        self.key = key
        self.id = id
        self.scheduler = scheduler
    }

    /// Waits for the dispatch. Throws `HostQueueDeadline` when the queue-wait budget ran out and
    /// `CancellationError` when the caller was cancelled; a cancelled ticket leaves the queue.
    func granted() async throws -> HostGrant {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let finished = install(continuation) { continuation.resume(with: finished) }
            }
        } onCancel: {
            cancel()
        }
    }

    /// Leaves the queue if still waiting. A ticket that was granted keeps its dispatch.
    func cancel() {
        scheduler.cancel(self)
    }

    fileprivate func finish(_ result: Result<HostGrant, any Error>) {
        let waiter: CheckedContinuation<HostGrant, any Error>? = lock.withLock {
            switch state {
            case .finished: return nil
            case .pending:
                state = .finished(result)
                return nil
            case .waiting(let continuation):
                state = .finished(result)
                return continuation
            }
        }
        waiter?.resume(with: result)
    }

    /// The result when the ticket already finished; otherwise the continuation is kept for `finish`.
    private func install(_ continuation: CheckedContinuation<HostGrant, any Error>) -> Result<HostGrant, any Error>? {
        lock.withLock {
            switch state {
            case .pending:
                state = .waiting(continuation)
                return nil
            case .finished(let result):
                return result
            case .waiting:
                return .failure(CancellationError())
            }
        }
    }
}

/// Orders one plugin's requests to each host.
///
/// - Strict FIFO per `HostKey`. A request is never dispatched before the one ahead of it, so a request with
///   looser limits cannot loosen the limits of another, and a stricter one holds everything behind it.
/// - One dispatch history per host. Every request is checked against all of it, under the host's hard ceiling
///   of ten dispatches per second and every still-applicable policy previously dispatched on that host.
/// - One timer per host queue, armed for the next moment anything can change and rearmed whenever the queue
///   changes. There is no polling.
/// - A request that would wait past its queue-wait budget fails with `HostQueueDeadline`.
///
/// The clock and the jitter source are injected; nothing here sleeps for ordering.
nonisolated final class HostRequestScheduler: @unchecked Sendable {
    static let hardCeilingPermits = 10
    static let hardCeilingWindowMs: Int64 = 1_000
    /// No window or gap the limits allow reaches back further than this.
    private static let historyRetentionMs: Int64 = 60_000
    private static let idleRetentionMs: Int64 = 120_000

    private struct Waiter {
        let ticket: HostTicket
        let enqueuedMs: Int64
        let deadlineMs: Int64
        let pacing: HostPacingPolicy?
        /// `minGapMs` plus this dispatch's jitter.
        let gapMs: Int64
    }

    /// Keep permit/window pairs intact: e.g. 1/100ms and 5/1000ms are two independent constraints.
    private struct WindowLimit: Hashable {
        let permits: Int
        let milliseconds: Int64
    }

    private struct Queue {
        var waiters: [Waiter] = []
        /// Dispatch times, ascending, no older than the retention.
        var dispatches: [Int64] = []
        var lastDispatchMs: Int64?
        /// Each dispatched policy remains applicable until its last dispatch leaves its window. Only a
        /// dispatch carrying that policy renews it; unpaced traffic cannot replace or prolong it.
        var windowExpiries: [WindowLimit: Int64] = [:]
        /// The sampled outgoing minimum-gap fence survives even when the next request has no policy.
        var gapNotBeforeMs: Int64 = 0
        var timer: Task<Void, Never>?
        var timerWakeMs: Int64?
        var timerGeneration: UInt64 = 0
    }

    private enum Outcome {
        case granted(HostTicket, HostGrant)
        case failed(HostTicket, any Error)

        func deliver() {
            switch self {
            case .granted(let ticket, let grant): ticket.finish(.success(grant))
            case .failed(let ticket, let error): ticket.finish(.failure(error))
            }
        }
    }

    private let clock: any HostClock
    private let jitter: any HostJitterSource
    private let lock = NSLock()
    private var queues: [HostKey: Queue] = [:]
    private var nextID: UInt64 = 0

    init(clock: any HostClock = SystemHostClock(), jitter: any HostJitterSource = SystemHostJitter()) {
        self.clock = clock
        self.jitter = jitter
    }

    /// Joins the back of `key`'s queue. Returns synchronously; a request that may go at once is already granted.
    /// `maxWaitMs` is the longest the request may wait from now; nil waits as long as the queue needs.
    func enqueue(key: HostKey, pacing: HostPacingPolicy?, maxWaitMs: Int64?) -> HostTicket {
        let (ticket, outcomes) = lock.withLock { () -> (HostTicket, [Outcome]) in
            let now = clock.now().milliseconds
            sweepLocked(now: now)
            nextID += 1
            let ticket = HostTicket(key: key, id: nextID, scheduler: self)
            let sampled = pacing.map { $0.jitterMs > 0 ? Int64(jitter.next(upTo: $0.jitterMs)) : 0 } ?? 0
            queues[key, default: Queue()].waiters.append(Waiter(
                ticket: ticket,
                enqueuedMs: now,
                deadlineMs: maxWaitMs.map { $0 >= Int64.max - now ? Int64.max : now + $0 } ?? Int64.max,
                pacing: pacing,
                gapMs: (pacing?.minGapMs ?? 0) + sampled))
            var outcomes: [Outcome] = []
            settleLocked(key, now: now, into: &outcomes)
            return (ticket, outcomes)
        }
        outcomes.forEach { $0.deliver() }
        return ticket
    }

    /// One permit, awaited: for a transport that takes a single request through the queue.
    func permit(for key: HostKey, pacing: HostPacingPolicy?, maxWaitMs: Int64?) async throws -> HostGrant {
        try await enqueue(key: key, pacing: pacing, maxWaitMs: maxWaitMs).granted()
    }

    /// Requests waiting in `key`'s queue.
    func waitingCount(for key: HostKey) -> Int {
        lock.withLock { queues[key]?.waiters.count ?? 0 }
    }

    fileprivate func cancel(_ ticket: HostTicket) {
        let outcomes = lock.withLock { () -> [Outcome] in
            var outcomes: [Outcome] = []
            if var queue = queues[ticket.key], let index = queue.waiters.firstIndex(where: { $0.ticket.id == ticket.id }) {
                queue.waiters.remove(at: index)
                queues[ticket.key] = queue
                outcomes.append(.failed(ticket, CancellationError()))
                settleLocked(ticket.key, now: clock.now().milliseconds, into: &outcomes)
            }
            return outcomes
        }
        outcomes.forEach { $0.deliver() }
    }

    private func timerFired(key: HostKey, generation: UInt64) {
        let outcomes = lock.withLock { () -> [Outcome] in
            var outcomes: [Outcome] = []
            guard var queue = queues[key], queue.timerGeneration == generation else { return outcomes }
            queue.timer = nil
            queue.timerWakeMs = nil
            queues[key] = queue
            settleLocked(key, now: clock.now().milliseconds, into: &outcomes)
            return outcomes
        }
        outcomes.forEach { $0.deliver() }
    }

    /// Drops queues that have nothing waiting and whose last dispatch no limit can still see.
    private func sweepLocked(now: Int64) {
        for (key, queue) in queues where queue.waiters.isEmpty && queue.timer == nil {
            if let last = queue.lastDispatchMs, now - last <= Self.idleRetentionMs { continue }
            queues[key] = nil
        }
    }

    /// Dispatches, fails and rearms `key`'s queue as of `now`.
    private func settleLocked(_ key: HostKey, now: Int64, into outcomes: inout [Outcome]) {
        guard var queue = queues[key] else { return }
        let horizon = now - Self.historyRetentionMs
        if let stale = queue.dispatches.firstIndex(where: { $0 >= horizon }) {
            queue.dispatches.removeFirst(stale)
        } else {
            queue.dispatches.removeAll()
        }
        queue.windowExpiries = queue.windowExpiries.filter { $0.value > now }

        var wake: Int64?
        while let head = queue.waiters.first {
            let earliest = Self.earliestDispatch(of: head, queue: queue)
            if now > head.deadlineMs || earliest > head.deadlineMs {
                // Actual elapsed time decides the deadline, including when the timer was delivered late.
                queue.waiters.removeFirst()
                outcomes.append(.failed(head.ticket, HostQueueDeadline(waitedMs: max(0, now - head.enqueuedMs))))
            } else if earliest <= now {
                queue.waiters.removeFirst()
                queue.dispatches.append(now)
                queue.lastDispatchMs = now
                if let pacing = head.pacing {
                    let limit = WindowLimit(permits: pacing.permits, milliseconds: pacing.windowMs)
                    queue.windowExpiries[limit] = now + pacing.windowMs
                }
                queue.gapNotBeforeMs = max(queue.gapNotBeforeMs, now + head.gapMs)
                outcomes.append(.granted(head.ticket, HostGrant(waitedMs: max(0, now - head.enqueuedMs))))
            } else {
                wake = earliest
                break
            }
        }

        // A waiter that is not next and has used up its budget cannot be dispatched in time.
        var index = 1
        while index < queue.waiters.count {
            let waiter = queue.waiters[index]
            if waiter.deadlineMs <= now {
                queue.waiters.remove(at: index)
                outcomes.append(.failed(waiter.ticket, HostQueueDeadline(waitedMs: max(0, now - waiter.enqueuedMs))))
            } else {
                if waiter.deadlineMs != Int64.max { wake = min(wake ?? waiter.deadlineMs, waiter.deadlineMs) }
                index += 1
            }
        }

        if queue.timerWakeMs != wake {
            queue.timer?.cancel()
            queue.timerGeneration += 1
            queue.timerWakeMs = wake
            if let wake {
                let generation = queue.timerGeneration
                let clock = self.clock
                queue.timer = Task { [weak self] in
                    do { try await clock.sleep(until: HostInstant(milliseconds: wake)) } catch { return }
                    self?.timerFired(key: key, generation: generation)
                }
            } else {
                queue.timer = nil
            }
        }
        queues[key] = queue
    }

    /// The first moment `waiter` may go: after every limit it is bound by, against the host's whole history.
    private static func earliestDispatch(of waiter: Waiter, queue: Queue) -> Int64 {
        let history = queue.dispatches
        var earliest = max(waiter.enqueuedMs, queue.gapNotBeforeMs)
        if history.count >= hardCeilingPermits {
            earliest = max(earliest, history[history.count - hardCeilingPermits] + hardCeilingWindowMs)
        }
        // Intersect every active pair against the same history. A constraint ceases to matter when its
        // issuing dispatch ages out, even if unrelated traffic has continued in the meantime.
        for (limit, expiry) in queue.windowExpiries where history.count >= limit.permits {
            let allowed = history[history.count - limit.permits] + limit.milliseconds
            earliest = max(earliest, min(expiry, allowed))
        }
        if let pacing = waiter.pacing, history.count >= pacing.permits {
            earliest = max(earliest, history[history.count - pacing.permits] + pacing.windowMs)
        }
        if waiter.gapMs > 0, let last = queue.lastDispatchMs {
            earliest = max(earliest, last + waiter.gapMs)
        }
        return earliest
    }
}

/// One plugin's scheduler, shared by every transport of that plugin: foreground, download and image.
/// Plugins never share a scheduler.
nonisolated final class HostRequestSchedulerRegistry: @unchecked Sendable {
    /// The app's registry. Transports built without an explicit scheduler take theirs from here.
    static let shared = HostRequestSchedulerRegistry()

    private let clock: any HostClock
    private let jitter: any HostJitterSource
    private let lock = NSLock()
    private var schedulers: [String: HostRequestScheduler] = [:]

    init(clock: any HostClock = SystemHostClock(), jitter: any HostJitterSource = SystemHostJitter()) {
        self.clock = clock
        self.jitter = jitter
    }

    func scheduler(for pluginID: String) -> HostRequestScheduler {
        lock.withLock {
            if let existing = schedulers[pluginID] { return existing }
            let created = HostRequestScheduler(clock: clock, jitter: jitter)
            schedulers[pluginID] = created
            return created
        }
    }
}

/// One call's use of its scheduler: its pacing, the queue-wait budget across every permit the call takes
/// (the request, its redirect hops and its retries) and what it has waited so far.
nonisolated final class HostCallPacer: @unchecked Sendable {
    private let scheduler: HostRequestScheduler
    private let pacing: HostPacingPolicy?
    private let budgetMs: Int64?
    private let lock = NSLock()
    private var waited: Int64 = 0
    private var hopTicket: HostTicket?
    private var hopsCancelled = false

    init(scheduler: HostRequestScheduler, pacing: HostPacingPolicy?, maxQueueWaitMs: Int64?) {
        self.scheduler = scheduler
        self.pacing = pacing
        self.budgetMs = maxQueueWaitMs
    }

    /// Everything this call has waited in a queue so far.
    var totalWaitedMs: Int64 { lock.withLock { waited } }

    /// Joins `url`'s host queue now, with what is left of the budget. Nil when `url` has no host key.
    func enqueue(for url: URL) -> HostTicket? {
        guard let key = HostKey(url: url) else { return nil }
        let remaining = lock.withLock { budgetMs.map { max(0, $0 - waited) } }
        return scheduler.enqueue(key: key, pacing: pacing, maxWaitMs: remaining)
    }

    /// Waits for `ticket` and counts the wait against the budget, whether it was granted or ran out.
    /// Returns how long it waited.
    @discardableResult
    func wait(for ticket: HostTicket) async throws -> Int64 {
        do {
            let grant = try await ticket.granted()
            addWaited(grant.waitedMs)
            return grant.waitedMs
        } catch let deadline as HostQueueDeadline {
            addWaited(deadline.waitedMs)
            throw deadline
        }
    }

    /// Takes the permit for a redirect hop that a delegate callback follows, outside any structured task.
    /// Registers the ticket synchronously so the call's cancellation can withdraw it.
    func enqueueHop(for url: URL) -> HostTicket? {
        guard let ticket = enqueue(for: url) else { return nil }
        let cancelled = lock.withLock { () -> Bool in
            hopTicket = ticket
            return hopsCancelled
        }
        if cancelled { ticket.cancel() }
        return ticket
    }

    /// Withdraws the hop that is waiting, and any hop that asks for a turn afterwards: the call is over.
    func cancelHop() {
        let ticket = lock.withLock { () -> HostTicket? in
            hopsCancelled = true
            defer { hopTicket = nil }
            return hopTicket
        }
        ticket?.cancel()
    }

    private func addWaited(_ ms: Int64) {
        lock.withLock { waited += ms }
    }
}
