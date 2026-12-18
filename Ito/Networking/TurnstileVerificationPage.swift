import Foundation
import UIKit
import WebKit
import ito_runner

@MainActor
private final class TurnstileHydrationWait {
    private var continuation: CheckedContinuation<Bool, Error>?
    private var task: Task<Void, Never>?
    private var finished = false

    func wait(for coordinator: SourceCookieCoordinator) async throws -> Bool {
        guard !finished else { throw CancellationError() }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            task = Task { [weak self] in
                let hydrated = await coordinator.hydrate()
                self?.finish(.success(hydrated))
            }
        }
    }

    func cancel() {
        task?.cancel()
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<Bool, Error>) {
        guard !finished else { return }
        finished = true
        task = nil
        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(with: result)
    }
}

/// What a source asked the host to solve. Never logged: the site key and challenge URL identify the source's
/// protection.
nonisolated struct TurnstileSolveRequest: Sendable, Equatable, CustomDebugStringConvertible {
    /// `https://host[:port]` of the declared site partition the solve belongs to.
    let site: String
    /// The page whose origin the widget is rendered for: same origin as `site`.
    let challengeURL: URL
    let siteKey: String
    let action: String?
    let cdata: String?

    var debugDescription: String { "TurnstileSolveRequest(<redacted>)" }
}

/// Solves one Turnstile widget and returns its token. The live implementation drives WebKit; tests inject their own.
protocol TurnstileSolving: Sendable {
    @MainActor
    func solve(
        _ request: TurnstileSolveRequest, context: NetworkOperationContext,
        admission: @escaping @Sendable () throws -> Void
    ) async throws -> String
}

// MARK: - Wrapper page

/// The minimal page that hosts the widget: Cloudflare's documented explicit render of Turnstile from its own
/// script, in the source's origin (the page's base URL), with the result reported to the host through one script
/// message handler. Nothing else is on the page.
nonisolated enum TurnstileWrapperPage {
    static let messageHandlerName = "itoTurnstile"
    static let cloudflareHost = "challenges.cloudflare.com"
    static let scriptURL = "https://challenges.cloudflare.com/turnstile/v0/api.js?onload=itoTurnstileReady&render=explicit"

    static func html(siteKey: String, action: String?, cdata: String?) -> String {
        var parameters: [String: Any] = ["sitekey": siteKey, "appearance": "interaction-only"]
        if let action { parameters["action"] = action }
        if let cdata { parameters["cData"] = cdata }
        let encoded = scriptLiteral(parameters)
        return """
        <!doctype html>
        <html><head><meta charset="utf-8">\
        <meta name="viewport" content="width=device-width, initial-scale=1">\
        <style>html,body{margin:0;min-height:100%;display:flex;align-items:center;justify-content:center}</style>\
        </head><body><div id="itoWidget"></div>
        <script>
        (function () {
          var options = \(encoded);
          var handler = window.webkit && window.webkit.messageHandlers
            && window.webkit.messageHandlers.\(messageHandlerName);
          function report(kind, value) {
            if (handler) { handler.postMessage({ kind: kind, value: value === undefined ? null : String(value) }); }
          }
          options.callback = function (token) { report("token", token); };
          options["error-callback"] = function () { report("error"); return true; };
          options["unsupported-callback"] = function () { report("error"); };
          options["timeout-callback"] = function () { report("error"); };
          options["before-interactive-callback"] = function () { report("interactive"); };
          window.itoTurnstileReady = function () {
            try { window.turnstile.render("#itoWidget", options); } catch (error) { report("error"); }
          };
        })();
        </script>
        <script src="\(scriptURL)" async defer></script>
        </body></html>
        """
    }

    /// A JSON object that is safe inside an inline script element: no value can close the element or the string.
    static func scriptLiteral(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
              var text = String(data: data, encoding: .utf8) else { return "{}" }
        for (character, replacement) in [("<", "\\u003c"), (">", "\\u003e"), ("&", "\\u0026"),
                                         ("\u{2028}", "\\u2028"), ("\u{2029}", "\\u2029")] {
            text = text.replacingOccurrences(of: character, with: replacement)
        }
        return text
    }
}

// MARK: - Navigation policy

