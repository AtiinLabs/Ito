import Foundation
import XCTest
import ito_runner
@testable import Ito

final class PluginImageTransportTests: XCTestCase {

    override func tearDown() {
        super.tearDown()
        PluginImageTransportTestURLProtocol.reset()
    }

    // MARK: - Origin Normalization & Parsing Tests

    func testOriginNormalizationDefaultAndExplicitPorts() throws {
        let url1 = try XCTUnwrap(URL(string: "https://example.com/images/1.jpg"))
        let origin1 = try PluginImageTransport.parseAndNormalizeOrigin(from: url1)
        XCTAssertEqual(origin1.scheme, "https")
        XCTAssertEqual(origin1.host, "example.com")
        XCTAssertEqual(origin1.port, 443)
        XCTAssertEqual(origin1.description, "https://example.com")

        let url2 = try XCTUnwrap(URL(string: "http://EXAMPLE.COM/images/2.png"))
        let origin2 = try PluginImageTransport.parseAndNormalizeOrigin(from: url2)
        XCTAssertEqual(origin2.scheme, "http")
        XCTAssertEqual(origin2.host, "example.com")
        XCTAssertEqual(origin2.port, 80)
        XCTAssertEqual(origin2.description, "http://example.com")

        let url3 = try XCTUnwrap(URL(string: "https://api.cdn.net:8443/photo"))
        let origin3 = try PluginImageTransport.parseAndNormalizeOrigin(from: url3)
        XCTAssertEqual(origin3.scheme, "https")
        XCTAssertEqual(origin3.host, "api.cdn.net")
        XCTAssertEqual(origin3.port, 8443)
        XCTAssertEqual(origin3.description, "https://api.cdn.net:8443")

        let url4 = try XCTUnwrap(URL(string: "http://example.com:80/cover"))
        let origin4 = try PluginImageTransport.parseAndNormalizeOrigin(from: url4)
        XCTAssertEqual(origin4.port, 80)
        XCTAssertEqual(origin4.description, "http://example.com")
    }

    func testRejectUserInfoInURL() {
        let url1 = URL(string: "https://user:pass@example.com/pic.jpg")!
        XCTAssertThrowsError(try PluginImageTransport.parseAndNormalizeOrigin(from: url1)) { error in
            XCTAssertEqual(error as? PluginImageTransportError, .userInfoNotAllowed)
        }

        let url2 = URL(string: "https://@example.com/pic.jpg")!
        XCTAssertThrowsError(try PluginImageTransport.parseAndNormalizeOrigin(from: url2)) { error in
            XCTAssertEqual(error as? PluginImageTransportError, .userInfoNotAllowed)
        }

        let url3 = URL(string: "https://user@example.com/pic.jpg")!
        XCTAssertThrowsError(try PluginImageTransport.parseAndNormalizeOrigin(from: url3)) { error in
            XCTAssertEqual(error as? PluginImageTransportError, .userInfoNotAllowed)
        }
    }

    func testRejectNonHttpOrHttpsSchemes() {
        let fileURL = URL(string: "file:///path/to/image.png")!
        XCTAssertThrowsError(try PluginImageTransport.parseAndNormalizeOrigin(from: fileURL)) { error in
            XCTAssertEqual(error as? PluginImageTransportError, .unpermittedScheme)
        }

        let itoURL = URL(string: "ito://plugin-image/123")!
        XCTAssertThrowsError(try PluginImageTransport.parseAndNormalizeOrigin(from: itoURL)) { error in
            XCTAssertEqual(error as? PluginImageTransportError, .unpermittedScheme)
        }

        let ftpURL = URL(string: "ftp://example.com/pic.jpg")!
        XCTAssertThrowsError(try PluginImageTransport.parseAndNormalizeOrigin(from: ftpURL)) { error in
            XCTAssertEqual(error as? PluginImageTransportError, .unpermittedScheme)
        }
    }

