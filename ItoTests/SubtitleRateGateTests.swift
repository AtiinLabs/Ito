import Foundation
import XCTest
@testable import Ito

@MainActor
final class SubtitleRateGateTests: XCTestCase {
    func testAdmitsRequestsWhenNoBlockHasBeenRecorded() async throws {
        let clock = SubtitleTestClock()
        let gate = SubtitleRateGate(now: { clock.current })

        let outcome = await Self.admissionOutcome(gate)

        XCTAssertNil(outcome)
    }

    func testRetryAfterHeaderBlocksAdmissionUntilTheWindowEnds() async throws {
        let clock = SubtitleTestClock()
        let gate = SubtitleRateGate(now: { clock.current })
        let start = clock.current

        let blockedUntil = await gate.record(statusCode: 429, headers: ["retry-after": "30"])

        XCTAssertEqual(blockedUntil, start.addingTimeInterval(30))
        clock.advance(by: 29)
        let inside = await Self.admissionOutcome(gate)
        XCTAssertEqual(inside, .rateLimited(until: start.addingTimeInterval(30)))

        clock.advance(by: 1)
        let atBoundary = await Self.admissionOutcome(gate)
        XCTAssertNil(atBoundary)
    }

    func testResetAfterHeaderTakesPrecedenceOverRetryAfter() async throws {
        let clock = SubtitleTestClock()
        let gate = SubtitleRateGate(now: { clock.current })
        let start = clock.current

        let blockedUntil = await gate.record(statusCode: 429, headers: [
            "x-ratelimit-reset-after": "5",
            "retry-after": "90"
        ])

        XCTAssertEqual(blockedUntil, start.addingTimeInterval(5))
    }

    func testEpochResetHeaderIsUsedWhenNoSecondsHeaderIsPresent() async throws {
        let clock = SubtitleTestClock()
        let gate = SubtitleRateGate(now: { clock.current })
        let resetEpoch = clock.current.timeIntervalSince1970 + 120

        let blockedUntil = await gate.record(statusCode: 429, headers: [
            "x-ratelimit-reset": String(resetEpoch)
        ])

        XCTAssertEqual(blockedUntil, Date(timeIntervalSince1970: resetEpoch))
    }

    func testLimitedResponseWithoutAnyResetHeaderUsesTheSixtySecondFallback() async throws {
        let clock = SubtitleTestClock()
        let gate = SubtitleRateGate(now: { clock.current })
        let start = clock.current

        let blockedUntil = await gate.record(statusCode: 429, headers: [:])

        XCTAssertEqual(blockedUntil, start.addingTimeInterval(60))
    }

    func testMalformedOrNegativeResetHeadersAreIgnoredForTheFallback() async throws {
        let clock = SubtitleTestClock()
        let gate = SubtitleRateGate(now: { clock.current })
        let start = clock.current

        let blockedUntil = await gate.record(statusCode: 429, headers: [
            "x-ratelimit-reset-after": "-5",
            "x-ratelimit-reset": "soon"
        ])

        XCTAssertEqual(blockedUntil, start.addingTimeInterval(60))
    }

    func testExhaustedBudgetOnASuccessfulResponseBlocksAdmission() async throws {
        let clock = SubtitleTestClock()
        let gate = SubtitleRateGate(now: { clock.current })
        let start = clock.current

        let blockedUntil = await gate.record(statusCode: 200, headers: [
            "x-ratelimit-remaining": "0",
            "x-ratelimit-reset-after": "10"
        ])

        XCTAssertEqual(blockedUntil, start.addingTimeInterval(10))
        let outcome = await Self.admissionOutcome(gate)
        XCTAssertEqual(outcome, .rateLimited(until: start.addingTimeInterval(10)))
    }

    func testRemainingBudgetAboveZeroOnASuccessfulResponseDoesNotBlock() async throws {
        let clock = SubtitleTestClock()
        let gate = SubtitleRateGate(now: { clock.current })

        let blockedUntil = await gate.record(statusCode: 200, headers: [
            "x-ratelimit-remaining": "1",
            "x-ratelimit-reset-after": "10"
        ])

        XCTAssertNil(blockedUntil)
        let outcome = await Self.admissionOutcome(gate)
        XCTAssertNil(outcome)
    }

    func testNonLimitedFailureStatusDoesNotBlockAdmission() async throws {
        let clock = SubtitleTestClock()
        let gate = SubtitleRateGate(now: { clock.current })

        let blockedUntil = await gate.record(statusCode: 500, headers: ["retry-after": "30"])

        XCTAssertNil(blockedUntil)
        let outcome = await Self.admissionOutcome(gate)
        XCTAssertNil(outcome)
    }

    func testLaterShorterBlockDoesNotShortenAnExistingWindow() async throws {
        let clock = SubtitleTestClock()
        let gate = SubtitleRateGate(now: { clock.current })
        let start = clock.current

        await gate.record(statusCode: 429, headers: ["x-ratelimit-reset-after": "100"])
        let reported = await gate.record(statusCode: 429, headers: ["x-ratelimit-reset-after": "10"])

        XCTAssertEqual(reported, start.addingTimeInterval(100))
        clock.advance(by: 50)
        let outcome = await Self.admissionOutcome(gate)
        XCTAssertEqual(outcome, .rateLimited(until: start.addingTimeInterval(100)))
    }

    func testLaterLongerBlockExtendsTheWindow() async throws {
        let clock = SubtitleTestClock()
        let gate = SubtitleRateGate(now: { clock.current })
        let start = clock.current

        await gate.record(statusCode: 429, headers: ["x-ratelimit-reset-after": "10"])
        let reported = await gate.record(statusCode: 429, headers: ["x-ratelimit-reset-after": "100"])

        XCTAssertEqual(reported, start.addingTimeInterval(100))
        clock.advance(by: 50)
        let outcome = await Self.admissionOutcome(gate)
        XCTAssertEqual(outcome, .rateLimited(until: start.addingTimeInterval(100)))
    }

    /// Returns the rate-limit error that admission threw, or nil when the request was admitted.
    nonisolated private static func admissionOutcome(_ gate: SubtitleRateGate) async -> SubtitleProviderError? {
        do {
            try await gate.admit()
            return nil
        } catch {
            return error as? SubtitleProviderError
        }
    }
}

/// A clock that tests move forward explicitly, so no test depends on wall time or sleeps.
private nonisolated final class SubtitleTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now = Date(timeIntervalSince1970: 1_000_000)

    var current: Date {
        lock.lock()
        defer { lock.unlock() }
        return now
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        now = now.addingTimeInterval(seconds)
    }
}
