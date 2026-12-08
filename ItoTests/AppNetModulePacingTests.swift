import Foundation
import ito_runner
import Testing
@testable import Ito

/// Paced and profiled v3 calls through the real transport. A virtual clock decides every wait, so nothing here
/// sleeps: the test moves time to the moment the scheduler's timer is armed for and checks what happened then.
struct AppNetModulePacingTests {
    private static let allowance = AllowanceV3(transmissions: 6, rateLimitRetries: 2, challengeRecoveries: 0)

    private static func pacing(gap: UInt32 = 0, maxWait: UInt32 = 60_000) -> PacingV3 {
        PacingV3(permits: 10, windowMs: 1_000, minGapMs: gap, jitterMs: 0, maxQueueWaitMs: maxWait)
    }

    private static func request(
        _ url: String,
        method: String = "GET",
        headers: [String: String] = [:],
        kind: FetchKindV3 = .none,
        initiator: String? = nil,
        referrer: ReferrerPolicyV3 = .browserDefault,
        redirect: RedirectModeV3 = .followAny,
        pacing: PacingV3? = nil
    ) -> NetRequestV3 {
        NetRequestV3(
            request: NetRequest(url: url, method: method, headers: headers, body: nil),
            policy: RequestPolicyV3(
                fetchKind: kind, initiator: initiator, referrerPolicy: referrer, redirect: redirect, maxRedirects: 5,
                pacing: pacing, allowance: allowance))
    }

    // MARK: Capabilities

    @Test func theModuleAdvertisesPacingAndRequestProfiles() {
        let fixture = PacingFixture(sites: 1, routes: [:])
        let module = fixture.module(declaring: [.a])

        #expect(module.supportsPacing)
        #expect(module.supportsRequestProfiles)
    }

    // MARK: Batch order

    @Test func aBatchTakesItsPlacesInIndexOrderAndIsSentThatWay() async throws {
        let fixture = PacingFixture(sites: 1, routes: ["a/0": .ok("0"), "a/1": .ok("1"), "a/2": .ok("2")])
        let module = fixture.module(declaring: [.a])
        let pacing = Self.pacing(gap: 1_000)
        let requests = (0..<3).map { Self.request(fixture.url(.a, "/\($0)"), pacing: pacing) }
        let context = makeTestNetworkContext()

        let batch = Task { try await module.fetchBatch(requests: requests, context: context, onResult: { _, _ in }) }
        // Time moves only after the request before has been sent, so each one is stamped with its own turn.
        await fixture.waitUntilSent(1)
        await fixture.clock.advanceToNextSleeper()
        await fixture.waitUntilSent(2)
        await fixture.clock.advanceToNextSleeper()
        let results = try await batch.value

        #expect(fixture.sent.map(\.key) == ["a/0", "a/1", "a/2"])
        #expect(fixture.sent.map(\.atMs) == [0, 1_000, 2_000])
        let responses = try results.map { try $0.get() }
        #expect(responses.map(\.status) == [200, 200, 200])
        #expect(responses.map(\.meta.queueWaitMs) == [0, 1_000, 2_000])
    }

    @Test func aBatchReportsEachResultAsItEnds() async throws {
        let fixture = PacingFixture(sites: 1, routes: ["a/0": .ok("0"), "a/1": .ok("1")])
        let module = fixture.module(declaring: [.a])
        let pacing = Self.pacing(gap: 1_000)
        let requests = (0..<2).map { Self.request(fixture.url(.a, "/\($0)"), pacing: pacing) }
        let reported = ResultOrder()

        let batch = Task {
            try await module.fetchBatch(requests: requests, context: makeTestNetworkContext(), onResult: { index, _ in
                reported.append(index)
            })
        }
        await fixture.clock.advanceToNextSleeper()
        let results = try await batch.value

        #expect(results.count == 2)
        #expect(reported.values.sorted() == [0, 1])
    }

