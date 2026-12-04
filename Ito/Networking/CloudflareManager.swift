import Foundation
import WebKit
import Combine
import UIKit
import ito_runner

typealias CloudflareCookieCoordinatorProvider = @MainActor @Sendable (
    NetworkOperationContext, String
) throws -> SourceCookieCoordinator?

@MainActor
final class CloudflareManager: NSObject, ObservableObject {
    /// Builds the challenge that solves one site for its first waiter. Tests substitute a page that does not load.
    typealias ChallengeFactory = @MainActor (
        _ url: URL, _ authority: NetworkRequestAuthority,
        _ completion: @escaping (Result<AppNetCloudflareResolution, Error>) -> Void
    ) -> CloudflareChallenge

    /// The host's WebKit user agent. A clearance is bound to it, so every request that uses one sends it too.
    nonisolated let userAgent: WebKitUserAgent

    /// One site of one source and account being solved. Every request of that source that meets the same wall while
    /// it is solved joins it instead of loading a second page.
    private struct SolveKey: Hashable {
        let scope: SourceWebsiteContexts.Scope
        let host: String
    }

    private final class Solve {
        var waiters: [UUID: CheckedContinuation<AppNetCloudflareResolution, Error>] = [:]
        var challenge: CloudflareChallenge?
    }

    private var solves: [SolveKey: Solve] = [:] {
        didSet { notifyWaiterCount() }
    }
    private let websites: SourceWebsiteContexts
    private var cookieCoordinatorProvider: CloudflareCookieCoordinatorProvider?
    private let makeChallenge: ChallengeFactory?

    init(websites: SourceWebsiteContexts, userAgent: WebKitUserAgent, makeChallenge: ChallengeFactory? = nil) {
        self.websites = websites
        self.userAgent = userAgent
        self.makeChallenge = makeChallenge
        super.init()
    }

    func configureCookieCoordinatorProvider(_ provider: @escaping CloudflareCookieCoordinatorProvider) {
        cookieCoordinatorProvider = provider
    }

    /// Solves the site's challenge, or joins the solve already running for that site of this source and account. A
    /// joined waiter gets the same resolution; cancelling it leaves the others and the page alone, and the page
    /// ends when its last waiter is gone.
    func resolveChallenge(for url: URL, authority: NetworkRequestAuthority) async throws -> AppNetCloudflareResolution {
        try Task.checkCancellation()
        try authority.checkInteractive()
        guard !websites.isClearing else { throw CancellationError() }
        let key = SolveKey(scope: .init(authority.context), host: (url.host ?? "").lowercased())
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AppNetCloudflareResolution, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let running = solves[key] {
                    running.waiters[id] = continuation
                    notifyWaiterCount()
                    return
                }
                let solve = Solve()
                solve.waiters[id] = continuation
                solves[key] = solve
                let completion: (Result<AppNetCloudflareResolution, Error>) -> Void = { [weak self] result in
                    self?.finish(solve, for: key, with: result)
                }
                let challenge = makeChallenge?(url, authority, completion) ?? CloudflareChallenge(
                    url: url, authority: authority, websites: websites, userAgent: userAgent,
                    cookieCoordinatorProvider: cookieCoordinatorProvider, completion: completion
                )
                solve.challenge = challenge
                challenge.start()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.leave(key, waiter: id) }
        }
    }

#if DEBUG
    /// Test hook: called with the number of waiters across all running solves whenever it may have changed.
    var onWaiterCountChange: ((Int) -> Void)?
