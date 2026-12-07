import Foundation
import Security
import Testing
import WebKit
import ito_runner
@testable import Ito

@MainActor
struct CookieWriterLifetimeTests {
    private let url = URL(string: "https://example.com/")!

    private func cookie(_ name: String = "session", value: String = "old") throws -> HTTPCookie {
        try #require(HTTPCookie(properties: [.name: name, .value: value, .domain: ".example.com", .path: "/"]))
    }

    private func contexts() -> PluginNetworkContexts {
        PluginNetworkContexts(epochs: ["source": String(repeating: "a", count: 32)], policy: NetworkPolicyCenter())
    }

    @Test func aCoordinatorCannotStartANewSyncInTheEpochAfterDeletion() async throws {
        let jar = PluginCookieJar(keychain: InMemoryPluginSecretKeychain())
        let store = ScriptedCookieStore()
        let created = SourceCookieCoordinator(pluginID: "source", site: "https://example.com", cookieJar: jar, store: store)
        let coordinator = try #require(created)
        #expect(await coordinator.hydrate())
        try jar.removeAll(pluginID: "source")
        // Deliberately start the next snapshot after deletion, not just finish an earlier read after it.
        store.siteSets(try cookie())
        #expect(await coordinator.barrier() == .init(applied: false, persisted: false))
        #expect(coordinator.isRetired && !store.isObserving)
        #expect(jar.contains(pluginID: "source", name: "session", for: url) == .available(false))
        #expect(await coordinator.hydrate() == false)
    }

    @Test func aCoordinatorCreatedBeforeClearCannotHydrateAfterClear() async throws {
        let jar = PluginCookieJar(keychain: InMemoryPluginSecretKeychain())
        let store = ScriptedCookieStore()
        let created = SourceCookieCoordinator(pluginID: "source", site: "https://example.com", cookieJar: jar, store: store)
        let coordinator = try #require(created)
        try jar.removeEveryPlugin()
        try jar.store([try cookie(value: "new")], pluginID: "source")
        #expect(await coordinator.hydrate() == false)
        #expect(store.cookies.isEmpty && coordinator.isRetired)
        #expect(jar.cookies(pluginID: "source", for: url).map(\.value) == ["new"])
    }

    @Test func scopeRotationRevokesWriterEpochsBeforeReturning() async throws {
        let contexts = contexts()
        let jar = PluginCookieJar(keychain: InMemoryPluginSecretKeychain())
        jar.bindAuthorization(to: contexts)
        let epoch = jar.captureWriterEpoch(pluginID: "source")
        let store = ScriptedCookieStore()
        let created = SourceCookieCoordinator(pluginID: "source", site: "https://example.com", cookieJar: jar, store: store)
        let coordinator = try #require(created)
        #expect(await coordinator.hydrate())
        contexts.replaceEpochs(["source": String(repeating: "b", count: 32)])
        // No actor turn or cleanup notification is needed for revocation to take effect.
        #expect(!jar.isCurrent(epoch))
        #expect(try jar.store([try cookie()], ifCurrent: epoch) == false)
        store.siteSets(try cookie())
        #expect(await coordinator.barrier().applied == false)
        #expect(coordinator.isRetired && !store.isObserving)
        #expect(jar.cookies(pluginID: "source", for: url).isEmpty)
        let fresh = jar.captureWriterEpoch(pluginID: "source")
        #expect(try jar.store([try cookie(value: "new")], ifCurrent: fresh))
    }

