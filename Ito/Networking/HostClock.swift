import Dispatch
import Foundation

/// A point on a monotonic clock, in whole milliseconds. Only differences and order mean anything.
nonisolated struct HostInstant: Comparable, Hashable, Sendable {
    var milliseconds: Int64

    static func < (lhs: HostInstant, rhs: HostInstant) -> Bool {
        lhs.milliseconds < rhs.milliseconds
    }
}

/// The time source of `HostRequestScheduler`. Tests inject a virtual clock, so no test sleeps to order requests.
nonisolated protocol HostClock: Sendable {
    func now() -> HostInstant
    /// Returns once `now() >= deadline`; returns at once for a deadline that has passed.
    /// Throws `CancellationError` when the calling task is cancelled.
    func sleep(until deadline: HostInstant) async throws
}

/// The source of per-dispatch jitter. Tests inject a scripted one.
nonisolated protocol HostJitterSource: Sendable {
    /// A value in `0...upperBound`.
    func next(upTo upperBound: UInt32) -> UInt32
}

/// The device's monotonic uptime.
nonisolated struct SystemHostClock: HostClock {
    func now() -> HostInstant {
        HostInstant(milliseconds: Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000))
    }

    func sleep(until deadline: HostInstant) async throws {
        while true {
            try Task.checkCancellation()
            let remaining = deadline.milliseconds - now().milliseconds
            if remaining <= 0 { return }
            try await Task.sleep(nanoseconds: UInt64(remaining) * 1_000_000)
        }
    }
}

nonisolated struct SystemHostJitter: HostJitterSource {
    func next(upTo upperBound: UInt32) -> UInt32 {
        UInt32.random(in: 0...upperBound)
    }
}
