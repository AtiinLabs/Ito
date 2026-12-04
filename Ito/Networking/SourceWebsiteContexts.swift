import Combine
import Foundation
import WebKit
import ito_runner

/// WebKit cannot intercept every HTTP subresource. Stores nevertheless never cross source/account epochs.
@MainActor
final class SourceWebsiteContexts {
    struct Scope: Hashable {
        let sourceID: String
        let authorizationScope: UUID
        init(_ context: NetworkOperationContext) {
            sourceID = context.sourceID
            authorizationScope = context.authorizationScope
        }
    }
    private struct CoordinatorKey: Hashable {
        let scope: Scope
        let site: String
    }
    private var stores: [Scope: WKWebsiteDataStore] = [:]
    private var coordinators: [CoordinatorKey: SourceCookieCoordinator] = [:]
    private var writerBindings: [Scope: (jar: PluginCookieJar, epoch: PluginCookieJar.WriterEpoch)] = [:]
    private var jars: [String: PluginCookieJar] = [:]
    private var jarObservations: [ObjectIdentifier: AnyCancellable] = [:]
    private var retiredScopes: Set<Scope> = []
    private var retiringScopes: Set<Scope> = []
    private var scopedRetirements: [UUID: (scope: Scope, retire: () -> Void)] = [:]

    /// Call before reusing a retained page: its store may have been revoked since the previous actor turn.
    func retireStaleWriters() { pruneRetiredWriters() }

    /// Revocation is synchronous in the jar. This observation only disposes WebKit resources on their actor.
    private func observe(_ jar: PluginCookieJar, pluginID: String) {
        jars[pluginID] = jar
        let id = ObjectIdentifier(jar)
        guard jarObservations[id] == nil else { return }
        jarObservations[id] = jar.writerRetirements.sink { [weak self] in
            Task { @MainActor [weak self] in self?.pruneRetiredWriters() }
        }
    }

    private func pruneRetiredWriters() {
        let stale = Set(writerBindings.filter {
            !$0.value.jar.isCurrent($0.value.epoch)
                || !$0.value.jar.authorizes(pluginID: $0.key.sourceID, scope: $0.key.authorizationScope)
        }.map(\.key))
        retire(scopes: stale)
    }

    private func retire(scopes requestedScopes: Set<Scope>) {
        let scopes = requestedScopes.subtracting(retiringScopes)
        guard !scopes.isEmpty else { return }
        retiringScopes.formUnion(scopes)
        defer { retiringScopes.subtract(scopes) }
        let callbacks = scopedRetirements.filter { scopes.contains($0.value.scope) }
        for id in callbacks.keys { scopedRetirements[id] = nil }
        // Retire surfaces before a replacement store can be acquired for their scopes.
        callbacks.values.forEach { $0.retire() }
        let retiring = coordinators.filter { scopes.contains($0.key.scope) }
        for (key, _) in retiring { coordinators[key] = nil }
        for scope in scopes {
            stores[scope] = nil
            writerBindings[scope] = nil
        }
        retiring.values.forEach { $0.retire() }
    }

    /// Uninstall revokes the old source/account's stores before deleting its durable cookies.
    func retire(pluginID: String) {
        let scopes = Set(stores.keys.filter { $0.sourceID == pluginID })
        retiredScopes.formUnion(scopes)
        retire(scopes: scopes)
    }

    /// A publication that keeps `pluginID` installed replaces its runner: every store, coordinator and surface of the
    /// source is revoked exactly as in `retire(pluginID:)` (old writer epochs stay dead), but the source may obtain a
    /// fresh store afterwards, and an earlier removal's tombstone no longer applies to a reinstalled source.
    func recycle(pluginID: String) {
        retiredScopes = retiredScopes.filter { $0.sourceID != pluginID }
        retire(scopes: Set(stores.keys.filter { $0.sourceID == pluginID }))
    }

    private var retirements: [UUID: () -> Void] = [:]
    private var clearingCount = 0
    var isClearing: Bool { clearingCount > 0 }

    /// The barrier spans the entire settings clear, including cookie/token and default-store awaits.
    func beginClearing() {
        clearingCount += 1
        // A coordinator must stop writing before the data store is emptied: the emptied store would read as every
        // cookie deleted.
        let retiring = Array(coordinators.values)
        coordinators.removeAll()
        retiring.forEach { $0.retire() }
        let scoped = Array(scopedRetirements.values)
        scopedRetirements.removeAll()
        scoped.forEach { $0.retire() }
        let callbacks = Array(retirements.values)
        retirements.removeAll()
        callbacks.forEach { $0() }
    }

    func endClearing() {
        precondition(clearingCount > 0)
        clearingCount -= 1
    }

