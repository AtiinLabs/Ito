import Foundation
import Security
import Testing
import ito_runner
@testable import Ito

/// A WebKit cookie store the test drives: reads can be held until released, sets can be dropped.
@MainActor
final class ScriptedCookieStore: SourceCookieStore {
    private(set) var cookies: [HTTPCookie] = []
    private(set) var setCalls: [HTTPCookie] = []
    private(set) var deleteCalls: [HTTPCookie] = []
    private(set) var readCount = 0
    private(set) var isObserving = false
    var readsFail = false
    var dropsSets = false
    var holdsReads = false
    private var held: [(CheckedContinuation<[HTTPCookie]?, Never>, [HTTPCookie]?)] = []
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []
    private var onChange: (@MainActor () -> Void)?

    func readAll() async -> [HTTPCookie]? {
        readCount += 1
        let snapshot = readsFail ? nil : cookies
        guard holdsReads else { return snapshot }
        return await withCheckedContinuation { continuation in
            held.append((continuation, snapshot))
            heldWaiters.forEach { $0.resume() }
            heldWaiters.removeAll()
        }
    }

    func set(_ cookie: HTTPCookie) async {
        setCalls.append(cookie)
        guard !dropsSets else { return }
        replace(cookie)
    }

    func delete(_ cookie: HTTPCookie) async {
        deleteCalls.append(cookie)
        cookies.removeAll { CookieIdentity($0) == CookieIdentity(cookie) }
    }

    func observe(_ onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        isObserving = true
    }

    func stopObserving() {
        onChange = nil
        isObserving = false
    }

    /// A site (or the page) set this cookie; the store notifies its observer.
    func siteSets(_ cookie: HTTPCookie) {
        replace(cookie)
        onChange?()
    }

    func siteDeletes(_ identity: CookieIdentity) {
        cookies.removeAll { CookieIdentity($0) == identity }
        onChange?()
    }

    func wipe() { cookies.removeAll() }

    func waitForHeldRead() async {
        if !held.isEmpty { return }
        await withCheckedContinuation { heldWaiters.append($0) }
    }

    func releaseReads() {
        let released = held
        held.removeAll()
        released.forEach { $0.0.resume(returning: $0.1) }
    }

    private func replace(_ cookie: HTTPCookie) {
        cookies.removeAll { CookieIdentity($0) == CookieIdentity(cookie) }
        cookies.append(cookie)
    }
}

@MainActor
struct SourceCookieCoordinatorTests {
    private nonisolated static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let site = "https://www.example.com"
    private static let url = URL(string: "https://www.example.com/")!

    private let keychain = InMemoryPluginSecretKeychain()
    private let jar: PluginCookieJar
    private let store = ScriptedCookieStore()

    init() {
        let keychain = keychain
        jar = PluginCookieJar(keychain: keychain, now: { Self.now })
    }