    @Test func aCancelledBatchDispatchesNoRequestThatWasStillWaiting() async throws {
        let fixture = PacingFixture(sites: 1, routes: ["a/0": .ok("0"), "a/1": .ok("1"), "a/2": .ok("2")])
        let module = fixture.module(declaring: [.a])
        let pacing = Self.pacing(gap: 1_000)
        let requests = (0..<3).map { Self.request(fixture.url(.a, "/\($0)"), pacing: pacing) }
        let context = makeTestNetworkContext()

        let batch = Task { try await module.fetchBatch(requests: requests, context: context, onResult: { _, _ in }) }
        await fixture.waitUntilSent(1)
        await fixture.clock.advanceToNextSleeper()  // the second request goes; the third is armed for 2000
        batch.cancel()
        let results = try await batch.value

        #expect(results.count == 3)
        #expect(fixture.sent.map(\.key).count <= 2)
        #expect(!fixture.sent.map(\.key).contains("a/2"))
        #expect(fixture.scheduler.waitingCount(for: HostKey(host: fixture.host(.a), port: 443)) == 0)
    }

    // MARK: Queue deadline

    @Test func aWaitBeyondTheBudgetIsQueueDeadlineWithTheTimeWaited() async throws {
        let fixture = PacingFixture(sites: 1, routes: ["a/0": .ok("0"), "a/1": .ok("1"), "a/2": .ok("2")])
        let module = fixture.module(declaring: [.a])
        let requests = [
            Self.request(fixture.url(.a, "/0"), pacing: Self.pacing(gap: 500)),
            Self.request(fixture.url(.a, "/1"), pacing: Self.pacing(gap: 500)),
            Self.request(fixture.url(.a, "/2"), pacing: Self.pacing(gap: 500, maxWait: 800))
        ]
        let context = makeTestNetworkContext()

        let batch = Task { try await module.fetchBatch(requests: requests, context: context, onResult: { _, _ in }) }
        await fixture.waitUntilSent(1)
        await fixture.clock.advanceToNextSleeper()
        let results = try await batch.value.map { try $0.get() }

        #expect(results[0].failure == nil)
        #expect(results[1].failure == nil)
        #expect(results[2].failure == .queueDeadline)
        #expect(results[2].meta.queueWaitMs == 500)
        #expect(results[2].finalURL.isEmpty)
        #expect(fixture.sent.map(\.key) == ["a/0", "a/1"])
    }

    // MARK: 429

    @Test func aRateLimitRetryTakesAnotherTurnInTheQueue() async throws {
        let fixture = PacingFixture(sites: 1, routes: [
            "a/limited": .sequence([.status(429, headers: ["Retry-After": "0"]), .ok("fine")])
        ])
        let module = fixture.module(declaring: [.a])
        let request = Self.request(fixture.url(.a, "/limited"), pacing: Self.pacing(gap: 1_000))
        let context = makeTestNetworkContext()

        let call = Task { try await module.fetch(request: request, context: context) }
        await fixture.clock.advanceToNextSleeper()
        let response = try await call.value

        #expect(response.failure == nil)
        #expect(response.status == 200)
        #expect(fixture.sent.map(\.atMs) == [0, 1_000])
        #expect(response.meta.transmissions == 2)
        #expect(response.meta.rateLimitRetriesUsed == 1)
        #expect(response.meta.queueWaitMs == 1_000)
    }

    // MARK: Redirects

    @Test func everyRedirectHopTakesAPermitOnItsOwnHost() async throws {
        let fixture = PacingFixture(sites: 2, routes: [
            "a/start": .redirect(to: "https://{b}/moved"),
            "b/moved": .redirect(to: "https://{a}/end"),
            "a/end": .ok("done")
        ])
        let module = fixture.module(declaring: [.a, .b])
        let request = Self.request(fixture.url(.a, "/start"), pacing: Self.pacing(gap: 1_000))
        let context = makeTestNetworkContext()

        let call = Task { try await module.fetch(request: request, context: context) }
        // The second host has no history, so it goes at once; coming back to the first has to wait out its gap.
        await fixture.clock.advanceToNextSleeper()
        let response = try await call.value

        #expect(response.failure == nil)
        #expect(response.finalURL == fixture.url(.a, "/end"))
        #expect(fixture.sent.map(\.key) == ["a/start", "b/moved", "a/end"])
        #expect(fixture.sent.map(\.atMs) == [0, 0, 1_000])
        #expect(response.meta.redirects == 2)
        #expect(response.meta.queueWaitMs == 1_000)
    }

