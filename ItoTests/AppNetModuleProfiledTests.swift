import Foundation
import ito_runner
import Testing
@testable import Ito

/// The native net v3 transport: the final URL of the response that arrived, redirect modes, and the call's
/// allowance. Requests run through a URLProtocol fixture, so redirects, cookies and retries are real URLSession
/// behaviour; nothing here waits on a clock.
struct AppNetModuleProfiledTests {
    private static let allowance = AllowanceV3(transmissions: 6, rateLimitRetries: 2, challengeRecoveries: 1)

    private static func policy(
        _ redirect: RedirectModeV3, hops: UInt8 = 5, allowance: AllowanceV3 = AppNetModuleProfiledTests.allowance
    ) -> RequestPolicyV3 {
        RequestPolicyV3(redirect: redirect, maxRedirects: hops, allowance: allowance)
    }

    private static func request(
        _ url: String, method: String = "GET", policy: RequestPolicyV3
    ) -> NetRequestV3 {
        NetRequestV3(request: NetRequest(url: url, method: method, headers: [:], body: nil), policy: policy)
    }

    // MARK: Final URL and redirect modes

    @Test func finalURLIsTheLastResponseOfAMultiHopChain() async throws {
        let fixture = Fixture(sites: 2, routes: [
            "a/start": .redirect(to: "https://{b}/moved"),
            "b/moved": .redirect(to: "https://{b}/home?x=1"),
            "b/home": .ok("page")
        ])
        let module = fixture.module(declaring: [.a, .b])

        let response = try await module.fetch(
            request: Self.request(fixture.url(.a, "/start"), policy: Self.policy(.followWithinSite)),
            context: makeTestNetworkContext())

        #expect(response.failure == nil)
        #expect(response.status == 200)
        #expect(response.body == Array("page".utf8))
        #expect(response.finalURL == fixture.url(.b, "/home?x=1"))
        #expect(response.meta.redirects == 2)
        #expect(response.meta.transmissions == 1)
    }

    @Test func refuseModeReturnsTheRedirectResponseItself() async throws {
        let fixture = Fixture(sites: 2, routes: [
            "a/start": .redirect(to: "https://{b}/moved"),
            "b/moved": .ok("never")
        ])
        let module = fixture.module(declaring: [.a, .b])

        let response = try await module.fetch(
            request: Self.request(fixture.url(.a, "/start"), policy: Self.policy(.refuse)),
            context: makeTestNetworkContext())

        #expect(response.failure == nil)
        #expect(response.status == 302)
        #expect(response.headers["Location"] == fixture.url(.b, "/moved"))
        #expect(response.finalURL == fixture.url(.a, "/start"))
        #expect(response.meta.redirects == 0)
        #expect(fixture.requestedPaths == ["a/start"])
    }

    @Test func followWithinSiteRefusesACrossSiteHopAndReturnsNoURL() async throws {
        let fixture = Fixture(sites: 2, routes: [
            "a/start": .redirect(to: "https://{b}/elsewhere"),
            "b/elsewhere": .ok("never")
        ])
        let module = fixture.module(declaring: [.a])

        let response = try await module.fetch(
            request: Self.request(fixture.url(.a, "/start"), policy: Self.policy(.followWithinSite)),
            context: makeTestNetworkContext())

        #expect(response.failure == .redirectRefused)
        #expect(response.finalURL.isEmpty)
        #expect(response.status == 0)
        #expect(response.body.isEmpty)
        #expect(fixture.requestedPaths == ["a/start"])
    }

    @Test func followWithinSiteWithoutDeclaredSitesFollowsNothing() async throws {
        let fixture = Fixture(sites: 1, routes: [
            "a/start": .redirect(to: "https://{a}/same"),
            "a/same": .ok("never")
        ])
        let module = fixture.module(declaring: [])

        let response = try await module.fetch(
            request: Self.request(fixture.url(.a, "/start"), policy: Self.policy(.followWithinSite)),
            context: makeTestNetworkContext())

        #expect(response.failure == .redirectRefused)
        #expect(fixture.requestedPaths == ["a/start"])
    }