#endif

    private func notifyWaiterCount() {
#if DEBUG
        onWaiterCountChange?(solves.values.reduce(0) { $0 + $1.waiters.count })
#endif
    }

    private func finish(_ solve: Solve, for key: SolveKey, with result: Result<AppNetCloudflareResolution, Error>) {
        if solves[key] === solve { solves[key] = nil }
        let waiters = solve.waiters
        solve.waiters.removeAll()
        solve.challenge = nil
        waiters.values.forEach { $0.resume(with: result) }
        notifyWaiterCount()
    }

    private func leave(_ key: SolveKey, waiter id: UUID) {
        guard let solve = solves[key], let continuation = solve.waiters.removeValue(forKey: id) else { return }
        continuation.resume(throwing: CancellationError())
        notifyWaiterCount()
        guard solve.waiters.isEmpty else { return }
        solves[key] = nil
        solve.challenge?.finish(.failure(CancellationError()))
    }
}

/// One page, deadline and completion per solve. No late callback can settle a newer challenge.
@MainActor
final class CloudflareChallenge: NSObject, WKNavigationDelegate, WKHTTPCookieStoreObserver {
    private let url: URL
    private let authority: NetworkRequestAuthority
    private let websites: SourceWebsiteContexts
    private let userAgent: WebKitUserAgent
    private var completion: ((Result<AppNetCloudflareResolution, Error>) -> Void)?
    private(set) var webView: WKWebView?
    private var presentation: PagePresentation?
    private var deadline: Task<Void, Never>?
    /// The clearance being resolved: its user agent may arrive late, and finishing the challenge cancels it.
    private var resolution: Task<Void, Never>?
    private var observation: AnyCancellable?
    /// Hydrates the source's jar cookies into the store before the page loads.
    private var hydration: Task<Void, Never>?
    private let cookieCoordinatorProvider: CloudflareCookieCoordinatorProvider?
    private var cookieCoordinator: SourceCookieCoordinator?
    private var retirement: UUID?
    private let presentsPage: Bool
    private let loadPage: @MainActor (WKWebView, URL) -> Void
    /// The clearances the store held before the challenge began, by identity: nil until they are read. A clearance
    /// from an earlier challenge passes a later one only for the site's old state, so only a clearance that is new
    /// or changed since then satisfies this challenge.
    private var priorClearances: [String: String]?
    private var didReadInitialCookies = false
    private var didLoadInitialPage = false
#if DEBUG
    var onPolicyEvaluation: (() -> Void)?
    /// Test hook: called after each look at the store's cookies, whether or not it resolved the challenge.
    var onCookieInspection: (() -> Void)?
#endif

    init(
        url: URL, authority: NetworkRequestAuthority, websites: SourceWebsiteContexts, userAgent: WebKitUserAgent,
        presentsPage: Bool = true, cookieCoordinatorProvider: CloudflareCookieCoordinatorProvider? = nil,
        loadPage: @escaping @MainActor (WKWebView, URL) -> Void = { page, url in page.load(URLRequest(url: url)) },
        completion: @escaping (Result<AppNetCloudflareResolution, Error>) -> Void
    ) {
        self.url = url
        self.authority = authority
        self.websites = websites
        self.userAgent = userAgent
        self.completion = completion
        self.presentsPage = presentsPage
        self.cookieCoordinatorProvider = cookieCoordinatorProvider
        self.loadPage = loadPage
    }

