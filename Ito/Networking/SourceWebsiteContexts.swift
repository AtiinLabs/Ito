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
        let callbacks = Array(retirements.values)
        retirements.removeAll()
        callbacks.forEach { $0() }
    }

    func endClearing() {
        precondition(clearingCount > 0)
        clearingCount -= 1
    }

    func store(for context: NetworkOperationContext) throws -> WKWebsiteDataStore {
        guard !isClearing else { throw CancellationError() }
        let scope = Scope(context)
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
        let dataStore = try store(for: context)
        guard let url = URL(string: site), let origin = AppNetModule.siteOrigin(of: url) else {
            throw ProtectedSourceError(code: .siteNotPermitted)
        }
        let key = CoordinatorKey(scope: Scope(context), site: origin)
        if let existing = coordinators[key], !existing.isRetired { return existing }
        guard let coordinator = SourceCookieCoordinator(
            pluginID: context.sourceID, site: origin, cookieJar: cookieJar,
            store: WebKitSourceCookieStore(dataStore.httpCookieStore),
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
        let scope = Scope(context)
        let active = coordinators.filter { $0.key.scope == scope && $0.value.isHydrated }.map(\.value)
        var result = SourceCookieCoordinator.BarrierResult(applied: true, persisted: true)
        for coordinator in active {
            let barrier = await coordinator.barrier()
            result = .init(applied: result.applied && barrier.applied, persisted: result.persisted && barrier.persisted)
        }
        return isClearing ? .init(applied: false, persisted: false) : result
    }

    func observeRetirement(_ retire: @escaping () -> Void) -> UUID? {
        guard !isClearing else { retire(); return nil }
        let id = UUID()
        retirements[id] = retire
        return id
    }
    func removeObserver(_ id: UUID) { retirements[id] = nil }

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
