import Foundation
import ito_runner

/// Answers "does this cookie exist for this URL" for one installed plugin, over its declared https site partitions
/// only. It never returns a value, expiry or attribute, and an unreadable jar is an error, never "absent":
/// a plugin must not conclude that a challenge is unsolved because the Keychain was locked.
nonisolated final class AppCookieQueryModule: CookieQueryModule, @unchecked Sendable {
    private struct Invocation: Hashable {
        let operationID: UUID
        let generation: UUID
        let scope: UUID
    }

    private let pluginID: String
    private let declaredSites: Set<String>
    private let cookieJar: PluginCookieJar
    private let contexts: PluginNetworkContexts
    private let trustIsCurrent: @Sendable () -> Bool
    private let synchronize: @Sendable (NetworkOperationContext) async -> SourceCookieCoordinator.BarrierResult
    private let lock = NSLock()
    private var invocations: Set<Invocation> = []

    /// - Parameters:
    ///   - websiteURL: the manifest's website; its https origin is the only partition.
    ///   - synchronize: brings WebKit-side cookies into the jar before it is read. The app passes
    ///     `SourceWebsiteContexts.synchronizeCookies(for:)`; with no web view in use it has nothing to do.
    init(
        pluginID: String,
        websiteURL: String?,
        cookieJar: PluginCookieJar,
        contexts: PluginNetworkContexts,
        trustIsCurrent: @escaping @Sendable () -> Bool,
        synchronize: @escaping @Sendable (NetworkOperationContext) async -> SourceCookieCoordinator.BarrierResult = { _ in
            .init(applied: true, persisted: true)
        }
    ) {
        self.pluginID = pluginID
        self.declaredSites = AppNetModule.siteOrigins(declaredBy: websiteURL)
        self.cookieJar = cookieJar
        self.contexts = contexts
        self.trustIsCurrent = trustIsCurrent
        self.synchronize = synchronize
    }

    func beginInvocation(context: NetworkOperationContext) {
        guard context.sourceID == pluginID,
              contexts.liveScope(pluginID: pluginID) == context.authorizationScope,
              trustIsCurrent() else { return }
        lock.lock()
        invocations.insert(Self.invocation(context))
        lock.unlock()
    }

    func finishInvocation(context: NetworkOperationContext) {
        lock.lock()
        invocations.remove(Self.invocation(context))
        lock.unlock()
    }

    func contains(url: String, name: String, context: NetworkOperationContext) async throws -> Bool {
        try check(context)
        guard let parsed = URL(string: url), let origin = AppNetModule.siteOrigin(of: parsed) else {
            throw ProtectedSourceError(code: .invalidRequest)
        }
        guard declaredSites.contains(origin) else {
            throw ProtectedSourceError(code: .siteNotPermitted)
        }
        let barrier = await synchronize(context)
        try check(context)
        guard barrier.applied, barrier.persisted,
              let present = cookieJar.contains(pluginID: pluginID, name: name, for: parsed).value else {
            throw ProtectedSourceError(code: .cookieStoreUnavailable)
        }
        return present
    }

    private func check(_ context: NetworkOperationContext) throws {
        guard context.sourceID == pluginID else {
            throw ProtectedSourceError(code: .missingContext)
        }
        guard contexts.liveScope(pluginID: pluginID) == context.authorizationScope, trustIsCurrent() else {
            throw ProtectedSourceError(code: .staleContext)
        }
        lock.lock()
        let active = invocations.contains(Self.invocation(context))
        lock.unlock()
        guard active else { throw ProtectedSourceError(code: .staleContext) }
        try Task.checkCancellation()
    }

    private static func invocation(_ context: NetworkOperationContext) -> Invocation {
        Invocation(operationID: context.operationID, generation: context.generation, scope: context.authorizationScope)
    }
}