    func start() {
        do { try authority.checkInteractive() } catch { finish(.failure(error)); return }
        guard let host = url.host, !presentsPage || PagePresentation.foregroundScene != nil else {
            finish(.failure(HostNetworkPolicyOutcome.foregroundPermissionRequired)); return
        }
        let configuration = WKWebViewConfiguration()
        do {
            configuration.websiteDataStore = try websites.store(for: authority.context)
            if let origin = AppNetModule.siteOrigin(of: url), let cookieCoordinatorProvider {
                let candidate = try cookieCoordinatorProvider(authority.context, origin)
                if let candidate {
                    guard candidate.site == origin, candidate.pluginID == authority.context.sourceID else {
                        throw ProtectedSourceError(code: .siteNotPermitted)
                    }
                    cookieCoordinator = candidate
                }
            }
        } catch { finish(.failure(error)); return }
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences = .hostWebView()
        let page = WKWebView(frame: UIScreen.main.bounds, configuration: configuration)
        page.navigationDelegate = self
        webView = page
        configuration.websiteDataStore.httpCookieStore.add(self)
        retirement = websites.observeRetirement(for: authority.context, store: configuration.websiteDataStore) { [weak self] in
            self?.finish(.failure(CancellationError()))
        }
        guard completion != nil else { return }
        let authority = self.authority
        observation = authority.changes.sink { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
#if DEBUG
                defer { self.onPolicyEvaluation?() }
#endif
                do {
                    try authority.checkLiveSurface()
                    self.loadInitialPageIfReady()
                } catch {
                    self.finish(.failure(error))
                }
            }
        }
        if presentsPage {
            presentation = PagePresentation(webView: page, origin: "\(url.scheme ?? "https")://\(host)", host: host,
                                            onClose: { [weak self] in self?.finish(.failure(CancellationError())) })
            guard presentation != nil else { finish(.failure(HostNetworkPolicyOutcome.foregroundPermissionRequired)); return }
        }
        // This is a request deadline, not an ordering or cookie-polling mechanism.
        deadline = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
            self?.finish(.failure(ItoError.hostCallTimedOut(.webview)))
        }
        if let coordinator = cookieCoordinator {
            hydration = Task { [weak self, weak page] in
                guard await coordinator.hydrate() else {
                    guard let self, self.completion != nil else { return }
                    self.finish(.failure(ProtectedSourceError(code: .cookieStoreUnavailable)))
                    return
                }
                guard !Task.isCancelled, let self, let page, self.webView === page, self.completion != nil else { return }
                do { try self.authority.checkLiveSurface() } catch { self.finish(.failure(error)); return }
                self.readInitialClearances(in: page)
            }
        } else {
            readInitialClearances(in: page)
        }
    }

    private func readInitialClearances(in page: WKWebView) {
        guard completion != nil else { return }
        page.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self, weak page] cookies in
            guard let self, let page, self.webView === page, self.completion != nil else { return }
            self.priorClearances = Self.clearanceValues(in: cookies)
            self.didReadInitialCookies = true
            self.loadInitialPageIfReady()
        }
    }

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor [weak self] in self?.inspectCookies() }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { inspectCookies() }

    /// Cookie reads are asynchronous. If the app backgrounds before the snapshot arrives, retain the live challenge
    /// and wait for the policy observer rather than starting network work or failing the whole solve.
    private func loadInitialPageIfReady() {
        guard completion != nil, didReadInitialCookies, !didLoadInitialPage, let page = webView,
              authority.contexts.policy.isForeground else { return }
        do {
            try authority.checkLiveSurface()
        } catch {
            finish(.failure(error))
            return
        }
        didLoadInitialPage = true
        loadPage(page, url)
    }

    private func inspectCookies() {
        guard completion != nil, let page = webView, let host = url.host?.lowercased(), let prior = priorClearances else { return }
        page.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self, weak page] cookies in
            guard let self, let page, self.webView === page, self.completion != nil else { return }
            let matching = cookies.filter { cookie in
                let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return host == domain || host.hasSuffix("." + domain)
            }
#if DEBUG
            defer { self.onCookieInspection?() }
