import OSLog
import Foundation
import WebKit
import ito_runner

enum AppNetRetryEvent: Equatable, Sendable {
    case challengeDetected
    case retryStarted
    case retryCompleted(status: Int32)
}

enum AppNetRetryDiagnostic {
    nonisolated static func format(_ event: AppNetRetryEvent) -> String {
        switch event {
        case .challengeDetected:
            return "[AppNetModule] Cloudflare challenge detected."
        case .retryStarted:
            return "[AppNetModule] Cloudflare retry started."
        case .retryCompleted(let status):
            return "[AppNetModule] Cloudflare retry completed with status code: \(status)"
        }
    }
}

nonisolated protocol AppNetRetryLogging: Sendable {
    nonisolated func log(_ event: AppNetRetryEvent)
}

struct OSLogAppNetRetryLogger: AppNetRetryLogging {
    nonisolated func log(_ event: AppNetRetryEvent) {
        AppLogger.network.debug("\(AppNetRetryDiagnostic.format(event))")
    }
}

struct AppNetCloudflareResolution: @unchecked Sendable {
    let userAgent: String
    let cookies: [HTTPCookie]
    /// True only when the source's cookie coordinator reconciled the challenge page's cookie store with the jar
    /// before this result was produced. The jar then already holds every ordinary cookie with its own attributes,
    /// so only the isolated clearance still needs storing.
    var jarReconciled = false
}

nonisolated protocol AppNetCloudflareHandling: Sendable {
    /// The host's WebKit user agent, or "" when none can be read now. Throws `CancellationError` if the caller is cancelled.
    nonisolated func cachedUserAgent(for host: String) async throws -> String
    nonisolated func resolveChallenge(for url: URL, authority: NetworkRequestAuthority?) async throws -> AppNetCloudflareResolution
}

struct LiveAppNetCloudflareHandler: AppNetCloudflareHandling {
    let manager: CloudflareManager?

    nonisolated func cachedUserAgent(for host: String) async throws -> String {
        try await manager?.userAgent.value() ?? ""
    }

    nonisolated func resolveChallenge(for url: URL, authority: NetworkRequestAuthority?) async throws -> AppNetCloudflareResolution {
        guard let authority, let manager else { throw HostNetworkPolicyOutcome.foregroundPermissionRequired }
        return try await manager.resolveChallenge(for: url, authority: authority)
    }
}