    @Test(arguments: [RedirectModeV3.followWithinSite, RedirectModeV3.followAny])
    func aRedirectCarryingUserInfoIsRefused(_ mode: RedirectModeV3) async throws {
        let fixture = Fixture(sites: 1, routes: [
            "a/start": .redirect(to: "https://user:secret@{a}/same"),
            "a/same": .ok("never")
        ])
        let module = fixture.module(declaring: [.a])

        let response = try await module.fetch(
            request: Self.request(fixture.url(.a, "/start"), policy: Self.policy(mode)),
            context: makeTestNetworkContext())

        #expect(response.failure == .redirectRefused)
        #expect(response.finalURL.isEmpty)
        #expect(fixture.requestedPaths == ["a/start"])
    }

    @Test func followWithinSiteRefusesADowngradeToHTTP() async throws {
        let fixture = Fixture(sites: 1, routes: [
            "a/start": .redirect(to: "http://{a}/plain"),
            "a/plain": .ok("never")
        ])
        let module = fixture.module(declaring: [.a])

        let response = try await module.fetch(
            request: Self.request(fixture.url(.a, "/start"), policy: Self.policy(.followWithinSite)),
            context: makeTestNetworkContext())

        #expect(response.failure == .redirectRefused)
        #expect(fixture.requestedPaths == ["a/start"])
    }

    @Test func followAnyReachesAnotherSite() async throws {
        let fixture = Fixture(sites: 2, routes: [
            "a/start": .redirect(to: "https://{b}/there"),
            "b/there": .ok("arrived")
        ])
        let module = fixture.module(declaring: [])

        let response = try await module.fetch(
            request: Self.request(fixture.url(.a, "/start"), policy: Self.policy(.followAny)),
            context: makeTestNetworkContext())

        #expect(response.failure == nil)
        #expect(response.finalURL == fixture.url(.b, "/there"))
    }

    @Test func theHopCapRefusesTheFirstRedirectBeyondIt() async throws {
        let fixture = Fixture(sites: 1, routes: [
            "a/0": .redirect(to: "https://{a}/1"),
            "a/1": .redirect(to: "https://{a}/2"),
            "a/2": .redirect(to: "https://{a}/3"),
            "a/3": .ok("too far")
        ])
        let module = fixture.module(declaring: [.a])

        let capped = try await module.fetch(
            request: Self.request(fixture.url(.a, "/0"), policy: Self.policy(.followWithinSite, hops: 2)),
            context: makeTestNetworkContext())
        #expect(capped.failure == .redirectRefused)
        #expect(capped.finalURL.isEmpty)
        #expect(capped.meta.redirects == 2)
        #expect(fixture.requestedPaths == ["a/0", "a/1", "a/2"])

        let exact = try await module.fetch(
            request: Self.request(fixture.url(.a, "/0"), policy: Self.policy(.followWithinSite, hops: 3)),
            context: makeTestNetworkContext())
        #expect(exact.failure == nil)
        #expect(exact.finalURL == fixture.url(.a, "/3"))
        #expect(exact.meta.redirects == 3)
    }

    @Test func zeroHopsRefusesAnyRedirectInAFollowingMode() async throws {
        let fixture = Fixture(sites: 1, routes: [
            "a/start": .redirect(to: "https://{a}/same"),
            "a/same": .ok("never")
        ])
        let module = fixture.module(declaring: [.a])

        let response = try await module.fetch(
            request: Self.request(fixture.url(.a, "/start"), policy: Self.policy(.followWithinSite, hops: 0)),
            context: makeTestNetworkContext())

        #expect(response.failure == .redirectRefused)
        #expect(fixture.requestedPaths == ["a/start"])
    }

    @Test func eachHopKeepsItsOwnSetCookieForTheNextRequest() async throws {
        let fixture = Fixture(sites: 1, routes: [
            "a/0": .redirect(to: "https://{a}/1", headers: ["Set-Cookie": "first=1; Path=/"]),
            "a/1": .redirect(to: "https://{a}/2", headers: ["Set-Cookie": "second=2; Path=/"]),
            "a/2": .ok("done")
        ])
        let module = fixture.module(declaring: [.a])

        let response = try await module.fetch(
            request: Self.request(fixture.url(.a, "/0"), policy: Self.policy(.followWithinSite)),
            context: makeTestNetworkContext())

        #expect(response.finalURL == fixture.url(.a, "/2"))
        let cookies = fixture.cookieHeaders
        #expect(cookies["a/1"]?.contains("first=1") == true)
        #expect(cookies["a/2"]?.contains("first=1") == true)
        #expect(cookies["a/2"]?.contains("second=2") == true)
    }

