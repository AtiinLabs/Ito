import Foundation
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