/// Network for one plugin's runner. Site cookies are stored for this plugin only.
actor AppNetModule: NetModule {
    /// Replaced when this plugin's trust changes; see `PluginSessionPool`.
    private let sessions: PluginSessionPool
    private let cloudflare: any AppNetCloudflareHandling
    private let retryLogger: any AppNetRetryLogging
    private let pluginID: String
    private let cookieJar: PluginCookieJar
    private let trust: PluginTrustStore?
    private let contexts: PluginNetworkContexts?
    private let admitContext: @Sendable (NetworkOperationContext) throws -> Void
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    /// Live HTTPS partitions from host authority, never from a guest request or header.
    private let declaredSites: PluginSiteScope
    /// This plugin's host queues, shared with its other transports. Only v3 calls go through it.
    private let scheduler: HostRequestScheduler

    /// A rate-limited safe request is sent again at most this many times.
    static let maxRateLimitRetries = 2
    /// The longest `Retry-After` the host waits out. A longer one, or none, goes back to the plugin as the 429.
    static let maxRateLimitWait: TimeInterval = 15
    /// Hosts one of this plugin's requests is solving a challenge for. A request reaching the same challenge
    /// meanwhile gets the challenge response as is: concurrent requests never stack challenge pages for the user.
    private var hostsSolvingChallenge: Set<String> = []

    init(pluginID: String, cookieJar: PluginCookieJar, trust: PluginTrustStore, contexts: PluginNetworkContexts? = nil, declaredSites: PluginSiteScope = [], scheduler: HostRequestScheduler? = nil, cloudflare: CloudflareManager?) {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        config.urlCredentialStorage = nil
        self.sessions = PluginSessionPool(configuration: Self.uncached(config), trust: trust)
        self.cloudflare = LiveAppNetCloudflareHandler(manager: cloudflare)
        self.retryLogger = OSLogAppNetRetryLogger()
        self.pluginID = pluginID
        self.cookieJar = cookieJar
        self.trust = trust
        self.contexts = contexts
        self.admitContext = { _ in }
        self.sleep = Self.taskSleep
        self.declaredSites = declaredSites
        self.scheduler = scheduler ?? HostRequestSchedulerRegistry.shared.scheduler(for: pluginID)
    }

    init(
        configuration: URLSessionConfiguration,
        cloudflare: any AppNetCloudflareHandling,
        retryLogger: any AppNetRetryLogging,
        pluginID: String,
        cookieJar: PluginCookieJar,
        trust: PluginTrustStore? = nil,
        contexts: PluginNetworkContexts? = nil,
        admitContext: @escaping @Sendable (NetworkOperationContext) throws -> Void = { _ in },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = AppNetModule.taskSleep,
        declaredSites: PluginSiteScope = [],
        scheduler: HostRequestScheduler? = nil
    ) {
        self.sessions = PluginSessionPool(configuration: Self.uncached(configuration), trust: trust)
        self.cloudflare = cloudflare
        self.retryLogger = retryLogger
        self.pluginID = pluginID
        self.cookieJar = cookieJar
        self.trust = trust
        self.contexts = contexts
        self.admitContext = admitContext
        self.sleep = sleep
        self.declaredSites = declaredSites
        self.scheduler = scheduler ?? HostRequestSchedulerRegistry.shared.scheduler(for: pluginID)
    }

    @Sendable nonisolated static func taskSleep(_ seconds: TimeInterval) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// A cached answer skips the TLS handshake, so a changed or revoked pin would never be
    /// checked; plugin requests therefore neither read nor write any response cache.
    private static func uncached(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        let config = (configuration.copy() as? URLSessionConfiguration) ?? .default
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }

    func fetch(request: NetRequest, context: NetworkOperationContext) async throws -> NetResponse {
        var usage = CallUsage()
        return try await fetchInternal(request: request, context: context, isRetry: false, call: nil, usage: &usage).response
    }

    private func fetchInternal(
        request: NetRequest,
        context: NetworkOperationContext,
        isRetry: Bool,
        rateLimitRetry: Bool = false,
        call: ProfiledCall?,
        ticket: HostTicket? = nil,
        usage: inout CallUsage
    ) async throws -> FetchOutcome {
        // A place in a queue that a batch took for this request is given up if the request never gets to use it.
        defer { ticket?.cancel() }
        try Task.checkCancellation()
        try admitContext(context)
        let authority = contexts.map { NetworkRequestAuthority(contexts: $0, context: context) }
        try authority?.check()
        guard let url = URL(string: request.url) else {
            throw URLError(.badURL)
        }
        // A v3 call waits for its turn on the host before anything is computed from the live state: the
        // authority is read again, then the cookies and the user agent, so none of them is stale after the wait.
        if let pacer = call?.pacer, let permit = ticket ?? pacer.enqueue(for: url) {
            // A turn granted at once leaves nothing stale; one that took time reads the authority again.
            if try await pacer.wait(for: permit) > 0 {
                try Task.checkCancellation()
                try admitContext(context)
                try authority?.check()
            }
        }
        guard declaredSites.transportReady else { throw HostNetworkPolicyOutcome.sourceAuthorizationFailure }
        let cookieGeneration = cookieJar.captureWriteGeneration()

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.httpShouldHandleCookies = false

        var updatedHeaders = request.headers

        // The host's WebKit user agent replaces any the plugin sent, under whatever case it used: a clearance is bound to
        // it, and `X-Used-User-Agent` reports what was sent. Without one, the plugin's own header (if any) is kept.
        if !isRetry, let host = url.host {
            let cachedUA = try await cloudflare.cachedUserAgent(for: host)
            if !cachedUA.isEmpty {
                updatedHeaders = Self.headers(updatedHeaders, settingUserAgent: cachedUA)
            }
        }

        // Headers a browser would send for this kind of request, only where the plugin sent none.
        let pluginHeaderNames = Set(request.headers.keys.map { $0.lowercased() })
        if let profile = call?.profile {
            updatedHeaders = profile.applying(to: updatedHeaders, method: request.method, target: url)
        }

        // The plugin's own Cookie header is for this URL's host only: a redirect elsewhere drops it.
        let explicitCookies = updatedHeaders["Cookie"] ?? updatedHeaders["cookie"]
        updatedHeaders["cookie"] = nil
        updatedHeaders["Cookie"] = Self.cookieHeader(
            stored: Self.storedCookies(for: url, pluginID: pluginID, in: cookieJar),
            explicit: explicitCookies
        )

        for (key, value) in updatedHeaders {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }

        if let body = request.body {
            urlRequest.httpBody = Data(body)
        }

        let sessions = self.sessions
        let cookieJar = self.cookieJar
        let pluginID = self.pluginID
        let admitContext = self.admitContext
        let declaredSites = self.declaredSites
        let redirects = AppNetCookieRedirects(
            originalHost: url.host,
            explicitCookies: explicitCookies,
            storedCookies: { url in
                declaredSites.transportReady ? Self.storedCookies(for: url, pluginID: pluginID, in: cookieJar) : []
            },
            keep: { response in
                guard declaredSites.transportReady else { return }
                Self.keepSetCookies(of: response, pluginID: pluginID, in: cookieJar, generation: cookieGeneration)
            },
            pluginID: pluginID,
            trust: trust,
            redirectPolicy: call.map {
                AppNetRedirectPolicy(mode: $0.redirect, maximumHops: Int($0.maxRedirects), sites: declaredSites)
            },
            pacer: call?.pacer,
            refreshHeaders: call?.profile.map { profile in
                { @Sendable (request: inout URLRequest, target: URL) in
                    profile.refresh(&request, target: target, pluginHeaderNames: pluginHeaderNames)
                }
            },
            admission: {
                try admitContext(context)
                try authority?.check()
            }
        )

        let data: Data
        let response: URLResponse
        let wireRequest = urlRequest
        let method = request.method.uppercased()
        let refusesLateResult = ["GET", "HEAD", "OPTIONS"].contains(method)
        usage.transmissions += 1
        if rateLimitRetry { usage.rateLimitRetries += 1 }
        do {
            let transfer: @Sendable () async throws -> (Data, URLResponse) = {
                try await withTaskCancellationHandler {
                    try await sessions.withSession(for: pluginID) { session in
                        try await session.data(for: wireRequest, delegate: redirects)
                    }
                } onCancel: {
                    redirects.cancelPendingHop()
                }
            }

            if let authority {
                (data, response) = try await authority.perform(refusesLateResult: refusesLateResult, transfer)
            } else {
                (data, response) = try await transfer()
            }
        } catch {
            usage.redirects = redirects.hops
            if Task.isCancelled { throw CancellationError() }
            if refusesLateResult, let refusal = redirects.policyError { throw refusal }
            if let trustError = redirects.trustError { throw trustError }
            if redirects.wasRefused { throw AppNetRedirectRefused() }
            if let deadline = redirects.hopDeadline { throw deadline }
            NetworkFailureDiagnostics.record(error, host: url.host, transport: "plugin")
            if (error as? URLError)?.code == .timedOut { throw ItoError.hostCallTimedOut(.net) }
            throw error
        }
        usage.redirects = redirects.hops
        // A redirect the policy refused ends the request even if the 3xx itself reached us.
        if redirects.wasRefused { throw AppNetRedirectRefused() }
        if let deadline = redirects.hopDeadline { throw deadline }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        Self.keepSetCookies(of: httpResponse, pluginID: pluginID, in: cookieJar, generation: cookieGeneration)

        // --- Cloudflare challenge interception ---
        // Cloudflare marks every challenge page with `cf-mitigated: challenge`. A block page
        // ("Sorry, you have been blocked") also comes from Cloudflare with 403 and CF-Ray but
        // has no such header: no web view can solve it, so it goes back to the plugin as is.
        let statusCode = httpResponse.statusCode
        // Recovery is bounded by the call's allowance; a v3 call never replays an unsafe request's body.
        let challengeRecoveryAllowed = call.map {
            refusesLateResult && usage.challengeRecoveries < Int($0.allowance.challengeRecoveries)
                && usage.transmissions < Int($0.allowance.transmissions)
        } ?? true
        if !isRetry {
            let isChallenge = httpResponse.allHeaderFields.contains { key, value in
                String(describing: key).lowercased() == "cf-mitigated"
                    && String(describing: value).trimmingCharacters(in: .whitespaces).lowercased() == "challenge"
            }

            let challengeHost = url.host ?? ""
            if isChallenge, challengeRecoveryAllowed, !hostsSolvingChallenge.contains(challengeHost) {
                retryLogger.log(.challengeDetected)
                try authority?.checkInteractive()
                hostsSolvingChallenge.insert(challengeHost)
                defer { hostsSolvingChallenge.remove(challengeHost) }

                // The live handler routes through CloudflareManager on MainActor.
                let bypassResult = try await cloudflare.resolveChallenge(for: url, authority: authority)

                try Task.checkCancellation()
                try authority?.check()
                guard declaredSites.transportReady else { throw HostNetworkPolicyOutcome.sourceAuthorizationFailure }
                let storedCookies = bypassResult.jarReconciled
                    ? bypassResult.cookies.filter { $0.name == "cf_clearance" }
                    : bypassResult.cookies
                guard try cookieJar.store(storedCookies, pluginID: pluginID, ifCurrent: cookieGeneration) else {
                    throw CancellationError()
                }
                var retriedRequest = request
                var retriedHeaders = request.headers

                retriedHeaders = Self.headers(retriedHeaders, settingUserAgent: bypassResult.userAgent)

                // Explicitly inject cookies into the request headers because HTTPCookieStorage drops subdomains
                var cookieStrings: [String] = []
                for cookie in bypassResult.cookies {
                    cookieStrings.append("\(cookie.name)=\(cookie.value)")
                }

                let cookieHeaderValue = cookieStrings.joined(separator: "; ")
                if !cookieHeaderValue.isEmpty {
                    retriedHeaders["Cookie"] = cookieHeaderValue
                }

                retriedRequest.headers = retriedHeaders

                retryLogger.log(.retryStarted)
                usage.challengeRecoveries += 1
                let retried = try await fetchInternal(
                    request: retriedRequest, context: context, isRetry: true, call: call, usage: &usage
                )
                let retriedResponse = retried.response
                retryLogger.log(.retryCompleted(status: retriedResponse.status))
                return retried
            }
        }
        // --------------------------------------

        // A site that is rate limiting says how long to wait. A safe request is sent again after a short wait, so
        // a plugin reading many pages gets them all instead of a 429 it may take for the end of the list. The
        // retry is admitted again like any request.
        let rateLimitBudget = call.map { Int($0.allowance.rateLimitRetries) } ?? Self.maxRateLimitRetries
        let transmissionsLeft = call.map { usage.transmissions < Int($0.allowance.transmissions) } ?? true
        if statusCode == 429, refusesLateResult, usage.rateLimitRetries < rateLimitBudget, transmissionsLeft,
           let delay = Self.rateLimitDelay(httpResponse, now: Date()) {
            try await sleep(delay)
            try Task.checkCancellation()
            return try await fetchInternal(
                request: request, context: context, isRetry: isRetry, rateLimitRetry: true, call: call, usage: &usage
            )
        }

        var resHeaders: [String: String] = [:]
        for (key, value) in httpResponse.allHeaderFields {
            resHeaders[String(describing: key)] = String(describing: value)
        }

        // Inject the used User-Agent so plugins know what was sent
        if let sentUA = urlRequest.value(forHTTPHeaderField: "User-Agent") {
            resHeaders["X-Used-User-Agent"] = sentUA
        }

        // The URL the transport reports for the response that arrived; never the requested URL.
        return FetchOutcome(
            response: NetResponse(status: Int32(statusCode), headers: resHeaders, body: [UInt8](data)),
            finalURL: httpResponse.url?.absoluteString
        )
    }

    /// How long `response` asks to wait, when it is a wait the host takes on: `Retry-After` in seconds or as an
    /// HTTP date, at most `maxRateLimitWait` away.
    nonisolated static func rateLimitDelay(_ response: HTTPURLResponse, now: Date) -> TimeInterval? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces),
              !value.isEmpty else { return nil }
        let delay: TimeInterval
        if let seconds = Int(value) {
            delay = TimeInterval(seconds)
        } else if let date = httpDate(value) {
            delay = max(0, date.timeIntervalSince(now))
        } else {
            return nil
        }
        return (0...maxRateLimitWait).contains(delay) ? delay : nil
    }

    /// An IMF-fixdate (`Sun, 06 Nov 1994 08:49:37 GMT`), the form HTTP dates are sent in.
    private nonisolated static func httpDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value)
    }

    /// The headers with one `User-Agent`: every spelling the plugin used is replaced, so two can never be sent together.
    nonisolated static func headers(_ headers: [String: String], settingUserAgent agent: String) -> [String: String] {
        var result = headers.filter { $0.key.lowercased() != "user-agent" }
        result["User-Agent"] = agent
        return result
    }

    /// Cookies belong to this source. Shared browser clearance is never source authorization.
    nonisolated static func storedCookies(for url: URL, pluginID: String, in cookieJar: PluginCookieJar) -> [HTTPCookie] {
        cookieJar.cookies(pluginID: pluginID, for: url)
    }

    /// The Cookie header for a request: this plugin's stored cookies, then those the plugin set itself;
    /// later layers win on the same name.
    nonisolated static func cookieHeader(stored: [HTTPCookie], explicit: String?) -> String? {
        var names: [String] = []
        var values: [String: String] = [:]
        func add(_ name: String, _ value: String) {
            if values[name] == nil { names.append(name) }
            values[name] = value
        }
        for cookie in stored {
            add(cookie.name, cookie.value)
        }
        for component in (explicit ?? "").components(separatedBy: ";") {
            let parts = component.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            add(String(parts[0]).trimmingCharacters(in: .whitespaces), String(parts[1]).trimmingCharacters(in: .whitespaces))
        }
        guard !names.isEmpty else { return nil }
        return names.map { "\($0)=\(values[$0] ?? "")" }.joined(separator: "; ")
    }

    /// Keeps the cookies `response` sets, for the URL that actually answered. A Keychain failure
    /// loses only this update; the response still reaches the plugin.
    nonisolated static func keepSetCookies(
        of response: HTTPURLResponse, pluginID: String, in cookieJar: PluginCookieJar, generation: UInt64
    ) {
        guard let url = response.url else { return }
        let fields = response.allHeaderFields.reduce(into: [String: String]()) { fields, field in
            fields[String(describing: field.key)] = String(describing: field.value)
        }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        guard !cookies.isEmpty else { return }
        _ = try? cookieJar.store(cookies, pluginID: pluginID, ifCurrent: generation)
    }
}