    // MARK: Allowance

    @Test func rateLimitRetriesStopAtTheAllowanceAndReportWhatWasSpent() async throws {
        let fixture = Fixture(sites: 1, routes: [
            "a/limited": .sequence([
                .status(429, headers: ["Retry-After": "0"]),
                .status(429, headers: ["Retry-After": "0"]),
                .ok("never")
            ])
        ])
        let module = fixture.module(declaring: [.a])
        let allowance = AllowanceV3(transmissions: 6, rateLimitRetries: 1, challengeRecoveries: 0)

        let response = try await module.fetch(
            request: Self.request(fixture.url(.a, "/limited"), policy: Self.policy(.followWithinSite, allowance: allowance)),
            context: makeTestNetworkContext())

        #expect(response.status == 429)
        #expect(response.failure == nil)
        #expect(response.meta.transmissions == 2)
        #expect(response.meta.rateLimitRetriesUsed == 1)
        #expect(fixture.requestedPaths == ["a/limited", "a/limited"])
    }

    @Test func theTransmissionAllowanceBoundsRetriesToo() async throws {
        let fixture = Fixture(sites: 1, routes: [
            "a/limited": .sequence([
                .status(429, headers: ["Retry-After": "0"]),
                .status(429, headers: ["Retry-After": "0"]),
                .ok("never")
            ])
        ])
        let module = fixture.module(declaring: [.a])
        let allowance = AllowanceV3(transmissions: 1, rateLimitRetries: 2, challengeRecoveries: 0)

        let response = try await module.fetch(
            request: Self.request(fixture.url(.a, "/limited"), policy: Self.policy(.followWithinSite, allowance: allowance)),
            context: makeTestNetworkContext())

        #expect(response.status == 429)
        #expect(response.meta.transmissions == 1)
        #expect(response.meta.rateLimitRetriesUsed == 0)
        #expect(fixture.requestedPaths.count == 1)
    }

    @Test func aChallengeIsRecoveredOnlyWithinTheAllowance() async throws {
        let challenge = Fixture.Reply.status(403, headers: ["cf-mitigated": "challenge"])

        let denied = Fixture(sites: 1, routes: ["a/page": .sequence([challenge, .ok("cleared")])])
        let deniedModule = denied.module(declaring: [.a])
        let withoutRecovery = AllowanceV3(transmissions: 6, rateLimitRetries: 0, challengeRecoveries: 0)
        let first = try await deniedModule.fetch(
            request: Self.request(denied.url(.a, "/page"), policy: Self.policy(.followWithinSite, allowance: withoutRecovery)),
            context: makeTestNetworkContext())
        #expect(first.status == 403)
        #expect(first.meta.challengeRecoveriesUsed == 0)
        #expect(denied.cloudflare.solves == 0)

        let allowed = Fixture(sites: 1, routes: ["a/page": .sequence([challenge, .ok("cleared")])])
        let allowedModule = allowed.module(declaring: [.a])
        let withRecovery = AllowanceV3(transmissions: 6, rateLimitRetries: 0, challengeRecoveries: 1)
        let second = try await allowedModule.fetch(
            request: Self.request(allowed.url(.a, "/page"), policy: Self.policy(.followWithinSite, allowance: withRecovery)),
            context: makeTestNetworkContext())
        #expect(second.status == 200)
        #expect(second.meta.transmissions == 2)
        #expect(second.meta.challengeRecoveriesUsed == 1)
        #expect(allowed.cloudflare.solves == 1)
    }

    @Test func aChallengeOnAnUnsafeMethodIsNeverReplayed() async throws {
        let fixture = Fixture(sites: 1, routes: [
            "a/post": .sequence([.status(403, headers: ["cf-mitigated": "challenge"]), .ok("never")])
        ])
        let module = fixture.module(declaring: [.a])

        let response = try await module.fetch(
            request: Self.request(fixture.url(.a, "/post"), method: "POST", policy: Self.policy(.followWithinSite)),
            context: makeTestNetworkContext())

        #expect(response.status == 403)
        #expect(response.meta.transmissions == 1)
        #expect(fixture.cloudflare.solves == 0)
        #expect(fixture.requestedPaths == ["a/post"])
    }

