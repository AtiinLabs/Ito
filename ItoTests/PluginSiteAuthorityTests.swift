import Foundation
import GRDB
import Security
import Testing
import ito_runner
@testable import Ito

@MainActor
struct PluginSiteAuthorityTests {
    @Test func consentNeverIncludesDocumentationAndHTTPRequiresAcknowledgment() async throws {
        let f = try Fixture(server: "http://192.168.1.4:8080/server-a/")
        try await f.prepare()
        #expect(f.authority.declaredSites(pluginID: f.id).origins.isEmpty)
        #expect(f.authority.siteScope(pluginID: f.id).transportReady) // Connect does not gate plain browsing.
        #expect(f.authority.signInURL(pluginID: f.id) == nil)
        let request = try #require(try f.authority.pendingConsent(pluginID: f.id))
        #expect(request.requiresInsecureAcknowledgment)
        await #expect(throws: PluginOriginError.insecureTransport) { try await f.authority.grant(request, acknowledgeInsecureHTTP: false) }
        try await f.authority.grant(request, acknowledgeInsecureHTTP: true)
        #expect(f.authority.declaredSites(pluginID: f.id).origins.isEmpty)
        #expect(f.authority.declaredSites(pluginID: f.id).insecureLocal == "http://192.168.1.4:8080")
        #expect(f.authority.signInURL(pluginID: f.id)?.absoluteString == "http://192.168.1.4:8080/server-a/")
        #expect(f.authority.linkBaseURL(pluginID: f.id)?.host == "192.168.1.4")
    }

    @Test func namedHTTPHostFailsClosedWithoutDNSGuessing() async throws {
        let f = try Fixture(server: "http://reader.local/")
        try await f.prepare()
        #expect(throws: PluginOriginError.insecureTransport) { try f.authority.pendingConsent(pluginID: f.id) }
        #expect(f.authority.declaredSites(pluginID: f.id).origins.isEmpty)
    }