#endif
            guard !Self.newClearances(in: matching, since: prior).isEmpty else { return }
            do { try self.authority.checkLiveSurface() } catch { self.finish(.failure(error)); return }
            self.resolve(cookies: matching, in: page)
        }
    }

    /// The value of every `cf_clearance` by its domain and path.
    nonisolated static func clearanceValues(in cookies: [HTTPCookie]) -> [String: String] {
        var values: [String: String] = [:]
        for cookie in cookies where cookie.name == "cf_clearance" {
            values[clearanceIdentity(cookie)] = cookie.value
        }
        return values
    }

    /// The clearances that were written after `prior` was read: absent from it, or with another value. An unchanged
    /// clearance is the one an earlier challenge earned, and does not show that this challenge was passed.
    nonisolated static func newClearances(in cookies: [HTTPCookie], since prior: [String: String]) -> [HTTPCookie] {
        cookies.filter { $0.name == "cf_clearance" && prior[clearanceIdentity($0)] != $0.value }
    }

    private nonisolated static func clearanceIdentity(_ cookie: HTTPCookie) -> String {
        "\(cookie.domain.lowercased())\u{1F}\(cookie.path)"
    }

    /// The clearance is bound to the user agent the challenge page sent: the host's WebKit user agent, which every
    /// request that uses the clearance sends too. Without one the challenge fails rather than hand out a clearance
    /// that no request can match. Internal so tests can resolve a challenge with a fixed agent.
    func resolve(cookies: [HTTPCookie], in page: WKWebView) {
        resolution = Task { @MainActor [weak self, weak page] in
            guard let self, let page else { return }
            let agent: String?
            do { agent = try await self.userAgent.value() } catch { return }
            guard !Task.isCancelled, self.webView === page, self.completion != nil else { return }
            do { try self.authority.checkLiveSurface() } catch { self.finish(.failure(error)); return }
            guard let agent else { self.finish(.failure(WebKitUserAgentError.unavailable)); return }
            var reconciled = false
            if let coordinator = self.cookieCoordinator {
                // WebKit-set site cookies reach the jar before any waiter retries. Only a complete store read that
                // also reached the Keychain counts; a clear that retired the coordinator meanwhile ends the solve.
                let barrier = await coordinator.barrier()
                guard !Task.isCancelled, self.webView === page, self.completion != nil else { return }
                do { try self.authority.checkLiveSurface() } catch { self.finish(.failure(error)); return }
                guard barrier.applied, barrier.persisted, !coordinator.isRetired else {
                    self.finish(.failure(ProtectedSourceError(code: .cookieStoreUnavailable)))
                    return
                }
                reconciled = true
            }
            self.finish(.success(AppNetCloudflareResolution(userAgent: agent, cookies: cookies, jarReconciled: reconciled)))
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard self.webView === webView else { decisionHandler(.cancel); return }
        decisionHandler(decideNavigation(to: navigationAction.request.url))
    }

    /// The policy for one navigation of the challenge page, in any frame. Local `about:`, `blob:` and `data:`
    /// documents make no HTTP request and need no network admission; an HTTP(S) request needs the interactive
    /// admission, and a downgrade or credentials in the URL end the challenge. Any other scheme is cancelled.
    func decideNavigation(to target: URL?) -> WKNavigationActionPolicy {
        guard completion != nil, let target, let scheme = target.scheme?.lowercased() else { return .cancel }
        if ["about", "blob", "data"].contains(scheme) { return .allow }
        guard scheme == "https" || scheme == "http" else { return .cancel }
        do {
            try authority.checkInteractive()
            guard target.user == nil, target.password == nil,
                  !(url.scheme == "https" && scheme == "http") else { throw URLError(.unsupportedURL) }
            return .allow
        } catch HostNetworkPolicyOutcome.foregroundPermissionRequired {
            return .cancel
        } catch {
            finish(.failure(error))
            return .cancel
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishNavigation(error)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishNavigation(error)
    }

    private func finishNavigation(_ error: Error) {
        // WebKit may cancel an old provisional navigation while following a redirect. Owner cancellation is
        // delivered separately through the token-matched cancellation handler.
        guard (error as? URLError)?.code != .cancelled else { return }
        finish(.failure(error))
    }

    func finish(_ result: Result<AppNetCloudflareResolution, Error>) {
        guard let completion else { return }
        self.completion = nil
        deadline?.cancel()
        resolution?.cancel()
        hydration?.cancel()
        observation?.cancel()
        if let retirement { websites.removeObserver(retirement) }
        webView?.configuration.websiteDataStore.httpCookieStore.remove(self)
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        presentation?.end()
        presentation = nil
        webView?.removeFromSuperview()
        webView = nil
        completion(result)
    }
}