    // MARK: Fail closed

    @Test func pacingAndRequestProfilesAreRefusedBeforeAnythingIsSent() async throws {
        let fixture = Fixture(sites: 1, routes: ["a/page": .ok("never")])
        let module = fixture.module(declaring: [.a])
        let url = fixture.url(.a, "/page")
        let pacing = PacingV3(permits: 1, windowMs: 1_000, minGapMs: 0, jitterMs: 0, maxQueueWaitMs: 1_000)

        let cases: [(RequestPolicyV3, NetFailureV3)] = [
            (RequestPolicyV3(redirect: .refuse, maxRedirects: 0, pacing: pacing, allowance: Self.allowance), .pacingUnavailable),
            (RequestPolicyV3(fetchKind: .script, redirect: .refuse, maxRedirects: 0, allowance: Self.allowance), .invalidRequest),
            (RequestPolicyV3(initiator: url, redirect: .refuse, maxRedirects: 0, allowance: Self.allowance), .invalidRequest),
            (RequestPolicyV3(referrerPolicy: .noReferrer, redirect: .refuse, maxRedirects: 0, allowance: Self.allowance), .invalidRequest),
            (Self.policy(.refuse, hops: 11), .invalidRequest),
            (Self.policy(.refuse, allowance: AllowanceV3(transmissions: 7, rateLimitRetries: 0, challengeRecoveries: 0)), .invalidRequest),
            (Self.policy(.refuse, allowance: AllowanceV3(transmissions: 1, rateLimitRetries: 3, challengeRecoveries: 0)), .invalidRequest),
            (Self.policy(.refuse, allowance: AllowanceV3(transmissions: 1, rateLimitRetries: 0, challengeRecoveries: 2)), .invalidRequest),
            (Self.policy(.refuse, allowance: AllowanceV3(transmissions: 0, rateLimitRetries: 0, challengeRecoveries: 0)), .budgetExhausted)
        ]
        for (policy, expected) in cases {
            let response = try await module.fetch(
                request: Self.request(url, policy: policy), context: makeTestNetworkContext())
            #expect(response.failure == expected)
            #expect(response.finalURL.isEmpty)
        }
        #expect(fixture.requestedPaths.isEmpty)
    }

    @Test func aRequestURLWithUserInfoOrAnotherSchemeIsInvalid() async throws {
        let fixture = Fixture(sites: 1, routes: ["a/page": .ok("never")])
        let module = fixture.module(declaring: [.a])

        for url in ["https://user:secret@\(fixture.host(.a))/page", "ftp://\(fixture.host(.a))/page", "not a url"] {
            let response = try await module.fetch(
                request: Self.request(url, policy: Self.policy(.followWithinSite)), context: makeTestNetworkContext())
            #expect(response.failure == .invalidRequest)
            #expect(response.finalURL.isEmpty)
        }
        #expect(fixture.requestedPaths.isEmpty)
    }

    @Test func theOriginalFetchStillFollowsAnyRedirect() async throws {
        let fixture = Fixture(sites: 2, routes: [
            "a/start": .redirect(to: "https://{b}/there"),
            "b/there": .ok("arrived")
        ])
        let module = fixture.module(declaring: [])

        let response = try await module.fetch(
            request: NetRequest(url: fixture.url(.a, "/start"), method: "GET", headers: [:], body: nil),
            context: makeTestNetworkContext())

        #expect(response.status == 200)
        #expect(response.body == Array("arrived".utf8))
    }

    @Test func declaredSitesComeFromAnHTTPSWebsiteWithoutCredentials() {
        #expect(AppNetModule.siteOrigins(declaredBy: "https://Example.TEST/path?q=1") == ["https://example.test"])
        #expect(AppNetModule.siteOrigins(declaredBy: "https://example.test:8443/") == ["https://example.test:8443"])
        #expect(AppNetModule.siteOrigins(declaredBy: "https://example.test:443/") == ["https://example.test"])
        #expect(AppNetModule.siteOrigins(declaredBy: "http://example.test/").isEmpty)
        #expect(AppNetModule.siteOrigins(declaredBy: "https://user@example.test/").isEmpty)
        #expect(AppNetModule.siteOrigins(declaredBy: nil).isEmpty)
    }

