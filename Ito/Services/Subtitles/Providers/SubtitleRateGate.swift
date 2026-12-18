import Foundation

/// Per-provider admission. It blocks requests until the reset time the provider reported, and it never sleeps or
/// retries: a request inside the window fails fast with `.rateLimited(until:)`.
actor SubtitleRateGate {
    private let now: @Sendable () -> Date
    private var blockedUntil: Date?

    init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    func admit() throws {
        if let blockedUntil, now() < blockedUntil {
            throw SubtitleProviderError.rateLimited(until: blockedUntil)
        }
    }

    /// Records a response's rate-limit headers. Returns the block end when this response blocks the provider.
    /// A later block is kept, so the reported end never moves earlier.
    @discardableResult
    func record(statusCode: Int, headers: [String: String]) -> Date? {
        guard let until = SubtitleRateLimit.blockedUntil(statusCode: statusCode, headers: headers, now: now()) else {
            return nil
        }
        if let current = blockedUntil, current >= until {
            return current
        }
        blockedUntil = until
        return until
    }
}

/// Reads the rate-limit headers Jimaku and SubDL send. Names are lowercased before this point.
nonisolated enum SubtitleRateLimit {
    /// Used when a limited response carries no reset time. It is a block window, not a retry delay.
    static let fallbackCooldown: TimeInterval = 60

    /// A 429 always blocks. So does a response whose remaining budget is 0.
    static func blockedUntil(statusCode: Int, headers: [String: String], now: Date) -> Date? {
        let remaining = headers["x-ratelimit-remaining"].flatMap { Int($0) }
        guard statusCode == 429 || remaining == 0 else { return nil }
        return resetDate(headers: headers, now: now) ?? now.addingTimeInterval(fallbackCooldown)
    }

    private static func resetDate(headers: [String: String], now: Date) -> Date? {
        if let seconds = (headers["x-ratelimit-reset-after"] ?? headers["retry-after"]).flatMap({ Double($0) }),
           seconds.isFinite, seconds >= 0 {
            return now.addingTimeInterval(seconds)
        }
        if let timestamp = headers["x-ratelimit-reset"].flatMap({ Double($0) }),
           timestamp.isFinite, timestamp >= 0 {
            return Date(timeIntervalSince1970: timestamp)
        }
        return nil
    }
}