    @Test func aRedirectHopThatCannotWaitFitsFailsWithQueueDeadline() async throws {
        let fixture = PacingFixture(sites: 1, routes: [
            "a/start": .redirect(to: "https://{a}/same"),
            "a/same": .ok("never")
        ])
        let module = fixture.module(declaring: [.a])
        let request = Self.request(fixture.url(.a, "/start"), pacing: Self.pacing(gap: 2_000, maxWait: 500))

        let response = try await module.fetch(request: request, context: makeTestNetworkContext())

        #expect(response.failure == .queueDeadline)
        #expect(response.finalURL.isEmpty)
        #expect(fixture.sent.map(\.key) == ["a/start"])
    }

    @Test func aCancelledCallWithAHopWaitingLeavesTheQueue() async throws {
        let fixture = PacingFixture(sites: 1, routes: [
            "a/start": .redirect(to: "https://{a}/same"),
            "a/same": .ok("never")
        ])
        let module = fixture.module(declaring: [.a])
        let request = Self.request(fixture.url(.a, "/start"), pacing: Self.pacing(gap: 1_000))
        let context = makeTestNetworkContext()

        let call = Task { try await module.fetch(request: request, context: context) }
        // The hop is queued once the clock has an armed timer; cancelling then must withdraw it.
        await fixture.clock.waitForSleeper()
        call.cancel()
        await #expect(throws: (any Error).self) { try await call.value }

        #expect(fixture.sent.map(\.key) == ["a/start"])
        #expect(fixture.scheduler.waitingCount(for: HostKey(host: fixture.host(.a), port: 443)) == 0)
    }

    // MARK: Headers

    @Test func aProfiledRequestCarriesTheHeadersOfItsKind() async throws {
        let fixture = PacingFixture(sites: 1, routes: ["a/api": .ok("{}")])
        let module = fixture.module(declaring: [.a])
        let initiator = fixture.url(.a, "/series/1?x=1#top")
        let request = Self.request(
            fixture.url(.a, "/api"), method: "POST", headers: ["accept": "application/json"],
            kind: .xhr, initiator: initiator)

        let response = try await module.fetch(request: request, context: makeTestNetworkContext())

        #expect(response.failure == nil)
        let headers = try #require(fixture.sent.first?.headers)
        #expect(headers["accept"] == "application/json")
        #expect(headers["sec-fetch-dest"] == "empty")
        #expect(headers["sec-fetch-mode"] == "cors")
        #expect(headers["sec-fetch-site"] == "same-origin")
        #expect(headers["origin"] == "https://\(fixture.host(.a))")
        #expect(headers["referer"] == fixture.url(.a, "/series/1?x=1"))
        #expect(!headers.keys.contains { $0.hasPrefix("sec-ch-") })
    }

    @Test func aRequestWithTheDefaultProfileIsSentAsThePluginBuiltIt() async throws {
        let fixture = PacingFixture(sites: 1, routes: ["a/plain": .ok("x")])
        let module = fixture.module(declaring: [.a])

        _ = try await module.fetch(
            request: Self.request(fixture.url(.a, "/plain"), method: "POST", headers: ["x-token": "t"]),
            context: makeTestNetworkContext())

        let headers = try #require(fixture.sent.first?.headers)
        #expect(headers["x-token"] == "t")
        #expect(headers["origin"] == nil)
        #expect(headers["referer"] == nil)
        #expect(headers["accept"] == nil)
        #expect(headers["sec-fetch-mode"] == nil)
    }

    @Test func aRedirectRecomputesTheRefererForTheNewTarget() async throws {
        let fixture = PacingFixture(sites: 2, routes: [
            "a/start": .redirect(to: "https://{b}/landing"),
            "b/landing": .ok("page")
        ])
        let module = fixture.module(declaring: [.a, .b])
        let request = Self.request(
            fixture.url(.a, "/start"), kind: .document, initiator: fixture.url(.a, "/page"))

        let response = try await module.fetch(request: request, context: makeTestNetworkContext())

        #expect(response.failure == nil)
        let first = try #require(fixture.sent.first?.headers)
        let second = try #require(fixture.sent.last?.headers)
        #expect(first["referer"] == fixture.url(.a, "/page"))
        #expect(first["sec-fetch-site"] == "same-origin")
        #expect(second["referer"] == fixture.url(.a, "/"))
        #expect(second["sec-fetch-site"] == "cross-site")
    }

