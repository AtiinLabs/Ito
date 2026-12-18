import Foundation
import XCTest
@testable import Ito

@MainActor
final class SubtitleProviderHTTPTests: XCTestCase {
    nonisolated private static let allowed: Set<String> = ["provider.example", "cdn.example"]
    nonisolated private static let authorized: Set<String> = ["provider.example"]
    nonisolated private static let apiURL = URL(string: "https://provider.example/api/items")!

    func testHostOutsideTheAllowlistIsRejectedBeforeTransport() async throws {
        let stub = SubtitleTransportStub { _ in throw URLError(.badServerResponse) }
        let http = Self.makeHTTP(gate: SubtitleRateGate(), stub: stub)
        let url = try XCTUnwrap(URL(string: "https://elsewhere.example/item"))

        let error = await Self.failure(of: http, url: url)

        XCTAssertEqual(error, .invalidRequest)
        XCTAssertEqual(stub.requests.count, 0)
    }

    func testNonHTTPSAndCredentialedAndNonStandardPortURLsAreRejectedBeforeTransport() async throws {
        let stub = SubtitleTransportStub { _ in throw URLError(.badServerResponse) }
        let http = Self.makeHTTP(gate: SubtitleRateGate(), stub: stub)
        let urls = [
            "http://provider.example/api/items",
            "https://user:pass@provider.example/api/items",
            "https://provider.example:8443/api/items"
        ]

        for string in urls {
            let url = try XCTUnwrap(URL(string: string))
            let error = await Self.failure(of: http, url: url)
            XCTAssertEqual(error, .invalidRequest, string)
        }
        XCTAssertEqual(stub.requests.count, 0)
    }

    func testHTTPSURLWithExplicitDefaultPortAndUppercaseHostIsAccepted() async throws {
        let url = try XCTUnwrap(URL(string: "https://PROVIDER.example:443/api/items"))
        let stub = SubtitleTransportStub(Self.reply(url: url, status: 200, body: Data("ok".utf8)))
        let http = Self.makeHTTP(gate: SubtitleRateGate(), stub: stub)

        let data = try await http.get(url, authorization: nil, accept: nil, limit: 1024)

        XCTAssertEqual(data, Data("ok".utf8))
        XCTAssertEqual(stub.requests.count, 1)
    }

    func testRequestUsesGetWithTimeoutWithoutCookiesAndWithTheInjectedUserAgent() async throws {
        let url = Self.apiURL
        let stub = SubtitleTransportStub(Self.reply(url: url, status: 200, body: Data("{}".utf8)))
        let http = Self.makeHTTP(gate: SubtitleRateGate(), stub: stub, userAgent: "Ito/2.0 (iOS; +https://itoapp.moe)")

        _ = try await http.get(url, authorization: nil, accept: "application/json", limit: 1024)

        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.timeoutInterval, 15)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Ito/2.0 (iOS; +https://itoapp.moe)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
    }

    func testDefaultUserAgentCarriesOnlyAppVersionAndProjectURL() {
        XCTAssertEqual(
            SubtitleProviderHTTP.userAgent(appVersion: "2.0"),
            "Ito/2.0 (iOS; +https://itoapp.moe)"
        )
    }

    func testAcceptHeaderIsOmittedWhenNotProvided() async throws {
        let url = Self.apiURL
        let stub = SubtitleTransportStub(Self.reply(url: url, status: 200, body: Data("x".utf8)))
        let http = Self.makeHTTP(gate: SubtitleRateGate(), stub: stub)

        _ = try await http.get(url, authorization: nil, accept: nil, limit: 1024)

        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertNil(request.value(forHTTPHeaderField: "Accept"))
    }

