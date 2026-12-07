import Combine
import Foundation
import GRDB
import ito_runner

/// The only source of privileged user-server authority. All reads fail closed; legacy manifest browsing is unchanged.
nonisolated final class PluginSiteAuthority: @unchecked Sendable {
    typealias InvalidateDelivery = @Sendable (String, PluginServerScope, PluginServerScope) async throws -> Void
    /// `nil` declaration means the export is absent; a thrown error means it is malformed. Never conflate the two.
    typealias DeclarationLoader = @MainActor @Sendable (InstalledPlugin) async throws -> (SiteDeclaration?, SettingsSurface?)
    private let declarationLoader: DeclarationLoader?
    private let cleanupSerial = PluginOriginCleanupSerial()
    private let settings: PluginSettingsStore
    private let consents: PluginOriginConsentStore
    private let invalidateDelivery: InvalidateDelivery
    private let lock = NSLock()
    private var plugins: [String: InstalledPlugin] = [:]
    private var declarations: [String: PluginSiteDeclaration] = [:]
    private var absentDeclarations: Set<String> = []
    private var observation: AnyCancellable?
    private var changed: (@MainActor @Sendable (String) -> Void)?
    private var publicationGeneration = UUID()

    init(settings: PluginSettingsStore, consents: PluginOriginConsentStore,
         declarationLoader: DeclarationLoader? = nil, invalidateDelivery: @escaping InvalidateDelivery) {
        self.settings = settings
        self.consents = consents
        self.invalidateDelivery = invalidateDelivery
        self.declarationLoader = declarationLoader
        observation = settings.networkContexts.scopeChanges.sink { [weak self] in
            guard let self else { return }
            let ids = self.lock.withLock { Array(self.declarations.keys) }
            for id in ids {
                Task { try? await self.refresh(pluginID: id) }
            }
        }
    }

    func register(_ plugins: [String: InstalledPlugin], onChange: @escaping @MainActor @Sendable (String) -> Void) {
        lock.withLock {
            self.plugins = plugins
            publicationGeneration = UUID()
            declarations.removeAll()
            absentDeclarations.removeAll()
            changed = onChange
        }
    }

    /// Pure discovery uses an isolated defaults snapshot and denying modules. No shared browsing runner or network.
    @MainActor
    func prepare(plugin: InstalledPlugin) async throws {
        guard plugin.features.requiresSiteAuthority else { return }
        let expectedPublication = lock.withLock { publicationGeneration }
        guard !lock.withLock({ absentDeclarations.contains(plugin.id) }) else { throw PluginOriginError.invalidDeclaration }
        if lock.withLock({ declarations[plugin.id] != nil }) { try await refresh(pluginID: plugin.id); return }
        let context = settings.networkContexts.context(pluginID: plugin.id, PluginNetworkOperation(purpose: .sourceSetup, operationID: UUID()))
        let wire: SiteDeclaration?
        let surface: SettingsSurface?
        if let declarationLoader {
            (wire, surface) = try await declarationLoader(plugin)
        } else {
            let runner = ItoRunner()
            let defaults = PluginCompletionDefaults(settings: try settings.snapshot(pluginId: plugin.id))
            await runner.setNetModule(PluginDiagnosticDenyingNetModule())
            await runner.setWebviewModule(PluginDiagnosticWebviewModule())
            await runner.setDefaultsModule(defaults)
            await runner.setStdModule(PluginCompletionStdModule())
            await runner.setHtmlModule(DefaultHtmlModule())
            _ = try await runner.loadBundle(from: plugin.url)
            surface = try await runner.getSettingsSurface(context: context)
            wire = try await runner.getSiteDeclaration(context: context)
        }
        if wire == nil, plugin.features.contains(.userOrigin) {
            // A dynamic declaration cannot be inferred. Remember the absence so repeated loads do not re-run discovery.
            lock.withLock {
                if publicationGeneration == expectedPublication { _ = absentDeclarations.insert(plugin.id) }
            }
        }
        let declaration = try PluginSiteDeclaration(wire: wire, features: plugin.features, installedURL: plugin.info.url, surface: surface)
        guard settings.networkContexts.liveScope(pluginID: plugin.id) == context.authorizationScope,
              lock.withLock({ publicationGeneration == expectedPublication && plugins[plugin.id]?.url == plugin.url }) else {
            throw PluginOriginError.staleBinding
        }
        let pluginID = plugin.id
        try await consents.dbPool.write { db in
            guard self.lock.withLock({ self.publicationGeneration == expectedPublication }) else { throw PluginOriginError.staleBinding }
            let identityControlsChanged = try PluginOriginConsentStore.saveDeclaration(declaration, pluginID: pluginID, in: db)
            let identity = try? Self.serverBase(pluginID: pluginID, declaration: declaration, in: db).identity
            _ = try PluginOriginConsentStore.replace(pluginID: pluginID, identity: identity,
                rotateAccount: identityControlsChanged, clearCookies: true, in: db)
        }
        lock.withLock {
            if publicationGeneration == expectedPublication { declarations[plugin.id] = declaration }
        }
        try await cleanup(pluginID: plugin.id)
    }

    func siteScope(pluginID: String) -> PluginSiteScope {
        PluginSiteScope(transportReady: { [weak self] in self?.transportReady(pluginID: pluginID) == true }) { [weak self] in
            self?.declaredSites(pluginID: pluginID).origins ?? []
        }
    }

    func declaredSites(pluginID: String) -> PluginDeclaredSites {
        guard let plugin = lock.withLock({ plugins[pluginID] }) else { return .none }
        // Static manifest origins are 1.8 browsing and need no consent. Only dynamic user origins are consent-gated.
        if !plugin.features.contains(.userOrigin) {
            return PluginDeclaredSites(origins: AppNetModule.siteOrigins(declaredBy: plugin.info.url), insecureLocal: nil)
        }
        guard let binding = try? authorized(pluginID: pluginID, use: nil) else { return .none }
        return PluginDeclaredSites(origins: binding.base.scheme == "https" ? [binding.base.origin] : [],
                                   insecureLocal: binding.base.scheme == "http" ? binding.base.origin : nil)
    }

    func pendingConsent(pluginID: String) throws -> PluginOriginConsentRequest? {
        guard let declaration = lock.withLock({ declarations[pluginID] }) else { throw PluginOriginError.invalidDeclaration }
        // Preserve secret/token -> DB lock ordering. Labels are never read from layered credentials.
        let labelID = declaration.accountLabelSettingID.flatMap { id in
            settings.secrets.value(pluginID: pluginID, key: id) == nil
                && settings.tokens.value(pluginID: pluginID, key: id) == nil ? id : nil
        }
        return try consents.dbPool.read { db in
            let binding = try Self.current(pluginID: pluginID, declaration: declaration, in: db)
            if try Self.isConsented(binding, declaration: declaration, in: db) { return nil }
            let label = try labelID.flatMap { try Self.value(pluginID: pluginID, key: $0, in: db) }
            return PluginOriginConsentRequest(binding: binding, label: declaration.label, accountLabel: label, uses: declaration.uses)
        }
    }

    /// Read-only declared account label for the current binding. Never throws; nil when absent or not current.
    func accountLabel(pluginID: String) -> String? {
        guard let declaration = lock.withLock({ declarations[pluginID] }), let labelID = declaration.accountLabelSettingID else { return nil }
        // Same ordering as pendingConsent: labels are never read from layered credentials.
        guard settings.secrets.value(pluginID: pluginID, key: labelID) == nil,
              settings.tokens.value(pluginID: pluginID, key: labelID) == nil else { return nil }
        return try? consents.dbPool.read { db in
            _ = try Self.current(pluginID: pluginID, declaration: declaration, in: db)
            return try Self.value(pluginID: pluginID, key: labelID, in: db)
        }
    }

    func grant(_ request: PluginOriginConsentRequest, acknowledgeInsecureHTTP: Bool) async throws {
        let pluginID = request.binding.pluginID
        guard let declaration = lock.withLock({ declarations[pluginID] }), declaration.uses == request.uses else { throw PluginOriginError.staleBinding }
        try await consents.dbPool.write { db in
            try self.checkDeclaration(declaration, pluginID: pluginID)
            let current = try Self.current(pluginID: pluginID, declaration: declaration, in: db)
            guard current == request.binding else { throw PluginOriginError.staleBinding }
            guard current.base.scheme == "https" || acknowledgeInsecureHTTP else { throw PluginOriginError.insecureTransport }
            try db.execute(sql: """
                INSERT INTO pluginOriginConsent(pluginId, serverScopeId, serverIdentity, accountGeneration, usesMask, insecureAcknowledged, revision)
                VALUES (?, ?, ?, ?, ?, ?, lower(hex(randomblob(16))))
                ON CONFLICT(pluginId) DO UPDATE SET serverScopeId=excluded.serverScopeId, serverIdentity=excluded.serverIdentity,
                    accountGeneration=excluded.accountGeneration, usesMask=excluded.usesMask,
                    insecureAcknowledged=excluded.insecureAcknowledged, revision=excluded.revision,
                    approvedOutboundMask=0, approvedInboundMask=0
                """, arguments: [pluginID, current.scope.serverScopeId, current.base.identity, current.scope.accountGeneration,
                                  declaration.usesMask, acknowledgeInsecureHTTP])
            try PluginOriginConsentStore.recordConsentedIdentity(current.base.identity, pluginID: pluginID, in: db)
        }
        await notify(pluginID)
    }

    /// Stored preferences alone never authorize a new server/account. Callers supply freshly advertised support.
    func effectiveTopics(pluginID: String, supportedOutbound: PluginSyncOutboundTopics,
                         supportedInbound: PluginSyncInboundTopics) throws -> PluginSyncConfiguration {
        guard let declaration = lock.withLock({ declarations[pluginID] }), declaration.uses.contains(.sync) else {
            return .disabled(pluginId: pluginID)
        }
        return try consents.dbPool.read { db in
            let binding = try Self.current(pluginID: pluginID, declaration: declaration, in: db)
            guard try Self.isConsented(binding, declaration: declaration, in: db),
                  let consent = try PluginOriginConsentStore.consent(pluginID: pluginID, in: db) else {
                return .disabled(pluginId: pluginID)
            }
            let preferences = try PluginSyncConfigurationStore.configuration(pluginId: pluginID, in: db)
            return PluginSyncConfiguration(pluginId: pluginID,
                outbound: preferences.outbound.intersection(supportedOutbound).intersection(.init(rawValue: consent.approvedOutboundMask)),
                inbound: preferences.inbound.intersection(supportedInbound).intersection(.init(rawValue: consent.approvedInboundMask)))
        }
    }

    /// The user edit boundary: preferences, scoped approvals and unsent cleanup commit atomically.
    @discardableResult
    func setTopicApproval(expected: PluginOriginBinding, outbound: PluginSyncOutboundTopics = [],
                          inbound: PluginSyncInboundTopics = [], approved: Bool,
                          now: Date = Date()) async throws -> PluginOriginBinding {
        guard let declaration = lock.withLock({ declarations[expected.pluginID] }), declaration.uses.contains(.sync) else {
            throw PluginOriginError.invalidDeclaration
        }
        return try await consents.dbPool.write { db in
            try self.checkDeclaration(declaration, pluginID: expected.pluginID)
            let current = try Self.current(pluginID: expected.pluginID, declaration: declaration, in: db)
            guard current == expected, try Self.isConsented(current, declaration: declaration, in: db),
                  let consent = try PluginOriginConsentStore.consent(pluginID: expected.pluginID, in: db) else {
                throw PluginOriginError.staleBinding
            }
            _ = try PluginSyncConfigurationStore.setOutbound(outbound, enabled: approved,
                pluginId: expected.pluginID, now: now, in: db)
            _ = try PluginSyncConfigurationStore.setInbound(inbound, enabled: approved,
                pluginId: expected.pluginID, now: now, in: db)
            let out = outbound.intersection(.supported).rawValue
            let inside = inbound.intersection(.supported).rawValue
            let nextOut = approved ? consent.approvedOutboundMask | out : consent.approvedOutboundMask & ~out
            let nextIn = approved ? consent.approvedInboundMask | inside : consent.approvedInboundMask & ~inside
            try db.execute(sql: """
                UPDATE pluginOriginConsent SET approvedOutboundMask=?, approvedInboundMask=?,
                    revision=lower(hex(randomblob(16))) WHERE pluginId=?
                """, arguments: [nextOut, nextIn, expected.pluginID])
            if !approved {
                let pairs: [(PluginSyncOutboundTopics, PluginSyncTopic)] = [
                    (.library, .library), (.categories, .categories), (.readState, .read),
                    (.pageProgress, .page), (.bookmarks, .bookmark)
                ]
                try PluginSyncStore.discardPending(pluginID: expected.pluginID,
                    topics: Set(pairs.compactMap { outbound.contains($0.0) ? $0.1 : nil }), in: db)
            }
            return try Self.current(pluginID: expected.pluginID, declaration: declaration, in: db)
        }
    }

    /// Revocation forgets consent for the account; the last consented identity survives for the sync-origin UI.
    func revoke(expected: PluginOriginBinding) async throws {
        try await replaceAccount(expected: expected, clearCookies: true, forgetConsent: true)
    }

    func explicitLoginCompleted(expected: PluginOriginBinding) async throws {
        try await replaceAccount(expected: expected, clearCookies: false, forgetConsent: false)
    }

    private func replaceAccount(expected: PluginOriginBinding, clearCookies: Bool, forgetConsent: Bool) async throws {
        guard let declaration = lock.withLock({ declarations[expected.pluginID] }) else { throw PluginOriginError.staleBinding }
        try await consents.dbPool.write { db in
            try self.checkDeclaration(declaration, pluginID: expected.pluginID)
            guard try Self.current(pluginID: expected.pluginID, declaration: declaration, in: db) == expected else {
                throw PluginOriginError.staleBinding
            }
            _ = try PluginOriginConsentStore.replace(pluginID: expected.pluginID, identity: expected.base.identity,
                                                    rotateAccount: true, clearCookies: clearCookies, in: db)
            if forgetConsent {
                try db.execute(sql: "DELETE FROM pluginOriginConsent WHERE pluginId = ?", arguments: [expected.pluginID])
            }
        }
        await notify(expected.pluginID)
        try await cleanup(pluginID: expected.pluginID)
    }

    func captureBinding(pluginID: String, use: OriginUse) throws -> PluginOriginBinding {
        try authorized(pluginID: pluginID, use: use)
    }
    func checkBinding(_ binding: PluginOriginBinding) throws {
        guard try authorized(pluginID: binding.pluginID, use: nil) == binding else { throw PluginOriginError.staleBinding }
    }
    func allowsServerURL(_ url: URL, binding: PluginOriginBinding, allowQuery: Bool = false) -> Bool {
        (try? checkBinding(binding)) != nil && binding.base.contains(url, allowQuery: allowQuery)
    }
    func signInURL(pluginID: String) -> URL? { targetURL(pluginID: pluginID, use: .signIn) }
    func linkBaseURL(pluginID: String) -> URL? { targetURL(pluginID: pluginID, use: .linkHandling) }
    func allowsImageURL(_ url: URL, pluginID: String) -> Bool {
        guard let plugin = lock.withLock({ plugins[pluginID] }) else { return false }
        if !plugin.features.contains(.userOrigin) { return true } // Static and feature-zero image/CDN behavior is 1.8 behavior.
        guard let binding = try? authorized(pluginID: pluginID, use: .images) else { return false }
        return PluginImageSiteBinding(authority: self, binding: binding).permits(url)
    }

    private func targetURL(pluginID: String, use: OriginUse) -> URL? {
        guard let plugin = lock.withLock({ plugins[pluginID] }) else { return nil }
        if !plugin.features.contains(.userOrigin) { return plugin.info.url.flatMap(URL.init(string:)) }
        return (try? authorized(pluginID: pluginID, use: use))?.base.url
    }

    /// Read-only binding for the sync-origin UI. Throws consentRequired, cleanupPending or staleBinding; never a raw value.
    func consentedBinding(pluginID: String) throws -> PluginOriginBinding {
        try authorized(pluginID: pluginID, use: nil)
    }

    /// The last server the user consented to, and whether its scheme, host or port differs from the current one.
    func previousServerBase(pluginID: String) throws -> (base: PluginServerBase, hostChanged: Bool)? {
        guard let declaration = lock.withLock({ declarations[pluginID] }) else { throw PluginOriginError.invalidDeclaration }
        return try consents.dbPool.read { db -> (base: PluginServerBase, hostChanged: Bool)? in
            guard let last = try PluginOriginConsentStore.lastConsentedIdentity(pluginID: pluginID, in: db) else { return nil }
            let previous = try PluginServerBase.normalize(last)
            let current = try Self.serverBase(pluginID: pluginID, declaration: declaration, in: db)
            return (base: previous, hostChanged: previous.origin != current.origin)
        }
    }

    func connectionStatus(pluginID: String) throws -> PluginOriginConnectionStatus {
        guard let declaration = lock.withLock({ declarations[pluginID] }) else { throw PluginOriginError.invalidDeclaration }
        return try consents.dbPool.read { db -> PluginOriginConnectionStatus in
            guard try !PluginOriginConsentStore.hasCleanup(pluginID: pluginID, in: db) else { throw PluginOriginError.cleanupPending }
            let base = try Self.serverBase(pluginID: pluginID, declaration: declaration, in: db)
            guard let last = try PluginOriginConsentStore.lastConsentedIdentity(pluginID: pluginID, in: db) else {
                return .neverConnected
            }
            if last != base.identity { return .identityChanged(previous: try PluginServerBase.normalize(last)) }
            guard let consent = try PluginOriginConsentStore.consent(pluginID: pluginID, in: db) else { return .revoked }
            guard let scope = try PluginCompletionScope.serverScope(pluginID: pluginID, in: db),
                  scope.serverIdentity == base.identity, consent.scopeID == scope.serverScopeId,
                  consent.account == scope.accountGeneration,
                  consent.usesMask & declaration.usesMask == declaration.usesMask,
                  base.scheme == "https" || consent.insecureAcknowledged else { return .pendingConsent }
            return .consented
        }
    }

    private func authorized(pluginID: String, use: OriginUse?) throws -> PluginOriginBinding {
        guard let declaration = lock.withLock({ declarations[pluginID] }), use.map(declaration.uses.contains) ?? true else {
            throw PluginOriginError.invalidDeclaration
        }
        return try consents.dbPool.read { db in
            let binding = try Self.current(pluginID: pluginID, declaration: declaration, in: db)
            guard try Self.isConsented(binding, declaration: declaration, in: db) else { throw PluginOriginError.consentRequired }
            return binding
        }
    }

    /// Server base from installation-local state only: dynamic bases read the user's setting, static bases the installed URL.
    private static func serverBase(pluginID: String, declaration: PluginSiteDeclaration, in db: Database) throws -> PluginServerBase {
        switch declaration.base {
        case .setting(let key, let defaultURL):
            return try PluginServerBase.normalize(try value(pluginID: pluginID, key: key, in: db) ?? defaultURL)
        case .manifest(let base):
            return base
        }
    }

    private static func current(pluginID: String, declaration: PluginSiteDeclaration, in db: Database) throws -> PluginOriginBinding {
        guard try !PluginOriginConsentStore.hasCleanup(pluginID: pluginID, in: db) else { throw PluginOriginError.cleanupPending }
        let base = try serverBase(pluginID: pluginID, declaration: declaration, in: db)
        guard base.scheme == "https" || (declaration.allowsPrivateHTTP && base.permitsHTTP) else { throw PluginOriginError.insecureTransport }
        guard let scope = try PluginCompletionScope.serverScope(pluginID: pluginID, in: db), scope.serverIdentity == base.identity else {
            throw PluginOriginError.staleBinding
        }
        let revision = try PluginOriginConsentStore.consent(pluginID: pluginID, in: db)?.revision
        return PluginOriginBinding(pluginID: pluginID, scope: scope, base: base, consentRevision: revision,
                                   declarationGeneration: declaration.generation)
    }

    private static func isConsented(_ binding: PluginOriginBinding, declaration: PluginSiteDeclaration, in db: Database) throws -> Bool {
        guard let consent = try PluginOriginConsentStore.consent(pluginID: binding.pluginID, in: db) else { return false }
        return consent.scopeID == binding.scope.serverScopeId && consent.identity == binding.base.identity
            && consent.account == binding.scope.accountGeneration && consent.usesMask & declaration.usesMask == declaration.usesMask
            && (binding.base.scheme == "https" || consent.insecureAcknowledged)
    }

    private static func value(pluginID: String, key: String, in db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT CAST(value AS TEXT) FROM pluginSetting WHERE pluginId = ? AND key = ?", arguments: [pluginID, key])
    }

    private func notify(_ pluginID: String) async {
        if let changed = lock.withLock({ self.changed }) { await changed(pluginID) }
    }

    func cleanup(pluginID: String) async throws {
        try await cleanupSerial.run(pluginID: pluginID) { [self] in
            try await consents.drainCleanup(pluginID: pluginID) { [self] old, replacement, clearCookies in
                await notify(pluginID)
                if clearCookies { try settings.cookies.removeAll(pluginID: pluginID) }
                if let identity = old.serverIdentity, let base = try? PluginServerBase.normalize(identity) {
                    try settings.trust.remove(host: base.host, pluginID: pluginID)
                }
                try await invalidateDelivery(pluginID, old, replacement)
            }
        }
    }

    /// Raw restore/database writes may bypass the UI adapter; epoch changes still reconcile the base path.
    private func refresh(pluginID: String) async throws {
        guard let declaration = lock.withLock({ declarations[pluginID] }) else { return }
        try await consents.dbPool.write { db in
            try self.checkDeclaration(declaration, pluginID: pluginID)
            let identity = try? Self.serverBase(pluginID: pluginID, declaration: declaration, in: db).identity
            _ = try PluginOriginConsentStore.replace(pluginID: pluginID, identity: identity,
                                                    rotateAccount: false, clearCookies: true, in: db)
        }
        try await cleanup(pluginID: pluginID)
    }

    /// Removal retires local-only authorization, never library/download/bookmark data.
    func removePlugin(pluginID: String) async throws {
        lock.withLock {
            declarations[pluginID] = nil
            plugins[pluginID] = nil
            publicationGeneration = UUID()
        }
        try await consents.dbPool.write { db in
            _ = try PluginOriginConsentStore.replace(pluginID: pluginID, identity: nil,
                rotateAccount: true, clearCookies: true, in: db)
            try db.execute(sql: "DELETE FROM pluginOriginConsent WHERE pluginId = ?", arguments: [pluginID])
            try db.execute(sql: "DELETE FROM pluginOriginDeclaration WHERE pluginId = ?", arguments: [pluginID])
        }
        try await cleanup(pluginID: pluginID)
    }

    /// Even plain browsing cannot borrow old-account cookies while their deletion is pending/failed.
    /// Once cleanup finishes, net.fetch remains independent of general Connect consent.
    func transportReady(pluginID: String) -> Bool {
        let declaration = lock.withLock { declarations[pluginID] }
        return (try? consents.dbPool.read { db in
            guard try !PluginOriginConsentStore.hasCleanup(pluginID: pluginID, in: db) else { return false }
            guard let declaration else { return true }
            let identity = try? Self.serverBase(pluginID: pluginID, declaration: declaration, in: db).identity
            return try PluginCompletionScope.serverScope(pluginID: pluginID, in: db)?.serverIdentity == identity
        }) == true
    }

    /// Consumers resolve relative server links from this consented base, never from a manifest URL.
    func approvedBaseURL(for binding: PluginOriginBinding) throws -> URL {
        try checkBinding(binding)
        return binding.base.url
    }

    private func checkDeclaration(_ declaration: PluginSiteDeclaration, pluginID: String) throws {
        guard lock.withLock({ declarations[pluginID]?.generation == declaration.generation }) else {
            throw PluginOriginError.staleBinding
        }
    }
}

/// Explicit per-source serialization, not scheduler timing. Every caller gets a fresh durable cleanup read.
private actor PluginOriginCleanupSerial {
    private var held: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func run(pluginID: String, work: @Sendable () async throws -> Void) async throws {
        if !held.insert(pluginID).inserted {
            await withCheckedContinuation { waiters[pluginID, default: []].append($0) }
        }
        defer {
            if var pending = waiters[pluginID], !pending.isEmpty {
                let next = pending.removeFirst()
                waiters[pluginID] = pending.isEmpty ? nil : pending
                next.resume()
            } else { held.remove(pluginID) }
        }
        try await work()
    }
}