    // MARK: Download wrapper

    @Test func theDownloadWrapperAdmitsAndRecordsV3LikeV1() async throws {
        let inner = ProfiledStub()
        let path = ManualNetworkPathObserver(initial: NetworkPathSnapshot(status: .satisfied, isExpensive: true))
        let recorder = DownloadPolicyRecorder()
        let net = DownloadNetModule(
            inner: inner,
            gate: NetworkPathAdmissionGate(observer: path, policy: NetworkPolicyCenter()),
            recorder: recorder)
        let request = Self.request("https://api.test/chapters", policy: Self.policy(.refuse))

        await #expect(throws: HostNetworkPolicyOutcome.deferred(.expensivePath)) {
            try await net.fetch(request: request, context: makeTestNetworkContext())
        }
        path.set(NetworkPathSnapshot(status: .satisfied))
        await #expect(throws: HostNetworkPolicyOutcome.deferred(.expensivePath)) {
            try await net.fetch(request: request, context: makeTestNetworkContext())
        }
        #expect(inner.calls == 0)
        #expect(recorder.firstDenial == .deferred(.expensivePath))
    }

    @Test func theDownloadWrapperPassesAnAdmittedV3RequestThrough() async throws {
        let inner = ProfiledStub()
        let net = DownloadNetModule(
            inner: inner,
            gate: NetworkPathAdmissionGate(
                observer: ManualNetworkPathObserver(initial: NetworkPathSnapshot(status: .satisfied)),
                policy: NetworkPolicyCenter()),
            recorder: DownloadPolicyRecorder())

        let response = try await net.fetch(
            request: Self.request("https://api.test/chapters", policy: Self.policy(.refuse)),
            context: makeTestNetworkContext())

        #expect(response.finalURL == "https://api.test/final")
        #expect(inner.calls == 1)
    }

    @Test func theDownloadWrapperRecordsASystemPathRefusalOfAV3Request() async throws {
        let refusal = URLError(.notConnectedToInternet, userInfo: [
            NSURLErrorNetworkUnavailableReasonKey: URLError.NetworkUnavailableReason.constrained.rawValue
        ])
        let recorder = DownloadPolicyRecorder()
        let net = DownloadNetModule(
            inner: ProfiledStub(throwing: refusal),
            gate: NetworkPathAdmissionGate(
                observer: ManualNetworkPathObserver(initial: NetworkPathSnapshot(status: .satisfied)),
                policy: NetworkPolicyCenter()),
            recorder: recorder)

        await #expect(throws: HostNetworkPolicyOutcome.deferred(.constrainedPath)) {
            try await net.fetch(
                request: Self.request("https://api.test/chapters", policy: Self.policy(.refuse)),
                context: makeTestNetworkContext())
        }
        #expect(recorder.firstDenial == .deferred(.constrainedPath))
    }

    @Test func aDownloadFollowsOnlyRedirectsWithinTheDeclaredSiteThroughTheWrapper() async throws {
        let fixture = Fixture(sites: 2, routes: [
            "a/start": .redirect(to: "https://{a}/same"),
            "a/same": .ok("inside"),
            "a/out": .redirect(to: "https://{b}/other"),
            "b/other": .ok("never")
        ])
        let recorder = DownloadPolicyRecorder()
        let net = DownloadNetModule(
            inner: fixture.module(declaring: [.a]),
            gate: NetworkPathAdmissionGate(
                observer: ManualNetworkPathObserver(initial: NetworkPathSnapshot(status: .satisfied)),
                policy: NetworkPolicyCenter()),
            recorder: recorder)

        let inside = try await net.fetch(
            request: Self.request(fixture.url(.a, "/out"), policy: Self.policy(.followWithinSite)),
            context: makeTestNetworkContext())
        #expect(inside.failure == .redirectRefused)

        let first = try await net.fetch(
            request: Self.request(fixture.url(.a, "/start"), policy: Self.policy(.followWithinSite, hops: 1)),
            context: makeTestNetworkContext())
        #expect(first.failure == nil)
        #expect(first.finalURL == fixture.url(.a, "/same"))
        #expect(first.status == 200)
        // A refused redirect is the call's own outcome; it never ends the download attempt.
        #expect(recorder.firstDenial == nil)
    }

    @Test func aPolicyRefusalAfterOneAttemptThrowsWithActualConsumption() async throws {
        let fixture = Fixture(sites: 1, routes: [
            "a/limited": .status(429, headers: ["Retry-After": "0"])
        ])
        let admissions = AdmissionCounter()
        let module = fixture.module(declaring: [.a], admitContext: { _ in
            if admissions.next() > 1 { throw HostNetworkPolicyOutcome.hardUserBlocked }
        })
        do {
            _ = try await module.fetch(
                request: Self.request(fixture.url(.a, "/limited"), policy: Self.policy(.followWithinSite)),
                context: makeTestNetworkContext())
            Issue.record("Expected a native terminal policy refusal")
        } catch let error as ProfiledNetTransportError {
            #expect(error.underlying as? HostNetworkPolicyOutcome == .hardUserBlocked)
            #expect(error.meta.transmissions == 1)
            #expect(error.meta.rateLimitRetriesUsed == 0)
        }
        #expect(fixture.requestedPaths == ["a/limited"])
    }

    @Test func theDownloadWrapperUnwrapsRecordsAndPreservesSpentMetadata() async throws {
        let meta = MetaV3(transmissions: 2, rateLimitRetriesUsed: 1, challengeRecoveriesUsed: 0, redirects: 1, queueWaitMs: 0)
        let refusal = URLError(.notConnectedToInternet, userInfo: [
            NSURLErrorNetworkUnavailableReasonKey: URLError.NetworkUnavailableReason.expensive.rawValue
        ])
        let recorder = DownloadPolicyRecorder()
        let net = DownloadNetModule(
            inner: ProfiledStub(throwing: ProfiledNetTransportError(underlying: refusal, meta: meta)),
            gate: NetworkPathAdmissionGate(
                observer: ManualNetworkPathObserver(initial: NetworkPathSnapshot(status: .satisfied)),
                policy: NetworkPolicyCenter()),
            recorder: recorder)
        do {
            _ = try await net.fetch(
                request: Self.request("https://api.test/chapters", policy: Self.policy(.refuse)),
                context: makeTestNetworkContext())
            Issue.record("Expected a native terminal path refusal")
        } catch let error as ProfiledNetTransportError {
            #expect(error.underlying as? HostNetworkPolicyOutcome == .deferred(.expensivePath))
            #expect(error.meta == meta)
            #expect(String(describing: error) == "profiled_net_transport_failed")
        }
        #expect(recorder.firstDenial == .deferred(.expensivePath))
    }
}

