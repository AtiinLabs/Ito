import Foundation
import Testing
import ito_runner
@testable import Ito

@MainActor
struct PluginManagementServerLinkTests {
    @Test func rejectsAmbiguousPathsWithoutRepair() throws {
        let base = try #require(URL(string: "https://server.example/Case%20Sensitive"))
        #expect(try PluginManagementServerLink.resolve("", against: base).absoluteString == "https://server.example/Case%20Sensitive/")
        #expect(try PluginManagementServerLink.resolve("A-_.~/B/", against: base).absoluteString == "https://server.example/Case%20Sensitive/A-_.~/B/")
        for path in ["/", "/outside", ".", "../outside", "a/../b", "a//b", "a//", "a%2Fb", "//elsewhere.invalid", "a?x=1",
                     "a#fragment", "a\\b", "a:", "a@b", "a b", "a\u{0}", "café", String(repeating: "a", count: 2049)] {
            #expect(throws: PluginManagementFailure.invalidRequest) { try PluginManagementServerLink.resolve(path, against: base) }
        }
    }

    @Test func privateHTTPRequiresConsentAndRevokeCannotDispatchOldTarget() async throws {
        let f = try await Fixture(server: "http://192.168.1.4:8080/CaseSensitive")
        let resolver = PluginManagementServerLinkResolver(authority: f.authority)
        #expect(throws: PluginOriginError.consentRequired) { try resolver.target(pluginID: f.id, relativePath: "") }
        let request = try #require(try f.authority.pendingConsent(pluginID: f.id))
        await #expect(throws: PluginOriginError.insecureTransport) {
            try await f.authority.grant(request, acknowledgeInsecureHTTP: false)
        }
        try await f.authority.grant(request, acknowledgeInsecureHTTP: true)
        let target = try resolver.target(pluginID: f.id, relativePath: "settings/")
        #expect(target.requiresInsecureTransportConfirmation)
        #expect(target.approvedBaseURL.absoluteString == "http://192.168.1.4:8080/CaseSensitive/")
        #expect(try resolver.revalidateBeforeDispatch(target).absoluteString == "http://192.168.1.4:8080/CaseSensitive/settings/")
        let binding = try f.authority.captureBinding(pluginID: f.id, use: .pages)
        try await f.authority.revoke(expected: binding)
        #expect(throws: (any Error).self) { try resolver.revalidateBeforeDispatch(target) }
        let replacement = try #require(try f.authority.pendingConsent(pluginID: f.id))
        try await f.authority.grant(replacement, acknowledgeInsecureHTTP: true)
        #expect(throws: PluginManagementFailure.staleBinding) { try resolver.revalidateBeforeDispatch(target) }
    }

    @Test func publicHTTPIsDeniedAndBasePathChangeInvalidatesTarget() async throws {
        let publicHTTP = try await Fixture(server: "http://203.0.113.1/base")
        let denied = PluginManagementServerLinkResolver(authority: publicHTTP.authority)
        #expect(throws: PluginOriginError.insecureTransport) {
            try denied.target(pluginID: publicHTTP.id, relativePath: "")
        }
        let f = try await Fixture(server: "https://server.example/Initial")
        let request = try #require(try f.authority.pendingConsent(pluginID: f.id))
        try await f.authority.grant(request, acknowledgeInsecureHTTP: false)
        let resolver = PluginManagementServerLinkResolver(authority: f.authority)
        let target = try resolver.target(pluginID: f.id, relativePath: "")
        #expect(try resolver.revalidateBeforeDispatch(target).absoluteString == "https://server.example/Initial/")
        #expect(f.settings.setByUser(pluginId: f.id, key: "server", value: "https://server.example/initial"))
        #expect(throws: (any Error).self) { try resolver.revalidateBeforeDispatch(target) }
    }

    private struct Fixture {
        let id = "management-origin"
        private let database: TestDatabase
        let settings: PluginSettingsStore
        let authority: PluginSiteAuthority

        init(server: String) async throws {
            database = try TestDatabase()
            settings = PluginSettingsStore(dbPool: database.dbPool, domainFactory: { ManagementTestDomain(domainName: $0) },
                secrets: PluginSecretStore(keychain: InMemoryPluginSecretKeychain()),
                cookies: PluginCookieJar(keychain: InMemoryPluginSecretKeychain()),
                tokens: PluginSecretStore(keychain: InMemoryPluginSecretKeychain()),
                trust: PluginTrustStore(keychain: InMemoryPluginSecretKeychain()), networkPolicy: NetworkPolicyCenter())
            try settings.registerInstalledPlugin(manifestId: id, filenameId: id)
            try settings.prepare(pluginId: id)
            #expect(settings.set(pluginId: id, key: "server", value: server))
            let plugin = InstalledPlugin(url: URL(fileURLWithPath: "/fixture.ito"),
                info: PluginInfo(id: id, name: "Management", version: "1", minAppVersion: "1.9.0",
                                 url: "https://manifest.example/not-server", features: ["user_origin", "pages"]),
                iconData: nil, binary: PluginBinaryInterface(abiVersion: 3, imports: [], kinds: [.manga], features: [.userOrigin, .pages]))
            let controls: [Control] = [.init(id: "server", title: "Server", kind: .text(.init(defaultValue: "", flags: [.url])))]
            let surface = SettingsSurface.form(SettingsForm(sections: [.init(id: "main", title: "", controls: controls)]))
            let declaration = SiteDeclaration(userOrigin: UserOrigin(settingId: "server", http: .privateNetworkOnly, uses: [.pages]))
            authority = PluginSiteAuthority(settings: settings, consents: PluginOriginConsentStore(dbPool: database.dbPool),
                declarationLoader: { _ in (declaration, surface) }, invalidateDelivery: { _, _, _ in })
            authority.register([id: plugin], onChange: { _ in })
            try await authority.prepare(plugin: plugin)
        }
    }
}

private struct ManagementTestDomain: LegacyDefaultsDomain {
    let domainName: String
    func persistentDomain() -> [String: Any] { [:] }
    func removeObject(forKey key: String) {}
}