    func testRejectInvalidHostOrPort() {
        let noHost = URL(string: "https:///path/to/image.png")!
        XCTAssertThrowsError(try PluginImageTransport.parseAndNormalizeOrigin(from: noHost)) { error in
            XCTAssertEqual(error as? PluginImageTransportError, .invalidURL)
        }

        let invalidPort = "https://example.com:999999"
        XCTAssertThrowsError(try PluginImageTransport.parseAndNormalizeOrigin(from: invalidPort)) { error in
            XCTAssertEqual(error as? PluginImageTransportError, .invalidURL)
        }
    }

    // MARK: - Header Validation Tests

    func testRejectProhibitedHeaders() async {
        let transport = PluginImageTransport()
        let targetURL = URL(string: "https://cdn.example.com/pic.png")!
        let allowed = ["https://cdn.example.com"]

        let forbiddenNames = [
            "Host",
            "host",
            "Connection",
            "Keep-Alive",
            "Proxy-Authenticate",
            "Proxy-Authorization",
            "TE",
            "Trailer",
            "Transfer-Encoding",
            "Upgrade",
            "Content-Length"
        ]

        for headerName in forbiddenNames {
            do {
                _ = try await transport.fetch(
                    url: targetURL,
                    headers: [headerName: "custom-val"],
                    allowedOrigins: allowed
                )
                XCTFail("Expected failure for prohibited header: \(headerName)")
            } catch let error as PluginImageTransportError {
                XCTAssertEqual(error, .prohibitedHeader)
            } catch {
                XCTFail("Unexpected error type: \(error)")
            }
        }
    }