/// One v3 call's constraints. Absent for the original `fetch`, which keeps its own behaviour.
nonisolated private struct ProfiledCall: Sendable {
    let redirect: RedirectModeV3
    let maxRedirects: UInt8
    let allowance: AllowanceV3
    /// Nil for the default profile: the request goes out as the plugin built it.
    let profile: RequestProfile?
    /// The call's turns in its host queues, its wait budget and what it has waited.
    let pacer: HostCallPacer
}

/// What one call has actually spent, across every attempt it made.
nonisolated private struct CallUsage {
    var transmissions = 0
    var rateLimitRetries = 0
    var challengeRecoveries = 0
    /// Hops followed by the last attempt.
    var redirects = 0

    func meta(queueWaitMs: Int64) -> MetaV3 {
        MetaV3(
            transmissions: UInt8(clamping: transmissions),
            rateLimitRetriesUsed: UInt8(clamping: rateLimitRetries),
            challengeRecoveriesUsed: UInt8(clamping: challengeRecoveries),
            redirects: UInt8(clamping: redirects),
            queueWaitMs: UInt32(clamping: queueWaitMs)
        )
    }
}

nonisolated private struct FetchOutcome {
    let response: NetResponse
    /// The URL of the response that arrived, as the transport reports it. Nil only if it reported none.
    let finalURL: String?
}

