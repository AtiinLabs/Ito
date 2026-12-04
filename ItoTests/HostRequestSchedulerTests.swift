import Foundation
import Testing
@testable import Ito

/// A clock that only moves when a test moves it. `advanceToNextSleeper` waits for the scheduler's timer to be
/// armed and then jumps to it, so tests order work by events, never by sleeping.
nonisolated final class VirtualHostClock: HostClock, @unchecked Sendable {
    private struct Sleeper {
        let deadline: Int64
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var current: Int64
    private var nextID: UInt64 = 0
    private var sleepers: [UInt64: Sleeper] = [:]
    private var cancelled: Set<UInt64> = []
    private var watchers: [CheckedContinuation<Void, Never>] = []

    init(start: Int64 = 0) {
        current = start
    }

    func now() -> HostInstant {
        lock.withLock { HostInstant(milliseconds: current) }
    }

    func sleep(until deadline: HostInstant) async throws {
        let id = allocateID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                register(id, deadline: deadline.milliseconds, continuation)
            }
        } onCancel: {
            cancelSleeper(id)
        }
    }

    /// Moves time forward and wakes every sleeper that is due.
    func advance(to milliseconds: Int64) {
        let due = lock.withLock { () -> [Sleeper] in
            current = max(current, milliseconds)
            let ids = sleepers.filter { $0.value.deadline <= current }.keys
            return ids.compactMap { sleepers.removeValue(forKey: $0) }.sorted { $0.deadline < $1.deadline }
        }
        due.forEach { $0.continuation.resume() }
    }

    func advance(by milliseconds: Int64) {
        advance(to: now().milliseconds + milliseconds)
    }

    /// Waits until a timer is armed, then moves to its deadline. Returns that time.
    @discardableResult
    func advanceToNextSleeper() async -> Int64 {
        while true {
            if let deadline = earliestDeadline() {
                advance(to: deadline)
                return deadline
            }
            await withCheckedContinuation { continuation in
                if parkIfNoSleeper(continuation) { continuation.resume() }
            }
        }
    }

    /// Waits until some timer is armed, without moving time.
    func waitForSleeper() async {
        await withCheckedContinuation { continuation in
            if parkIfNoSleeper(continuation) { continuation.resume() }
        }
    }

    private func allocateID() -> UInt64 {
        lock.withLock {
            nextID += 1
            return nextID
        }
    }

    private func earliestDeadline() -> Int64? {
        lock.withLock { sleepers.values.map(\.deadline).min() }
    }

    /// True when a sleeper exists already; otherwise the continuation waits for the next one.
    private func parkIfNoSleeper(_ continuation: CheckedContinuation<Void, Never>) -> Bool {
        lock.withLock {
            if !sleepers.isEmpty { return true }
            watchers.append(continuation)
            return false
        }
    }

    private func register(_ id: UInt64, deadline: Int64, _ continuation: CheckedContinuation<Void, any Error>) {
        enum Action {
            case resume
            case fail
            case parked([CheckedContinuation<Void, Never>])
        }
        let action = lock.withLock { () -> Action in
            if cancelled.remove(id) != nil { return .fail }
            if deadline <= current { return .resume }
            sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
            let waiting = watchers
            watchers = []
            return .parked(waiting)
        }
        switch action {
        case .resume: continuation.resume()
        case .fail: continuation.resume(throwing: CancellationError())
        case .parked(let waiting): waiting.forEach { $0.resume() }
        }
    }

    private func cancelSleeper(_ id: UInt64) {
        let sleeper = lock.withLock { () -> Sleeper? in
            if let sleeper = sleepers.removeValue(forKey: id) { return sleeper }
            cancelled.insert(id)
            return nil
        }
        sleeper?.continuation.resume(throwing: CancellationError())
    }
}

/// Jitter that returns scripted values and remembers the bound it was asked for.
nonisolated final class ScriptedHostJitter: HostJitterSource, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UInt32]
    private var asked: [UInt32] = []

    init(_ values: [UInt32] = []) {
        self.values = values
    }

    var bounds: [UInt32] { lock.withLock { asked } }

    func next(upTo upperBound: UInt32) -> UInt32 {
        lock.withLock {
            asked.append(upperBound)
            return values.isEmpty ? 0 : values.removeFirst()
        }
    }
}

struct HostRequestSchedulerTests {
    private let key = HostKey(host: "a.test", port: 443)

    private func makeScheduler(jitter: [UInt32] = []) -> (HostRequestScheduler, VirtualHostClock, ScriptedHostJitter) {
        let clock = VirtualHostClock()
        let source = ScriptedHostJitter(jitter)
        return (HostRequestScheduler(clock: clock, jitter: source), clock, source)
    }

    private func pacing(
        permits: Int = 10, window: Int64 = 1_000, gap: Int64 = 0, jitter: UInt32 = 0
    ) -> HostPacingPolicy {
        HostPacingPolicy(permits: permits, windowMs: window, minGapMs: gap, jitterMs: jitter)
    }

