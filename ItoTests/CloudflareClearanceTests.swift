import Foundation
import Security
import Testing
import WebKit
import ito_runner
@testable import Ito

@MainActor
struct CloudflareClearanceTests {
    private static let challengeURL = URL(string: "https://fixture.invalid/")!

    private func clearance(_ value: String, domain: String = "fixture.invalid", path: String = "/") throws -> HTTPCookie {
        try #require(HTTPCookie(properties: [.domain: domain, .path: path, .name: "cf_clearance", .value: value]))
    }

    private func makeAuthority() -> (ManualNetworkPathObserver, PluginNetworkContexts, NetworkRequestAuthority) {
        let path = ManualNetworkPathObserver(initial: .init(status: .satisfied))
        let policy = NetworkPolicyCenter(path: path)
        policy.enterForeground()
        let contexts = PluginNetworkContexts(epochs: ["fixture": String(repeating: "a", count: 32)], policy: policy)
        let context = contexts.context(pluginID: "fixture", PluginNetworkOperation(purpose: .foregroundReading, operationID: UUID()))
        return (path, contexts, NetworkRequestAuthority(contexts: contexts, context: context))
    }

    // MARK: Newer clearance

    @Test func onlyANewOrChangedClearanceIsNewerThanThePriorOnes() throws {
        let prior = CloudflareChallenge.clearanceValues(in: [try clearance("old"), try clearance("other-path", path: "/x")])

        #expect(CloudflareChallenge.newClearances(in: [try clearance("old")], since: prior).isEmpty)
        #expect(CloudflareChallenge.newClearances(in: [try clearance("old"), try clearance("other-path", path: "/x")], since: prior).isEmpty)
        #expect(CloudflareChallenge.newClearances(in: [try clearance("new")], since: prior).map(\.value) == ["new"])
        #expect(CloudflareChallenge.newClearances(in: [try clearance("old", domain: "sub.fixture.invalid")], since: prior).count == 1)
        let unrelated = try #require(HTTPCookie(properties: [.domain: "fixture.invalid", .path: "/", .name: "other", .value: "new"]))
        #expect(CloudflareChallenge.newClearances(in: [unrelated], since: prior).isEmpty)
        #expect(CloudflareChallenge.newClearances(in: [try clearance("first")], since: [:]).count == 1)
    }

    @Test func aClearanceThatWasAlreadyInTheStoreDoesNotSatisfyTheChallenge() async throws {
        let (path, contexts, authority) = makeAuthority()
        let websites = SourceWebsiteContexts()
        let store = try websites.store(for: authority.context)
        await store.httpCookieStore.setCookie(try clearance("old"))
        let loaded = AsyncStream<WKWebView>.makeStream()
        let results = AsyncStream<Result<AppNetCloudflareResolution, Error>>.makeStream()
        let challenge = CloudflareChallenge(
            url: Self.challengeURL, authority: authority, websites: websites, userAgent: .testing("Agent/1"),
            presentsPage: false, loadPage: { page, _ in loaded.continuation.yield(page) },
            completion: { results.continuation.yield($0) }
        )
        let inspections = AsyncStream<Void>.makeStream()
        challenge.onCookieInspection = { inspections.continuation.yield() }
        challenge.start()

        // The page is not loaded before the store's clearances are known.
        var loadedPages = loaded.stream.makeAsyncIterator()
        let page = try #require(await loadedPages.next())
        challenge.webView(page, didFinish: nil)
        var seen = inspections.stream.makeAsyncIterator()
        _ = await seen.next()

        // The unchanged clearance did not end the challenge; a newly written one does.
        await store.httpCookieStore.setCookie(try clearance("new"))
        var iterator = results.stream.makeAsyncIterator()
        let resolution = try #require(await iterator.next()).get()

        #expect(resolution.cookies.filter { $0.name == "cf_clearance" }.map(\.value) == ["new"])
        #expect(resolution.userAgent == "Agent/1")
        withExtendedLifetime((path, contexts)) {}
    }