    @Test func scopedStoresAndCoordinatorsAreRemovedRatherThanReusedAfterRotation() async throws {
        let contexts = contexts()
        let jar = PluginCookieJar(keychain: InMemoryPluginSecretKeychain())
        jar.bindAuthorization(to: contexts)
        let websites = SourceWebsiteContexts()
        let old = contexts.context(pluginID: "source", makeTestNetworkOperation())
        let first = try websites.cookieCoordinator(for: old, site: "https://example.com", cookieJar: jar)
        let oldStore = try websites.store(for: old)
        #expect(await first.hydrate())
        await oldStore.httpCookieStore.setCookie(try cookie())
        contexts.replaceEpochs(["source": String(repeating: "b", count: 32)])
        #expect(throws: ProtectedSourceError(code: .staleContext)) { try websites.store(for: old) }
        #expect(first.isRetired)
        #expect(throws: ProtectedSourceError(code: .staleContext)) {
            try websites.cookieCoordinator(for: old, site: "https://example.com", cookieJar: jar)
        }
        let fresh = contexts.context(pluginID: "source", makeTestNetworkOperation())
        let next = try websites.cookieCoordinator(for: fresh, site: "https://example.com", cookieJar: jar)
        let newStore = try websites.store(for: fresh)
        #expect(next !== first && newStore !== oldStore)
        #expect(await next.hydrate())
        #expect(await next.barrier().applied)
        #expect(jar.cookies(pluginID: "source", for: url).isEmpty)
    }

    @Test func uninstallRetiresTheOldStoreAndRefusesItsContext() async throws {
        let contexts = contexts()
        let jar = PluginCookieJar(keychain: InMemoryPluginSecretKeychain())
        jar.bindAuthorization(to: contexts)
        let websites = SourceWebsiteContexts()
        let context = contexts.context(pluginID: "source", makeTestNetworkOperation())
        let coordinator = try websites.cookieCoordinator(for: context, site: "https://example.com", cookieJar: jar)
        #expect(await coordinator.hydrate())
        websites.retire(pluginID: "source")
        try jar.removeAll(pluginID: "source")
        #expect(coordinator.isRetired)
        #expect(throws: ProtectedSourceError(code: .staleContext)) { try websites.store(for: context) }
        #expect(await coordinator.barrier().applied == false)
    }

    @Test func aSignInSnapshotCapturedBeforeClearOrScopeRotationCannotRestoreCookies() async throws {
        let contexts = contexts()
        let jar = PluginCookieJar(keychain: InMemoryPluginSecretKeychain())
        jar.bindAuthorization(to: contexts)
        let target = try #require(PluginSignInTarget(pluginID: "source", pluginName: "Source", siteURL: url.absoluteString))
        var linked = 0
        let clearedDraft = PluginSignInViewModel(target: target, cookieJar: jar, evictRunner: { _ in linked += 1 })
        let snapshot = [try cookie()]
        try jar.removeEveryPlugin()
        #expect(await clearedDraft.finish(with: snapshot) == false)
        let accountDraft = PluginSignInViewModel(target: target, cookieJar: jar, evictRunner: { _ in linked += 1 })
        contexts.replaceEpochs(["source": String(repeating: "b", count: 32)])
        #expect(await accountDraft.finish(with: snapshot) == false)
        let dismissedDraft = PluginSignInViewModel(target: target, cookieJar: jar, evictRunner: { _ in linked += 1 })
        dismissedDraft.retire()
        #expect(await dismissedDraft.finish(with: snapshot) == false)
        #expect(linked == 0 && jar.cookies(pluginID: "source", for: url).isEmpty)
        let freshDraft = PluginSignInViewModel(target: target, cookieJar: jar, evictRunner: { _ in linked += 1 })
        #expect(await freshDraft.finish(with: [try cookie(value: "new")]))
        #expect(linked == 1 && jar.cookies(pluginID: "source", for: url).map(\.value) == ["new"])
        #expect(await freshDraft.finish(with: snapshot) == false)
    }

    @Test func corruptPayloadIsUnavailableAndNeitherCachedAsEmptyNorOverwritten() async throws {
        let keychain = InMemoryPluginSecretKeychain()
        let corrupt = Data("not-json".utf8)
        #expect(keychain.setData(corrupt, account: "source") == errSecSuccess)
        let jar = PluginCookieJar(keychain: keychain)
        let contexts = contexts()
        jar.bindAuthorization(to: contexts)
        let context = contexts.context(pluginID: "source", makeTestNetworkOperation())
        let module = AppCookieQueryModule(pluginID: "source", declaredSites: .manifest(url.absoluteString), cookieJar: jar,
                                          contexts: contexts, trustIsCurrent: { true })
        module.beginInvocation(context: context)
        #expect(jar.records(pluginID: "source") == .unavailable)
        await #expect(throws: ProtectedSourceError(code: .cookieStoreUnavailable)) {
            try await module.contains(url: url.absoluteString, name: "session", context: context)
        }
        #expect(throws: PluginSecretStoreError(status: errSecDecode)) {
            try jar.store([try cookie()], pluginID: "source")
        }
        #expect(keychain.data(account: "source").1 == corrupt)
        #expect(keychain.setData(Data("[]".utf8), account: "source") == errSecSuccess)
        #expect(jar.contains(pluginID: "source", name: "session", for: url) == .available(false))
    }

    @Test func successfulKeychainStatusWithoutPayloadIsUnavailable() throws {
        let keychain = InMemoryPluginSecretKeychain()
        // This fake returns the configured status and nil data, including a malformed success response.
        keychain.failingStatus = errSecSuccess
        let jar = PluginCookieJar(keychain: keychain)
        #expect(jar.contains(pluginID: "source", name: "session", for: url) == .unavailable)
        #expect(throws: PluginSecretStoreError(status: errSecDecode)) {
            try jar.store([try cookie()], pluginID: "source")
        }
        keychain.failingStatus = nil
        #expect(jar.contains(pluginID: "source", name: "session", for: url) == .available(false))
    }
}