/// A v1 and v3 stub transport for the download wrapper.
nonisolated private final class ProfiledStub: NetModule, ProfiledNetModule, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let error: (any Error)?

    init(throwing error: (any Error)? = nil) { self.error = error }

    var calls: Int { lock.withLock { count } }

    func fetch(request: NetRequest, context: NetworkOperationContext) async throws -> NetResponse {
        lock.withLock { count += 1 }
        if let error { throw error }
        return NetResponse(status: 200, headers: [:], body: [])
    }

    func fetch(request: NetRequestV3, context: NetworkOperationContext) async throws -> NetResponseV3 {
        lock.withLock { count += 1 }
        if let error { throw error }
        return NetResponseV3(status: 200, headers: [:], body: [], finalURL: "https://api.test/final", meta: .none)
    }
}

nonisolated private final class AdmissionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}

// MARK: - URLProtocol fixture

nonisolated private enum Site: Int { case a = 0, b = 1 }

/// A private set of hosts with scripted routes, served by `FixtureProtocol`. Route keys are `a/path` or `b/path`.
nonisolated private final class Fixture: @unchecked Sendable {
    nonisolated enum Reply {
        case ok(String)
        case status(Int, headers: [String: String] = [:])
        case redirect(to: String, headers: [String: String] = [:])
        case sequence([Reply])
    }

    let id = UUID().uuidString.lowercased()
    let routes: [String: Reply]
    let cloudflare = CountingCloudflare()
    private let lock = NSLock()
    private var served: [String: Int] = [:]
    private var paths: [String] = []
    private var cookies: [String: String] = [:]
    private let hosts: [String]

    init(sites: Int, routes: [String: Reply]) {
        self.hosts = (0..<sites).map { "v3-\($0)-\(UUID().uuidString.lowercased()).example.invalid" }
        self.routes = routes
        for host in hosts { FixtureProtocol.register(self, host: host) }
    }

    deinit { for host in hosts { FixtureProtocol.unregister(host: host) } }

    func host(_ site: Site) -> String { hosts[site.rawValue] }
    func url(_ site: Site, _ path: String) -> String { "https://\(host(site))\(path)" }

    /// The routes in the order they were requested.
    var requestedPaths: [String] { lock.withLock { paths } }
    /// The Cookie header each route's request carried.
    var cookieHeaders: [String: String] { lock.withLock { cookies } }

    func module(
        declaring declared: [Site],
        admitContext: @escaping @Sendable (NetworkOperationContext) throws -> Void = { _ in }
    ) -> AppNetModule {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureProtocol.self]
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return AppNetModule(
            configuration: config,
            cloudflare: cloudflare,
            retryLogger: SilentRetryLogger(),
            pluginID: "v3.test.\(id)",
            cookieJar: PluginCookieJar(keychain: InMemoryPluginSecretKeychain()),
            admitContext: admitContext,
            sleep: { _ in },
            declaredSites: Set(declared.compactMap { AppNetModule.siteOrigin(of: URL(string: url($0, "/"))!) }))
    }

    /// Resolves `{a}` and `{b}` in a redirect target.
    private func expand(_ target: String) -> String {
        var result = target
        for (index, host) in hosts.enumerated() {
            result = result.replacingOccurrences(of: index == 0 ? "{a}" : "{b}", with: host)
        }
        return result
    }

    func answer(for request: URLRequest) -> (status: Int, headers: [String: String], body: Data)? {
        guard let url = request.url, let host = url.host, let index = hosts.firstIndex(of: host) else { return nil }
        let key = "\(index == 0 ? "a" : "b")\(url.path)"
        return lock.withLock {
            paths.append(key)
            if let cookie = request.value(forHTTPHeaderField: "Cookie") { cookies[key] = cookie }
            guard var reply = routes[key] else { return (404, [:], Data()) }
            if case .sequence(let steps) = reply {
                let position = served[key, default: 0]
                served[key] = position + 1
                reply = steps[min(position, steps.count - 1)]
            }
            switch reply {
            case .ok(let body): return (200, [:], Data(body.utf8))
            case .status(let code, let headers): return (code, headers, Data())
            case .redirect(let target, let headers):
                return (302, headers.merging(["Location": expand(target)]) { $1 }, Data())
            case .sequence: return (500, [:], Data())
            }
        }
    }
}