    @Test func aFirstClearanceSatisfiesAChallengeOnAnEmptyStore() async throws {
        let (path, contexts, authority) = makeAuthority()
        let websites = SourceWebsiteContexts()
        let store = try websites.store(for: authority.context)
        let loaded = AsyncStream<WKWebView>.makeStream()
        let results = AsyncStream<Result<AppNetCloudflareResolution, Error>>.makeStream()
        let challenge = CloudflareChallenge(
            url: Self.challengeURL, authority: authority, websites: websites, userAgent: .testing("Agent/1"),
            presentsPage: false, loadPage: { page, _ in loaded.continuation.yield(page) },
            completion: { results.continuation.yield($0) }
        )
        challenge.start()
        var loadedPages = loaded.stream.makeAsyncIterator()
        _ = await loadedPages.next()

        await store.httpCookieStore.setCookie(try clearance("first"))
        var iterator = results.stream.makeAsyncIterator()

        #expect(try #require(await iterator.next()).get().cookies.map(\.value) == ["first"])
        withExtendedLifetime((path, contexts)) {}
    }

    @Test func scopedRetirementStopsTheChallengeBeforeItsInitialCookieReadReturns() throws {
        let (path, contexts, authority) = makeAuthority()
        let websites = SourceWebsiteContexts()
        var outcome: Result<AppNetCloudflareResolution, Error>?
        var loaded = false
        let challenge = CloudflareChallenge(
            url: Self.challengeURL, authority: authority, websites: websites, userAgent: .testing("Agent/1"),
            presentsPage: false, loadPage: { _, _ in loaded = true },
            completion: { outcome = $0 }
        )
        challenge.start()
        #expect(challenge.webView != nil)
        websites.retire(pluginID: authority.context.sourceID)
        #expect(challenge.webView == nil)
        #expect(!loaded)
        let result = try #require(outcome)
        #expect(throws: CancellationError.self) { try result.get() }
        withExtendedLifetime((path, contexts)) {}
    }

    // MARK: Source cookie coordination

    @MainActor
    private final class CookieFixture {
        let path: ManualNetworkPathObserver
        let contexts: PluginNetworkContexts
        let authority: NetworkRequestAuthority
        let websites = SourceWebsiteContexts()
        let keychain = InMemoryPluginSecretKeychain()
        lazy var jar = PluginCookieJar(keychain: keychain)
        let store = ScriptedCookieStore()
        let loaded = AsyncStream<WKWebView>.makeStream()
        let results = AsyncStream<Result<AppNetCloudflareResolution, Error>>.makeStream()
        private(set) var pageLoads = 0

        @MainActor
        init() {
            let path = ManualNetworkPathObserver(initial: .init(status: .satisfied))
            let policy = NetworkPolicyCenter(path: path)
            policy.enterForeground()
            let contexts = PluginNetworkContexts(epochs: ["fixture": String(repeating: "a", count: 32)], policy: policy)
            let context = contexts.context(pluginID: "fixture", PluginNetworkOperation(purpose: .foregroundReading, operationID: UUID()))
            self.path = path
            self.contexts = contexts
            authority = NetworkRequestAuthority(contexts: contexts, context: context)
        }

        @MainActor
        func coordinator(site: String = "https://fixture.invalid") throws -> SourceCookieCoordinator {
            try #require(SourceCookieCoordinator(pluginID: "fixture", site: site, cookieJar: jar, store: store))
        }

        @MainActor
        func challenge(provider: CloudflareCookieCoordinatorProvider?) -> CloudflareChallenge {
            let loaded = loaded, results = results
            return CloudflareChallenge(
                url: CloudflareClearanceTests.challengeURL, authority: authority, websites: websites,
                userAgent: .testing("Agent/1"), presentsPage: false, cookieCoordinatorProvider: provider,
                loadPage: { [weak self] page, _ in
                    self?.pageLoads += 1
                    loaded.continuation.yield(page)
                },
                completion: { results.continuation.yield($0) }
            )
        }
    }

    private func siteCookie(_ name: String, _ value: String = "v") throws -> HTTPCookie {
        try #require(HTTPCookie(properties: [.domain: "fixture.invalid", .path: "/", .name: name, .value: value]))
    }