/// How a v3 call's redirects are decided. `sites` are normalized origins, see `AppNetModule.siteOrigin(of:)`.
nonisolated struct AppNetRedirectPolicy: Sendable {
    let mode: RedirectModeV3
    let maximumHops: Int
    let sites: PluginSiteScope
}

/// Thrown inside the transport when a redirect was refused by the call's redirect policy.
nonisolated struct AppNetRedirectRefused: Error {}

extension AppNetModule: ProfiledNetModule {
    /// Origins the source's own manifest declares, in the form `declaredSites` takes. Nil, non-https or
    /// credential-carrying URLs declare nothing.
    nonisolated static func siteOrigins(declaredBy website: String?) -> Set<String> {
        website.flatMap { URL(string: $0) }.flatMap { siteOrigin(of: $0) }.map { [$0] } ?? []
    }

    /// `https://host[:port]` with a lowercase host and the default port omitted; nil unless the URL is https
    /// without user information.
    nonisolated static func siteOrigin(of url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        return "https://\(host)" + (components.port == nil || components.port == 443 ? "" : ":\(components.port!)")
    }

    /// The failure a v3 request is refused with before anything is sent, if any. A field is never accepted and
    /// ignored: the pacing limits and the initiator, which must lie inside one of `declaredSites`, are checked here.
    nonisolated static func rejection(of request: NetRequestV3, declaredSites: Set<String>) -> NetFailureV3? {
        let policy = request.policy
        guard policy.maxRedirects <= RequestPolicyV3.maximumRedirects,
              policy.allowance.transmissions <= AllowanceV3.maximumTransmissions,
              policy.allowance.rateLimitRetries <= AllowanceV3.maximumRateLimitRetries,
              policy.allowance.challengeRecoveries <= AllowanceV3.maximumChallengeRecoveries,
              let components = URLComponents(string: request.request.url),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              components.host?.isEmpty == false,
              components.user == nil, components.password == nil,
              URL(string: request.request.url) != nil else { return .invalidRequest }
        if let pacing = policy.pacing {
            guard (1...10).contains(pacing.permits), (100...60_000).contains(pacing.windowMs),
                  pacing.minGapMs <= 60_000, pacing.jitterMs <= 60_000, pacing.maxQueueWaitMs <= 60_000
            else { return .invalidRequest }
        }
        if let initiator = policy.initiator {
            guard let url = URL(string: initiator), let origin = siteOrigin(of: url), declaredSites.contains(origin) else {
                return .invalidRequest
            }
        }
        if policy.allowance.transmissions == 0 { return .budgetExhausted }
        return nil
    }