    func testAuthorizationIsSentOnlyToAuthorizedHostsAndNeverAppearsInTheURL() async throws {
        let apiURL = Self.apiURL
        let cdnURL = try XCTUnwrap(URL(string: "https://cdn.example/files/a.srt"))
        let stub = SubtitleTransportStub { request in
            try Self.okReply(for: request)
        }
        let http = Self.makeHTTP(gate: SubtitleRateGate(), stub: stub)

        _ = try await http.get(apiURL, authorization: "key-123", accept: nil, limit: 1024)
        _ = try await http.get(cdnURL, authorization: "key-123", accept: nil, limit: 1024)

        let requests = stub.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "key-123")
        XCTAssertNil(requests[1].value(forHTTPHeaderField: "Authorization"))
        for request in requests {
            XCTAssertFalse(request.url?.absoluteString.contains("key-123") ?? true)
        }
    }

    func testUnauthorizedAndForbiddenStatusesMapToUnauthorized() async throws {
        for status in [401, 403] {
            let url = Self.apiURL
            let stub = SubtitleTransportStub(Self.reply(url: url, status: status))
            let http = Self.makeHTTP(gate: SubtitleRateGate(), stub: stub)

            let error = await Self.failure(of: http, url: url)

            XCTAssertEqual(error, .unauthorized, "status \(status)")
        }
    }

    func testNotFoundAndPayloadTooLargeAndOtherStatusesMapToTheirErrors() async throws {
        let cases: [(Int, SubtitleProviderError)] = [
            (404, .notFound),
            (413, .payloadTooLarge),
            (500, .httpStatus(500))
        ]
        for (status, expected) in cases {
            let url = Self.apiURL
            let stub = SubtitleTransportStub(Self.reply(url: url, status: status))
            let http = Self.makeHTTP(gate: SubtitleRateGate(), stub: stub)

            let error = await Self.failure(of: http, url: url)

            XCTAssertEqual(error, expected, "status \(status)")
        }
    }

    func testLimitedResponseReportsItsBlockAndGatesTheNextRequestWithoutTransport() async throws {
        let clock = SubtitleTestClock()
        let gate = SubtitleRateGate(now: { clock.current })
        let url = Self.apiURL
        let stub = SubtitleTransportStub(Self.reply(url: url, status: 429, headers: ["retry-after": "30"]))
        let http = Self.makeHTTP(gate: gate, stub: stub)
        let start = clock.current

        let first = await Self.failure(of: http, url: url)
        let second = await Self.failure(of: http, url: url)

        XCTAssertEqual(first, .rateLimited(until: start.addingTimeInterval(30)))
        XCTAssertEqual(second, .rateLimited(until: start.addingTimeInterval(30)))
        XCTAssertEqual(stub.requests.count, 1)
    }

    func testRequestsResumeAfterTheRateLimitWindowEnds() async throws {
        let clock = SubtitleTestClock()
        let gate = SubtitleRateGate(now: { clock.current })
        let url = Self.apiURL
        let limited = SubtitleTransportStub(Self.reply(url: url, status: 429, headers: ["retry-after": "30"]))
        let recovered = SubtitleTransportStub(Self.reply(url: url, status: 200, body: Data("ok".utf8)))
        _ = await Self.failure(of: Self.makeHTTP(gate: gate, stub: limited), url: url)

        clock.advance(by: 30)
        let http = Self.makeHTTP(gate: gate, stub: recovered)
        let data = try await http.get(url, authorization: nil, accept: nil, limit: 1024)

        XCTAssertEqual(data, Data("ok".utf8))
        XCTAssertEqual(limited.requests.count, 1)
        XCTAssertEqual(recovered.requests.count, 1)
    }

    func testSuccessfulResponseWithExhaustedBudgetReturnsDataThenBlocksTheNextRequest() async throws {
        let clock = SubtitleTestClock()
        let gate = SubtitleRateGate(now: { clock.current })
        let url = Self.apiURL
        let stub = SubtitleTransportStub(Self.reply(url: url, status: 200, body: Data("body".utf8), headers: [
            "x-ratelimit-remaining": "0",
            "x-ratelimit-reset-after": "10"
        ]))
        let http = Self.makeHTTP(gate: gate, stub: stub)
        let start = clock.current

        let data = try await http.get(url, authorization: nil, accept: nil, limit: 1024)
        let next = await Self.failure(of: http, url: url)

        XCTAssertEqual(data, Data("body".utf8))
        XCTAssertEqual(next, .rateLimited(until: start.addingTimeInterval(10)))
        XCTAssertEqual(stub.requests.count, 1)
    }

    func testEmptyBodyIsAnInvalidResponse() async throws {
        let url = Self.apiURL
        let stub = SubtitleTransportStub(Self.reply(url: url, status: 200, body: Data()))
        let http = Self.makeHTTP(gate: SubtitleRateGate(), stub: stub)

        let error = await Self.failure(of: http, url: url)

        XCTAssertEqual(error, .invalidResponse)
    }

    func testBodyOverTheCallerLimitIsRejectedAsPayloadTooLarge() async throws {
        let url = Self.apiURL
        let stub = SubtitleTransportStub(Self.reply(url: url, status: 200, body: Data("12345678901".utf8)))
        let http = Self.makeHTTP(gate: SubtitleRateGate(), stub: stub)

        let error = await Self.failure(of: http, url: url, limit: 10)

        XCTAssertEqual(error, .payloadTooLarge)
        XCTAssertEqual(stub.limits, [10])
    }

    func testBodyExactlyAtTheCallerLimitIsAccepted() async throws {
        let url = Self.apiURL
        let stub = SubtitleTransportStub(Self.reply(url: url, status: 200, body: Data("1234567890".utf8)))
        let http = Self.makeHTTP(gate: SubtitleRateGate(), stub: stub)

        let data = try await http.get(url, authorization: nil, accept: nil, limit: 10)

        XCTAssertEqual(data.count, 10)
    }

    func testHTMLResponseIsRejectedAsInvalidResponseWhateverTheCase() async throws {
        let url = Self.apiURL
        let stub = SubtitleTransportStub(Self.reply(url: url, status: 200, body: Data("<html></html>".utf8), headers: [
            "content-type": "Text/HTML; charset=utf-8"
        ]))
        let http = Self.makeHTTP(gate: SubtitleRateGate(), stub: stub)

        let error = await Self.failure(of: http, url: url)

        XCTAssertEqual(error, .invalidResponse)
    }

    func testNonHTTPResponseIsRejectedAsInvalidResponse() async throws {
        let url = Self.apiURL
        let stub = SubtitleTransportStub { request in
            let response = URLResponse(
                url: request.url ?? url,
                mimeType: "application/json",
                expectedContentLength: 2,
                textEncodingName: nil
            )
            return (Data("{}".utf8), response)
        }
        let http = Self.makeHTTP(gate: SubtitleRateGate(), stub: stub)

        let error = await Self.failure(of: http, url: url)

        XCTAssertEqual(error, .invalidResponse)
    }

    func testURLErrorIsMappedToItsNetworkCode() async throws {
        let url = Self.apiURL
        let stub = SubtitleTransportStub { _ in throw URLError(.timedOut) }
        let http = Self.makeHTTP(gate: SubtitleRateGate(), stub: stub)

        let error = await Self.failure(of: http, url: url)

        XCTAssertEqual(error, .network(.timedOut))
    }

    func testOtherTransportFailuresAreRefusedWithoutExposingTheirDetail() async throws {
        let url = Self.apiURL
        let stub = SubtitleTransportStub { _ in throw TransportDetailError() }
        let http = Self.makeHTTP(gate: SubtitleRateGate(), stub: stub)

        let error = await Self.failure(of: http, url: url)

        XCTAssertEqual(error, .transportRefused)
        XCTAssertFalse(String(describing: error).contains("internal-detail"))
    }

    func testCancellationIsRethrownAsCancellation() async throws {
        let url = Self.apiURL
        let stub = SubtitleTransportStub { _ in throw CancellationError() }
        let http = Self.makeHTTP(gate: SubtitleRateGate(), stub: stub)

        do {
            _ = try await http.get(url, authorization: nil, accept: nil, limit: 1024)
            XCTFail("expected cancellation")
        } catch is CancellationError {
            // Expected: cancellation must not be disguised as a provider error.
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
    }

    func testErrorDescriptionsNeverContainResponseBodyText() async throws {
        let url = Self.apiURL
        let stub = SubtitleTransportStub(Self.reply(url: url, status: 500, body: Data("private-body-text".utf8)))
        let http = Self.makeHTTP(gate: SubtitleRateGate(), stub: stub)

        let error = await Self.failure(of: http, url: url)

        XCTAssertFalse(String(describing: error).contains("private-body-text"))
    }

    /// Returns the provider error thrown by `get`, or fails the test when the request succeeds.
    nonisolated private static func failure(
        of http: SubtitleProviderHTTP,
        url: URL,
        limit: Int = 1024
    ) async -> SubtitleProviderError? {
        do {
            _ = try await http.get(url, authorization: nil, accept: nil, limit: limit)
            return nil
        } catch {
            return error as? SubtitleProviderError
        }
    }

    nonisolated private static func makeHTTP(
        gate: SubtitleRateGate,
        stub: SubtitleTransportStub,
        userAgent: String = "Ito/test"
    ) -> SubtitleProviderHTTP {
        SubtitleProviderHTTP(
            allowedHosts: allowed,
            authorizedHosts: authorized,
            gate: gate,
            userAgent: userAgent,
            requestData: stub.requestData
        )
    }

    nonisolated private static func reply(
        url: URL,
        status: Int,
        body: Data = Data(),
        headers: [String: String] = [:]
    ) -> SubtitleTransportStub.Handler {
        { _ in
            let response = try httpResponse(url: url, status: status, headers: headers)
            return (body, response)
        }
    }

    nonisolated private static func okReply(for request: URLRequest) throws -> (Data, URLResponse) {
        let url = request.url ?? apiURL
        return (Data("ok".utf8), try httpResponse(url: url, status: 200, headers: [:]))
    }

    nonisolated private static func httpResponse(
        url: URL,
        status: Int,
        headers: [String: String]
    ) throws -> HTTPURLResponse {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers) else {
            throw URLError(.badServerResponse)
        }
        return response
    }
}

private struct TransportDetailError: Error, CustomStringConvertible {
    var description: String { "internal-detail" }
}

/// Records every request the provider sends and replies with a scripted response.
private nonisolated final class SubtitleTransportStub: @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Data, URLResponse)

    private let lock = NSLock()
    private let handler: Handler
    private var recorded: [(request: URLRequest, limit: Int)] = []

    init(_ handler: @escaping Handler) {
        self.handler = handler
    }

    var requestData: SubtitleProviderHTTP.RequestData {
        { [self] request, limit in
            record(request, limit: limit)
            return try handler(request)
        }
    }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded.map(\.request)
    }

    var limits: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return recorded.map(\.limit)
    }

    private func record(_ request: URLRequest, limit: Int) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append((request, limit))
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