/// Which navigations the wrapper page may make. It is one document from the host's own string; the widget adds
/// frames from Cloudflare's challenge host and nothing else, so everything but those is refused.
nonisolated enum TurnstileNavigationPolicy {
    enum Decision: Equatable { case allow, refuse }

    /// - Parameters:
    ///   - target: where the navigation goes.
    ///   - isMainFrame: whether it replaces the page rather than a frame inside it.
    ///   - wrapperStarted: whether the host's own load of the wrapper already began. Only that first navigation of
    ///     the main frame is allowed, and only to the wrapper's base URL.
    static func decide(target: URL?, isMainFrame: Bool, wrapperStarted: Bool, challengeURL: URL) -> Decision {
        guard let target, let scheme = target.scheme?.lowercased() else { return .refuse }
        if isMainFrame {
            guard !wrapperStarted else { return .refuse }
            return target == challengeURL || target.absoluteString == "about:blank" ? .allow : .refuse
        }
        switch scheme {
        case "about":
            return ["about:blank", "about:srcdoc"].contains(target.absoluteString) ? .allow : .refuse
        case "blob":
            return .allow
        case "https":
            let isCloudflare = target.host?.lowercased() == TurnstileWrapperPage.cloudflareHost
            return isCloudflare && target.user == nil && target.password == nil ? .allow : .refuse
        default:
            return .refuse
        }
    }
}

// MARK: - Driver and session

nonisolated enum TurnstilePageEvent: Sendable, Equatable, CustomDebugStringConvertible {
    /// The widget produced a token.
    case token(String)
    /// The widget reported an error, timeout or unsupported browser.
    case widgetError
    /// The widget needs the user: the page must be shown.
    case needsInteraction
    case crashed
    case navigationRefused
    /// The wrapper or the widget script failed to load.
    case loadFailed
    /// The user closed the presented page.
    case dismissed

    var debugDescription: String {
        if case .token = self { return "TurnstilePageEvent.token(<redacted>)" }
        return "TurnstilePageEvent.\(self)"
    }
}

/// One page that runs the widget. The session decides when to show it; the driver only loads, shows and ends it.
@MainActor
protocol TurnstilePageDriver: AnyObject {
    var onEvent: (@MainActor (TurnstilePageEvent) -> Void)? { get set }
    /// Loads the wrapper without showing it.
    func start()
    /// Shows the page to the user. False when nothing can show it (the app is not in the foreground).
    func present() -> Bool
    /// Ends the page, shown or not. Idempotent.
    func stop()
}

/// One solve: a hidden page for a short while, then, if the widget needs the user or does not finish, one presented
/// page. The first outcome wins; every timer, event and cancellation after it is ignored.
@MainActor
final class TurnstileSolveSession {
    struct Schedule: Sendable, Equatable {
        /// How long the hidden page may run before the user is asked.
        var headless: TimeInterval = 20
        /// How long the presented page may run.
        var presented: TimeInterval = 120
        /// The cap on both together.
        var total: TimeInterval = 150
    }

    typealias Sleeper = @Sendable (TimeInterval) async throws -> Void

    private enum Phase { case idle, headless, presented, finished }

    private let driver: any TurnstilePageDriver
    private let schedule: Schedule
    private let sleep: Sleeper
    private var phase = Phase.idle
    private var continuation: CheckedContinuation<String, Error>?
    /// Why a session that was ended before it started never will.
    private var endedBeforeStart: Error?
    private var timers: [Task<Void, Never>] = []

    init(
        driver: any TurnstilePageDriver,
        schedule: Schedule = Schedule(),
        sleep: @escaping Sleeper = { try await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1_000_000_000)) }
    ) {
        self.driver = driver
        self.schedule = schedule
        self.sleep = sleep
    }

    var isFinished: Bool { phase == .finished }

    func solve() async throws -> String {
        if let endedBeforeStart { throw endedBeforeStart }
        guard phase == .idle else { throw ProtectedSourceError(code: .invalidRequest) }
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                guard !Task.isCancelled else {
                    phase = .finished
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                phase = .headless
                driver.onEvent = { [weak self] event in self?.handle(event) }
                arm(after: schedule.headless) { $0.escalate() }
                arm(after: schedule.total) { $0.finish(.failure(ProtectedSourceError(code: .solveTimeout))) }
                driver.start()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.abort(with: CancellationError()) }
        }
    }

    /// Ends the solve from outside (cancellation, a clear of the source's data). No-op after an outcome.
    func abort(with error: Error) {
        finish(.failure(error))
    }

    private func arm(after duration: TimeInterval, _ action: @escaping @MainActor (TurnstileSolveSession) -> Void) {
        let sleep = self.sleep
        timers.append(Task { [weak self] in
            do { try await sleep(duration) } catch { return }
            guard !Task.isCancelled else { return }
            if let self { action(self) }
        })
    }

    private func escalate() {
        guard phase == .headless else { return }
        guard driver.present() else {
            finish(.failure(HostNetworkPolicyOutcome.foregroundPermissionRequired))
            return
        }
        phase = .presented
        arm(after: schedule.presented) { $0.finish(.failure(ProtectedSourceError(code: .solveTimeout))) }
    }

    private func handle(_ event: TurnstilePageEvent) {
        guard phase == .headless || phase == .presented else { return }
        switch event {
        case .token(let token):
            guard !token.isEmpty, token.utf8.count <= 4096 else {
                finish(.failure(ProtectedSourceError(code: .solveFailed)))
                return
            }
            finish(.success(token))
        case .needsInteraction: escalate()
        case .widgetError, .loadFailed: finish(.failure(ProtectedSourceError(code: .solveFailed)))
        case .crashed: finish(.failure(ProtectedSourceError(code: .rendererCrashed)))
        case .navigationRefused: finish(.failure(ProtectedSourceError(code: .navigationRefused)))
        case .dismissed: finish(.failure(ProtectedSourceError(code: .interactionDismissed)))
        }
    }

    private func finish(_ result: Result<String, Error>) {
        guard phase != .finished else { return }
        if phase == .idle, case .failure(let error) = result { endedBeforeStart = error }
        phase = .finished
        timers.forEach { $0.cancel() }
        timers.removeAll()
        driver.onEvent = nil
        driver.stop()
        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(with: result)
    }
}