    /// The call's constraints with its place in the scheduler. Nil when the request is refused.
    private func profiledCall(for request: NetRequestV3) -> ProfiledCall? {
        guard Self.rejection(of: request, declaredSites: declaredSites.origins) == nil else { return nil }
        let policy = request.policy
        let pacing = policy.pacing.map {
            HostPacingPolicy(
                permits: Int($0.permits), windowMs: Int64($0.windowMs), minGapMs: Int64($0.minGapMs), jitterMs: $0.jitterMs)
        }
        return ProfiledCall(
            redirect: policy.redirect,
            maxRedirects: policy.maxRedirects,
            allowance: policy.allowance,
            profile: RequestProfile(policy: policy, initiator: policy.initiator.flatMap { URL(string: $0) }),
            pacer: HostCallPacer(
                scheduler: scheduler, pacing: pacing, maxQueueWaitMs: policy.pacing.map { Int64($0.maxQueueWaitMs) }))
    }

    /// Policy refusals, cancellation and system path refusals stay native terminal errors; the wrapper carries
    /// actual usage to the bridge without turning that authority into an ignorable guest response.
    func fetch(request: NetRequestV3, context: NetworkOperationContext) async throws -> NetResponseV3 {
        if let rejection = Self.rejection(of: request, declaredSites: declaredSites.origins) { return .failed(rejection) }
        guard let call = profiledCall(for: request) else { return .failed(.invalidRequest) }
        return try await run(request, call: call, ticket: nil, context: context)
    }