    func testRejectInvalidHeaderNames() async {
        let transport = PluginImageTransport()
        let targetURL = URL(string: "https://cdn.example.com/pic.png")!
        let allowed = ["https://cdn.example.com"]

        let invalidNames = [
            "",
            "Header Name With Spaces",
            "Header\tTab",
            "Bad@Header",
            "Bad(Header)",
            "Bad[Header]",
            "Bad/Header",
            "Bad:Header",
            "Bad;Header",
            "Bad<Header>",
            "Bad?Header",
            "Bad=Header",
            "Bad{Header}",
            "Bad\"Quote\"",
            "Bad\\Slash",
            "Bad\r\nHeader",
            "X-É",
            "X-汉字"
        ]

        for badName in invalidNames {
            do {
                _ = try await transport.fetch(
                    url: targetURL,
                    headers: [badName: "validValue"],
                    allowedOrigins: allowed
                )
                XCTFail("Expected failure for invalid header name: '\(badName)'")
            } catch let error as PluginImageTransportError {
                XCTAssertEqual(error, .invalidHeaderName)
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testRejectCRLFInHeaderValues() async {
        let transport = PluginImageTransport()
        let targetURL = URL(string: "https://cdn.example.com/pic.png")!
        let allowed = ["https://cdn.example.com"]

        for value in ["value\ninjection", "value\rinjection", "value\r\ninjection"] {
            do {
                _ = try await transport.fetch(
                    url: targetURL,
                    headers: ["X-Safe-Name": value],
                    allowedOrigins: allowed
                )
                XCTFail("Header line delimiters must be rejected before networking")
            } catch let error as PluginImageTransportError {
                XCTAssertEqual(error, .invalidHeaderValue)
            } catch {
                XCTFail("Unexpected error category")
            }
        }
    }

    // MARK: - Secret Leakage / Error Description Boundary Tests

    func testRejectedPrivateRequestsDoNotExposeTheirInputsThroughErrors() async throws {
        let secret = "PRIVATE_TOKEN_SENTINEL"
        let host = "private-host-sentinel.example"
        let url = try XCTUnwrap(URL(string: "https://\(host)/private-path?token=\(secret)"))
        let transport = PluginImageTransport()

        for allowed in [["https://different.example"], ["https://\(host)"]] {
            do {
                _ = try await transport.fetch(
                    url: url,
                    headers: ["X-Private": "\(secret)\r\nInjected: value"],
                    allowedOrigins: allowed
                )
                XCTFail("Unsafe image request must be refused")
            } catch {
                let descriptions = [error.localizedDescription, String(describing: error)]
                for description in descriptions {
                    XCTAssertFalse(description.contains(secret))
                    XCTAssertFalse(description.contains(host))
                    XCTAssertFalse(description.contains("private-path"))
                }
            }
        }
    }

    func testSessionErrorsCannotRetainPrivateRequestMetadata() async throws {
        let secret = "PRIVATE_SESSION_ERROR_SENTINEL"
        let target = try XCTUnwrap(URL(string: "https://private.example/image?token=\(secret)"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PluginImageTransportTestURLProtocol.self]
        let transport = PluginImageTransport(configuration: config)
        PluginImageTransportTestURLProtocol.registerHandler(for: target) { _ in
            throw NSError(
                domain: NSURLErrorDomain,
                code: NSURLErrorCannotFindHost,
                userInfo: [NSURLErrorFailingURLStringErrorKey: target.absoluteString]
            )
        }

        do {
            _ = try await transport.fetch(url: target, headers: nil, allowedOrigins: ["https://private.example"])
            XCTFail("Scripted connection failure must fail the image")
        } catch {
            XCTAssertEqual(error as? PluginImageTransportError, .downloadFailed)
            XCTAssertFalse(String(reflecting: error).contains(secret))
            XCTAssertFalse(String(describing: (error as NSError).userInfo).contains(secret))
        }
    }

    // MARK: - Pre-fetch Origin Mismatch Tests

    func testInitialOriginMismatchThrowsBeforeFetch() async {
        let transport = PluginImageTransport()
        let targetURL = URL(string: "https://attacker.com/pic.png")!
        let allowed = ["https://trusted.com"]

        do {
            _ = try await transport.fetch(url: targetURL, headers: nil, allowedOrigins: allowed)
            XCTFail("Expected unpermittedOrigin error")
        } catch let error as PluginImageTransportError {
            XCTAssertEqual(error, .unpermittedOrigin)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - Request Execution & Non-2xx Rejection

    func testSuccessfulFetchPreservesHeaders() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PluginImageTransportTestURLProtocol.self]
        let transport = PluginImageTransport(configuration: config)

        let targetURL = try XCTUnwrap(URL(string: "https://cdn.example.com/image.jpg"))
        let allowed = ["https://cdn.example.com"]

        let responseBody = Data("JPEG_IMAGE_BYTES".utf8)
        PluginImageTransportTestURLProtocol.registerHandler(for: targetURL) { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://read.example.com")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Auth-Token"), "secret123")
            return (
                HTTPURLResponse(
                    url: targetURL,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "image/jpeg"]
                )!,
                responseBody
            )
        }

        let (data, response) = try await transport.fetch(
            url: targetURL,
            headers: [
                "Referer": "https://read.example.com",
                "X-Auth-Token": "secret123"
            ],
            allowedOrigins: allowed
        )

        XCTAssertEqual(data, responseBody)
        XCTAssertEqual(response.statusCode, 200)
    }

    func testRejectNon2xxResponses() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PluginImageTransportTestURLProtocol.self]
        let transport = PluginImageTransport(configuration: config)

        let targetURL = try XCTUnwrap(URL(string: "https://cdn.example.com/not-found.jpg"))
        let allowed = ["https://cdn.example.com"]

        for statusCode in [400, 403, 404, 500, 502] {
            PluginImageTransportTestURLProtocol.registerHandler(for: targetURL) { _ in
                (
                    HTTPURLResponse(
                        url: targetURL,
                        statusCode: statusCode,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "text/plain"]
                    )!,
                    Data("Error body".utf8)
                )
            }

            do {
                _ = try await transport.fetch(url: targetURL, headers: nil, allowedOrigins: allowed)
                XCTFail("Expected fetch to fail for HTTP \(statusCode)")
            } catch let error as PluginImageTransportError {
                XCTAssertEqual(error, .badServerResponse)
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    // MARK: - Same-Origin vs Cross-Origin Redirect Tests

    func testSameOriginRedirectReappliesHeadersAndSucceeds() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PluginImageTransportTestURLProtocol.self]
        let transport = PluginImageTransport(configuration: config)

        let initialURL = try XCTUnwrap(URL(string: "https://cdn.example.com/redirect-me"))
        let redirectTargetURL = try XCTUnwrap(URL(string: "https://cdn.example.com/final-image.jpg"))
        let allowed = ["https://cdn.example.com"]

        let responseBody = Data("FINAL_IMAGE_BYTES".utf8)

        PluginImageTransportTestURLProtocol.registerHandler(for: initialURL) { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Custom-Header"), "preserved-value")
            return (
                HTTPURLResponse(
                    url: initialURL,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": redirectTargetURL.absoluteString]
                )!,
                Data()
            )
        }

        PluginImageTransportTestURLProtocol.registerHandler(for: redirectTargetURL) { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Custom-Header"), "preserved-value")
            return (
                HTTPURLResponse(
                    url: redirectTargetURL,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "image/jpeg"]
                )!,
                responseBody
            )
        }

        let (data, response) = try await transport.fetch(
            url: initialURL,
            headers: ["X-Custom-Header": "preserved-value"],
            allowedOrigins: allowed
        )

        XCTAssertEqual(data, responseBody)
        XCTAssertEqual(response.statusCode, 200)
    }

