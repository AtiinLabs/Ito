import Security
import XCTest
@testable import Ito

@MainActor
final class OpenSubtitlesSessionTests: XCTestCase {
    private func loginRoutes(_ token: String = "tok-1") -> [String: [OSRoute]] {
        ["POST /api/v1/login": [.json(200, #"{"token":"\#(token)"}"#)]]
    }

    func testStoredAccountLogsInOnceAndReusesToken() async throws {
        let h = osMakeHarness(routes: loginRoutes())
        try await osSeedAccount(h.store)
        let first = await h.session.bearerToken()
        let second = await h.session.bearerToken()
        XCTAssertEqual(first, "tok-1")
        XCTAssertEqual(second, "tok-1")
        XCTAssertEqual(h.transport.requests.count, 1)
    }

    func testLoginSendsStoredAccountSecretsWithoutBearer() async throws {
        let h = osMakeHarness(routes: loginRoutes())
        try await osSeedAccount(h.store)
        _ = await h.session.bearerToken()
        let login = try XCTUnwrap(h.transport.requests.first)
        XCTAssertEqual(login.httpMethod, "POST")
        XCTAssertNil(login.value(forHTTPHeaderField: "Authorization"))
        let body = try XCTUnwrap(login.httpBody)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
        XCTAssertEqual(fields, ["username": "user", "password": "pass"])
    }

    func testTokenIsStaleExactlyAtItsExpiry() async throws {
        let h = osMakeHarness(routes: loginRoutes())
        try await osSeedAccount(h.store)
        _ = await h.session.bearerToken()
        h.clock.advance(by: OpenSubtitlesSession.tokenLifetime - 1)
        _ = await h.session.bearerToken()
        XCTAssertEqual(h.transport.requests.count, 1)
        h.clock.advance(by: 1)
        _ = await h.session.bearerToken()
        XCTAssertEqual(h.transport.requests.count, 2)
    }

    func testLoginAttemptsAreSpacedOneSecondApart() async throws {
        let h = osMakeHarness(routes: loginRoutes())
        try await osSeedAccount(h.store)
        _ = await h.session.bearerToken()
        await h.session.logout()

        h.clock.advance(by: 0.5)
        let refused = await h.session.bearerToken()
        XCTAssertNil(refused)
        XCTAssertEqual(h.transport.requests.count, 1)

        h.clock.advance(by: 0.5)
        let allowed = await h.session.bearerToken()
        XCTAssertEqual(allowed, "tok-1")
        XCTAssertEqual(h.transport.requests.count, 2)
    }

    func testRejectedLoginIsNotCached() async throws {
        let routes: [String: [OSRoute]] = [
            "POST /api/v1/login": [.json(401, #"{}"#), .json(200, #"{"token":"tok-2"}"#)]
        ]
        let h = osMakeHarness(routes: routes)
        try await osSeedAccount(h.store)
        let rejected = await h.session.bearerToken()
        XCTAssertNil(rejected)

        h.clock.advance(by: 1)
        let retried = await h.session.bearerToken()
        XCTAssertEqual(retried, "tok-2")
        XCTAssertEqual(h.transport.requests.count, 2)
    }

    func testDiscardingAnOldTokenKeepsTheCurrentOne() async throws {
        let h = osMakeHarness(routes: loginRoutes())
        try await osSeedAccount(h.store)
        _ = await h.session.bearerToken()
        await h.session.discardToken("stale-token")
        let current = await h.session.bearerToken()
        XCTAssertEqual(current, "tok-1")
        XCTAssertEqual(h.transport.requests.count, 1)
    }

    func testNoStoredAccountMeansAnonymousWithoutLogin() async throws {
        let h = osMakeHarness(routes: loginRoutes())
        let token = await h.session.bearerToken()
        XCTAssertNil(token)
        XCTAssertTrue(h.transport.requests.isEmpty)
    }

    func testUnreadableKeychainMeansAnonymousWithoutLogin() async throws {
        let h = osMakeHarness(routes: loginRoutes())
        try await osSeedAccount(h.store)
        h.keychain.failReads(with: errSecAuthFailed)
        let token = await h.session.bearerToken()
        XCTAssertNil(token)
        XCTAssertTrue(h.transport.requests.isEmpty)
    }

    func testOverlappingBearerCallsShareOneLogin() async throws {
        let h = osMakeHarness(routes: loginRoutes())
        try await osSeedAccount(h.store)
        async let first = h.session.bearerToken()
        async let second = h.session.bearerToken()
        let tokens = await [first, second]
        XCTAssertEqual(tokens, ["tok-1", "tok-1"])
        XCTAssertEqual(h.transport.requests.count, 1)
    }

    func testAPIRequestRequiresAppKey() throws {
        let h = osMakeHarness(appKey: "")
        do {
            _ = try h.session.apiRequest("subtitles", bearer: nil)
            XCTFail("expected notConfigured")
        } catch {
            XCTAssertEqual(error as? SubtitleProviderError, SubtitleProviderError.notConfigured)
        }
    }

    func testAPIRequestSetsKeyAndOptionalBearer() throws {
        let h = osMakeHarness()
        let anonymous = try h.session.apiRequest("subtitles", bearer: nil)
        XCTAssertEqual(anonymous.url?.host, "api.opensubtitles.com")
        XCTAssertEqual(anonymous.url?.path, osSearchPath)
        XCTAssertEqual(anonymous.value(forHTTPHeaderField: "Api-Key"), "test-key")
        XCTAssertNil(anonymous.value(forHTTPHeaderField: "Authorization"))

        let signedIn = try h.session.apiRequest("subtitles", bearer: "t")
        XCTAssertEqual(signedIn.value(forHTTPHeaderField: "Authorization"), "Bearer t")
        XCTAssertTrue(signedIn.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("Ito v") == true)
    }

    func testRemovingStoredAccountSecretsDropsTokenWithoutRequest() async throws {
        let h = osMakeHarness(routes: loginRoutes())
        try await osSeedAccount(h.store)
        let signedIn = await h.session.bearerToken()
        XCTAssertEqual(signedIn, "tok-1")

        try await h.store.removeAccountSecret(.openSubtitlesUsername)
        try await h.store.removeAccountSecret(.openSubtitlesPassword)
        let afterRemoval = await h.session.bearerToken()
        XCTAssertNil(afterRemoval)
        XCTAssertEqual(h.transport.requests.count, 1)
    }

    func testChangingStoredUsernameSignsInAgainInsteadOfReusingToken() async throws {
        let h = osMakeHarness(routes: [
            "POST /api/v1/login": [.json(200, #"{"token":"tok-1"}"#), .json(200, #"{"token":"tok-2"}"#)]
        ])
        try await osSeedAccount(h.store)
        let first = await h.session.bearerToken()
        XCTAssertEqual(first, "tok-1")

        try await h.store.setAccountSecret("other", for: .openSubtitlesUsername)
        h.clock.advance(by: 1)
        let second = await h.session.bearerToken()
        XCTAssertEqual(second, "tok-2")

        let requests = h.transport.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.last?.httpMethod, "POST")
        XCTAssertEqual(requests.last?.url?.path, osLoginPath)
        let body = try XCTUnwrap(requests.last?.httpBody)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
        XCTAssertEqual(fields, ["username": "other", "password": "pass"])
    }
}
