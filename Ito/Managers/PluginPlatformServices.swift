import Combine
import Foundation
import GRDB
import OSLog
import ito_runner

/// Whether plugin operations may start. Cleared before a backup restore, a runtime teardown or while the app
/// is not ready, and read synchronously by every action dispatch, so a stopped runtime cannot start one.
nonisolated final class PluginPlatformActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var permitted = false

    var permits: Bool { lock.withLock { permitted } }

    func set(_ value: Bool) {
        lock.withLock { permitted = value }
    }
}

/// The plugin platform of one runtime: one delivery gate, server authority and operation sandbox factory,
/// shared by completion, sync, actions and management. Nothing here is global.
@MainActor
final class PluginPlatformServices {
    let gate: PluginDeliveryGate
    let siteAuthority: PluginSiteAuthority
    let factory: PluginOperationSandboxFactory
    let syncStore: PluginSyncStore
    let mappingStore: PluginCategoryMappingStore
    let syncAuthorizations: PluginSyncAuthorizations
    let syncCoordinator: PluginSyncCoordinator
    let syncService: PluginSyncService
    let bookmarks: ChapterBookmarkManager
    let actionPresenter: PluginActionNativePresenter
    /// The shared action service, or the explicit unavailable service when no staging directory can be made.
    let actions: any PluginActionServicing
    let managementLoader: PluginManagementSandboxLoader
    let serverLinks: PluginManagementServerLinkResolver
    let activity: PluginPlatformActivity
    /// Local categories for category mapping.
    let library: LibraryManager
    private let pluginManager: PluginManager
    private var libraryUpdateObservation: AnyCancellable?

    // Composition takes every runtime dependency explicitly.
    init(
        dbPool: DatabasePool,
        gate: PluginDeliveryGate,
        siteAuthority: PluginSiteAuthority,
        pluginSettings: PluginSettingsStore,
        pluginManager: PluginManager,
        library: LibraryManager,
        progress: ReadProgressManager,
        stagingRoot: URL?,
        locatePlugin: @escaping @MainActor @Sendable (String) throws -> URL,
        onActionReconciled: @escaping @MainActor () -> Void
    ) {
        self.gate = gate
        self.siteAuthority = siteAuthority
        self.pluginManager = pluginManager
        self.library = library
        let activity = PluginPlatformActivity()
        self.activity = activity
        let factory = PluginOperationSandboxFactory(
            settings: pluginSettings, authority: siteAuthority, locatePlugin: locatePlugin
        )
        self.factory = factory
        let syncStore = PluginSyncStore(dbPool: dbPool)
        self.syncStore = syncStore
        mappingStore = PluginCategoryMappingStore(dbPool: dbPool)
        let transport = PluginSyncRunnerTransport(factory: factory)
        let authorizations = PluginSyncAuthorizations(
            authority: siteAuthority,
            transport: transport,
            features: { pluginID in await MainActor.run { pluginManager.features(for: pluginID) } }
        )
        syncAuthorizations = authorizations
        let coordinator = PluginSyncCoordinator(
            dbPool: dbPool,
            gate: gate,
            authorizations: authorizations,
            executor: PluginSyncPushExecutor(dbPool: dbPool, gate: gate, transport: transport, now: Date.init)
        )
        syncCoordinator = coordinator
        let wakeDelivery: @Sendable () -> Void = { [weak coordinator] in
            Task { @MainActor in coordinator?.wake() }
        }
        let intents = PluginSyncIntentBuilder(
            authorization: { authorizations.cachedAuthorization(pluginID: $0) },
            wake: wakeDelivery
        )
        library.configureSync(intents: intents)
        progress.configureSync(intents: intents)
        let bookmarks = ChapterBookmarkManager(store: ChapterBookmarkStore(dbPool: dbPool), intents: intents)
        self.bookmarks = bookmarks
        syncService = PluginSyncService(
            dbPool: dbPool,
            gate: gate,
            transport: transport,
            authorizations: authorizations,
            authority: siteAuthority,
            store: syncStore,
            wake: wakeDelivery,
            didMerge: { [weak library, weak progress, weak bookmarks] media in
                Task { @MainActor in
                    do {
                        try await library?.reload()
                        try await progress?.reload()
                        try await bookmarks?.refreshAfterRemoteMerge(for: media)
                    } catch {
                        AppLogger.database.error("Reloading after a server merge failed")
                    }
                }
            }
        )
        let presenter = PluginActionNativePresenter()
        actionPresenter = presenter
        actions = Self.makeActions(
            stagingRoot: stagingRoot, gate: gate, siteAuthority: siteAuthority, factory: factory,
            pluginSettings: pluginSettings, presenter: presenter, activity: activity,
            onActionReconciled: onActionReconciled
        )
        managementLoader = PluginManagementSandboxLoader(
            factory: factory, authority: siteAuthority,
            binaryFeatures: { pluginManager.features(for: $0) }
        )
        serverLinks = PluginManagementServerLinkResolver(authority: siteAuthority)
    }

    /// After a library update run, pulls each consented sync source's library. The service rate-limits the
    /// pull and runs it only for approved inbound topics; a failed pull changes nothing local.
    func observeLibraryUpdates(_ runFinished: AnyPublisher<UpdateRunKind, Never>) {
        libraryUpdateObservation = runFinished
            .filter { $0 != .subscriptions }
            .sink { [weak self] _ in
                guard let self else { return }
                let pluginIDs = self.pluginManager.installedPlugins.keys.filter { self.offers(pluginID: $0).sync }
                let service = self.syncService
                Task {
                    for pluginID in pluginIDs {
                        do {
                            _ = try await service.libraryUpdated(pluginID: pluginID)
                        } catch {
                            AppLogger.database.error("A library pull from a source's server failed")
                        }
                    }
                }
            }
    }

