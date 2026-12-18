import Foundation
import XCTest
@testable import Ito

@MainActor
final class AniSkipClientTests: XCTestCase {
    func testBuildsEpisodeAndDurationQueryAndReturnsMatchingIntroAndOutro() async throws {
        let capture = AniSkipRequestCapture()
        let client = AniSkipClient { request in
            capture.store(request)
            return (Self.responseData("""
            {
              "found": true,
              "results": [
                { "interval": { "startTime": 82.5, "endTime": 108.0 }, "skipType": "op", "episodeLength": 1430 },
                { "interval": { "startTime": 1320, "endTime": 1342 }, "skipType": "ed", "episodeLength": 1440 }
              ]
            }
            """), Self.httpResponse(statusCode: 200))
        }

        let segments = try await client.segments(
            for: AniSkipEpisode(malID: 12345, number: 2.5),
            duration: 1432
        )

        XCTAssertEqual(
            segments,
            [
                AniSkipSegment(kind: .intro, start: 82.5, end: 108),
                AniSkipSegment(kind: .outro, start: 1320, end: 1342)
            ]
        )

        let request = try XCTUnwrap(capture.request)
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "api.aniskip.com")
        XCTAssertEqual(url.path, "/v2/skip-times/12345/2.5")
        let queryItems = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(queryItems.filter { $0.name == "types" }.compactMap(\.value), ["op", "ed"])
        XCTAssertEqual(queryItems.first { $0.name == "episodeLength" }?.value, "0")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertFalse(request.httpShouldHandleCookies)
    }

    func testDropsMalformedOutOfBoundsMismatchedAndUnrelatedResults() async throws {
        let client = AniSkipClient { _ in
            (Self.responseData("""
            {
              "found": true,
              "results": [
                { "interval": { "startTime": 10, "endTime": 20 }, "skipType": "op", "episodeLength": 700 },
                { "interval": { "startTime": "bad", "endTime": 30 }, "skipType": "op", "episodeLength": 600 },
                { "interval": { "startTime": -1, "endTime": 30 }, "skipType": "op", "episodeLength": 600 },
                { "interval": { "startTime": 30, "endTime": 601 }, "skipType": "ed", "episodeLength": 600 },
                { "interval": { "startTime": 40, "endTime": 40 }, "skipType": "ed", "episodeLength": 600 },
                { "interval": { "startTime": 50, "endTime": 60 }, "skipType": "recap", "episodeLength": 600 }
              ]
            }
            """), Self.httpResponse(statusCode: 200))
        }

        let segments = try await client.segments(for: AniSkipEpisode(malID: 1, number: 1), duration: 600)

        XCTAssertTrue(segments.isEmpty)
    }

    func testKeepsSubmissionsTimedAgainstASlightlyDifferentReleaseAndPicksTheClosestPerType() async throws {
        // A stream 25 s longer than the release the opening was timed on, with two ending submissions.
        let client = AniSkipClient { _ in
            (Self.responseData("""
            {
              "found": true,
              "results": [
                { "interval": { "startTime": 186, "endTime": 270 }, "skipType": "op", "episodeLength": 1420 },
                { "interval": { "startTime": 1290, "endTime": 1380 }, "skipType": "ed", "episodeLength": 1400 },
                { "interval": { "startTime": 1310, "endTime": 1400 }, "skipType": "ed", "episodeLength": 1440 },
                { "interval": { "startTime": 100, "endTime": 180 }, "skipType": "op", "episodeLength": 1300 }
              ]
            }
            """), Self.httpResponse(statusCode: 200))
        }

        let segments = try await client.segments(for: AniSkipEpisode(malID: 59741, number: 2), duration: 1445)

        XCTAssertEqual(
            segments,
            [
                AniSkipSegment(kind: .intro, start: 186, end: 270),
                AniSkipSegment(kind: .outro, start: 1310, end: 1400)
            ]
        )
    }

    nonisolated private static func responseData(_ json: String) -> Data {
        Data(json.utf8)
    }

    nonisolated private static func httpResponse(statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://api.aniskip.com")!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
    }
}

private nonisolated final class AniSkipRequestCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storedRequest: URLRequest?

    var request: URLRequest? {
        lock.withLock { storedRequest }
    }

    func store(_ request: URLRequest) {
        lock.withLock { storedRequest = request }
    }
}