nonisolated private final class CountingCloudflare: AppNetCloudflareHandling, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var solves: Int { lock.withLock { count } }

    nonisolated func cachedUserAgent(for host: String) async throws -> String { "" }

    nonisolated func resolveChallenge(
        for url: URL, authority: NetworkRequestAuthority?
    ) async throws -> AppNetCloudflareResolution {
        lock.withLock { count += 1 }
        return AppNetCloudflareResolution(userAgent: "", cookies: [])
    }
}

nonisolated private struct SilentRetryLogger: AppNetRetryLogging {
    nonisolated func log(_ event: AppNetRetryEvent) {}
}

nonisolated private class FixtureProtocol: URLProtocol {
    private final class WeakFixture {
        weak var value: Fixture?
        init(_ value: Fixture) { self.value = value }
    }
    nonisolated(unsafe) private static var fixtures: [String: WeakFixture] = [:]
    private static let lock = NSLock()

    nonisolated static func register(_ fixture: Fixture, host: String) {
        lock.withLock { fixtures[host] = WeakFixture(fixture) }
    }

    nonisolated static func unregister(host: String) {
        lock.withLock { fixtures[host] = nil }
    }

    nonisolated private static func fixture(for request: URLRequest) -> Fixture? {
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
            // Like the system's HTTP stack, the 3xx is offered as a redirect and, when the delegate declines to
            // follow it, it is the response: the client ignores what a followed redirect's protocol sends later.
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
