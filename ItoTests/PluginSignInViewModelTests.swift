import Foundation
import Testing
@testable import Ito

@MainActor
struct PluginSignInViewModelTests {
    private let pluginID = "plugin.suwayomi"
    private let siteURL = URL(string: "https://example.com/")!

    private func cookie(_ name: String = "sid", domain: String = "example.com") throws -> HTTPCookie {
        try #require(HTTPCookie(properties: [
            .domain: domain, .path: "/", .name: name, .value: "value", .secure: "TRUE"
        ]))
    }

    private func consentedBinding() -> PluginOriginBinding {
        PluginOriginBinding(
            pluginID: pluginID,
            scope: PluginServerScope(serverScopeId: "scope-1", serverIdentity: "https://example.com", accountGeneration: "acct-1", epoch: "epoch-1"),
            base: PluginServerBase(scheme: "https", host: "example.com", effectivePort: 443, path: ""),
            consentRevision: "rev-1",
            declarationGeneration: UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
        )
    }

    @Test func aConsentedSignInFailsClosedWithoutItsAuthorityAndStoresNothing() async throws {
        let jar = PluginCookieJar(keychain: InMemoryPluginSecretKeychain())
        let target = try #require(PluginSignInTarget(
            pluginID: pluginID, pluginName: "Suwayomi", url: siteURL, binding: consentedBinding()
        ))
        var evicted: [String] = []
        let model = PluginSignInViewModel(target: target, cookieJar: jar, evictRunner: { evicted.append($0) })

        #expect(await model.finish(with: [try cookie()]) == false)
        #expect(model.errorMessage == PluginSignInViewModel.saveFailureMessage)
        #expect(jar.cookies(pluginID: pluginID, for: siteURL).isEmpty)
        #expect(evicted.isEmpty)
        #expect(model.isCurrentDraft)
    }

    @Test func aLegacySignInStoresOnlyTheSitesCookiesAndRetiresOnce() async throws {
        let jar = PluginCookieJar(keychain: InMemoryPluginSecretKeychain())
        let target = try #require(PluginSignInTarget(pluginID: pluginID, pluginName: "Suwayomi", siteURL: siteURL.absoluteString))
        var evicted: [String] = []
        let model = PluginSignInViewModel(target: target, cookieJar: jar, evictRunner: { evicted.append($0) })

        #expect(await model.finish(with: [try cookie("sid"), try cookie("tracker", domain: ".tracker.test")]))
        #expect(jar.cookies(pluginID: pluginID, for: siteURL).map(\.name) == ["sid"])
        #expect(evicted == [pluginID])
        #expect(model.errorMessage == nil)
        #expect(model.isCurrentDraft == false)
        #expect(await model.finish(with: [try cookie("again")]) == false)
        #expect(evicted == [pluginID])
    }

    @Test func aSignInTargetOnlyAcceptsWebAddressesWithAHost() {
        #expect(PluginSignInTarget(pluginID: pluginID, pluginName: "S", siteURL: "file:///tmp/site") == nil)
        #expect(PluginSignInTarget(pluginID: pluginID, pluginName: "S", siteURL: "https://") == nil)
        #expect(PluginSignInTarget(pluginID: pluginID, pluginName: "S", siteURL: nil) == nil)
        #expect(PluginSignInTarget(pluginID: pluginID, pluginName: "S", siteURL: "https://example.com/")?.siteURL == siteURL)
    }
}