    @Test func theSourcesJarCookiesAreInTheStoreBeforeThePageLoads() async throws {
        let fixture = CookieFixture()
        try fixture.jar.store([try siteCookie("sid", "jar-value")], pluginID: "fixture")
        let coordinator = try fixture.coordinator()
        fixture.store.holdsReads = true
        var loadedPages = fixture.loaded.stream.makeAsyncIterator()
        let challenge = fixture.challenge(provider: { _, _ in coordinator })
        challenge.start()

        // The mirror's readback is still pending, so navigation must not start yet.
        await fixture.store.waitForHeldRead()
        #expect(fixture.pageLoads == 0)
        #expect(challenge.webView != nil)
        fixture.store.holdsReads = false
        fixture.store.releaseReads()

        let page = try #require(await loadedPages.next())
        #expect(challenge.webView === page)
        #expect(fixture.pageLoads == 1)
        #expect(fixture.store.setCalls.map(\.name) == ["sid"])
        #expect(fixture.store.setCalls.first?.value == "jar-value")
        challenge.finish(.failure(CancellationError()))
        withExtendedLifetime((fixture.path, fixture.contexts)) {}
    }

    @Test func aCoordinatorOutsideTheDeclaredSiteNeverGivesThePageTheJar() async throws {
        let fixture = CookieFixture()
        try fixture.jar.store([try siteCookie("sid")], pluginID: "fixture")
        let other = try fixture.coordinator(site: "https://other.invalid")
        var results = fixture.results.stream.makeAsyncIterator()
        let wrongSite = fixture.challenge(provider: { _, _ in other })
        wrongSite.start()

        let refused = try #require(await results.next())
        #expect(throws: ProtectedSourceError(code: .siteNotPermitted)) { try refused.get() }
        #expect(fixture.store.setCalls.isEmpty && fixture.store.readCount == 0)
        #expect(wrongSite.webView == nil)

        // A provider that finds no declared partition leaves the page unhydrated and the jar unread.
        var pages = fixture.loaded.stream.makeAsyncIterator()
        let undeclared = fixture.challenge(provider: { _, _ in nil })
        undeclared.start()
        _ = try #require(await pages.next())
        #expect(fixture.store.setCalls.isEmpty && fixture.store.readCount == 0)
        undeclared.finish(.failure(CancellationError()))
        withExtendedLifetime((fixture.path, fixture.contexts)) {}
    }

    @Test func aClearanceIsHandedBackOnlyAfterThePagesCookiesReachTheJar() async throws {
        let fixture = CookieFixture()
        let coordinator = try fixture.coordinator()
        let store = try fixture.websites.store(for: fixture.authority.context)
        var pages = fixture.loaded.stream.makeAsyncIterator()
        var results = fixture.results.stream.makeAsyncIterator()
        let challenge = fixture.challenge(provider: { _, _ in coordinator })
        challenge.start()
        _ = try #require(await pages.next())

        // The page sets a site cookie; the store read that reconciles it with the jar is held.
        fixture.store.holdsReads = true
        fixture.store.siteSets(try siteCookie("page-session", "from-page"))
        await store.httpCookieStore.setCookie(try clearance("first"))
        await fixture.store.waitForHeldRead()
        #expect(fixture.jar.records(pluginID: "fixture").value?.contains { $0.name == "page-session" } != true)

        fixture.store.holdsReads = false
        fixture.store.releaseReads()
        let resolution = try #require(await results.next()).get()
        #expect(resolution.cookies.map(\.name) == ["cf_clearance"])
        #expect(resolution.jarReconciled)
        #expect(fixture.jar.records(pluginID: "fixture").value?.contains { $0.name == "page-session" } == true)
        #expect(fixture.jar.records(pluginID: "fixture").value?.contains { $0.name == "cf_clearance" } != true)
        withExtendedLifetime((fixture.path, fixture.contexts)) {}
    }