    @Test func pathChangeInvalidatesOldBindingAndCleansOnlyServerState() async throws {
        let f = try Fixture()
        try await f.prepareAndGrant()
        let binding = try f.authority.captureBinding(pluginID: f.id, use: .sync)
        try f.settings.trust.trust(fingerprint: "A", host: "server.example", pluginID: f.id)
        try f.settings.trust.trust(fingerprint: "B", host: "other.example", pluginID: f.id)
        try f.settings.cookies.store([HTTPCookie(properties: [.name: "session", .value: "old-secret", .domain: "server.example", .path: "/"])!], pluginID: f.id)
        #expect(f.settings.setByUser(pluginId: f.id, key: "server", value: "https://server.example/server-b"))
        #expect(throws: (any Error).self) { try f.authority.checkBinding(binding) }
        try await f.authority.cleanup(pluginID: f.id)
        let next = try #require(try f.authority.pendingConsent(pluginID: f.id))
        #expect(next.binding.scope.serverScopeId != binding.scope.serverScopeId)
        #expect(next.binding.base.origin == binding.base.origin)
        #expect(next.binding.base.path == "/server-b")
        #expect(f.settings.cookies.cookies(pluginID: f.id, for: URL(string: "https://server.example/")!).isEmpty)
        #expect(f.settings.trust.pinnedFingerprint(pluginID: f.id, host: "server.example") == nil)
        #expect(f.settings.trust.pinnedFingerprint(pluginID: f.id, host: "other.example") == "B")
        #expect(f.cleanup.calls.contains { $0.0.serverScopeId == binding.scope.serverScopeId })
        await #expect(throws: (any Error).self) {
            try await f.authority.grant(PluginOriginConsentRequest(binding: binding, label: nil, accountLabel: nil, uses: [.sync]), acknowledgeInsecureHTTP: false)
        }
    }

    @Test func presentationEditFencesResponsesWithoutInventingAccountReplacement() async throws {
        let f = try Fixture()
        try await f.prepareAndGrant()
        let old = try f.authority.captureBinding(pluginID: f.id, use: .sync)
        #expect(f.settings.setByUser(pluginId: f.id, key: "theme", value: "compact"))
        let new = try f.authority.captureBinding(pluginID: f.id, use: .sync)
        #expect(old.scope.accountGeneration == new.scope.accountGeneration)
        #expect(old.scope.serverScopeId == new.scope.serverScopeId)
        #expect(old.scope.epoch != new.scope.epoch)
        #expect(throws: PluginOriginError.staleBinding) { try f.authority.checkBinding(old) }
        #expect(try f.authority.pendingConsent(pluginID: f.id) == nil)
    }

    @Test func explicitAccountEditsReplaceGenerationButDerivedRefreshDoesNot() async throws {
        let f = try Fixture()
        try await f.prepareAndGrant()
        let old = try f.authority.captureBinding(pluginID: f.id, use: .sync)
        try f.settings.tokens.setValue("fresh-token", pluginID: f.id, key: "access_token")
        #expect(try f.authority.captureBinding(pluginID: f.id, use: .sync) == old)
        #expect(f.settings.setSecretByUser(pluginId: f.id, key: "password", value: "replacement-secret"))
        try await f.authority.cleanup(pluginID: f.id)
        let request = try #require(try f.authority.pendingConsent(pluginID: f.id))
        #expect(request.binding.scope.accountGeneration != old.scope.accountGeneration)
        #expect(request.binding.scope.serverScopeId != old.scope.serverScopeId)
        #expect(request.accountLabel == "Reader")
        #expect(f.authority.signInURL(pluginID: f.id) == nil)
        await #expect(throws: (any Error).self) { try await f.authority.explicitLoginCompleted(expected: old) }
    }

    @Test func loginCompletionPreservesFreshCookiesAndRequiresNewAccountConsent() async throws {
        let f = try Fixture()
        try await f.prepareAndGrant()
        let old = try f.authority.captureBinding(pluginID: f.id, use: .signIn)
        try f.settings.cookies.store([HTTPCookie(properties: [.name: "session", .value: "new-secret", .domain: "server.example", .path: "/"])!], pluginID: f.id)
        try await f.authority.explicitLoginCompleted(expected: old)
        #expect(f.settings.cookies.cookies(pluginID: f.id, for: URL(string: "https://server.example/")!).count == 1)
        let pending = try #require(try f.authority.pendingConsent(pluginID: f.id))
        #expect(pending.binding.scope.accountGeneration != old.scope.accountGeneration)
    }

    @Test func connectDoesNotEnableStoredPreferencesAndStaleToggleCannotApproveReplacement() async throws {
        let f = try Fixture()
        try await f.prepareAndGrant()
        let config = PluginSyncConfigurationStore(dbPool: f.database.dbPool)
        _ = try await config.setOutbound(.library, enabled: true, pluginId: f.id, now: Date(timeIntervalSince1970: 1))
        _ = try await config.setInbound(.readState, enabled: true, pluginId: f.id, now: Date(timeIntervalSince1970: 1))
        func effective() throws -> PluginSyncConfiguration {
            try f.authority.effectiveTopics(pluginID: f.id, supportedOutbound: .supported, supportedInbound: .supported)
        }
        #expect(try effective().outbound.isEmpty)
        #expect(try effective().inbound.isEmpty)
        let old = try f.authority.captureBinding(pluginID: f.id, use: .sync)
        let approved = try await f.authority.setTopicApproval(expected: old, outbound: .library, inbound: .readState, approved: true)
        #expect(try effective().outbound == .library)
        #expect(try effective().inbound == .readState)
        let revoked = try await f.authority.setTopicApproval(expected: approved, outbound: .library, approved: false)
        #expect(try effective().outbound.isEmpty)
        try await f.authority.revoke(expected: revoked)
        let request = try #require(try f.authority.pendingConsent(pluginID: f.id))
        try await f.authority.grant(request, acknowledgeInsecureHTTP: false)
        #expect(try effective().outbound.isEmpty)
        #expect(try effective().inbound.isEmpty)
        await #expect(throws: PluginOriginError.staleBinding) {
            try await f.authority.setTopicApproval(expected: old, outbound: .library, approved: true)
        }
    }

    @Test func restoreClearsApprovalsEvenForTheSameCurrentServerAccount() async throws {
        let f = try Fixture()
        try await f.prepareAndGrant()
        let config = PluginSyncConfigurationStore(dbPool: f.database.dbPool)
        _ = try await config.setOutbound(.library, enabled: true, pluginId: f.id, now: Date(timeIntervalSince1970: 1))
        let before = try f.authority.captureBinding(pluginID: f.id, use: .sync)
        let approved = try await f.authority.setTopicApproval(expected: before, outbound: .library, approved: true)
        try await f.database.dbPool.write { db in try PluginOriginConsentStore.clearApprovalsForRestore(in: db) }
        let effective = try f.authority.effectiveTopics(pluginID: f.id, supportedOutbound: .supported, supportedInbound: .supported)
        #expect(effective.outbound.isEmpty)
        #expect(throws: PluginOriginError.staleBinding) { try f.authority.checkBinding(approved) }
        #expect(try f.authority.captureBinding(pluginID: f.id, use: .sync).scope.serverScopeId == approved.scope.serverScopeId)
    }

    @Test func topicEditAndRestoreCannotReactivateEachOthersPreferences() async throws {
        let f = try Fixture()
        try await f.prepareAndGrant()
        let original = try f.authority.captureBinding(pluginID: f.id, use: .sync)
        let edited = try await f.authority.setTopicApproval(expected: original, outbound: .library,
            inbound: .readState, approved: true, now: Date(timeIntervalSince1970: 1))
        let saved = try await f.database.dbPool.read { db in
            let config = try PluginSyncConfigurationStore.configuration(pluginId: f.id, in: db)
            let consent = try #require(try PluginOriginConsentStore.consent(pluginID: f.id, in: db))
            return (config, consent.approvedOutboundMask, consent.approvedInboundMask)
        }
        #expect(saved.0.outbound == .library)
        #expect(saved.0.inbound == .readState)
        #expect(saved.1 == PluginSyncOutboundTopics.library.rawValue)
        #expect(saved.2 == PluginSyncInboundTopics.readState.rawValue)
        try await f.database.dbPool.write { db in
            _ = try PluginSyncConfigurationStore.replace(
                PluginSyncConfiguration(pluginId: f.id, outbound: .categories, inbound: .pageProgress),
                now: Date(timeIntervalSince1970: 2), in: db)
            try PluginOriginConsentStore.clearApprovalsForRestore(in: db)
        }
        await #expect(throws: PluginOriginError.staleBinding) {
            try await f.authority.setTopicApproval(expected: edited, outbound: .library, approved: true)
        }
        let after = try await PluginSyncConfigurationStore(dbPool: f.database.dbPool).configuration(pluginId: f.id)
        #expect(after.outbound == .categories)
        #expect(after.inbound == .pageProgress)
        let current = try f.authority.captureBinding(pluginID: f.id, use: .sync)
        #expect(current.scope == original.scope) // Restore changed approval, not server/account/config epoch.
        let effective = try f.authority.effectiveTopics(pluginID: f.id, supportedOutbound: .supported, supportedInbound: .supported)
        #expect(effective.outbound.isEmpty && effective.inbound.isEmpty)
    }

    @Test func concurrentTopicEditsWithOneBindingCommitOnlyOneWholeChoice() async throws {
        let f = try Fixture()
        try await f.prepareAndGrant()
        let expected = try f.authority.captureBinding(pluginID: f.id, use: .sync)
        let first = Task { try await f.authority.setTopicApproval(expected: expected, outbound: .library, approved: true) }
        let second = Task { try await f.authority.setTopicApproval(expected: expected, outbound: .bookmarks, approved: true) }
        let a = await first.result
        let b = await second.result
        let winner: PluginSyncOutboundTopics
        switch (a, b) {
        case (.success, .failure(let error)):
            #expect(error as? PluginOriginError == .staleBinding)
            winner = .library
        case (.failure(let error), .success):
            #expect(error as? PluginOriginError == .staleBinding)
            winner = .bookmarks
        default:
            Issue.record("Exactly one current-binding edit must commit")
            return
        }
        let config = try await PluginSyncConfigurationStore(dbPool: f.database.dbPool).configuration(pluginId: f.id)
        let effective = try f.authority.effectiveTopics(pluginID: f.id, supportedOutbound: .supported, supportedInbound: .supported)
        #expect(config.outbound == winner)
        #expect(effective.outbound == winner)
    }

    @Test func cleanupMustFinishBeforeReplacementCanBeConsented() async throws {
        let latch = OriginCleanupLatch()
        let f = try Fixture(cleanupHook: { await latch.hold() })
        try await f.prepareAndGrant()
        let old = try f.authority.captureBinding(pluginID: f.id, use: .sync)
        #expect(f.settings.setByUser(pluginId: f.id, key: "account", value: "Other Reader"))
        let cleanup = Task { try await f.authority.cleanup(pluginID: f.id) }
        await latch.waitUntilEntered()
        #expect(throws: PluginOriginError.cleanupPending) { try f.authority.pendingConsent(pluginID: f.id) }
        #expect(f.authority.declaredSites(pluginID: f.id).origins.isEmpty)
        #expect(!f.authority.siteScope(pluginID: f.id).transportReady) // No old-account cookie/pin borrowing.
        await latch.release()
        try await cleanup.value
        let pending = try #require(try f.authority.pendingConsent(pluginID: f.id))
        #expect(f.authority.siteScope(pluginID: f.id).transportReady)
        #expect(pending.binding.scope.accountGeneration != old.scope.accountGeneration)
    }

    @Test func secretOrTokenShadowNeverBecomesAnAccountLabel() async throws {
        let f = try Fixture()
        try await f.prepare()
        try f.settings.tokens.setValue("private-token", pluginID: f.id, key: "account")
        let pending = try #require(try f.authority.pendingConsent(pluginID: f.id))
        #expect(pending.accountLabel == nil)
    }

    @Test func binaryPublicationInvalidatesAnOpenConsentDraft() async throws {
        let f = try Fixture()
        try await f.prepare()
        let old = try #require(try f.authority.pendingConsent(pluginID: f.id))
        f.authority.register([f.id: f.plugin], onChange: { _ in })
        try await f.prepare()
        await #expect(throws: PluginOriginError.staleBinding) {
            try await f.authority.grant(old, acknowledgeInsecureHTTP: false)
        }
        let current = try #require(try f.authority.pendingConsent(pluginID: f.id))
        try await f.authority.grant(current, acknowledgeInsecureHTTP: false)
        #expect(f.authority.declaredSites(pluginID: f.id).origins == ["https://server.example"])
    }

    @Test func legacyBinaryIgnoresFeatureHintsAndKeepsManifestSites() throws {
        let f = try Fixture(features: [])
        #expect(f.authority.declaredSites(pluginID: f.id).origins == ["https://documentation.example"])
        #expect(f.authority.signInURL(pluginID: f.id)?.host == "documentation.example")
        let resolver = PluginSiteResolver()
        resolver.update(plugins: [f.id: f.plugin], authority: nil)
        #expect(resolver.scope(for: f.id).origins == ["https://documentation.example"])
        let user = try Fixture()
        resolver.update(plugins: [user.id: user.plugin], authority: nil)
        #expect(resolver.scope(for: user.id).origins.isEmpty)
        #expect(throws: PluginOriginError.consentRequired) { try resolver.imageBinding(for: user.id) }
    }

    @Test func staticActionsOnlyPluginBrowsesWithoutConsentButGatesItsPrivilegedUses() async throws {
        let f = try Fixture(features: [.actions], installedURL: "https://static.example/api", dynamic: false)
        try await f.prepare()
        #expect(f.authority.declaredSites(pluginID: f.id).origins == ["https://static.example"])
        #expect(f.authority.siteScope(pluginID: f.id).transportReady)
        #expect(f.authority.allowsImageURL(URL(string: "https://images.example/cover.jpg")!, pluginID: f.id))
        #expect(f.authority.signInURL(pluginID: f.id)?.absoluteString == "https://static.example/api")
        #expect(f.authority.linkBaseURL(pluginID: f.id)?.absoluteString == "https://static.example/api")
        let resolver = PluginSiteResolver()
        resolver.update(plugins: [f.id: f.plugin], authority: f.authority)
        #expect(resolver.scope(for: f.id).origins == ["https://static.example"])
        #expect(try resolver.imageBinding(for: f.id) == nil)
        #expect(throws: PluginOriginError.consentRequired) { try f.authority.captureBinding(pluginID: f.id, use: .actions) }
        let request = try #require(try f.authority.pendingConsent(pluginID: f.id))
        #expect(request.uses == [.actions])
        try await f.authority.grant(request, acknowledgeInsecureHTTP: false)
        _ = try f.authority.captureBinding(pluginID: f.id, use: .actions)
        #expect(throws: PluginOriginError.invalidDeclaration) { try f.authority.captureBinding(pluginID: f.id, use: .pages) }
    }

    private final class Fixture: @unchecked Sendable {
        let id = "plugin.origin.test"
        let database: TestDatabase
        let settings: PluginSettingsStore
        let authority: PluginSiteAuthority
        let plugin: InstalledPlugin
        let cleanup = CleanupRecorder()

        init(server: String = "https://server.example/server-a", features: PluginFeatures = [.userOrigin, .syncPush, .syncPull, .actions, .pages],
             installedURL: String = "https://documentation.example/project", dynamic: Bool = true,
             cleanupHook: (@Sendable () async -> Void)? = nil) throws {
            database = try TestDatabase()
            settings = PluginSettingsStore(dbPool: database.dbPool, domainFactory: { OriginTestDomain(domainName: $0) },
                secrets: PluginSecretStore(keychain: InMemoryPluginSecretKeychain()),
                cookies: PluginCookieJar(keychain: InMemoryPluginSecretKeychain()),
                tokens: PluginSecretStore(keychain: InMemoryPluginSecretKeychain()),
                trust: PluginTrustStore(keychain: InMemoryPluginSecretKeychain()), networkPolicy: NetworkPolicyCenter())
            try settings.registerInstalledPlugin(manifestId: id, filenameId: id)
            try settings.prepare(pluginId: id)
            #expect(settings.set(pluginId: id, key: "server", value: server))
            #expect(settings.set(pluginId: id, key: "account", value: "Reader"))
            plugin = InstalledPlugin(url: URL(fileURLWithPath: "/fixture.ito"), info: PluginInfo(id: id, name: "Origin", version: "1", minAppVersion: "1.9.0",
                url: installedURL, features: dynamic ? ["user_origin"] : []), iconData: nil,
                binary: PluginBinaryInterface(abiVersion: 3, imports: [], kinds: [.manga], features: features))
            let controls: [Control] = [
                .init(id: "server", title: "Server", kind: .text(.init(defaultValue: "", flags: [.url]))),
                .init(id: "account", title: "Account", kind: .text(.init(defaultValue: ""))),
                .init(id: "password", title: "Password", kind: .secret(.init()))
            ]
            let surface: SettingsSurface? = dynamic ? SettingsSurface.form(SettingsForm(sections: [.init(id: "main", title: "", controls: controls)])) : nil
            let wire: SiteDeclaration? = dynamic ? SiteDeclaration(userOrigin: UserOrigin(settingId: "server", http: .privateNetworkOnly,
                uses: [.sync, .actions, .pages, .images, .linkHandling, .signIn], accountSettingIds: ["account", "password"], accountLabelSettingId: "account")) : nil
            let cleanup = cleanup
            authority = PluginSiteAuthority(settings: settings, consents: PluginOriginConsentStore(dbPool: database.dbPool),
                declarationLoader: { _ in (wire, surface) }, invalidateDelivery: { _, old, replacement in
                    cleanup.record(old, replacement)
                    await cleanupHook?()
                })
            authority.register([id: plugin], onChange: { _ in })
        }
        func prepare() async throws { try await authority.prepare(plugin: plugin) }
        func prepareAndGrant() async throws {
            try await prepare()
            let request = try #require(try authority.pendingConsent(pluginID: id))
            try await authority.grant(request, acknowledgeInsecureHTTP: false)
        }
    }
}

private final class CleanupRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(PluginServerScope, PluginServerScope)] = []
    var calls: [(PluginServerScope, PluginServerScope)] { lock.withLock { values } }
    func record(_ old: PluginServerScope, _ new: PluginServerScope) { lock.withLock { values.append((old, new)) } }
}

private struct OriginTestDomain: LegacyDefaultsDomain {
    let domainName: String
    func persistentDomain() -> [String: Any] { [:] }
    func removeObject(forKey key: String) {}
}

private actor OriginCleanupLatch {
    private var entered = false
    private var released = false
    private var entrants: [CheckedContinuation<Void, Never>] = []
    private var continuation: CheckedContinuation<Void, Never>?

    func hold() async {
        entered = true
        entrants.forEach { $0.resume() }
        entrants.removeAll()
        if !released { await withCheckedContinuation { continuation = $0 } }
    }
    func waitUntilEntered() async {
        if !entered { await withCheckedContinuation { entrants.append($0) } }
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