// MARK: - WebKit

/// The live page: the wrapper in the source's nonpersistent website data, hidden in the app's own window until the
/// session asks to show it, then in the shared page overlay.
@MainActor
final class WebKitTurnstileDriver: NSObject, TurnstilePageDriver, WKNavigationDelegate {
    var onEvent: (@MainActor (TurnstilePageEvent) -> Void)?
    var onAdmissionRefused: (@MainActor (Error) -> Void)?

    private let store: WKWebsiteDataStore
    private let challengeURL: URL
    private let html: String
    private var webView: WKWebView?
    private var presentation: PagePresentation?
    private var wrapperStarted = false
    private var isStopped = false
    private let admission: @Sendable () throws -> Void

    init(
        store: WKWebsiteDataStore, request: TurnstileSolveRequest, html: String? = nil,
        admission: @escaping @Sendable () throws -> Void = {}
    ) {
        self.store = store
        challengeURL = request.challengeURL
        self.html = html ?? TurnstileWrapperPage.html(siteKey: request.siteKey, action: request.action, cdata: request.cdata)
        self.admission = admission
        super.init()
    }

    func start() {
        guard webView == nil, !isStopped else { return }
        guard checkAdmission() else { return }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences = .hostWebView()
        // A weak proxy: the configuration's user content controller retains its handlers.
        configuration.userContentController.add(MessageProxy(self), name: TurnstileWrapperPage.messageHandlerName)
        let page = WKWebView(frame: UIScreen.main.bounds, configuration: configuration)
        page.navigationDelegate = self
        page.alpha = 0.01
        page.isUserInteractionEnabled = false
        page.accessibilityLabel = String(
            localized: "Site verification",
            bundle: AppLocalization.bundle,
            locale: AppLocalization.locale,
            comment: "VoiceOver label of the web page that completes a website's human-verification check."
        )
        // Home is the app's own window, never an overlay that may be up at the moment. A page outside any window
        // would be throttled as hidden and might never finish its challenge.
        if let scene = PagePresentation.foregroundScene,
           let window = scene.windows.first(where: { !($0.rootViewController is PageOverlayViewController) }) {
            window.insertSubview(page, at: 0)
        }
        webView = page
        page.loadHTMLString(html, baseURL: challengeURL)
    }

