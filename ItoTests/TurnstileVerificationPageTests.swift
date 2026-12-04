import Foundation
import Testing
import WebKit
import ito_runner
@testable import Ito

/// A page the test drives: it records what the session did to it and emits the events the test chooses.
@MainActor
final class FakeTurnstileDriver: TurnstilePageDriver {
    var onEvent: (@MainActor (TurnstilePageEvent) -> Void)?
    var canPresent = true
    private(set) var started = 0
    private(set) var presented = 0
    private(set) var stopped = 0

    func start() { started += 1 }

    func present() -> Bool {
        presented += 1
        return canPresent
    }

    func stop() { stopped += 1 }

    func emit(_ event: TurnstilePageEvent) { onEvent?(event) }
}

@MainActor
struct TurnstileVerificationPageTests {
    private static let challengeURL = URL(string: "https://source.example/@waf/challenge")!

    // MARK: Wrapper page

    /// The options object the wrapper page assigns, parsed back out of its script.
    private func options(of html: String) throws -> [String: Any] {
        let start = try #require(html.range(of: "var options = "))
        let end = try #require(html.range(of: ";\n  var handler", range: start.upperBound..<html.endIndex))
        let data = Data(html[start.upperBound..<end.lowerBound].utf8)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func theWrapperRendersTheDocumentedExplicitWidgetWithItsParameters() throws {
        let html = TurnstileWrapperPage.html(siteKey: "1x00000000000000000000AA", action: "login", cdata: "abc_123")
        let parsed = try options(of: html)

        #expect(parsed["sitekey"] as? String == "1x00000000000000000000AA")
        #expect(parsed["action"] as? String == "login")
        #expect(parsed["cData"] as? String == "abc_123")
        #expect(parsed["appearance"] as? String == "interaction-only")
        #expect(html.contains("src=\"https://challenges.cloudflare.com/turnstile/v0/api.js?onload=itoTurnstileReady&render=explicit\""))
        #expect(html.contains("window.webkit.messageHandlers.itoTurnstile"))
        let withoutOptional = try options(of: TurnstileWrapperPage.html(siteKey: "key", action: nil, cdata: nil))
        #expect(withoutOptional["action"] == nil && withoutOptional["cData"] == nil)
    }

    @Test func parametersCanNeverBreakOutOfTheScript() throws {
        let hostile = ["</script><img src=x onerror=alert(1)>", "\"};alert(1);//", "<!--", "a&b\u{2028}\u{2029}", "\\\"'`${x}"]
        for value in hostile {
            let html = TurnstileWrapperPage.html(siteKey: value, action: value, cdata: value)
            let parsed = try options(of: html)
            #expect(parsed["sitekey"] as? String == value)
            #expect(parsed["action"] as? String == value)
            #expect(parsed["cData"] as? String == value)
            // Only the page's own two scripts close.
            #expect(html.components(separatedBy: "</script>").count == 3)
            #expect(!html.contains("<img"))
            let literal = TurnstileWrapperPage.scriptLiteral(["v": value])
            #expect(!literal.contains("<") && !literal.contains(">") && !literal.contains("&"))
            #expect(!literal.contains("\u{2028}") && !literal.contains("\u{2029}"))
        }
    }

    // MARK: Navigation

    @Test func onlyTheWrapperAndCloudflaresFramesMayNavigate() {
        func decide(_ url: String?, main: Bool, started: Bool = true) -> TurnstileNavigationPolicy.Decision {
            TurnstileNavigationPolicy.decide(target: url.flatMap(URL.init(string:)), isMainFrame: main, wrapperStarted: started, challengeURL: Self.challengeURL)
        }
        // The host's own load of the wrapper, once.
        #expect(decide(Self.challengeURL.absoluteString, main: true, started: false) == .allow)
        #expect(decide(Self.challengeURL.absoluteString, main: true) == .refuse)
        #expect(decide("https://source.example/other", main: true, started: false) == .refuse)
        // The widget's frames.
        #expect(decide("https://challenges.cloudflare.com/cdn-cgi/challenge-platform/h/b/turnstile/if/ov2/av0/x", main: false) == .allow)
        #expect(decide("about:blank", main: false) == .allow)
        #expect(decide("about:srcdoc", main: false) == .allow)
        #expect(decide("blob:https://source.example/id", main: false) == .allow)
        // Everything else, in any frame.
        #expect(decide("https://challenges.cloudflare.com/x", main: true) == .refuse)
        for refused in ["https://evil.example/", "https://source.example/", "http://challenges.cloudflare.com/", "https://challenges.cloudflare.com.evil.example/",
                        "https://user:pw@challenges.cloudflare.com/", "data:text/html,x", "file:///etc/passwd", "javascript:alert(1)", "itms-apps://x", "about:config"] {
            #expect(decide(refused, main: false) == .refuse, "\(refused)")
        }
        #expect(decide(nil, main: false) == .refuse)
    }

    // MARK: Session

    @MainActor
    private struct Rig {
        let driver = FakeTurnstileDriver()
        let sleeps = VerificationHeldSleeps()
        let session: TurnstileSolveSession

        init(schedule: TurnstileSolveSession.Schedule = .init()) {
            let sleeps = sleeps
            session = TurnstileSolveSession(driver: driver, schedule: schedule, sleep: { await sleeps.sleep($0); try Task.checkCancellation() })
        }

        /// Starts the solve and waits until its two deadlines are armed.
        func run() async -> Task<String, Error> {
            let session = session
            let task = Task { try await session.solve() }
            await sleeps.waitForRequests(2)
            return task
        }
    }

    @Test func aHeadlessPageThatSolvesNeverShowsAnything() async throws {
        let rig = Rig()
        let task = await rig.run()
        #expect(rig.driver.started == 1)
        #expect(await rig.sleeps.requested == [20, 150])

        rig.driver.emit(.token("solved-token"))

        #expect(try await task.value == "solved-token")
        #expect(rig.driver.presented == 0)
        #expect(rig.driver.stopped == 1)
        #expect(rig.session.isFinished)
    }

    @Test func aWidgetThatNeedsTheUserEscalatesAtOnceToOnePresentedPage() async throws {
        let rig = Rig()
        let task = await rig.run()

        rig.driver.emit(.needsInteraction)
        rig.driver.emit(.needsInteraction)
        #expect(rig.driver.presented == 1)
        await rig.sleeps.waitForRequests(3)
        #expect(await rig.sleeps.requested == [20, 150, 120])
        rig.driver.emit(.token("human-token"))

        #expect(try await task.value == "human-token")
        #expect(rig.driver.presented == 1)
    }

    @Test func aHeadlessPageThatDoesNotFinishInTwentySecondsEscalatesThenTimesOutAfterTwoMinutes() async throws {
        let rig = Rig()
        let task = await rig.run()

        await rig.sleeps.release(0)
        await rig.sleeps.waitForRequests(3)
        #expect(rig.driver.presented == 1)
        #expect(await rig.sleeps.requested == [20, 150, 120])
        await rig.sleeps.release(2)

        await #expect(throws: ProtectedSourceError(code: .solveTimeout)) { try await task.value }
        #expect(rig.driver.stopped == 1)
    }

    @Test func theTotalCapEndsASolveThatNeverEscalated() async throws {
        let rig = Rig()
        let task = await rig.run()

        await rig.sleeps.release(1)

        await #expect(throws: ProtectedSourceError(code: .solveTimeout)) { try await task.value }
        #expect(rig.driver.presented == 0)
        #expect(rig.driver.stopped == 1)
    }

    @Test func escalatingWithoutAForegroundSceneAsksForTheForeground() async throws {
        let rig = Rig()
        rig.driver.canPresent = false
        let task = await rig.run()

        rig.driver.emit(.needsInteraction)

        await #expect(throws: HostNetworkPolicyOutcome.foregroundPermissionRequired) { try await task.value }
        #expect(rig.driver.stopped == 1)
    }

    @Test func eachPageFailureHasItsOwnCode() async throws {
        let cases: [(TurnstilePageEvent, ProtectedSourceErrorCode)] = [
            (.dismissed, .interactionDismissed), (.crashed, .rendererCrashed), (.navigationRefused, .navigationRefused),
            (.widgetError, .solveFailed), (.loadFailed, .solveFailed), (.token(""), .solveFailed),
            (.token(String(repeating: "x", count: 4097)), .solveFailed)
        ]
        for (event, code) in cases {
            let rig = Rig()
            let task = await rig.run()
            rig.driver.emit(event)
            await #expect(throws: ProtectedSourceError(code: code), "\(event)") { try await task.value }
            #expect(rig.driver.stopped == 1)
        }
    }

    @Test func theFirstOutcomeWinsAndLaterOnesAreIgnored() async throws {
        let rig = Rig()
        let task = await rig.run()

        rig.driver.emit(.dismissed)
        rig.driver.emit(.token("late-token"))
        await rig.sleeps.releaseAll()

        await #expect(throws: ProtectedSourceError(code: .interactionDismissed)) { try await task.value }
        #expect(rig.driver.stopped == 1)
        #expect(rig.driver.onEvent == nil)
    }

    @Test func cancellingEndsThePageAndADeliveredTokenIsIgnored() async throws {
        let rig = Rig()
        let task = await rig.run()

        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }

        #expect(rig.driver.stopped == 1)
        rig.driver.emit(.token("late-token"))
        #expect(rig.session.isFinished)
    }