    @Test func anInitiatorOutsideTheDeclaredSiteIsInvalid() async throws {
        let fixture = PacingFixture(sites: 2, routes: ["a/api": .ok("never")])
        let module = fixture.module(declaring: [.a])

        for initiator in [fixture.url(.b, "/page"), "http://\(fixture.host(.a))/page", "not a url"] {
            let response = try await module.fetch(
                request: Self.request(fixture.url(.a, "/api"), kind: .xhr, initiator: initiator),
                context: makeTestNetworkContext())
            #expect(response.failure == .invalidRequest)
        }
        #expect(fixture.sent.isEmpty)
    }

    @Test(arguments: [
        PacingV3(permits: 0, windowMs: 1_000, minGapMs: 0, jitterMs: 0, maxQueueWaitMs: 0),
        PacingV3(permits: 11, windowMs: 1_000, minGapMs: 0, jitterMs: 0, maxQueueWaitMs: 0),
        PacingV3(permits: 1, windowMs: 99, minGapMs: 0, jitterMs: 0, maxQueueWaitMs: 0),
        PacingV3(permits: 1, windowMs: 60_001, minGapMs: 0, jitterMs: 0, maxQueueWaitMs: 0),
        PacingV3(permits: 1, windowMs: 1_000, minGapMs: 60_001, jitterMs: 0, maxQueueWaitMs: 0),
        PacingV3(permits: 1, windowMs: 1_000, minGapMs: 0, jitterMs: 60_001, maxQueueWaitMs: 0),
        PacingV3(permits: 1, windowMs: 1_000, minGapMs: 0, jitterMs: 0, maxQueueWaitMs: 60_001)
    ])
    func pacingOutsideTheLimitsIsInvalid(_ pacing: PacingV3) async throws {
        let fixture = PacingFixture(sites: 1, routes: ["a/api": .ok("never")])
        let module = fixture.module(declaring: [.a])

        let response = try await module.fetch(
            request: Self.request(fixture.url(.a, "/api"), pacing: pacing), context: makeTestNetworkContext())

        #expect(response.failure == .invalidRequest)
        #expect(fixture.sent.isEmpty)
    }
}

nonisolated private final class ResultOrder: @unchecked Sendable {
    private let lock = NSLock()
    private var order: [Int] = []
    func append(_ index: Int) { lock.withLock { order.append(index) } }
    var values: [Int] { lock.withLock { order } }
}

// MARK: - URLProtocol fixture

nonisolated private enum PacingSite: Int { case a = 0, b = 1 }

nonisolated private struct SentRequest: Sendable {
    let key: String
    let atMs: Int64
    /// Header names are lowercased.
    let headers: [String: String]
}