    func present() -> Bool {
        guard let webView, !isStopped, presentation == nil, let host = challengeURL.host else { return false }
        guard checkAdmission() else { return false }
        presentation = PagePresentation(
            webView: webView, origin: "\(challengeURL.scheme ?? "https")://\(host)", host: host,
            onClose: { [weak self] in self?.onEvent?(.dismissed) }
        )
        return presentation != nil
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        presentation?.end()
        presentation = nil
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: TurnstileWrapperPage.messageHandlerName)
        webView?.removeFromSuperview()
        webView = nil
    }

    // MARK: Page messages

    private func checkAdmission(defersWhileBackgrounded: Bool = false) -> Bool {
        do { try admission(); return true } catch {
            if defersWhileBackgrounded, error as? HostNetworkPolicyOutcome == .foregroundPermissionRequired {
                // A live surface survives backgrounding, but does not admit new navigations until foregrounded.
                return false
            }
            onAdmissionRefused?(error)
            stop()
            return false
        }
    }

    fileprivate func receive(_ message: WKScriptMessage) {
        guard !isStopped, message.webView === webView, message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any], let kind = body["kind"] as? String else { return }
        switch kind {
        case "token":
            guard let token = body["value"] as? String else { onEvent?(.widgetError); return }
            onEvent?(.token(token))
        case "interactive": onEvent?(.needsInteraction)
        case "error": onEvent?(.widgetError)
        default: break
        }
    }

    // MARK: WKNavigationDelegate

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        guard self.webView === webView, !isStopped else { decisionHandler(.cancel); return }
        guard checkAdmission(defersWhileBackgrounded: true) else { decisionHandler(.cancel); return }
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let decision = TurnstileNavigationPolicy.decide(
            target: navigationAction.request.url, isMainFrame: isMainFrame,
            wrapperStarted: wrapperStarted, challengeURL: challengeURL
        )
        guard decision == .allow else {
            decisionHandler(.cancel)
            // A link the user tapped inside the widget (its help or privacy page) is not opened, and does not end
            // the verification; anything the page navigated to on its own does.
            if navigationAction.navigationType != .linkActivated { onEvent?(.navigationRefused) }
            return
        }
        if isMainFrame { wrapperStarted = true }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard self.webView === webView, !isStopped else { return }
        onEvent?(.crashed)
    }

    private func loadFailed(_ error: Error) {
        // A refused navigation cancels itself; its own event already decided the outcome.
        guard !isStopped, (error as? URLError)?.code != .cancelled else { return }
        onEvent?(.loadFailed)
    }

    /// Receives page messages for the driver. The user content controller retains its handlers, so the proxy holds the
    /// driver weakly.
    private final class MessageProxy: NSObject, WKScriptMessageHandler {
        private weak var target: WebKitTurnstileDriver?

        init(_ target: WebKitTurnstileDriver) { self.target = target }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.receive(message)
        }
    }
}

// MARK: - Solver

/// Solves Turnstile in the source's own website data. Cookies of the plugin's jar are mirrored into that store first,
/// so the page sees the session the plugin's requests have, and what the page sets is reconciled back by the cookie
/// coordinator.
@MainActor
final class WebKitTurnstileSolver: TurnstileSolving {
    typealias DriverFactory = @MainActor (
        WKWebsiteDataStore, TurnstileSolveRequest, @escaping @Sendable () throws -> Void
    ) -> WebKitTurnstileDriver
    private let websites: SourceWebsiteContexts
    private let cookieCoordinator: VerificationCookieCoordinatorProvider
    private let makeDriver: DriverFactory

    /// - Parameter cookieCoordinator: the cookie coordinator of one site partition of a source, as
    ///   `SourceWebsiteContexts.cookieCoordinator(for:site:cookieJar:)` returns it.
    init(
        websites: SourceWebsiteContexts, cookieCoordinator: @escaping VerificationCookieCoordinatorProvider,
        makeDriver: @escaping DriverFactory = { store, request, admission in
            WebKitTurnstileDriver(store: store, request: request, admission: admission)
        }
    ) {
        self.websites = websites
        self.cookieCoordinator = cookieCoordinator
        self.makeDriver = makeDriver
    }

    func solve(
        _ request: TurnstileSolveRequest, context: NetworkOperationContext,
        admission: @escaping @Sendable () throws -> Void = {}
    ) async throws -> String {
        try Task.checkCancellation()
        try admission()
        let dataStore = try websites.store(for: context)
        let coordinator = try cookieCoordinator(context, request.site)
        let driver = makeDriver(dataStore, request, admission)
        let session = TurnstileSolveSession(driver: driver)
        driver.onAdmissionRefused = { [weak session] error in session?.abort(with: error) }
        // Bind the exact store before hydration suspends. A retired/replaced store can never be reauthorized
        // by looking up a fresh coordinator while the page still owns its predecessor.
        let hydration = TurnstileHydrationWait()
        let retirement = websites.observeRetirement(for: context, store: dataStore) {
            session.abort(with: CancellationError())
            hydration.cancel()
        }
        defer { if let retirement { websites.removeObserver(retirement) } }
        guard retirement != nil else { throw CancellationError() }
        let hydrated = try await withTaskCancellationHandler {
            try await hydration.wait(for: coordinator)
        } onCancel: {
            Task { @MainActor in hydration.cancel() }
        }
        try Task.checkCancellation()
        guard !session.isFinished else { throw CancellationError() }
        guard hydrated else { throw ProtectedSourceError(code: .cookieStoreUnavailable) }
        // Cookie hydration suspends: source/account/trust may have changed while WebKit was answering.
        try admission()
        return try await session.solve()
    }
}