    @Test func aSessionEndedBeforeItStartedNeverLoadsAPage() async throws {
        let rig = Rig()
        rig.session.abort(with: CancellationError())

        await #expect(throws: CancellationError.self) { try await rig.session.solve() }
        #expect(rig.driver.started == 0)
    }

    @Test func aSolveCannotBeStartedTwice() async throws {
        let rig = Rig()
        let task = await rig.run()
        await #expect(throws: ProtectedSourceError(code: .invalidRequest)) { try await rig.session.solve() }
        rig.driver.emit(.token("t"))
        _ = try await task.value
    }

    // MARK: Live WebKit page

    /// Runs a real page whose own script stands in for the widget: nothing here reaches the network.
    private func solve(html: String) async throws -> String {
        let request = TurnstileSolveRequest(site: "https://fixture.invalid", challengeURL: URL(string: "https://fixture.invalid/challenge")!, siteKey: "key", action: nil, cdata: nil)
        let driver = WebKitTurnstileDriver(store: .nonPersistent(), request: request, html: html)
        return try await TurnstileSolveSession(driver: driver).solve()
    }

    @Test func aTokenPostedByThePagesMainFrameIsDelivered() async throws {
        let token = try await solve(html: "<script>window.webkit.messageHandlers.itoTurnstile.postMessage({kind:'token',value:'main-frame-token'})</script>")
        #expect(token == "main-frame-token")
    }