    func testCrossOriginRedirectBlockedEvenIfDestinationIsAnAllowedOrigin() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PluginImageTransportTestURLProtocol.self]
        let transport = PluginImageTransport(configuration: config)

        let initialURL = try XCTUnwrap(URL(string: "https://origin-a.com/image.jpg"))
        let redirectTargetURL = try XCTUnwrap(URL(string: "https://origin-b.com/image.jpg"))
        let allowed = ["https://origin-a.com", "https://origin-b.com"]

        PluginImageTransportTestURLProtocol.registerHandler(for: initialURL) { _ in
            (
                HTTPURLResponse(
                    url: initialURL,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": redirectTargetURL.absoluteString]
                )!,
                Data()
            )
        }

        do {
            _ = try await transport.fetch(
                url: initialURL,
                headers: ["Authorization": "Bearer secret"],
                allowedOrigins: allowed
            )
            XCTFail("Expected cross-origin redirect to be blocked")
        } catch let error as PluginImageTransportError {
            XCTAssertEqual(error, .crossOriginRedirectBlocked)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testHTTPSDowngradeRedirectBlocked() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PluginImageTransportTestURLProtocol.self]
        let transport = PluginImageTransport(configuration: config)

        let initialURL = try XCTUnwrap(URL(string: "https://cdn.example.com/secure.jpg"))
        let redirectTargetURL = try XCTUnwrap(URL(string: "http://cdn.example.com/insecure.jpg"))
        let allowed = ["https://cdn.example.com", "http://cdn.example.com"]

        PluginImageTransportTestURLProtocol.registerHandler(for: initialURL) { _ in
            (
                HTTPURLResponse(
                    url: initialURL,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": redirectTargetURL.absoluteString]
                )!,
                Data()
            )
        }

        do {
            _ = try await transport.fetch(
                url: initialURL,
                headers: nil,
                allowedOrigins: allowed
            )
            XCTFail("Expected HTTPS downgrade to be blocked")
        } catch let error as PluginImageTransportError {
            XCTAssertEqual(error, .httpsDowngradeBlocked)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - Cookie and URLCache Isolation Tests

    func testNoAmbientCookiesTransmittedOrStored() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PluginImageTransportTestURLProtocol.self]
        // The session's own in-memory jar, filled with an ambient cookie. The shared jar is
        // persistent and system-backed in the simulator: slow, and it hung CI runs.
        let customCookieStorage = try XCTUnwrap(config.httpCookieStorage)
        config.httpShouldSetCookies = true

        let targetURL = try XCTUnwrap(URL(string: "https://cdn.example.com/cookie-test.jpg"))
        let allowed = ["https://cdn.example.com"]

        let cookieProperties: [HTTPCookiePropertyKey: Any] = [
            .domain: "cdn.example.com",
            .path: "/",
            .name: "ambient_session",
            .value: "LEAKED_COOKIE",
            .secure: "TRUE"
        ]
        if let cookie = HTTPCookie(properties: cookieProperties) {
            customCookieStorage.setCookie(cookie)
        }

        let transport = PluginImageTransport(configuration: config)

        PluginImageTransportTestURLProtocol.registerHandler(for: targetURL) { request in
            let cookieHeader = request.value(forHTTPHeaderField: "Cookie")
            XCTAssertNil(cookieHeader, "Transport must not transmit ambient cookies")
            return (
                HTTPURLResponse(
                    url: targetURL,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "image/jpeg",
                        "Set-Cookie": "server_cookie=val; Path=/"
                    ]
                )!,
                Data("TEST".utf8)
            )
        }

        let (data, response) = try await transport.fetch(
            url: targetURL,
            headers: nil,
            allowedOrigins: allowed
        )

        XCTAssertEqual(data, Data("TEST".utf8))
        XCTAssertEqual(response.statusCode, 200)

        let storedCookies = customCookieStorage.cookies(for: targetURL) ?? []
        let serverCookie = storedCookies.first { $0.name == "server_cookie" }
        XCTAssertNil(serverCookie, "Set-Cookie from response must not be stored")
    }

    // MARK: - Cancellation Test

    func testCancellationCancelsInFlightFetch() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PluginImageTransportTestURLProtocol.self]
        let transport = PluginImageTransport(configuration: config)

        let targetURL = try XCTUnwrap(URL(string: "https://cdn.example.com/hang.jpg"))
        let allowed = ["https://cdn.example.com"]

        let startedExpectation = expectation(description: "Request started and entered URLProtocol")
        let stoppedExpectation = expectation(description: "Request stopped loading due to cancellation")

        PluginImageTransportTestURLProtocol.registerPendingRoute(
            for: targetURL,
            onStart: {
                startedExpectation.fulfill()
            },
            onStop: {
                stoppedExpectation.fulfill()
            }
        )

        let task = Task {
            try await transport.fetch(url: targetURL, headers: nil, allowedOrigins: allowed)
        }

        await fulfillment(of: [startedExpectation], timeout: 5.0)

        task.cancel()

        await fulfillment(of: [stoppedExpectation], timeout: 5.0)

        do {
            _ = try await task.value
            XCTFail("Fetch should throw when task is cancelled")
        } catch is CancellationError {
            // Expected CancellationError
        } catch let urlError as URLError where urlError.code == .cancelled {
            // Expected URLError.cancelled
        } catch {
            let nsError = error as NSError
            XCTAssertTrue(
                nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled,
                "Expected cancellation error, got \(error)"
            )
        }
    }

    // MARK: - Shared host pacing

    private func fillHostHistory(
        _ registry: HostRequestSchedulerRegistry, pluginID: String, url: URL, permits: Int = 10
    ) async throws {
        let scheduler = registry.scheduler(for: pluginID)
        let key = try XCTUnwrap(HostKey(url: url))
        for _ in 0..<permits {
            _ = try await scheduler.enqueue(key: key, pacing: nil, maxWaitMs: nil).granted()
        }
    }

    private func pacedTransport(_ registry: HostRequestSchedulerRegistry) -> PluginImageTransport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PluginImageTransportTestURLProtocol.self]
        return PluginImageTransport(
            configuration: configuration, userAgent: WebKitUserAgent(probe: { "Host/1" }), schedulers: registry)
    }

    func testImagesWaitBehindTheSharedPluginHistoryRatherThanRefusingABurst() async throws {
        let clock = VirtualHostClock()
        let registry = HostRequestSchedulerRegistry(clock: clock, jitter: ScriptedHostJitter())
        let pluginID = UUID().uuidString
        let url = try XCTUnwrap(URL(string: "https://cdn.example.com/queued.jpg"))
        // These permits could have been spent by foreground or download v3 requests on this plugin.
        try await fillHostHistory(registry, pluginID: pluginID, url: url)
        let received = expectation(description: "Image dispatched after the shared window")
        PluginImageTransportTestURLProtocol.registerHandler(for: url) { request in
            XCTAssertEqual(clock.now().milliseconds, 1_000)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Host/1")
            received.fulfill()
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data([1]))
        }
        let transport = pacedTransport(registry)
        let call = Task {
            try await transport.fetch(url: url, headers: nil, allowedOrigins: ["https://cdn.example.com"], pluginID: pluginID)
        }
        await clock.waitForSleeper()
        XCTAssertEqual(registry.scheduler(for: pluginID).waitingCount(for: HostKey(url: url)!), 1)
        clock.advance(to: 1_000)
        let result = try await call.value
        XCTAssertEqual(result.0, Data([1]))
        await fulfillment(of: [received], timeout: 5)
    }

    func testCancellationWithdrawsAnImageStillWaitingForItsFirstPermit() async throws {
        let clock = VirtualHostClock()
        let registry = HostRequestSchedulerRegistry(clock: clock, jitter: ScriptedHostJitter())
        let pluginID = UUID().uuidString
        let url = try XCTUnwrap(URL(string: "https://cdn.example.com/cancel-queued.jpg"))
        try await fillHostHistory(registry, pluginID: pluginID, url: url)
        PluginImageTransportTestURLProtocol.registerHandler(for: url) { _ in
            XCTFail("Cancelled queued image must not be sent")
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
        }
        let transport = pacedTransport(registry)
        let call = Task {
            try await transport.fetch(url: url, headers: nil, allowedOrigins: ["https://cdn.example.com"], pluginID: pluginID)
        }
        await clock.waitForSleeper()
        call.cancel()
        do {
            _ = try await call.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertEqual(registry.scheduler(for: pluginID).waitingCount(for: HostKey(url: url)!), 0)
    }

    func testAnotherPluginDoesNotWaitOnTheFirstPluginsImageHost() async throws {
        let clock = VirtualHostClock()
        let registry = HostRequestSchedulerRegistry(clock: clock, jitter: ScriptedHostJitter())
        let url = try XCTUnwrap(URL(string: "https://cdn.example.com/independent.jpg"))
        try await fillHostHistory(registry, pluginID: "busy", url: url)
        PluginImageTransportTestURLProtocol.registerHandler(for: url) { _ in
            XCTAssertEqual(clock.now().milliseconds, 0)
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data([2]))
        }
        let result = try await pacedTransport(registry).fetch(
            url: url, headers: nil, allowedOrigins: ["https://cdn.example.com"], pluginID: "other")
        XCTAssertEqual(result.0, Data([2]))
    }

    func testRedirectHopsTakeAnotherPermitBeforeReadingTheUserAgentAndFollowing() async throws {
        let clock = VirtualHostClock()
        let registry = HostRequestSchedulerRegistry(clock: clock, jitter: ScriptedHostJitter())
        let pluginID = UUID().uuidString
        let start = try XCTUnwrap(URL(string: "https://cdn.example.com/start-paced.jpg"))
        let end = try XCTUnwrap(URL(string: "https://cdn.example.com/end-paced.jpg"))
        try await fillHostHistory(registry, pluginID: pluginID, url: start, permits: 9)
        PluginImageTransportTestURLProtocol.registerHandler(for: start) { _ in
            XCTAssertEqual(clock.now().milliseconds, 0)
            return (HTTPURLResponse(
                url: start, statusCode: 302, httpVersion: nil, headerFields: ["Location": end.absoluteString])!, Data())
        }
        PluginImageTransportTestURLProtocol.registerHandler(for: end) { request in
            XCTAssertEqual(clock.now().milliseconds, 1_000)
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Host/1")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            return (HTTPURLResponse(url: end, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data([3]))
        }
        let transport = pacedTransport(registry)
        let call = Task {
            try await transport.fetch(
                url: start, headers: nil, allowedOrigins: ["https://cdn.example.com"], pluginID: pluginID)
        }
        await clock.waitForSleeper()
        XCTAssertEqual(registry.scheduler(for: pluginID).waitingCount(for: HostKey(url: end)!), 1)
        clock.advance(to: 1_000)
        let result = try await call.value
        XCTAssertEqual(result.0, Data([3]))
        XCTAssertEqual(result.1.url, end)
    }

    func testCancellationWithdrawsARedirectHopWaitingForItsPermit() async throws {
        let clock = VirtualHostClock()
        let registry = HostRequestSchedulerRegistry(clock: clock, jitter: ScriptedHostJitter())
        let pluginID = UUID().uuidString
        let start = try XCTUnwrap(URL(string: "https://cdn.example.com/start-cancel-hop.jpg"))
        let end = try XCTUnwrap(URL(string: "https://cdn.example.com/end-cancel-hop.jpg"))
        try await fillHostHistory(registry, pluginID: pluginID, url: start, permits: 9)
        PluginImageTransportTestURLProtocol.registerHandler(for: start) { _ in
            (HTTPURLResponse(
                url: start, statusCode: 302, httpVersion: nil, headerFields: ["Location": end.absoluteString])!, Data())
        }
        PluginImageTransportTestURLProtocol.registerHandler(for: end) { _ in
            XCTFail("Cancelled redirect hop must not be sent")
            return (HTTPURLResponse(url: end, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
        }
        let transport = pacedTransport(registry)
        let call = Task {
            try await transport.fetch(
                url: start, headers: nil, allowedOrigins: ["https://cdn.example.com"], pluginID: pluginID)
        }
        await clock.waitForSleeper()
        call.cancel()
        do {
            _ = try await call.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertEqual(registry.scheduler(for: pluginID).waitingCount(for: HostKey(url: end)!), 0)
    }

    func testQueuedImageRechecksRevokedAuthorityBeforeComputingItsUserAgent() async throws {
        let clock = VirtualHostClock()
        let registry = HostRequestSchedulerRegistry(clock: clock, jitter: ScriptedHostJitter())
        let pluginID = UUID().uuidString
        let url = try XCTUnwrap(URL(string: "https://cdn.example.com/revoked-queued.jpg"))
        try await fillHostHistory(registry, pluginID: pluginID, url: url)
        let contexts = PluginNetworkContexts(policy: NetworkPolicyCenter())
        let context = contexts.context(pluginID: pluginID, PluginNetworkOperation(purpose: .coverImage, operationID: UUID()))
        let authority = NetworkRequestAuthority(contexts: contexts, context: context)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PluginImageTransportTestURLProtocol.self]
        let transport = PluginImageTransport(
            configuration: configuration,
            userAgent: WebKitUserAgent(probe: {
                XCTFail("Revoked queued request must not compute the user agent")
                return "Host/1"
            }),
            schedulers: registry)
        PluginImageTransportTestURLProtocol.registerHandler(for: url) { _ in
            XCTFail("Revoked queued image must not be sent")
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
        }
        let call = Task {
            try await transport.fetch(
                url: url, headers: nil, allowedOrigins: ["https://cdn.example.com"], pluginID: pluginID, authority: authority)
        }
        await clock.waitForSleeper()
        contexts.replaceEpochs([:])
        clock.advance(to: 1_000)
        do {
            _ = try await call.value
            XCTFail("Expected revoked authority to refuse the queued image")
        } catch let outcome as HostNetworkPolicyOutcome {
            XCTAssertEqual(outcome, .sourceAuthorizationFailure)
        }
    }

    func testAnUnpacedImageRedirectObeysAPreviouslyDispatchedStrictWindow() async throws {
        let clock = VirtualHostClock()
        let registry = HostRequestSchedulerRegistry(clock: clock, jitter: ScriptedHostJitter())
        let pluginID = UUID().uuidString
        let start = try XCTUnwrap(URL(string: "https://cdn.example.com/prior-policy-start.jpg"))
        let end = try XCTUnwrap(URL(string: "https://cdn.example.com/prior-policy-end.jpg"))
        // One prior runner dispatch established a 2/1000ms window. The initial image consumes the second
        // permit, so its unpaced redirect must wait even though the hard 10/1000ms ceiling has room.
        _ = try await registry.scheduler(for: pluginID).enqueue(
            key: HostKey(url: start)!,
            pacing: HostPacingPolicy(permits: 2, windowMs: 1_000, minGapMs: 0, jitterMs: 0),
            maxWaitMs: nil).granted()
        PluginImageTransportTestURLProtocol.registerHandler(for: start) { _ in
            XCTAssertEqual(clock.now().milliseconds, 0)
            return (HTTPURLResponse(
                url: start, statusCode: 302, httpVersion: nil, headerFields: ["Location": end.absoluteString])!, Data())
        }
        PluginImageTransportTestURLProtocol.registerHandler(for: end) { _ in
            XCTAssertEqual(clock.now().milliseconds, 1_000)
            return (HTTPURLResponse(url: end, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data([4]))
        }
        let transport = pacedTransport(registry)
        let call = Task {
            try await transport.fetch(
                url: start, headers: nil, allowedOrigins: ["https://cdn.example.com"], pluginID: pluginID)
        }
        await clock.waitForSleeper()
        XCTAssertEqual(registry.scheduler(for: pluginID).waitingCount(for: HostKey(url: start)!), 1)
        clock.advance(to: 1_000)
        let result = try await call.value
        XCTAssertEqual(result.0, Data([4]))
    }
}

// MARK: - Test URLProtocol for Mocking Network

final class PluginImageTransportTestURLProtocol: URLProtocol, @unchecked Sendable {
    private struct PendingRoute: Sendable {
        let onStart: @Sendable () -> Void
        let onStop: @Sendable () -> Void
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [URL: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)] = [:]
    nonisolated(unsafe) private static var pendingRoutes: [URL: PendingRoute] = [:]

    private let routeLock = NSLock()
    private var activePendingRoute: PendingRoute?

    static func reset() {
        lock.lock()
        handlers.removeAll()
        pendingRoutes.removeAll()
        lock.unlock()
    }

    static func registerHandler(
        for url: URL,
        handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    ) {
        lock.lock()
        handlers[url] = handler
        lock.unlock()
    }

    static func registerPendingRoute(
        for url: URL,
        onStart: @escaping @Sendable () -> Void,
        onStop: @escaping @Sendable () -> Void
    ) {
        lock.lock()
        pendingRoutes[url] = PendingRoute(onStart: onStart, onStop: onStop)
        lock.unlock()
    }

    override static func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url else { return false }
        lock.lock()
        defer { lock.unlock() }
        return handlers[url] != nil || pendingRoutes[url] != nil
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        Self.lock.lock()
        let handler = Self.handlers[url]
        let pending = Self.pendingRoutes[url]
        Self.lock.unlock()

        if let pending = pending {
            routeLock.lock()
            activePendingRoute = pending
            routeLock.unlock()

            pending.onStart()
            // Intentionally leave request pending with no client callbacks
            return
        }

        if let handler = handler {
            do {
                let (response, data) = try handler(request)

                if (300...399).contains(response.statusCode),
                   let location = response.allHeaderFields["Location"] as? String,
                   let redirectURL = URL(string: location, relativeTo: url) {
                    var redirectRequest = URLRequest(url: redirectURL)
                    redirectRequest.httpMethod = "GET"
                    client?.urlProtocol(self, wasRedirectedTo: redirectRequest, redirectResponse: response)
                    return
                }

                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        } else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
        }
    }

    override func stopLoading() {
        routeLock.lock()
        let pending = activePendingRoute
        activePendingRoute = nil
        routeLock.unlock()

        pending?.onStop()
    }
}