    @Test func aKeychainFailureWhileReconcilingEndsTheChallengeWithoutAResolution() async throws {
        let fixture = CookieFixture()
        let coordinator = try fixture.coordinator()
        let store = try fixture.websites.store(for: fixture.authority.context)
        var pages = fixture.loaded.stream.makeAsyncIterator()
        var results = fixture.results.stream.makeAsyncIterator()
        let challenge = fixture.challenge(provider: { _, _ in coordinator })
        challenge.start()
        _ = try #require(await pages.next())

        fixture.keychain.failingStatus = errSecInteractionNotAllowed
        fixture.store.siteSets(try siteCookie("page-session", "from-page"))
        await store.httpCookieStore.setCookie(try clearance("first"))

        let result = try #require(await results.next())
        #expect(throws: ProtectedSourceError(code: .cookieStoreUnavailable)) { try result.get() }
        #expect(challenge.webView == nil)
        withExtendedLifetime((fixture.path, fixture.contexts)) {}
    }

    @Test func aClearOrRevocationWhileTheJarIsHydratingEndsTheChallengeBeforeAnyLoad() async throws {
        for revokesAuthority in [false, true] {
            let fixture = CookieFixture()
            try fixture.jar.store([try siteCookie("sid")], pluginID: "fixture")
            let coordinator = try fixture.coordinator()
            fixture.store.holdsReads = true
            var results = fixture.results.stream.makeAsyncIterator()
            let evaluations = AsyncStream<Void>.makeStream()
            let challenge = fixture.challenge(provider: { _, _ in coordinator })
            challenge.onPolicyEvaluation = { evaluations.continuation.yield() }
            challenge.start()
            await fixture.store.waitForHeldRead()

            if revokesAuthority {
                fixture.contexts.replaceEpochs(["fixture": String(repeating: "b", count: 32)])
                var evaluated = evaluations.stream.makeAsyncIterator()
                _ = await evaluated.next()
            } else {
                fixture.websites.retire(pluginID: "fixture")
            }
            let result = try #require(await results.next())
            #expect(throws: (any Error).self) { try result.get() }
            #expect(challenge.webView == nil)

            fixture.store.holdsReads = false
            fixture.store.releaseReads()
            // The hydration job is serial with this barrier, so its late continuation has run by now.
            _ = await coordinator.barrier()
            var pages = fixture.loaded.stream.makeAsyncIterator()
            fixture.loaded.continuation.finish()
            #expect(await pages.next() == nil)
            withExtendedLifetime((fixture.path, fixture.contexts)) {}
        }
    }

    // MARK: Joined solves

    private final class Challenges {
        private(set) var made: [(challenge: CloudflareChallenge, url: URL)] = []
        let websites: SourceWebsiteContexts

        init(websites: SourceWebsiteContexts) { self.websites = websites }

        @MainActor
        func make(_ url: URL, _ authority: NetworkRequestAuthority, _ completion: @escaping (Result<AppNetCloudflareResolution, Error>) -> Void) -> CloudflareChallenge {
            let challenge = CloudflareChallenge(
                url: url, authority: authority, websites: websites, userAgent: .testing("Agent/1"),
                presentsPage: false, loadPage: { _, _ in }, completion: completion
            )
            made.append((challenge, url))
            return challenge
        }
    }

    private func manager(_ challenges: Challenges, websites: SourceWebsiteContexts) -> CloudflareManager {
        CloudflareManager(websites: websites, userAgent: .testing("Agent/1"), makeChallenge: { url, authority, completion in
            challenges.make(url, authority, completion)
        })
    }

    /// Follows how many waiters the manager has, as it changes.
    @MainActor
    private final class Waiters {
        private var seen: [Int] = []
        private var cursor = 0
        private var pending: CheckedContinuation<Void, Never>?

        init(of manager: CloudflareManager) {
            manager.onWaiterCountChange = { [weak self] count in self?.record(count) }
        }

        private func record(_ count: Int) {
            seen.append(count)
            let waiting = pending
            pending = nil
            waiting?.resume()
        }

        /// Returns once the manager has reported exactly `count` waiters since the last return.
        func wait(for count: Int) async {
            while true {
                while cursor < seen.count {
                    let value = seen[cursor]
                    cursor += 1
                    if value == count { return }
                }
                await withCheckedContinuation { pending = $0 }
            }
        }
    }