    /// Takes every request's place in its host queue, in index order and before anything is awaited, so the
    /// order the plugin wrote is the order the host sees; then runs them concurrently. `onResult` is told of
    /// each request as it ends. A cancelled batch withdraws every request still waiting: none is dispatched.
    func fetchBatch(
        requests: [NetRequestV3],
        context: NetworkOperationContext,
        onResult: @escaping @Sendable (Int, Result<NetResponseV3, Error>) -> Void
    ) async throws -> [Result<NetResponseV3, Error>] {
        var rejections: [NetFailureV3?] = []
        var calls: [ProfiledCall?] = []
        var tickets: [HostTicket?] = []
        for request in requests {
            rejections.append(Self.rejection(of: request, declaredSites: declaredSites.origins))
            let call = profiledCall(for: request)
            calls.append(call)
            tickets.append(call.flatMap { call in URL(string: request.request.url).flatMap { call.pacer.enqueue(for: $0) } })
        }
        defer { tickets.forEach { $0?.cancel() } }

        return await withTaskGroup(of: (Int, Result<NetResponseV3, Error>).self) { group in
            for (index, request) in requests.enumerated() {
                let rejection = rejections[index]
                let call = calls[index]
                let ticket = tickets[index]
                group.addTask {
                    let result: Result<NetResponseV3, Error>
                    if let rejection {
                        result = .success(.failed(rejection))
                    } else if let call {
                        do {
                            result = .success(try await self.run(request, call: call, ticket: ticket, context: context))
                        } catch {
                            result = .failure(error)
                        }
                    } else {
                        result = .success(.failed(.invalidRequest))
                    }
                    onResult(index, result)
                    return (index, result)
                }
            }
            var results = [Result<NetResponseV3, Error>](repeating: .failure(CancellationError()), count: requests.count)
            for await (index, result) in group {
                results[index] = result
                if case .failure(let error) = result {
                    let underlying = (error as? ProfiledNetTransportError)?.underlying ?? error
                    if underlying is HostNetworkPolicyOutcome { group.cancelAll() }
                    if case .networkPolicy? = underlying as? ItoError { group.cancelAll() }
                }
            }
            return results
        }
    }

