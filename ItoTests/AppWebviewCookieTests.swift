import Foundation
import Testing
import WebKit
import ito_runner
@testable import Ito

@MainActor
struct AppWebviewCookieTests {
    private func fixture() -> (PluginNetworkContexts, NetworkRequestAuthority, SourceWebsiteContexts, PluginCookieJar) {
        let policy = NetworkPolicyCenter(path: ManualNetworkPathObserver(initial: .init(status: .satisfied)))
        policy.enterForeground()
        let contexts = PluginNetworkContexts(policy: policy)
        let context = contexts.context(pluginID: "cookie-source", makeTestNetworkOperation())
        return (contexts, NetworkRequestAuthority(contexts: contexts, context: context), SourceWebsiteContexts(),
                PluginCookieJar(keychain: InMemoryPluginSecretKeychain()))
    }

    private func cookie(_ name: String, domain: String = ".example.com") throws -> HTTPCookie {
        try #require(HTTPCookie(properties: [.name: name, .value: "session", .domain: domain, .path: "/"]))
    }

    @Test func declaredPagePreparationSeedsOnlySourceCookiesInItsScopedStore() async throws {
        let (_, authority, websites, jar) = fixture()
        try jar.store([try cookie("session"), try cookie("foreign", domain: ".other.test")], pluginID: "cookie-source")
        let manager = WebviewManager(authority: authority, websites: websites, cookieJar: jar,
                                     declaredSites: ["https://example.com"])
        defer { manager.retire(with: CancellationError()) }
        try await manager.prepareCookies(for: #require(URL(string: "https://example.com/login")))
        let store = try websites.store(for: authority.context).httpCookieStore
        let cookies = await store.allCookies()
        #expect(cookies.map(\.name) == ["session"])
        #expect(cookies.allSatisfy { $0.isSecure && $0.isHTTPOnly && $0.sameSitePolicy == .sameSiteLax })
        let other = authority.context.sourceID + "-other"
        let otherContext = authority.contexts.context(pluginID: other, makeTestNetworkOperation())
        let otherCookies = await (try websites.store(for: otherContext)).httpCookieStore.allCookies()
        #expect(otherCookies.isEmpty)
    }

    @Test func pluginSelectedOriginsCannotImportCookiesFromTheJar() async throws {
        let (_, authority, websites, jar) = fixture()
        try jar.store([try cookie("session"), try cookie("other", domain: ".other.test")], pluginID: "cookie-source")
        let manager = WebviewManager(authority: authority, websites: websites, cookieJar: jar,
                                     declaredSites: ["https://example.com"])
        defer { manager.retire(with: CancellationError()) }
        for address in ["https://other.test/", "https://sub.example.com/", "http://example.com/", "https://example.com:8443/"] {
            try await manager.prepareCookies(for: #require(URL(string: address)))
        }
        let cookies = await (try websites.store(for: authority.context)).httpCookieStore.allCookies()
        #expect(cookies.isEmpty)
    }

    @Test func scriptResultsWaitForPageCookieWritesToReachTheJar() async throws {
        let (_, authority, websites, jar) = fixture()
        let manager = WebviewManager(authority: authority, websites: websites, cookieJar: jar,
                                     declaredSites: ["https://example.com"])
        defer { manager.retire(with: CancellationError()) }
        try await manager.prepareCookies(for: #require(URL(string: "https://example.com/")))
        _ = try await manager.loadUrl(request: WebviewRequest(url: "data:text/html,<p>ready</p>", script: nil))
        let store = try websites.store(for: authority.context).httpCookieStore
        await store.setCookie(try cookie("waf_pass"))
        #expect(try await manager.executeJs(script: "'verified'") == "verified")
        let url = try #require(URL(string: "https://example.com/"))
        #expect(jar.contains(pluginID: "cookie-source", name: "waf_pass", for: url) == .available(true))
        for cookie in await store.allCookies() { await store.deleteCookie(cookie) }
        _ = try await manager.executeJs(script: "'signed-out'")
        #expect(jar.contains(pluginID: "cookie-source", name: "waf_pass", for: url) == .available(false))
    }

    @Test func unboundPagesNeverUseTheNativeGlobalStore() async throws {
        let manager = WebviewManager(websites: SourceWebsiteContexts())
        defer { manager.retire(with: CancellationError()) }
        _ = try await manager.loadUrl(request: WebviewRequest(url: "data:text/html,<p>isolated</p>", script: nil))
        #expect(manager.webView?.configuration.websiteDataStore.isPersistent == false)
    }

    @Test func rotatingOneSourceRetiresItsPagesWithoutDetachingAnotherSourcesCookies() async throws {
        let policy = NetworkPolicyCenter(path: ManualNetworkPathObserver(initial: .init(status: .satisfied)))
        policy.enterForeground()
        let epochs = ["a": String(repeating: "a", count: 32), "b": String(repeating: "b", count: 32)]
        let contexts = PluginNetworkContexts(epochs: epochs, policy: policy)
        let jar = PluginCookieJar(keychain: InMemoryPluginSecretKeychain())
        jar.bindAuthorization(to: contexts)
        let websites = SourceWebsiteContexts()
        let a = contexts.context(pluginID: "a", makeTestNetworkOperation())
        let b = contexts.context(pluginID: "b", makeTestNetworkOperation())
        let first = WebviewManager(authority: NetworkRequestAuthority(contexts: contexts, context: a),
                                   websites: websites, cookieJar: jar, declaredSites: ["https://example.com"])
        let second = WebviewManager(authority: NetworkRequestAuthority(contexts: contexts, context: b),
                                    websites: websites, cookieJar: jar, declaredSites: ["https://example.com"])
        defer {
            first.retire(with: CancellationError())
            second.retire(with: CancellationError())
        }
        let site = try #require(URL(string: "https://example.com/"))
        try await first.prepareCookies(for: site)
        try await second.prepareCookies(for: site)
        let request = WebviewRequest(url: "data:text/html,<p>live</p>", script: nil)
        _ = try await first.loadUrl(request: request)
        _ = try await second.loadUrl(request: request)
        let survivingPage = try #require(second.webView)
        let survivingStore = survivingPage.configuration.websiteDataStore

        contexts.replaceEpochs(["a": String(repeating: "c", count: 32), "b": epochs["b"]!])
        websites.retireStaleWriters()
        #expect(first.isRetired && first.webView == nil)
        #expect(!second.isRetired && second.webView === survivingPage)
        #expect(try websites.store(for: b) === survivingStore)
        await #expect(throws: HostNetworkPolicyOutcome.sourceAuthorizationFailure) {
            try await first.executeJs(script: "'stale'")
        }

        // Reload the retained B page, then write into the store the actual page owns, not a looked-up substitute.
        _ = try await second.loadUrl(request: request)
        await survivingStore.httpCookieStore.setCookie(try cookie("waf_pass"))
        _ = try await second.executeJs(script: "'verified'")
        #expect(jar.cookies(pluginID: "b", for: site).map(\.name) == ["waf_pass"])
        let query = AppCookieQueryModule(pluginID: "b", declaredSites: .manifest(site.absoluteString), cookieJar: jar,
                                        contexts: contexts, trustIsCurrent: { true })
        query.beginInvocation(context: b)
        #expect(try await query.contains(url: site.absoluteString, name: "waf_pass", context: b))
        #expect(jar.cookies(pluginID: "a", for: site).isEmpty)
    }

    @Test func storeRetirementNotifiesSurfacesBeforeReplacementAndRejectsLateSubscribers() async throws {
        let (_, authority, websites, jar) = fixture()
        let context = authority.context
        let coordinator = try websites.cookieCoordinator(for: context, site: "https://example.com", cookieJar: jar)
        #expect(await coordinator.hydrate())
        let oldStore = try websites.store(for: context)
        var retired = false
        var replacementWasBlocked = false
        let observer = websites.observeRetirement(for: context, store: oldStore) {
            retired = true
            do { _ = try websites.store(for: context) } catch { replacementWasBlocked = true }
        }
        #expect(observer != nil)
        try jar.removeAll(pluginID: context.sourceID)
        websites.retireStaleWriters()
        #expect(retired && replacementWasBlocked && coordinator.isRetired)
        let replacement = try websites.store(for: context)
        #expect(replacement !== oldStore)
        var lateRetired = false
        let late = websites.observeRetirement(for: context, store: oldStore) { lateRetired = true }
        #expect(late == nil && lateRetired)
        if let observer { websites.removeObserver(observer) }
    }
}