/// Hosts with scripted routes served by `PacingProtocol`, a virtual clock and a scheduler on it.
nonisolated private final class PacingFixture: @unchecked Sendable {
    nonisolated enum Reply {
        case ok(String)
        case status(Int, headers: [String: String] = [:])
        case redirect(to: String)
        case sequence([Reply])
    }

    let clock = VirtualHostClock()
    let scheduler: HostRequestScheduler
    let routes: [String: Reply]
    private let id = UUID().uuidString.lowercased()
    private let lock = NSLock()
    private var served: [String: Int] = [:]
    private var log: [SentRequest] = []
    private var sentWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private let hosts: [String]

    init(sites: Int, routes: [String: Reply]) {
        hosts = (0..<sites).map { "pace-\($0)-\(UUID().uuidString.lowercased()).example.invalid" }
        self.routes = routes
        scheduler = HostRequestScheduler(clock: clock, jitter: ScriptedHostJitter())
        for host in hosts { PacingProtocol.register(self, host: host) }
    }

    deinit { for host in hosts { PacingProtocol.unregister(host: host) } }

    func host(_ site: PacingSite) -> String { hosts[site.rawValue] }
    func url(_ site: PacingSite, _ path: String) -> String { "https://\(host(site))\(path)" }

    var sent: [SentRequest] { lock.withLock { log } }

    /// Waits until the server has seen `count` requests.
    func waitUntilSent(_ count: Int) async {
        await withCheckedContinuation { continuation in
            if parkUntilSent(count, continuation) { continuation.resume() }
        }
    }

    private func parkUntilSent(_ count: Int, _ continuation: CheckedContinuation<Void, Never>) -> Bool {
        lock.withLock {
            if log.count >= count { return true }
            sentWaiters.append((count, continuation))
            return false
        }
    }

    func module(declaring declared: [PacingSite]) -> AppNetModule {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PacingProtocol.self]
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return AppNetModule(
            configuration: config,
            cloudflare: PacingCloudflare(),
            retryLogger: PacingSilentLogger(),
            pluginID: "pacing.test.\(id)",
            cookieJar: PluginCookieJar(keychain: InMemoryPluginSecretKeychain()),
            sleep: { _ in },
            declaredSites: .fixed(Set(declared.compactMap { AppNetModule.siteOrigin(of: URL(string: url($0, "/"))!) })),
            scheduler: scheduler)
    }

    private func expand(_ target: String) -> String {
        var result = target
        for (index, host) in hosts.enumerated() {
            result = result.replacingOccurrences(of: index == 0 ? "{a}" : "{b}", with: host)
        }
        return result
    }

    func answer(for request: URLRequest) -> (status: Int, headers: [String: String])? {
        guard let url = request.url, let host = url.host, let index = hosts.firstIndex(of: host) else { return nil }
        let key = "\(index == 0 ? "a" : "b")\(url.path)"
        let headers = Dictionary(
            uniqueKeysWithValues: (request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) })
        var ready: [CheckedContinuation<Void, Never>] = []
        defer { ready.forEach { $0.resume() } }
        return lock.withLock {
            log.append(SentRequest(key: key, atMs: clock.now().milliseconds, headers: headers))
            let reached = sentWaiters.filter { $0.count <= log.count }
            sentWaiters.removeAll { $0.count <= log.count }
            ready = reached.map(\.continuation)
            guard var reply = routes[key] else { return (404, [:]) }
            if case .sequence(let steps) = reply {
                let position = served[key, default: 0]
                served[key] = position + 1
                reply = steps[min(position, steps.count - 1)]
            }
            switch reply {
            case .ok: return (200, [:])
            case .status(let code, let headers): return (code, headers)
            case .redirect(let target): return (302, ["Location": expand(target)])
            case .sequence: return (500, [:])
            }
        }
    }

    func body(for request: URLRequest) -> Data {
        guard let url = request.url, let host = url.host, let index = hosts.firstIndex(of: host),
              case .ok(let text)? = routes["\(index == 0 ? "a" : "b")\(url.path)"] else { return Data() }
        return Data(text.utf8)
    }
}

nonisolated private struct PacingCloudflare: AppNetCloudflareHandling {
    nonisolated func cachedUserAgent(for host: String) async throws -> String { "" }
    nonisolated func resolveChallenge(
        for url: URL, authority: NetworkRequestAuthority?
    ) async throws -> AppNetCloudflareResolution {
        AppNetCloudflareResolution(userAgent: "", cookies: [])
    }
}

nonisolated private struct PacingSilentLogger: AppNetRetryLogging {
    nonisolated func log(_ event: AppNetRetryEvent) {}
}

nonisolated private class PacingProtocol: URLProtocol {
    private final class WeakFixture {
        weak var value: PacingFixture?
        init(_ value: PacingFixture) { self.value = value }
    }
    nonisolated(unsafe) private static var fixtures: [String: WeakFixture] = [:]
    private static let lock = NSLock()

    nonisolated static func register(_ fixture: PacingFixture, host: String) {
        lock.withLock { fixtures[host] = WeakFixture(fixture) }
    }

    nonisolated static func unregister(host: String) {
        lock.withLock { fixtures[host] = nil }
    }

    nonisolated private static func fixture(for request: URLRequest) -> PacingFixture? {
        request.url?.host.flatMap { host in lock.withLock { fixtures[host]?.value } }
    }

    nonisolated override class func canInit(with request: URLRequest) -> Bool { fixture(for: request) != nil }
    nonisolated override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    nonisolated override func stopLoading() {}

    nonisolated override func startLoading() {
        guard let url = request.url, let fixture = Self.fixture(for: request),
              let answer = fixture.answer(for: request),
              let response = HTTPURLResponse(
                url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        if answer.status == 302, let location = answer.headers["Location"], let target = URL(string: location) {
            var next = URLRequest(url: target)
            next.allHTTPHeaderFields = request.allHTTPHeaderFields
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: fixture.body(for: request))
        client?.urlProtocolDidFinishLoading(self)
    }
}
