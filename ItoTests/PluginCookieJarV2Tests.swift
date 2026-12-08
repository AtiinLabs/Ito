import Foundation
import Security
import Testing
@testable import Ito

struct PluginCookieJarV2Tests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let url = URL(string: "https://example.com/")!

    /// Version 1 of the stored item, as released builds wrote it.
    private struct LegacyCookie: Codable {
        let name: String
        let value: String
        let domain: String
        let path: String
        let expires: Date?
        let secure: Bool
    }

    private func cookie(
        _ name: String, _ value: String = "v", domain: String = ".example.com", path: String = "/",
        expires: Date? = nil, secure: Bool = false, httpOnly: Bool = false, sameSite: HTTPCookieStringPolicy? = nil
    ) throws -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: path]
        if let expires { properties[.expires] = expires }
        if secure { properties[.secure] = "TRUE" }
        if httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        if let sameSite { properties[.sameSitePolicy] = sameSite }
        return try #require(HTTPCookie(properties: properties))
    }

    private func jar(_ keychain: InMemoryPluginSecretKeychain = InMemoryPluginSecretKeychain()) -> PluginCookieJar {
        PluginCookieJar(keychain: keychain, now: { Self.now })
    }

    private func seedLegacy(_ cookies: [LegacyCookie], into keychain: InMemoryPluginSecretKeychain, account: String = "a") throws {
        #expect(keychain.setData(try JSONEncoder().encode(cookies), account: account) == errSecSuccess)
    }

    // MARK: Schema

    @Test func legacyEntriesDecodeWithUnknownMetadataAndKeepTheirHTTPBehaviour() throws {
        let keychain = InMemoryPluginSecretKeychain()
        try seedLegacy([
            LegacyCookie(name: "sid", value: "1", domain: ".example.com", path: "/", expires: nil, secure: true),
            LegacyCookie(name: "gone", value: "1", domain: ".example.com", path: "/", expires: Self.now.addingTimeInterval(-1), secure: false)
        ], into: keychain)
        let jar = jar(keychain)

        let records = try #require(jar.records(pluginID: "a").value)
        let legacy = try #require(records.first)
        #expect(records.count == 1)
        #expect(legacy.isLegacy)
        #expect(legacy.schema == nil && legacy.httpOnly == nil && legacy.sameSite == nil)
        #expect(legacy.hostOnly == nil && legacy.isSession == nil)
        #expect(legacy.secure)

        #expect(jar.cookies(pluginID: "a", for: Self.url).map(\.name) == ["sid"])
        #expect(jar.cookies(pluginID: "a", for: try #require(URL(string: "http://example.com/"))).isEmpty)
        let sent = try #require(jar.cookies(pluginID: "a", for: Self.url).first)
        #expect(!sent.isHTTPOnly && sent.sameSitePolicy == nil)
    }

    @Test func aWriteStoresFullMetadataAndSurvivesAReopen() throws {
        let keychain = InMemoryPluginSecretKeychain()
        let expires = Self.now.addingTimeInterval(3_600)
        try jar(keychain).store([
            try cookie("persistent", domain: ".example.com", expires: expires, secure: true, httpOnly: true, sameSite: .sameSiteStrict),
            try cookie("session", domain: "example.com")
        ], pluginID: "a")

        let records = try #require(jar(keychain).records(pluginID: "a").value)
        let persistent = try #require(records.first { $0.name == "persistent" })
        #expect(persistent.schema == PluginCookieRecord.currentSchema && !persistent.isLegacy)
        #expect(persistent.httpOnly == true && persistent.sameSite == "strict")
        #expect(persistent.hostOnly == false && persistent.isSession == false && persistent.secure)
        let session = try #require(records.first { $0.name == "session" })
        #expect(session.httpOnly == false && session.sameSite == nil)
        #expect(session.hostOnly == true && session.isSession == true)

        let rebuilt = try #require(persistent.httpCookie)
        #expect(rebuilt.isHTTPOnly && rebuilt.isSecure && rebuilt.sameSitePolicy == .sameSiteStrict)
    }

    @Test func aRewrittenLegacyEntryUpgradesAndAnOlderReaderStillDecodesTheItem() throws {
        let keychain = InMemoryPluginSecretKeychain()
        try seedLegacy([LegacyCookie(name: "sid", value: "1", domain: ".example.com", path: "/", expires: nil, secure: false)], into: keychain)
        let jar = jar(keychain)
        try jar.store([try cookie("sid", "1", httpOnly: true)], pluginID: "a")

        let record = try #require(jar.records(pluginID: "a").value?.first)
        #expect(!record.isLegacy && record.httpOnly == true)
        let data = try #require(keychain.data(account: "a").1)
        let older = try JSONDecoder().decode([LegacyCookie].self, from: data)
        #expect(older.map(\.name) == ["sid"])
    }

    // MARK: State-aware reads

    @Test func anUnreadableJarIsUnavailableAndAnEmptyOneIsNot() throws {
        let keychain = InMemoryPluginSecretKeychain()
        let jar = jar(keychain)
        #expect(jar.contains(pluginID: "a", name: "sid", for: Self.url) == .available(false))
        #expect(jar.read(pluginID: "a", for: Self.url).value?.isEmpty == true)

        keychain.failingStatus = errSecInteractionNotAllowed
        let locked = PluginCookieJar(keychain: keychain, now: { Self.now })
        #expect(locked.contains(pluginID: "a", name: "sid", for: Self.url) == .unavailable)
        #expect(locked.read(pluginID: "a", for: Self.url) == .unavailable)
        #expect(locked.records(pluginID: "a") == .unavailable)
        #expect(locked.cookies(pluginID: "a", for: Self.url).isEmpty)

        keychain.failingStatus = nil
        try jar.store([try cookie("sid")], pluginID: "a")
        let reopened = PluginCookieJar(keychain: keychain, now: { Self.now })
        keychain.failingStatus = errSecInteractionNotAllowed
        #expect(reopened.contains(pluginID: "a", name: "sid", for: Self.url) == .unavailable)
        keychain.failingStatus = nil
        // A failed read is not cached as empty: once the Keychain opens, the cookies are there.
        #expect(reopened.contains(pluginID: "a", name: "sid", for: Self.url) == .available(true))
    }

    @Test func aWriteNeverOverwritesAJarItCouldNotRead() throws {
        let keychain = InMemoryPluginSecretKeychain()
        try jar(keychain).store([try cookie("kept")], pluginID: "a")
        let reopened = jar(keychain)

        keychain.failingStatus = errSecInteractionNotAllowed
        #expect(throws: PluginSecretStoreError(status: errSecInteractionNotAllowed)) {
            try reopened.store([try cookie("new")], pluginID: "a")
        }
        keychain.failingStatus = nil
        #expect(Set(reopened.cookies(pluginID: "a", for: Self.url).map(\.name)) == ["kept"])
    }

    @Test func containsFollowsRequestMatching() throws {
        let jar = jar()
        try jar.store([
            try cookie("secure", secure: true), try cookie("scoped", path: "/account"),
            try cookie("hostOnly", domain: "example.com"), try cookie("httpOnly", httpOnly: true),
            try cookie("expired", expires: Self.now.addingTimeInterval(-5))
        ], pluginID: "a")
        func has(_ name: String, _ address: String) throws -> Bool? {
            jar.contains(pluginID: "a", name: name, for: try #require(URL(string: address))).value
        }
        #expect(try has("secure", "https://example.com/") == true)
        #expect(try has("secure", "http://example.com/") == false)
        #expect(try has("scoped", "https://example.com/account/x") == true)
        #expect(try has("scoped", "https://example.com/other") == false)
        #expect(try has("hostOnly", "https://cdn.example.com/") == false)
        #expect(try has("httpOnly", "https://cdn.example.com/") == true)
        #expect(try has("expired", "https://example.com/") == false)
    }

    // MARK: Identity removal

    @Test func removingByIdentityKeepsOtherCookiesAndRefusesARetiredGeneration() throws {
        let jar = jar()
        try jar.store([
            try cookie("a", domain: ".example.com"), try cookie("a", domain: "example.com"), try cookie("b")
        ], pluginID: "a")

        let generation = jar.captureWriteGeneration()
        let identity = CookieIdentity(name: "a", domain: ".EXAMPLE.com", path: "")
        #expect(try jar.remove([identity], pluginID: "a", ifCurrent: generation))
        let left = try #require(jar.records(pluginID: "a").value)
        #expect(Set(left.map(\.identity)) == [CookieIdentity(name: "a", domain: "example.com", path: "/"), CookieIdentity(name: "b", domain: ".example.com", path: "/")])

        try jar.removeEveryPlugin()
        try jar.store([try cookie("c")], pluginID: "a")
        #expect(try jar.remove([CookieIdentity(name: "c", domain: ".example.com", path: "/")], pluginID: "a", ifCurrent: generation) == false)
        #expect(jar.contains(pluginID: "a", name: "c", for: Self.url) == .available(true))
    }

    // MARK: Write log

    @Test func aWindowSeesWritesAfterItsRevisionAndNeverACookieThatMerelyExists() throws {
        let jar = jar()
        try jar.store([try cookie("waf_pass", "1")], pluginID: "a")
        let revision = jar.revision

        #expect(jar.wasCookieWritten(pluginID: "a", name: "waf_pass", for: Self.url, after: revision) == .notWritten)
        // The site sends the very same cookie again: no Keychain write, but it was written.
        try jar.store([try cookie("waf_pass", "1")], pluginID: "a")
        #expect(jar.wasCookieWritten(pluginID: "a", name: "waf_pass", for: Self.url, after: revision) == .written)
        #expect(jar.wasCookieWritten(pluginID: "a", name: "waf_pass", for: Self.url, after: jar.revision) == .notWritten)
    }

    @Test func theWriteLogMatchesByNameAndRequestAndNeverCountsRemovalsOrOtherPlugins() throws {
        let jar = jar()
        let start = jar.revision
        try jar.store([
            try cookie("hostOnly", domain: "other.example.com"), try cookie("secure", secure: true),
            try cookie("scoped", path: "/account"), try cookie("gone", expires: Self.now.addingTimeInterval(-1))
        ], pluginID: "a")
        try jar.store([try cookie("foreign")], pluginID: "b")

        func state(_ name: String, _ address: String, plugin: String = "a") throws -> CookieWriteObservation {
            jar.wasCookieWritten(pluginID: plugin, name: name, for: try #require(URL(string: address)), after: start)
        }
        #expect(try state("hostOnly", "https://other.example.com/") == .written)
        #expect(try state("hostOnly", "https://example.com/") == .notWritten)
        #expect(try state("secure", "https://example.com/") == .written)
        #expect(try state("secure", "http://example.com/") == .notWritten)
        #expect(try state("scoped", "https://example.com/other") == .notWritten)
        #expect(try state("gone", "https://example.com/") == .notWritten)
        #expect(try state("foreign", "https://example.com/") == .notWritten)
    }

    @Test func aWindowStraddlingAClearOrTrimmedLogIsIndeterminate() throws {
        let jar = jar()
        let beforeClear = jar.revision
        try jar.store([try cookie("waf_pass")], pluginID: "a")
        try jar.removeAll(pluginID: "a")
        #expect(jar.wasCookieWritten(pluginID: "a", name: "waf_pass", for: Self.url, after: beforeClear) == .indeterminate)
        #expect(jar.wasCookieWritten(pluginID: "b", name: "waf_pass", for: Self.url, after: beforeClear) == .notWritten)
        try jar.removeEveryPlugin()
        #expect(jar.wasCookieWritten(pluginID: "b", name: "waf_pass", for: Self.url, after: beforeClear) == .indeterminate)

        let start = jar.revision
        try jar.store([try cookie("waf_pass")], pluginID: "c")
        for index in 0..<600 { try jar.store([try cookie("noise\(index)")], pluginID: "c") }
        #expect(jar.wasCookieWritten(pluginID: "c", name: "waf_pass", for: Self.url, after: start) == .indeterminate)
        #expect(jar.wasCookieWritten(pluginID: "c", name: "noise599", for: Self.url, after: jar.revision - 1) == .written)
    }

    // MARK: Sign-in

    @MainActor
    @Test func theSignInKeepsFullMetadataOfTheSitesCookiesOnly() async throws {
        let jar = jar()
        let target = try #require(PluginSignInTarget(pluginID: "a", pluginName: "A", siteURL: "https://www.example.com/"))
        let model = PluginSignInViewModel(target: target, cookieJar: jar, evictRunner: { _ in })

        #expect(await model.finish(with: [
            try cookie("sid", secure: true, httpOnly: true, sameSite: .sameSiteLax),
            try cookie("tracker", domain: ".tracker.test"), try cookie("suffix", domain: ".co.uk")
        ]))
        let records = try #require(jar.records(pluginID: "a").value)
        #expect(records.map(\.name) == ["sid"])
        #expect(records.first?.httpOnly == true && records.first?.sameSite == "lax" && records.first?.secure == true)
    }

    @Test func publicSuffixLikeParentDomainsAreNeverTheSites() throws {
        let target = try #require(PluginSignInTarget(pluginID: "p", pluginName: "P", siteURL: "https://reader.example.co.uk/"))
        for domain in ["reader.example.co.uk", ".example.co.uk", "api.reader.example.co.uk"] {
            #expect(target.owns(cookieDomain: domain), "\(domain)")
        }
        for domain in [".co.uk", "uk", "co.uk", ".uk"] {
            #expect(!target.owns(cookieDomain: domain), "\(domain)")
        }
        let hosted = try #require(PluginSignInTarget(pluginID: "p", pluginName: "P", siteURL: "https://reader.github.io/"))
        #expect(hosted.owns(cookieDomain: "reader.github.io"))
        #expect(!hosted.owns(cookieDomain: ".github.io"))
        let pages = try #require(PluginSignInTarget(pluginID: "p", pluginName: "P", siteURL: "https://a.pages.dev/"))
        #expect(!pages.owns(cookieDomain: "pages.dev"))
    }
}
