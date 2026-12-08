import Foundation
import Testing
import ito_runner
@testable import Ito

struct PluginOriginNormalizationTests {
    @Test func canonicalIdentityIncludesCaseSensitiveBasePathAndEffectivePort() throws {
        let base = try PluginServerBase.normalize(" HTTPS://Example.COM:443/Server-A/// ")
        #expect(base.identity == "https://example.com/Server-A")
        #expect(base == (try PluginServerBase.normalize("https://example.com/Server-A/")))
        #expect(base != (try PluginServerBase.normalize("https://example.com/server-a")))
        #expect(base != (try PluginServerBase.normalize("https://example.com/Server-B")))
        #expect(base.contains(URL(string: "https://example.com/Server-A/book/1?token=x")!, allowQuery: true))
        #expect(!base.contains(URL(string: "https://example.com/Server-AB/book/1")!))
        #expect(!base.contains(URL(string: "https://sub.example.com/Server-A/book/1")!))
        #expect(!base.contains(URL(string: "https://example.com:8443/Server-A/book/1")!))
    }

    @Test(arguments: [
        "https://u:p@example.com/base", "https://example.com/base?q=1", "https://example.com/base#x",
        "https://example.com/a/../b", "https://example.com/a/./b", "https://example.com/a%2fb",
        "https://example.com/a%5Cb", "https://example.com/%2e%2e/b", "https://example.com/%252e%252e/b",
        "https://example.com/a//b", "https://127.1/", "https://0177.0.0.1/", "https://2130706433/",
        "https://example.com:0/", "https://example.com:65536/", "ftp://example.com/", "https://[fe80::1%25en0]/"
    ])
    func ambiguousOrCredentialBearingAddressesAreRejected(_ address: String) {
        #expect(throws: PluginOriginError.invalidURL) { try PluginServerBase.normalize(address) }
    }

    @Test(arguments: ["127.0.0.1", "127.255.0.3", "10.0.0.1", "172.16.0.1", "172.31.255.255", "192.168.1.2",
                       "169.254.3.4", "::1", "fc00::1", "fdfe::1", "fe80::1", "febf::1", "localhost", "::ffff:192.168.1.1"])
    func onlyLiteralPrivateRangesAndExactLocalhostPermitHTTP(_ host: String) {
        #expect(LocalNetworkClassifier.permitsInsecureHTTP(host: host))
    }

    @Test(arguments: ["server", "server.local", "server.lan", "server.internal", "server.home.arpa", "localhost.example",
                       "100.64.1.1", "172.15.0.1", "172.32.0.1", "192.169.1.1", "8.8.8.8", "::ffff:8.8.8.8", "fec0::1", "2001:db8::1"])
    func namesAndPublicAddressesNeverAuthorizeHTTP(_ host: String) {
        #expect(!LocalNetworkClassifier.permitsInsecureHTTP(host: host))
    }

    @Test func mappedIPv6IsCanonicalAndClassifiedAsIPv4() throws {
        let first = try PluginServerBase.normalize("http://[0:0:0:0:0:ffff:c0a8:0101]:80/base/")
        let second = try PluginServerBase.normalize("http://[::ffff:192.168.1.1]/base")
        #expect(first == second)
        #expect(first.permitsHTTP)
        #expect(!(try PluginServerBase.normalize("http://[::ffff:0808:0808]/base")).permitsHTTP)
    }

    @Test func declarationRejectsUnknownDuplicateAndSecretLabelReferences() throws {
        let controls: [Control] = [
            Control(id: "server", title: "Server", kind: .text(.init(defaultValue: "", flags: [.url]))),
            Control(id: "account", title: "Account", kind: .text(.init(defaultValue: ""))),
            Control(id: "password", title: "Password", kind: .secret(.init()))
        ]
        let surface = SettingsSurface.form(SettingsForm(sections: [.init(id: "main", title: "", controls: controls)]))
        func wire(ids: [String] = ["account", "password"], label: String? = "account") -> SiteDeclaration {
            .init(userOrigin: .init(settingId: "server", http: .privateNetworkOnly, uses: [.sync], accountSettingIds: ids, accountLabelSettingId: label))
        }
        _ = try PluginSiteDeclaration(wire: wire(), features: [.userOrigin, .syncPush], installedURL: nil, surface: surface)
        #expect(throws: PluginOriginError.invalidDeclaration) { try PluginSiteDeclaration(wire: wire(label: "password"), features: [.userOrigin, .syncPush], installedURL: nil, surface: surface) }
        #expect(throws: PluginOriginError.invalidDeclaration) { try PluginSiteDeclaration(wire: wire(ids: ["missing"]), features: [.userOrigin, .syncPush], installedURL: nil, surface: surface) }
        #expect(throws: PluginOriginError.invalidDeclaration) { try PluginSiteDeclaration(wire: wire(ids: ["account", "account"]), features: [.userOrigin, .syncPush], installedURL: nil, surface: surface) }
        #expect(throws: PluginOriginError.invalidDeclaration) { try PluginSiteDeclaration(wire: wire(ids: ["server"]), features: [.userOrigin, .syncPush], installedURL: nil, surface: surface) }
        let duplicate = SettingsSurface.form(SettingsForm(sections: [.init(id: "main", title: "", controls: controls + [controls[0]])]))
        #expect(throws: PluginOriginError.invalidDeclaration) { try PluginSiteDeclaration(wire: wire(), features: [.userOrigin, .syncPush], installedURL: nil, surface: duplicate) }
    }

    @Test func staticAbsentDeclarationUsesInstalledURLAndAdvertisedUsesOnly() throws {
        let declaration = try PluginSiteDeclaration(wire: nil, features: [.actions], installedURL: "https://server.example/api", surface: nil)
        #expect(declaration.base == .manifest(try PluginServerBase.normalize("https://server.example/api")))
        #expect(declaration.uses == [.actions])
        #expect(declaration.accountControls == .allExplicit)
        #expect(declaration.allowsPrivateHTTP == false)
    }

    @Test func staticDeclarationRequiresValidInstalledURLAndRejectsUserOriginWire() throws {
        #expect(throws: PluginOriginError.invalidDeclaration) {
            try PluginSiteDeclaration(wire: nil, features: [.actions], installedURL: nil, surface: nil)
        }
        let dynamicWire = SiteDeclaration(userOrigin: .init(settingId: "server", http: .privateNetworkOnly, uses: [.sync],
            accountSettingIds: [], accountLabelSettingId: nil))
        #expect(throws: PluginOriginError.invalidDeclaration) {
            try PluginSiteDeclaration(wire: dynamicWire, features: [.actions], installedURL: "https://server.example/api", surface: nil)
        }
    }

    @Test func staticManifestNarrowsButNeverWidensAdvertisedUses() throws {
        let manifest = SiteDeclaration(manifestOrigin: .init(label: nil, http: .never, uses: [.actions, .sync],
            accountSettingIds: [], accountLabelSettingId: nil))
        let declaration = try PluginSiteDeclaration(wire: manifest, features: [.actions], installedURL: "https://server.example/api", surface: nil)
        #expect(declaration.uses == [.actions])
        #expect(declaration.allowsPrivateHTTP == false)
    }
}
