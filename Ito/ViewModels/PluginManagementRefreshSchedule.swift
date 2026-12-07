import Foundation
import ito_runner

/// SDK refresh policy applied to a visible management page. Pure value: the owner supplies a
/// monotonic `now` and performs the waiting, so no hidden poller or sleep decides correctness.
nonisolated struct PluginManagementRefreshSchedule: Equatable, Sendable {
    static let minimumInterval: TimeInterval = 3
    static let maximumInterval: TimeInterval = 5 * 60
    static let failureLimit = 3
    static let activeWindow: TimeInterval = 30 * 60

    private(set) var consecutiveFailures = 0
    private(set) var windowStart: TimeInterval?
    private(set) var isPaused = false

    /// Only `poll` refreshes repeatedly; `on_appear`, `manual` and unknown policies never do.
    static func interval(for policy: RefreshPolicy?) -> TimeInterval? {
        guard case .poll(let seconds)? = policy else { return nil }
        return min(max(TimeInterval(seconds), minimumInterval), maximumInterval)
    }

    /// Delay before the next visible refresh, or nil when none is due (no polling, or paused).
    mutating func nextDelay(policy: RefreshPolicy?, now: TimeInterval) -> TimeInterval? {
        guard !isPaused, let interval = Self.interval(for: policy) else { return nil }
        let start = windowStart ?? now
        windowStart = start
        if now - start >= Self.activeWindow {
            isPaused = true
            return nil
        }
        return interval
    }

    mutating func recordSuccess() { consecutiveFailures = 0 }

    mutating func recordFailure() {
        consecutiveFailures += 1
        if consecutiveFailures >= Self.failureLimit { isPaused = true }
    }

    /// Explicit user resume starts a fresh window.
    mutating func resume(now: TimeInterval) {
        isPaused = false
        consecutiveFailures = 0
        windowStart = now
    }

    /// A different page starts a new policy window.
    mutating func reset() { self = PluginManagementRefreshSchedule() }
}
