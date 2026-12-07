import Foundation
import Security
import Testing
import ito_runner
@testable import Ito

struct AppCookieQueryModuleTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let site = "https://source.example/home"

    private final class Fixture {
        let keychain = InMemoryPluginSecretKeychain()
        let jar: PluginCookieJar
        let contexts = PluginNetworkContexts(policy: NetworkPolicyCenter())
        let module: AppCookieQueryModule

        init(
            trusted: @escaping @Sendable () -> Bool = { true },
            synchronize: @escaping @Sendable (NetworkOperationContext) async -> SourceCookieCoordinator.BarrierResult = { _ in .init(applied: true, persisted: true) }
        ) {
            let jar = PluginCookieJar(keychain: keychain, now: { AppCookieQueryModuleTests.now })
            self.jar = jar
            module = AppCookieQueryModule(
                pluginID: "plugin.test", declaredSites: .manifest(AppCookieQueryModuleTests.site), cookieJar: jar,
                contexts: contexts, trustIsCurrent: trusted, synchronize: synchronize
            )
        }

        func begin() -> NetworkOperationContext {
            let context = contexts.context(pluginID: "plugin.test", makeTestNetworkOperation())
            module.beginInvocation(context: context)
            return context
        }
    }

    private func cookie(
        _ name: String, domain: String = ".source.example", path: String = "/", expires: Date? = nil,
        secure: Bool = false, httpOnly: Bool = false
    ) throws -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "secret-value", .domain: domain, .path: path]
        if let expires { properties[.expires] = expires }
        if secure { properties[.secure] = "TRUE" }
        if httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        return try #require(HTTPCookie(properties: properties))
    }

    @Test func presenceFollowsTheJarsRequestMatching() async throws {
        let fixture = Fixture()
        try fixture.jar.store([
            try cookie("waf_pass", secure: true, httpOnly: true), try cookie("scoped", path: "/account"),
            try cookie("expired", expires: Self.now.addingTimeInterval(-1))
        ], pluginID: "plugin.test")
        let context = fixture.begin()

        #expect(try await fixture.module.contains(url: "https://source.example/", name: "waf_pass", context: context))
        #expect(try await fixture.module.contains(url: "https://source.example/", name: "missing", context: context) == false)
        #expect(try await fixture.module.contains(url: "https://source.example/", name: "scoped", context: context) == false)
        #expect(try await fixture.module.contains(url: "https://source.example/account/x", name: "scoped", context: context))
        #expect(try await fixture.module.contains(url: "https://source.example/", name: "expired", context: context) == false)
    }

    @Test func onlyTheDeclaredHttpsPartitionIsQueryable() async throws {
        let fixture = Fixture()
        try fixture.jar.store([try cookie("tracked", domain: ".other.example")], pluginID: "plugin.test")
        let context = fixture.begin()

        for url in ["https://other.example/", "https://cdn.source.example/", "https://source.example:8443/"] {
            await #expect(throws: ProtectedSourceError(code: .siteNotPermitted)) {
                try await fixture.module.contains(url: url, name: "tracked", context: context)
            }
        }
        for url in ["http://source.example/", "https://user:pw@source.example/", "not a url"] {
            await #expect(throws: ProtectedSourceError(code: .invalidRequest)) {
                try await fixture.module.contains(url: url, name: "tracked", context: context)
            }
        }
    }

    @Test func anUnreadableJarIsNeverReportedAsAbsent() async throws {
        let fixture = Fixture()
        try fixture.jar.store([try cookie("waf_pass")], pluginID: "plugin.test")
        let context = fixture.begin()
        let reopened = Fixture()
        try reopened.jar.store([try cookie("waf_pass")], pluginID: "plugin.test")
        let lockedContext = reopened.begin()
        reopened.keychain.failingStatus = errSecInteractionNotAllowed
        let locked = PluginCookieJar(keychain: reopened.keychain, now: { Self.now })
        let module = AppCookieQueryModule(
            pluginID: "plugin.test", declaredSites: .manifest(Self.site), cookieJar: locked, contexts: reopened.contexts, trustIsCurrent: { true }
        )
        module.beginInvocation(context: lockedContext)

        await #expect(throws: ProtectedSourceError(code: .cookieStoreUnavailable)) {
            try await module.contains(url: "https://source.example/", name: "waf_pass", context: lockedContext)
        }
        await #expect(throws: ProtectedSourceError(code: .cookieStoreUnavailable)) {
            try await module.contains(url: "https://source.example/", name: "missing", context: lockedContext)
        }
        #expect(try await fixture.module.contains(url: "https://source.example/", name: "waf_pass", context: context))
    }

    @Test func aStoreThatCouldNotBeReconciledIsNeverReportedAsAbsent() async throws {
        for result in [
            SourceCookieCoordinator.BarrierResult(applied: false, persisted: true),
            SourceCookieCoordinator.BarrierResult(applied: true, persisted: false)
        ] {
            let fixture = Fixture(synchronize: { _ in result })
            let context = fixture.begin()
            await #expect(throws: ProtectedSourceError(code: .cookieStoreUnavailable)) {
                try await fixture.module.contains(url: "https://source.example/", name: "waf_pass", context: context)
            }
        }
    }

    @Test func webKitCookiesAreReconciledBeforeTheJarIsRead() async throws {
        let holder = JarHolder()
        let fixture = Fixture(synchronize: { _ in
            // What a coordinator does when the page set a cookie: the jar has it when the barrier returns.
            try? holder.jar?.store([HTTPCookie(properties: [.name: "waf_pass", .value: "1", .domain: ".source.example", .path: "/"])!], pluginID: "plugin.test")
            return .init(applied: true, persisted: true)
        })
        holder.jar = fixture.jar
        let context = fixture.begin()

        #expect(try await fixture.module.contains(url: "https://source.example/", name: "waf_pass", context: context))
    }

    @Test func anInvocationThatEndedOrNeverBeganAndAStaleTrustAreRefused() async throws {
        let trusted = TrustFlag()
        let fixture = Fixture(trusted: { trusted.value })
        let context = fixture.begin()
        let stranger = fixture.contexts.context(pluginID: "plugin.test", makeTestNetworkOperation())
        let foreign = fixture.contexts.context(pluginID: "other.plugin", makeTestNetworkOperation())

        await #expect(throws: ProtectedSourceError(code: .staleContext)) {
            try await fixture.module.contains(url: "https://source.example/", name: "a", context: stranger)
        }
        await #expect(throws: ProtectedSourceError(code: .missingContext)) {
            try await fixture.module.contains(url: "https://source.example/", name: "a", context: foreign)
        }
        trusted.value = false
        await #expect(throws: ProtectedSourceError(code: .staleContext)) {
            try await fixture.module.contains(url: "https://source.example/", name: "a", context: context)
        }
        trusted.value = true
        fixture.module.finishInvocation(context: context)
        await #expect(throws: ProtectedSourceError(code: .staleContext)) {
            try await fixture.module.contains(url: "https://source.example/", name: "a", context: context)
        }
    }

    @Test func aPluginWithoutADeclaredHttpsSiteQueriesNothing() async throws {
        let contexts = PluginNetworkContexts(policy: NetworkPolicyCenter())
        let module = AppCookieQueryModule(
            pluginID: "plugin.test", declaredSites: .manifest("http://source.example/"), cookieJar: PluginCookieJar(keychain: InMemoryPluginSecretKeychain()),
            contexts: contexts, trustIsCurrent: { true }
        )
        let context = contexts.context(pluginID: "plugin.test", makeTestNetworkOperation())
        module.beginInvocation(context: context)
        await #expect(throws: ProtectedSourceError(code: .siteNotPermitted)) {
            try await module.contains(url: "https://source.example/", name: "a", context: context)
        }
    }
}

private final class JarHolder: @unchecked Sendable {
    var jar: PluginCookieJar?
}

private final class TrustFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = true
    var value: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
}