    func store(for context: NetworkOperationContext) throws -> WKWebsiteDataStore {
        pruneRetiredWriters()
        guard !isClearing else { throw CancellationError() }
        let scope = Scope(context)
        guard !retiredScopes.contains(scope), !retiringScopes.contains(scope),
              jars[context.sourceID]?.authorizes(pluginID: context.sourceID, scope: context.authorizationScope) ?? true
        else { throw ProtectedSourceError(code: .staleContext) }
        if let store = stores[scope] { return store }
        let store = WKWebsiteDataStore.nonPersistent()
        stores[scope] = store
        return store
    }

    /// The cookie coordinator of one site partition of this source's store, created on first use. Callers hydrate it
    /// before relying on it. `site` is the partition's `https://host[:port]` origin, taken from the plugin's manifest.
    func cookieCoordinator(
        for context: NetworkOperationContext, site: String, cookieJar: PluginCookieJar
    ) throws -> SourceCookieCoordinator {
        observe(cookieJar, pluginID: context.sourceID)
        pruneRetiredWriters()
        guard cookieJar.authorizes(pluginID: context.sourceID, scope: context.authorizationScope) else {
            throw ProtectedSourceError(code: .staleContext)
        }
        let scope = Scope(context)
        let dataStore = try store(for: context)
        writerBindings[scope] = (cookieJar, cookieJar.captureWriterEpoch(pluginID: context.sourceID))
        guard let url = URL(string: site), let origin = AppNetModule.siteOrigin(of: url) else {
            throw ProtectedSourceError(code: .siteNotPermitted)
        }
        let key = CoordinatorKey(scope: Scope(context), site: origin)
        if let existing = coordinators[key], existing.hasCurrentAuthority { return existing }
        guard let coordinator = SourceCookieCoordinator(
            pluginID: context.sourceID, site: origin, cookieJar: cookieJar,
            store: WebKitSourceCookieStore(dataStore.httpCookieStore),
            authorizationScope: context.authorizationScope,
            onRetire: { [weak self] retired in
                if self?.coordinators[key] === retired { self?.coordinators[key] = nil }
            }
        ) else { throw ProtectedSourceError(code: .siteNotPermitted) }
        coordinators[key] = coordinator
        return coordinator
    }

    /// Reconciles every hydrated coordinator of this source's scope with the jar. With none, there is nothing a page
    /// could have set that the jar lacks, which is `applied` and `persisted` both. While a clear runs, nothing is.
    func synchronizeCookies(for context: NetworkOperationContext) async -> SourceCookieCoordinator.BarrierResult {
        guard !isClearing else { return .init(applied: false, persisted: false) }
        pruneRetiredWriters()
        guard jars[context.sourceID]?.authorizes(pluginID: context.sourceID, scope: context.authorizationScope) ?? true
        else { return .init(applied: false, persisted: false) }
        let scope = Scope(context)
        let active = coordinators.filter { $0.key.scope == scope && $0.value.isHydrated }.map(\.value)
        var result = SourceCookieCoordinator.BarrierResult(applied: true, persisted: true)
        for coordinator in active {
            let barrier = await coordinator.barrier()
            result = .init(applied: result.applied && barrier.applied, persisted: result.persisted && barrier.persisted)
        }
        return isClearing ? .init(applied: false, persisted: false) : result
    }

    /// Binds a surface to the exact store it owns, before hydration or navigation suspends. A late registration
    /// against an already-retired store is cancelled immediately, never attached to a replacement store.
    func observeRetirement(
        for context: NetworkOperationContext, store: WKWebsiteDataStore, _ retire: @escaping () -> Void
    ) -> UUID? {
        pruneRetiredWriters()
        let scope = Scope(context)
        guard !isClearing, !retiredScopes.contains(scope), !retiringScopes.contains(scope),
              stores[scope] === store,
              jars[context.sourceID]?.authorizes(pluginID: context.sourceID, scope: context.authorizationScope) ?? true
        else { retire(); return nil }
        let id = UUID()
        scopedRetirements[id] = (scope, retire)
        return id
    }

    func observeRetirement(_ retire: @escaping () -> Void) -> UUID? {
        guard !isClearing else { retire(); return nil }
        let id = UUID()
        retirements[id] = retire
        return id
    }
    func removeObserver(_ id: UUID) {
        retirements[id] = nil
        scopedRetirements[id] = nil
    }

    func clear() async {
        beginClearing()
        defer { endClearing() }
        let retired = Array(stores.values)
        stores.removeAll()
        for store in retired {
            await withCheckedContinuation { continuation in
                store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {
                    continuation.resume()
                }
            }
        }
    }
}