    @Test func concurrentSolvesOfOneSiteJoinOnePage() async throws {
        let (path, contexts, authority) = makeAuthority()
        let websites = SourceWebsiteContexts()
        let challenges = Challenges(websites: websites)
        let manager = manager(challenges, websites: websites)
        let waiters = Waiters(of: manager)

        let first = Task { try await manager.resolveChallenge(for: Self.challengeURL, authority: authority) }
        let second = Task { try await manager.resolveChallenge(for: URL(string: "https://fixture.invalid/other")!, authority: authority) }
        await waiters.wait(for: 2)
        #expect(challenges.made.count == 1)

        let challenge = try #require(challenges.made.first?.challenge)
        challenge.resolve(cookies: [try clearance("shared")], in: try #require(challenge.webView))

        let results = try await [first.value, second.value]
        #expect(results.map { $0.cookies.map(\.value) } == [["shared"], ["shared"]])
        #expect(challenges.made.count == 1)
        withExtendedLifetime((path, contexts)) {}
    }

    @Test func aDifferentSiteOrSourceSolvesOnItsOwnPage() async throws {
        let (path, contexts, authority) = makeAuthority()
        let otherContext = contexts.context(pluginID: "other", PluginNetworkOperation(purpose: .foregroundReading, operationID: UUID()))
        let other = NetworkRequestAuthority(contexts: contexts, context: otherContext)
        let websites = SourceWebsiteContexts()
        let challenges = Challenges(websites: websites)
        let manager = manager(challenges, websites: websites)
        let waiters = Waiters(of: manager)

        let tasks = [
            Task { try await manager.resolveChallenge(for: Self.challengeURL, authority: authority) },
            Task { try await manager.resolveChallenge(for: URL(string: "https://elsewhere.invalid/")!, authority: authority) },
            Task { try await manager.resolveChallenge(for: Self.challengeURL, authority: other) }
        ]
        await waiters.wait(for: 3)
        #expect(challenges.made.count == 3)
        for made in challenges.made {
            made.challenge.finish(.failure(CancellationError()))
        }
        for task in tasks { await #expect(throws: CancellationError.self) { try await task.value } }
        withExtendedLifetime((path, contexts)) {}
    }

    @Test func aCancelledJoinerLeavesTheOthersAndThePageAlone() async throws {
        let (path, contexts, authority) = makeAuthority()
        let websites = SourceWebsiteContexts()
        let challenges = Challenges(websites: websites)
        let manager = manager(challenges, websites: websites)
        let waiters = Waiters(of: manager)

        let leaving = Task { try await manager.resolveChallenge(for: Self.challengeURL, authority: authority) }
        let staying = Task { try await manager.resolveChallenge(for: Self.challengeURL, authority: authority) }
        await waiters.wait(for: 2)
        let challenge = try #require(challenges.made.first?.challenge)

        leaving.cancel()
        await #expect(throws: CancellationError.self) { try await leaving.value }
        await waiters.wait(for: 1)
        #expect(challenge.webView != nil)

        challenge.resolve(cookies: [try clearance("kept")], in: try #require(challenge.webView))
        #expect(try await staying.value.cookies.map(\.value) == ["kept"])
        withExtendedLifetime((path, contexts)) {}
    }

    @Test func thePageEndsWhenItsLastWaiterIsGoneAndALaterSolveStartsAgain() async throws {
        let (path, contexts, authority) = makeAuthority()
        let websites = SourceWebsiteContexts()
        let challenges = Challenges(websites: websites)
        let manager = manager(challenges, websites: websites)
        let waiters = Waiters(of: manager)

        let only = Task { try await manager.resolveChallenge(for: Self.challengeURL, authority: authority) }
        await waiters.wait(for: 1)
        let first = try #require(challenges.made.first?.challenge)
        only.cancel()
        await #expect(throws: CancellationError.self) { try await only.value }
        await waiters.wait(for: 0)
        #expect(first.webView == nil)

        let again = Task { try await manager.resolveChallenge(for: Self.challengeURL, authority: authority) }
        await waiters.wait(for: 1)
        #expect(challenges.made.count == 2)
        let second = try #require(challenges.made.last?.challenge)
        second.resolve(cookies: [try clearance("again")], in: try #require(second.webView))
        #expect(try await again.value.cookies.map(\.value) == ["again"])
        withExtendedLifetime((path, contexts)) {}
    }
}