    private func run(
        _ request: NetRequestV3, call: ProfiledCall, ticket: HostTicket?, context: NetworkOperationContext
    ) async throws -> NetResponseV3 {
        var usage = CallUsage()
        func meta() -> MetaV3 { usage.meta(queueWaitMs: call.pacer.totalWaitedMs) }
        do {
            let outcome = try await fetchInternal(
                request: request.request, context: context, isRetry: false, call: call, ticket: ticket, usage: &usage
            )
            guard let finalURL = outcome.finalURL, !finalURL.isEmpty else {
                return .failed(.network, meta: meta())
            }
            return NetResponseV3(
                status: outcome.response.status, headers: outcome.response.headers, body: outcome.response.body,
                finalURL: finalURL, meta: meta()
            )
        } catch is AppNetRedirectRefused {
            return .failed(.redirectRefused, meta: meta())
        } catch is HostQueueDeadline {
            return .failed(.queueDeadline, meta: meta())
        } catch {
            if error is CancellationError || error is HostNetworkPolicyOutcome {
                throw ProfiledNetTransportError(underlying: error, meta: meta())
            }
            if case ItoError.networkPolicy = error {
                throw ProfiledNetTransportError(underlying: error, meta: meta())
            }
            if let urlError = error as? URLError, urlError.networkUnavailableReason != nil {
                // DownloadNetModule must see this system refusal to record the attempt's policy outcome.
                throw ProfiledNetTransportError(underlying: error, meta: meta())
            }
            if case ItoError.hostCallTimedOut = error {
                return .failed(.timedOut, meta: meta())
            }
            return .failed((error as? URLError)?.code == .timedOut ? .timedOut : .network, meta: meta())
        }
    }
}

extension AppNetModule: ProfiledNetCapabilities {
    nonisolated var supportsPacing: Bool { true }
    nonisolated var supportsRequestProfiles: Bool { true }
}