    private func cookie(
        _ name: String, _ value: String = "v", domain: String = ".example.com", path: String = "/",
        expires: Date? = nil, secure: Bool = false, httpOnly: Bool = false
    ) throws -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: path]
        if let expires { properties[.expires] = expires }
        if secure { properties[.secure] = "TRUE" }
        if httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        return try #require(HTTPCookie(properties: properties))
    }

    private func coordinator(onRetire: @escaping @MainActor (SourceCookieCoordinator) -> Void = { _ in }) throws -> SourceCookieCoordinator {
        let made = SourceCookieCoordinator(
            pluginID: "a", site: Self.site, cookieJar: jar, store: store, now: { Self.now }, onRetire: onRetire
        )
        return try #require(made)
    }

    private func jarNames() -> Set<String> {
        Set(jar.records(pluginID: "a").value?.map(\.name) ?? [])
    }

    private func storeValue(_ name: String) -> String? { store.cookies.first { $0.name == name }?.value }

    // MARK: Hydration

    @Test func hydrationMirrorsOnlyThePartitionsCookiesAsRestrictiveOnes() async throws {
        try jar.store([
            try cookie("domainCookie", domain: ".example.com"),
            try cookie("hostOnly", domain: "www.example.com", expires: Self.now.addingTimeInterval(600)),
            try cookie("outside", domain: ".tracker.test"),
            try cookie("registry", domain: ".co.uk"),
            try cookie("cf_clearance", domain: ".example.com")
        ], pluginID: "a")
        let coordinator = try coordinator()

        #expect(await coordinator.hydrate())

        #expect(Set(store.cookies.map(\.name)) == ["domainCookie", "hostOnly"])
        for mirrored in store.cookies {
            #expect(mirrored.isSecure && mirrored.isHTTPOnly && mirrored.sameSitePolicy == .sameSiteLax, "\(mirrored.name)")
        }
        #expect(store.cookies.first { $0.name == "hostOnly" }?.expiresDate == Self.now.addingTimeInterval(600))
        #expect(store.cookies.first { $0.name == "domainCookie" }?.expiresDate == nil)
        #expect(store.isObserving)
    }

    @Test func mirroringIsAnEchoThatNeverWritesTheJarBack() async throws {
        try jar.store([try cookie("sid", "1"), try cookie("hostOnly", domain: "www.example.com")], pluginID: "a")
        let revision = jar.revision
        let coordinator = try coordinator()

        #expect(await coordinator.hydrate())
        let result = await coordinator.barrier()

        #expect(result == .init(applied: true, persisted: true))
        #expect(jar.revision == revision)
        // The jar keeps its own metadata: the mirror's forced attributes never leak back into it.
        let record = try #require(jar.records(pluginID: "a").value?.first { $0.name == "sid" })
        #expect(record.secure == false && record.httpOnly == false)
    }

    @Test func aFailedOrUnreadableHydrationLeavesTheJarAndTheCoordinatorUntouched() async throws {
        try jar.store([try cookie("sid")], pluginID: "a")
        let coordinator = try coordinator()

        store.readsFail = true
        #expect(await coordinator.hydrate() == false)
        #expect(!coordinator.isHydrated)
        #expect(await coordinator.barrier() == .init(applied: false, persisted: false))
        #expect(jarNames() == ["sid"])

        keychain.failingStatus = errSecInteractionNotAllowed
        store.readsFail = false
        let locked = try #require(SourceCookieCoordinator(
            pluginID: "a", site: Self.site, cookieJar: PluginCookieJar(keychain: keychain, now: { Self.now }), store: store
        ))
        #expect(await locked.hydrate() == false)
        keychain.failingStatus = nil
        #expect(jarNames() == ["sid"])
    }

    @Test func aStoreThatRefusesAMirrorIsNeverReadAsHavingDeletedIt() async throws {
        try jar.store([try cookie("sid")], pluginID: "a")
        store.dropsSets = true
        let coordinator = try coordinator()

        #expect(await coordinator.hydrate())
        #expect(store.cookies.isEmpty)
        #expect(await coordinator.barrier() == .init(applied: true, persisted: true))
        #expect(jarNames() == ["sid"])
    }

    @Test func hydratingAgainRestoresNothingThePageDeletedAndPushesWhatHTTPChanged() async throws {
        try jar.store([try cookie("deleted"), try cookie("changed", "old")], pluginID: "a")
        let coordinator = try coordinator()
        #expect(await coordinator.hydrate())

        // The page signs out of one cookie; the response path updates another. Neither has been synchronized yet.
        store.siteDeletes(CookieIdentity(name: "deleted", domain: ".example.com", path: "/"))
        try jar.store([try cookie("changed", "new"), try cookie("fresh", "1")], pluginID: "a")
        #expect(await coordinator.hydrate())

        #expect(jarNames() == ["changed", "fresh"])
        #expect(storeValue("deleted") == nil)
        #expect(storeValue("changed") == "new")
        #expect(storeValue("fresh") == "1")
    }

    @Test func hydratingAgainRemovesWhatTheJarNoLongerHolds() async throws {
        try jar.store([try cookie("sid")], pluginID: "a")
        let coordinator = try coordinator()
        #expect(await coordinator.hydrate())

        _ = try jar.remove([CookieIdentity(name: "sid", domain: ".example.com", path: "/")], pluginID: "a", ifCurrent: jar.captureWriteGeneration())
        #expect(await coordinator.hydrate())
        #expect(storeValue("sid") == nil)
    }

    // MARK: WebKit to jar

    @Test func aCookieTheSiteSetsReachesTheJarWithItsRealMetadata() async throws {
        let coordinator = try coordinator()
        #expect(await coordinator.hydrate())

        store.siteSets(try cookie("waf_pass", "token", secure: true, httpOnly: true))
        #expect(await coordinator.barrier() == .init(applied: true, persisted: true))

        let record = try #require(jar.records(pluginID: "a").value?.first)
        #expect(record.name == "waf_pass" && record.value == "token")
        #expect(record.secure && record.httpOnly == true && !record.isLegacy)
    }

    @Test func aValueChangeUpdatesTheJarAndAnUnchangedSnapshotWritesNothing() async throws {
        try jar.store([try cookie("sid", "1")], pluginID: "a")
        let coordinator = try coordinator()
        #expect(await coordinator.hydrate())

        store.siteSets(try cookie("sid", "2", secure: true, httpOnly: true))
        _ = await coordinator.barrier()
        #expect(jar.read(pluginID: "a", for: Self.url).value?.map(\.value) == ["2"])
        let revision = jar.revision
        _ = await coordinator.barrier()
        #expect(jar.revision == revision)
    }

    @Test func cookiesOutsideThePartitionAndTheClearanceStayInTheIsolatedStore() async throws {
        let coordinator = try coordinator()
        #expect(await coordinator.hydrate())

        store.siteSets(try cookie("third", domain: ".tracker.test"))
        store.siteSets(try cookie("cf_clearance", "c", domain: ".example.com"))
        store.siteSets(try cookie("registry", domain: ".co.uk"))
        #expect(await coordinator.barrier() == .init(applied: true, persisted: true))
        #expect(jarNames().isEmpty)
    }

    @Test func aDeletionAndAnExpiryInTheStorePropagateToTheJar() async throws {
        try jar.store([try cookie("deleted"), try cookie("expiring", expires: Self.now.addingTimeInterval(30)), try cookie("kept")], pluginID: "a")
        let coordinator = try coordinator()
        #expect(await coordinator.hydrate())

        store.siteDeletes(CookieIdentity(name: "deleted", domain: ".example.com", path: "/"))
        _ = await coordinator.barrier()
        #expect(jarNames() == ["expiring", "kept"])

        // WebKit reports an expired cookie it has not purged yet: it is gone, not a change.
        let expired = try cookie("expiring", expires: Self.now.addingTimeInterval(-1))
        store.siteSets(expired)
        _ = await coordinator.barrier()
        #expect(jarNames() == ["kept"])
    }

    @Test func anUnreadableSnapshotDeletesNothing() async throws {
        try jar.store([try cookie("sid")], pluginID: "a")
        let coordinator = try coordinator()
        #expect(await coordinator.hydrate())

        store.wipe()
        store.readsFail = true
        #expect(await coordinator.barrier() == .init(applied: false, persisted: false))
        #expect(jarNames() == ["sid"])
        store.readsFail = false
        // The same wiped store, read completely, is a real deletion.
        #expect(await coordinator.barrier() == .init(applied: true, persisted: true))
        #expect(jarNames().isEmpty)
    }

    @Test func aKeychainFailureIsAppliedButNotPersistedAndTheNextBarrierRetries() async throws {
        let coordinator = try coordinator()
        #expect(await coordinator.hydrate())

        keychain.failingStatus = errSecInteractionNotAllowed
        store.siteSets(try cookie("sid", "1"))
        #expect(await coordinator.barrier() == .init(applied: true, persisted: false))
        #expect(storeValue("sid") == "1")

        keychain.failingStatus = nil
        #expect(await coordinator.barrier() == .init(applied: true, persisted: true))
        #expect(jarNames() == ["sid"])
    }

    // MARK: Races

    @Test func aClearWhileASnapshotIsInFlightWinsAndRetiresTheCoordinator() async throws {
        try jar.store([try cookie("old")], pluginID: "a")
        var retired = 0
        let coordinator = try coordinator(onRetire: { _ in retired += 1 })
        #expect(await coordinator.hydrate())

        store.holdsReads = true
        store.siteSets(try cookie("late", "1"))
        let pending = Task { await coordinator.barrier() }
        await store.waitForHeldRead()
        try jar.removeEveryPlugin()
        // The snapshot being read began before the clear, and holds the cookie the page set.
        store.holdsReads = false
        store.releaseReads()

        #expect(await pending.value == .init(applied: false, persisted: false))
        #expect(jarNames().isEmpty)
        #expect(coordinator.isRetired && retired == 1)
        #expect(await coordinator.barrier() == .init(applied: false, persisted: false))
    }

    @Test func retiringStopsEveryWriteEvenOfASnapshotAlreadyBeingRead() async throws {
        let coordinator = try coordinator()
        #expect(await coordinator.hydrate())

        store.holdsReads = true
        store.siteSets(try cookie("late", "1"))
        let pending = Task { await coordinator.barrier() }
        await store.waitForHeldRead()
        coordinator.retire()
        store.holdsReads = false
        store.releaseReads()

        #expect(await pending.value == .init(applied: false, persisted: false))
        #expect(jarNames().isEmpty)
        #expect(!store.isObserving)
        #expect(await coordinator.hydrate() == false)
    }

    @Test func aBarrierCoversEveryChangeMadeBeforeItEvenWhenAnEarlierReadIsInFlight() async throws {
        let coordinator = try coordinator()
        #expect(await coordinator.hydrate())

        store.holdsReads = true
        let first = Task { await coordinator.barrier() }
        await store.waitForHeldRead()
        // This change is after the first read's snapshot: only a later read can contain it.
        store.siteSets(try cookie("after", "1"))
        let second = Task { await coordinator.barrier() }
        await Task.yield()
        store.holdsReads = false
        store.releaseReads()

        #expect(await first.value == .init(applied: true, persisted: true))
        #expect(await second.value == .init(applied: true, persisted: true))
        #expect(jarNames() == ["after"])
    }

    // MARK: Watch windows

    @Test func aCookieThatMerelyExistsIsNotWrittenInTheWindowButAWebKitWriteIs() async throws {
        try jar.store([try cookie("waf_pass", "1")], pluginID: "a")
        let coordinator = try coordinator()
        #expect(await coordinator.hydrate())

        let window = await coordinator.beginWatchWindow()
        #expect(window.isReliable)
        #expect(await coordinator.observeWrite(named: "waf_pass", for: Self.url, since: window).observation == .notWritten)

        store.siteSets(try cookie("waf_pass", "2", secure: true, httpOnly: true))
        let report = await coordinator.observeWrite(named: "waf_pass", for: Self.url, since: window)
        #expect(report == .init(observation: .written, persisted: true))
    }

    @Test func anIdenticalHTTPRewriteInTheWindowCountsAndAPreWindowWriteDoesNot() async throws {
        let coordinator = try coordinator()
        #expect(await coordinator.hydrate())
        store.siteSets(try cookie("waf_pass", "1"))

        // The earlier page write is reconciled before the window starts, so it is not in it.
        let window = await coordinator.beginWatchWindow()
        #expect(await coordinator.observeWrite(named: "waf_pass", for: Self.url, since: window).observation == .notWritten)

        try jar.store([try cookie("waf_pass", "1")], pluginID: "a")
        #expect(await coordinator.observeWrite(named: "waf_pass", for: Self.url, since: window).observation == .written)
        #expect(await coordinator.observeWrite(named: "other", for: Self.url, since: window).observation == .notWritten)
    }

    @Test func theIsolatedClearanceIsObservedEvenThoughItNeverReachesTheJar() async throws {
        let coordinator = try coordinator()
        #expect(await coordinator.hydrate())
        let window = await coordinator.beginWatchWindow()

        store.siteSets(try cookie("cf_clearance", "c", secure: true))
        #expect(await coordinator.observeWrite(named: "cf_clearance", for: Self.url, since: window).observation == .written)
        #expect(jarNames().isEmpty)
    }

    @Test func aWindowIsIndeterminateWhenItsStartOrItsClearCannotBeTrusted() async throws {
        let coordinator = try coordinator()
        let early = await coordinator.beginWatchWindow()
        #expect(!early.isReliable)
        #expect(await coordinator.hydrate())
        #expect(await coordinator.observeWrite(named: "waf_pass", for: Self.url, since: early).observation == .indeterminate)

        let window = await coordinator.beginWatchWindow()
        try jar.removeEveryPlugin()
        let report = await coordinator.observeWrite(named: "waf_pass", for: Self.url, since: window)
        #expect(report.observation == .indeterminate)
    }

    // MARK: Contexts

    @Test func clearingSiteDataRetiresTheCoordinatorAndALaterRequestGetsAFreshOne() async throws {
        let contexts = SourceWebsiteContexts()
        let context = makeTestNetworkContext()
        let first = try contexts.cookieCoordinator(for: context, site: Self.site, cookieJar: jar)
        #expect(try contexts.cookieCoordinator(for: context, site: Self.site, cookieJar: jar) === first)
        #expect(try contexts.cookieCoordinator(for: makeTestNetworkContext(pluginID: "other"), site: Self.site, cookieJar: jar) !== first)

        contexts.beginClearing()
        #expect(first.isRetired)
        #expect(throws: CancellationError.self) { try contexts.cookieCoordinator(for: context, site: Self.site, cookieJar: jar) }
        #expect(await contexts.synchronizeCookies(for: context) == .init(applied: false, persisted: false))
        contexts.endClearing()

        let second = try contexts.cookieCoordinator(for: context, site: Self.site, cookieJar: jar)
        #expect(second !== first && !second.isRetired)
        #expect(await contexts.synchronizeCookies(for: context) == .init(applied: true, persisted: true))
        #expect(throws: ProtectedSourceError(code: .siteNotPermitted)) {
            try contexts.cookieCoordinator(for: context, site: "http://www.example.com", cookieJar: jar)
        }
    }

    @Test func publicSuffixLikeDomainsNeverBelongToASite() {
        for domain in ["example.com", ".example.com", "www.example.com", "cdn.www.example.com"] {
            #expect(SiteCookieDomains.owns(cookieDomain: domain, siteHost: "www.example.com"), "\(domain)")
        }
        for domain in ["com", ".com", "co.uk", "github.io", "tracker.test", "notexample.com", "example.com.evil.test"] {
            #expect(!SiteCookieDomains.owns(cookieDomain: domain, siteHost: "www.example.com"), "\(domain)")
        }
        #expect(!SiteCookieDomains.owns(cookieDomain: "pages.dev", siteHost: "a.pages.dev"))
    }
}