    // The action service needs every shared piece plus its own staging store.
    // swiftlint:disable:next function_parameter_count
    private static func makeActions(
        stagingRoot: URL?,
        gate: PluginDeliveryGate,
        siteAuthority: PluginSiteAuthority,
        factory: PluginOperationSandboxFactory,
        pluginSettings: PluginSettingsStore,
        presenter: PluginActionNativePresenter,
        activity: PluginPlatformActivity,
        onActionReconciled: @escaping @MainActor () -> Void
    ) -> any PluginActionServicing {
        guard let stagingRoot, let files = try? PluginActionFileStore(root: stagingRoot) else {
            AppLogger.database.error("Plugin action staging is unavailable; server actions are disabled")
            return UnavailablePluginActions()
        }
        files.purgeRevokedStaging()
        return PluginActionService(
            site: siteAuthority,
            gate: gate,
            factory: factory,
            contexts: pluginSettings.networkContexts,
            files: files,
            transfer: PluginActionTransfer(files: files, trust: pluginSettings.trust, cookies: pluginSettings.cookies),
            presenter: presenter,
            permitsActivity: { activity.permits },
            reconciliation: { _ in onActionReconciled() }
        )
    }

    /// The staging directory for action file transfers: app-private caches, never shared with the user.
    static func defaultStagingRoot() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("PluginActionStaging", isDirectory: true)
    }

    /// Starts or stops outbound sync and action admission with the runtime's activity.
    func setActive(_ active: Bool) {
        activity.set(active)
        if active {
            syncCoordinator.start()
        } else {
            syncCoordinator.suspend()
        }
    }

    /// Stops every plugin operation: no new dispatch, in-flight work cancelled. A sent request stays
    /// outcome-unknown in the shared gate; nothing is reported as rolled back.
    func stopAll() async {
        setActive(false)
        await actions.cancelAll()
    }

    /// What one plugin offers in the source screen: its binary features, plus the user's consent for the
    /// current server and account where a surface needs it.
    func offers(pluginID: String) -> PluginPlatformOffers {
        let authority = siteAuthority
        return PluginPlatformOffers(features: pluginManager.features(for: pluginID)) { use in
            (try? authority.captureBinding(pluginID: pluginID, use: use)) != nil
        }
    }

    /// Reads sync support for consented sync sources, so local edits are recorded against verified support.
    /// Sources without consent or sync stay cold; enqueue still works from durable consent and delivery re-checks.
    func warmSync(pluginIDs: [String]) async {
        let ids = pluginIDs.filter { offers(pluginID: $0).sync }
        guard !ids.isEmpty else { return }
        await syncAuthorizations.warm(pluginIDs: ids)
    }

    /// The sync topics the plugin supports for its current server, read from the plugin. Nil without consent
    /// or sync support.
    func syncSupport(pluginID: String) async -> PluginSyncSupport? {
        guard (try? await syncAuthorizations.authorization(pluginID: pluginID)) != nil else { return nil }
        return syncAuthorizations.cachedSupport(pluginID: pluginID)
    }
}

/// Which 1.9 surfaces a source offers. Server Access follows the plugin's features alone; pages and sync also
/// need the user's consent for the current server and account.
nonisolated struct PluginPlatformOffers: Equatable, Sendable {
    let serverAccess: Bool
    let sync: Bool
    let pages: Bool

    init(features: PluginFeatures, isConsented: (OriginUse) -> Bool) {
        let advertisesSync = !features.isDisjoint(with: [.syncPush, .syncPull])
        serverAccess = advertisesSync || !features.isDisjoint(with: [.pages, .actions])
        sync = advertisesSync && isConsented(.sync)
        pages = features.contains(.pages) && isConsented(.pages)
    }

    /// A source that offers nothing, as before its features or consent are known.
    static let none = PluginPlatformOffers(features: []) { _ in false }
}

/// Read-only server facts for a series, from the sync service.
@MainActor
final class PluginSyncMediaDetailServerState: MediaDetailServerStateReading {
    private let service: PluginSyncService

    init(service: PluginSyncService) {
        self.service = service
    }

    func boundContext(media: MediaIdentity, mediaKey: String) async throws -> PluginDeliveryContext? {
        try await service.boundDeliveryContext(media: media, mediaKey: mediaKey)
    }

    func readSyncStatus(media: MediaIdentity, mediaKey: String) async throws -> MediaDetailReadSyncStatus? {
        switch try await service.entryStatus(media: media, mediaKey: mediaKey) {
        case .notConnected, .notBound: return nil
        case .readTopicNotApproved: return .off
        case .upToDate: return .on
        case .pending(let count): return .waiting(count)
        case .paused: return .paused
        case .blockedUnknown: return .needsCheck
        }
    }
}

extension PluginSyncMediaDetailServerState {
    /// Ties a series just loaded from the live source to the current server, then pulls its state. Both are
    /// best effort: without consent or sync support they do nothing, and a failure leaves local state as it was.
    func detailLoaded(media: MediaIdentity, mediaKey: String, chapterKeys: [String]) async {
        do {
            try await service.bindVerifiedEntry(media: media, mediaKey: mediaKey, chapterKeys: chapterKeys)
            _ = try await service.entryOpened(media: media, mediaKey: mediaKey)
        } catch {
            AppLogger.database.debug("A series could not be tied to its source's server")
        }
    }
}