/// Follows a request's redirects with the right cookies: each redirect's Set-Cookie is kept for
/// the URL that sent it, and the next request carries only the cookies stored for its own URL.
/// The plugin's own Cookie header goes along only while the host stays the same.
nonisolated final class AppNetCookieRedirects: PluginTrustDelegate, @unchecked Sendable {
    private let originalHost: String?
    private let explicitCookies: String?
    private let storedCookies: @Sendable (URL) -> [HTTPCookie]
    private let keep: @Sendable (HTTPURLResponse) -> Void
    private let admission: @Sendable () throws -> Void
    private let pacer: HostCallPacer?
    private let refreshHeaders: (@Sendable (inout URLRequest, URL) -> Void)?
    private let policyLock = NSLock()
    private var refusal: Error?
    private var redirectsFollowed = 0
    private var redirectWasRefused = false
    private let redirectPolicy: AppNetRedirectPolicy?
    private var queueDeadline: HostQueueDeadline?
    var policyError: Error? { policyLock.withLock { refusal } }
    /// Hops this request followed.
    var hops: Int { policyLock.withLock { redirectsFollowed } }
    /// Whether the redirect policy refused a redirect.
    var wasRefused: Bool { policyLock.withLock { redirectWasRefused } }
    /// Set when a hop could not get its turn on the next host within the call's queue-wait budget.
    var hopDeadline: HostQueueDeadline? { policyLock.withLock { queueDeadline } }

    init(
        originalHost: String?,
        explicitCookies: String?,
        storedCookies: @escaping @Sendable (URL) -> [HTTPCookie],
        keep: @escaping @Sendable (HTTPURLResponse) -> Void,
        pluginID: String,
        trust: PluginTrustStore?,
        redirectPolicy: AppNetRedirectPolicy? = nil,
        pacer: HostCallPacer? = nil,
        refreshHeaders: (@Sendable (inout URLRequest, URL) -> Void)? = nil,
        admission: @escaping @Sendable () throws -> Void = {}
    ) {
        self.originalHost = originalHost?.lowercased()
        self.explicitCookies = explicitCookies
        self.storedCookies = storedCookies
        self.keep = keep
        self.admission = admission
        self.redirectPolicy = redirectPolicy
        self.pacer = pacer
        self.refreshHeaders = refreshHeaders
        super.init(pluginID: pluginID, trustStore: trust)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        do { try admission() } catch {
            policyLock.withLock { refusal = error }
            completionHandler(nil)
            task.cancel()
            return
        }
        keep(response)
        if let policy = redirectPolicy {
            if policy.mode == .refuse {
                // The 3xx itself becomes the response; its Set-Cookie is kept with every final response.
                completionHandler(nil)
                return
            }
            guard let target = request.url, hops < policy.maximumHops,
                  !(response.url?.scheme?.lowercased() == "https" && target.scheme?.lowercased() == "http"),
                  Self.permits(target, policy: policy) else {
                policyLock.withLock { redirectWasRefused = true }
                completionHandler(nil)
                task.cancel()
                return
            }
        }
        guard let url = request.url else {
            completionHandler(request)
            return
        }
        // Every hop takes a permit on its own host before anything is computed for it.
        guard let pacer, let ticket = pacer.enqueueHop(for: url) else {
            follow(request, to: url, completionHandler: completionHandler)
            return
        }
        Task { [self] in
            do {
                // The authority is read again once a wait is over.
                if try await pacer.wait(for: ticket) > 0 { try self.admission() }
                self.follow(request, to: url, completionHandler: completionHandler)
            } catch let deadline as HostQueueDeadline {
                self.policyLock.withLock { self.queueDeadline = deadline }
                completionHandler(nil)
                task.cancel()
            } catch is CancellationError {
                // The call was cancelled and reports that itself.
                completionHandler(nil)
            } catch {
                self.policyLock.withLock { self.refusal = error }
                completionHandler(nil)
                task.cancel()
            }
        }
    }

    /// Withdraws a hop that is still waiting for its turn.
    func cancelPendingHop() {
        pacer?.cancelHop()
    }

    /// Follows the redirect with the cookies stored for its own URL and the headers recomputed for it.
    private func follow(_ request: URLRequest, to url: URL, completionHandler: @Sendable (URLRequest?) -> Void) {
        policyLock.withLock { redirectsFollowed += 1 }
        var redirected = request
        let sameHost = url.host?.lowercased() == originalHost
        let header = AppNetModule.cookieHeader(
            stored: storedCookies(url),
            explicit: sameHost ? explicitCookies : nil
        )
        redirected.setValue(header, forHTTPHeaderField: "Cookie")
        refreshHeaders?(&redirected, url)
        completionHandler(redirected)
    }

    /// Whether the policy lets a redirect go to `target`. Both following modes refuse user information and
    /// anything but http(s); staying within the site also needs https and a declared origin.
    private static func permits(_ target: URL, policy: AppNetRedirectPolicy) -> Bool {
        guard let components = URLComponents(url: target, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              components.user == nil, components.password == nil else { return false }
        switch policy.mode {
        case .followAny:
            return true
        case .followWithinSite:
            return AppNetModule.siteOrigin(of: target).map(policy.sites.contains) ?? false
        case .refuse:
            return false
        }
    }
}