    @Test func aMessageFromAnotherFrameIsIgnored() async throws {
        // The frame posts a token first; only the main frame's later error may decide the outcome.
        let html = """
        <iframe srcdoc="<script>window.webkit.messageHandlers.itoTurnstile.postMessage({kind:'token',value:'frame-token'})</script>"></iframe>
        <script>window.addEventListener('load', function () { window.webkit.messageHandlers.itoTurnstile.postMessage({kind:'error'}) })</script>
        """
        await #expect(throws: ProtectedSourceError(code: .solveFailed)) { try await solve(html: html) }
    }

    @Test func aPageThatNavigatesAwayIsRefused() async throws {
        await #expect(throws: ProtectedSourceError(code: .navigationRefused)) {
            try await solve(html: "<script>window.location.href = 'https://elsewhere.invalid/'</script>")
        }
    }

    @Test func theRealSolverRechecksAdmissionAfterHydrationBeforeStartingWebKit() async throws {
        let contexts = VerificationFixtureContexts()
        let context = contexts.context()
        let store = ScriptedCookieStore()
        store.holdsReads = true
        let jar = PluginCookieJar(keychain: InMemoryPluginSecretKeychain())
        let cookies = try #require(SourceCookieCoordinator(
            pluginID: "plugin.test", site: "https://source.example", cookieJar: jar, store: store
        ))
        let solver = WebKitTurnstileSolver(websites: SourceWebsiteContexts(), cookieCoordinator: { _, _ in cookies })
        let permitted = VerificationTrustFlag()
        let request = TurnstileSolveRequest(
            site: "https://source.example", challengeURL: Self.challengeURL, siteKey: "test-key", action: nil, cdata: nil
        )
        let solving = Task {
            try await solver.solve(request, context: context, admission: {
                if !permitted.value { throw ProtectedSourceError(code: .verificationUnavailablePinned) }
            })
        }
        await store.waitForHeldRead()
        permitted.value = false
        store.holdsReads = false
        store.releaseReads()
        await #expect(throws: ProtectedSourceError(code: .verificationUnavailablePinned)) { try await solving.value }
    }

    @Test func everyWebKitNavigationRechecksItsLiveAuthority() async throws {
        let counter = SourceVerificationCoordinatorCounter()
        let request = TurnstileSolveRequest(
            site: "https://source.example", challengeURL: Self.challengeURL, siteKey: "test-key", action: nil, cdata: nil
        )
        // Authority is valid when the page is created, but gone when WebKit asks to navigate its first document.
        let driver = WebKitTurnstileDriver(
            store: .nonPersistent(), request: request,
            html: "<script>window.webkit.messageHandlers.itoTurnstile.postMessage({kind:'token',value:'must-not-arrive'})</script>",
            admission: { if counter.next() > 1 { throw HostNetworkPolicyOutcome.hardUserBlocked } }
        )
        let session = TurnstileSolveSession(driver: driver)
        driver.onAdmissionRefused = { [weak session] error in session?.abort(with: error) }
        await #expect(throws: HostNetworkPolicyOutcome.hardUserBlocked) { try await session.solve() }
        #expect(session.isFinished)
    }

    @Test func retiringTheStoreCancelsTheSolverWhileHydrationIsStillPending() async throws {
        let contexts = VerificationFixtureContexts()
        let context = contexts.context()
        let websites = SourceWebsiteContexts()
        let store = ScriptedCookieStore()
        store.holdsReads = true
        let jar = PluginCookieJar(keychain: InMemoryPluginSecretKeychain())
        let cookies = try #require(SourceCookieCoordinator(
            pluginID: context.sourceID, site: "https://source.example", cookieJar: jar, store: store
        ))
        let solver = WebKitTurnstileSolver(websites: websites, cookieCoordinator: { _, _ in cookies })
        let request = TurnstileSolveRequest(
            site: "https://source.example", challengeURL: Self.challengeURL, siteKey: "test-key", action: nil, cdata: nil
        )
        let solving = Task { try await solver.solve(request, context: context) }

        await store.waitForHeldRead()
        websites.retire(pluginID: context.sourceID)
        await #expect(throws: CancellationError.self) { try await solving.value }
        #expect(throws: ProtectedSourceError(code: .staleContext)) { try websites.store(for: context) }
        store.holdsReads = false
        store.releaseReads()
    }
}