    @Test func aRequestThatMayGoIsGrantedAtOnce() async throws {
        let (scheduler, _, _) = makeScheduler()
        let ticket = scheduler.enqueue(key: key, pacing: nil, maxWaitMs: nil)

        #expect(try await ticket.granted() == HostGrant(waitedMs: 0))
        #expect(scheduler.waitingCount(for: key) == 0)
    }

    @Test func theMinimumGapSeparatesDispatches() async throws {
        let (scheduler, clock, _) = makeScheduler()
        let first = scheduler.enqueue(key: key, pacing: pacing(gap: 500), maxWaitMs: nil)
        _ = try await first.granted()

        let second = scheduler.enqueue(key: key, pacing: pacing(gap: 500), maxWaitMs: nil)
        #expect(scheduler.waitingCount(for: key) == 1)
        #expect(await clock.advanceToNextSleeper() == 500)
        #expect(try await second.granted().waitedMs == 500)
    }

    @Test func thePermitsOfASlidingWindowAreCountedFromTheHistory() async throws {
        let (scheduler, clock, _) = makeScheduler()
        let policy = pacing(permits: 2, window: 1_000)
        _ = try await scheduler.enqueue(key: key, pacing: policy, maxWaitMs: nil).granted()
        clock.advance(to: 300)
        _ = try await scheduler.enqueue(key: key, pacing: policy, maxWaitMs: nil).granted()

        let third = scheduler.enqueue(key: key, pacing: policy, maxWaitMs: nil)
        #expect(await clock.advanceToNextSleeper() == 1_000)
        #expect(try await third.granted().waitedMs == 700)

        // Dispatches at 0, 300 and 1000: the next one waits for the one at 300 to leave the window.
        let fourth = scheduler.enqueue(key: key, pacing: policy, maxWaitMs: nil)
        #expect(await clock.advanceToNextSleeper() == 1_300)
        #expect(try await fourth.granted().waitedMs == 300)
    }

    @Test func theHostNeverSeesMoreThanTenDispatchesPerSecond() async throws {
        let (scheduler, clock, _) = makeScheduler()
        let tickets = (0..<11).map { _ in scheduler.enqueue(key: key, pacing: nil, maxWaitMs: nil) }
        for ticket in tickets.prefix(10) { _ = try await ticket.granted() }
        #expect(scheduler.waitingCount(for: key) == 1)

        #expect(await clock.advanceToNextSleeper() == 1_000)
        #expect(try await tickets[10].granted().waitedMs == 1_000)
    }

    @Test func aLooserRequestNeverLoosensAStricterOne() async throws {
        let (scheduler, clock, _) = makeScheduler()
        let strict = pacing(permits: 1, window: 1_000)
        _ = try await scheduler.enqueue(key: key, pacing: strict, maxWaitMs: nil).granted()
        // The unpaced request goes at once, and its dispatch counts against the strict one behind it.
        _ = try await scheduler.enqueue(key: key, pacing: nil, maxWaitMs: nil).granted()

        let stricterAgain = scheduler.enqueue(key: key, pacing: strict, maxWaitMs: nil)
        let looserBehind = scheduler.enqueue(key: key, pacing: nil, maxWaitMs: nil)
        // Strict FIFO: the looser request does not pass the stricter one ahead of it.
        #expect(scheduler.waitingCount(for: key) == 2)

        #expect(await clock.advanceToNextSleeper() == 1_000)
        #expect(try await stricterAgain.granted().waitedMs == 1_000)
        #expect(try await looserBehind.granted().waitedMs == 1_000)
    }

    @Test func requestsAreGrantedInTheOrderTheyJoined() async throws {
        let (scheduler, clock, _) = makeScheduler()
        let policy = pacing(gap: 100)
        let tickets = (0..<4).map { _ in scheduler.enqueue(key: key, pacing: policy, maxWaitMs: nil) }

        var waits: [Int64] = []
        for ticket in tickets {
            if scheduler.waitingCount(for: key) > 0, waits.count > 0 { await clock.advanceToNextSleeper() }
            waits.append(try await ticket.granted().waitedMs)
        }
        #expect(waits == [0, 100, 200, 300])
    }

    @Test func jitterIsSampledOncePerDispatchInsideItsBound() async throws {
        let (scheduler, clock, jitter) = makeScheduler(jitter: [100, 250])
        let policy = pacing(gap: 1_000, jitter: 500)
        _ = try await scheduler.enqueue(key: key, pacing: policy, maxWaitMs: nil).granted()
        let second = scheduler.enqueue(key: key, pacing: policy, maxWaitMs: nil)

        #expect(jitter.bounds == [500, 500])
        #expect(await clock.advanceToNextSleeper() == 1_250)
        #expect(try await second.granted().waitedMs == 1_250)
    }

    @Test func noJitterIsSampledWhenThereIsNone() async throws {
        let (scheduler, _, jitter) = makeScheduler()
        _ = try await scheduler.enqueue(key: key, pacing: pacing(gap: 10), maxWaitMs: nil).granted()
        _ = try await scheduler.enqueue(key: key, pacing: nil, maxWaitMs: nil).granted()
        #expect(jitter.bounds.isEmpty)
    }

    @Test func cancellingTheHeadRearmsTheTimerForTheNextWaiter() async throws {
        let (scheduler, clock, _) = makeScheduler()
        _ = try await scheduler.enqueue(key: key, pacing: pacing(gap: 1), maxWaitMs: nil).granted()
        let slow = scheduler.enqueue(key: key, pacing: pacing(gap: 5_000), maxWaitMs: nil)
        let quick = scheduler.enqueue(key: key, pacing: pacing(gap: 1_000), maxWaitMs: nil)
        #expect(scheduler.waitingCount(for: key) == 2)

        slow.cancel()
        await #expect(throws: CancellationError.self) { try await slow.granted() }
        #expect(scheduler.waitingCount(for: key) == 1)

        // The timer follows the waiter that is now next, not the one that left.
        #expect(await clock.advanceToNextSleeper() == 1_000)
        #expect(try await quick.granted().waitedMs == 1_000)
    }

    @Test func cancellingTheAwaitingTaskLeavesTheQueue() async throws {
        let (scheduler, _, _) = makeScheduler()
        _ = try await scheduler.enqueue(key: key, pacing: pacing(gap: 1_000), maxWaitMs: nil).granted()
        let ticket = scheduler.enqueue(key: key, pacing: pacing(gap: 1_000), maxWaitMs: nil)

        let waiter = Task { try await ticket.granted() }
        waiter.cancel()
        let result = await waiter.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(scheduler.waitingCount(for: key) == 0)
    }

    @Test func aWaitBeyondTheBudgetFailsAtOnceWhenTheHeadCannotMakeIt() async throws {
        let (scheduler, _, _) = makeScheduler()
        _ = try await scheduler.enqueue(key: key, pacing: pacing(gap: 2_000), maxWaitMs: nil).granted()
        let late = scheduler.enqueue(key: key, pacing: pacing(gap: 2_000), maxWaitMs: 500)

        await #expect(throws: HostQueueDeadline(waitedMs: 0)) { try await late.granted() }
        #expect(scheduler.waitingCount(for: key) == 0)
    }

    @Test func aWaiterBehindAnotherFailsWhenItsBudgetRunsOut() async throws {
        let (scheduler, clock, _) = makeScheduler()
        _ = try await scheduler.enqueue(key: key, pacing: pacing(gap: 1), maxWaitMs: nil).granted()
        let head = scheduler.enqueue(key: key, pacing: pacing(gap: 3_000), maxWaitMs: nil)
        let behind = scheduler.enqueue(key: key, pacing: nil, maxWaitMs: 1_000)

        #expect(await clock.advanceToNextSleeper() == 1_000)
        await #expect(throws: HostQueueDeadline(waitedMs: 1_000)) { try await behind.granted() }
        // The head is still waiting for its own gap.
        #expect(scheduler.waitingCount(for: key) == 1)

        #expect(await clock.advanceToNextSleeper() == 3_000)
        #expect(try await head.granted().waitedMs == 3_000)
    }

    @Test func hostsAreQueuedIndependently() async throws {
        let (scheduler, _, _) = makeScheduler()
        _ = try await scheduler.enqueue(key: key, pacing: pacing(gap: 5_000), maxWaitMs: nil).granted()
        _ = scheduler.enqueue(key: key, pacing: pacing(gap: 5_000), maxWaitMs: nil)

        let other = scheduler.enqueue(key: HostKey(host: "a.test", port: 8_443), pacing: pacing(gap: 5_000), maxWaitMs: nil)
        #expect(try await other.granted().waitedMs == 0)
    }

    @Test func aKeyComesFromTheActualHostAndPort() {
        #expect(HostKey(url: URL(string: "https://Example.COM/x")!) == HostKey(host: "example.com", port: 443))
        #expect(HostKey(url: URL(string: "http://example.com/x")!) == HostKey(host: "example.com", port: 80))
        #expect(HostKey(url: URL(string: "https://example.com:8443/x")!) == HostKey(host: "example.com", port: 8_443))
        #expect(HostKey(url: URL(string: "ftp://example.com/x")!) == nil)
    }

    @Test func eachPluginHasItsOwnSchedulerThatEveryTransportSharesTheSame() {
        let registry = HostRequestSchedulerRegistry(clock: VirtualHostClock(), jitter: ScriptedHostJitter())

        #expect(registry.scheduler(for: "one") === registry.scheduler(for: "one"))
        #expect(registry.scheduler(for: "one") !== registry.scheduler(for: "two"))
    }
}
