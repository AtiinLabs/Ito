import Combine
import Foundation
import GRDB
import OSLog
import UIKit
import ito_runner

public protocol DurableStateBootstrapExtension: Sendable {
    func prepare(dbPool: DatabasePool) async throws
}

public struct NoopDurableStateBootstrapExtension: DurableStateBootstrapExtension {
    public init() {}

    public func prepare(dbPool: DatabasePool) async throws {}
}

public enum DurableConsumerKind: String, CaseIterable, Sendable {
    case appearanceManager = "AppearanceManager"
    case storageManager = "StorageManager"
    case readProgressManager = "ReadProgressManager"
    case trackerManager = "TrackerManager"
    case updateManager = "UpdateManager"
    case repoManager = "RepoManager"
    case pluginManager = "PluginManager"
    case trackerCredentialLifecycle = "TrackerCredentialLifecycle"
}

public struct DurableConsumerConstructor: Sendable {
    public let kind: DurableConsumerKind
    private let operation: @MainActor @Sendable () -> Void

    public init(kind: DurableConsumerKind, operation: @escaping @MainActor @Sendable () -> Void) {
        self.kind = kind
        self.operation = operation
    }

    @MainActor
    func construct() {
        operation()
    }
}

@MainActor
public final class DurableStateBootstrap: ObservableObject {
    public enum State: Equatable, Sendable {
        case idle
        case preparing
        case awaitingRestoreAcknowledgment(BackupRestoreReport)
        case restoreCommittedRefreshPending(operationId: String)
        case ready
        case failed(String)
    }

    public static let shared = production(resolveOfflineRoot: { try OfflineChaptersLocation.rootURL() })

    @Published public private(set) var state: State = .idle
    @Published public private(set) var settingsStore: AppSettingsStore?
    @Published public private(set) var pluginSettingsStore: PluginSettingsStore?
    @Published public private(set) var readProgressManager: ReadProgressManager?
    @Published public private(set) var trackerManager: TrackerManager?
    @Published public private(set) var updateManager: UpdateManager?
    @Published public private(set) var repoManager: RepoManager?
    @Published public private(set) var pluginResolver: PluginResolver?
    @Published public private(set) var libraryManager: LibraryManager?
    @Published public private(set) var pluginManager: PluginManager?
    @Published public private(set) var storageManager: StorageManager?
    @Published public private(set) var discordRPCManager: DiscordRPCManager?
    @Published public private(set) var historyManager: HistoryManager?
    @Published public private(set) var notificationManager: NotificationManager?
    @Published public private(set) var backupManager: BackupManager?
    @Published public private(set) var librarySourceRemapper: LibrarySourceRemapper?
    @Published private(set) var appScope: AppScope?
    @Published private(set) var completionCoordinator: PluginCompletionCoordinator?

    private let migration: @MainActor @Sendable () async throws -> Void
    private let extensions: [any DurableStateBootstrapExtension]
    private let dbPool: DatabasePool
    private let scalarConsumerConfiguration: @MainActor @Sendable (AppSettingsStore) -> Void
    private let consumerConstructors: [DurableConsumerConstructor]
    private let onReady: @MainActor @Sendable () -> Void
    private let sourceDatabaseURL: URL
    private let installedPluginsDirectory: URL?
    private let runtimeDefaultsSuiteName: String?
    private let trackerKeychainService: String
    private let pluginSecrets: PluginSecretStore
    private let pluginCookies: PluginCookieJar
    private let pluginTokens: PluginSecretStore
    private let pluginTrust: PluginTrustStore
    private let subtitleCredentials: SubtitleCredentialStore
    let offlineChapterStore: OfflineChapterStore?
    /// The one network path monitor of the process, shared by the download queue and the screens that
    /// say when the device is offline.
    private let networkPath: any NetworkPathObserving
    /// Grants the time an in-flight download attempt needs when the app leaves the foreground.
    private let backgroundGranting: any BackgroundExecutionGranting
    private var preparationTask: Task<Bool, Never>?
    private var sourcesPrepared = false
    private var runtime: Runtime?
    private var automaticLimitSubscriptions = Set<AnyCancellable>()
    private var completionBarrierObservation: AnyCancellable?
    private var completionRestoreBlocked = false
    private var completionForeground = UIApplication.shared.applicationState != .background
    private var downloadCoordinator: DownloadQueueCoordinator?
    /// The foreground scheduler of automatic downloads, running only while the app is ready and in the foreground.
    private(set) var subscriptionScheduler: SubscriptionCheckScheduler?
    /// What a cleared runtime's download worker is still finishing.
    private var retiredDownloadWork: Task<Void, Never>?

    private struct Runtime {
        let settingsStore: AppSettingsStore
        let pluginSettingsStore: PluginSettingsStore
        let readProgressManager: ReadProgressManager
        let trackerManager: TrackerManager
        let updateManager: UpdateManager
        let repoManager: RepoManager
        let pluginResolver: PluginResolver
        let libraryManager: LibraryManager
        let pluginManager: PluginManager
        let storageManager: StorageManager
        let appearanceManager: AppearanceManager
        let discordRPCManager: DiscordRPCManager
        let historyManager: HistoryManager
        let notificationManager: NotificationManager
        let backupManager: BackupManager
        let librarySourceRemapper: LibrarySourceRemapper
        let restoreRefresher: BackupRestoreRefresher
        let recentSearchDefaults: UserDefaults
        let completionCoordinator: PluginCompletionCoordinator
        let platform: PluginPlatformServices
        let downloads: DownloadStack?
        /// The command facade of automatic downloads and the foreground scheduler behind it; nil without an offline store.
        let automaticDownloads: AutomaticDownloads?
        let subscriptionScheduler: SubscriptionCheckScheduler?
        /// The one in-memory durable-cover service, shared by the Library screens and the restore refresh.
        let coverThumbnails: LibraryCoverThumbnails
    }

    /// - Parameter networkPath: The process's one network path monitor. It is shared with the download queue
    ///   and the screens that say when the device is offline; tests pass one they drive.
    init(
        dbPool: DatabasePool,
        migration: @escaping @MainActor @Sendable () async throws -> Void,
        extensions: [any DurableStateBootstrapExtension] = [],
        scalarConsumerConfiguration: @escaping @MainActor @Sendable (AppSettingsStore) -> Void = { _ in },
        consumerConstructors: [DurableConsumerConstructor] = [],
        onReady: @escaping @MainActor @Sendable () -> Void = {},
        sourceDatabaseURL: URL,
        installedPluginsDirectory: URL? = nil,
        runtimeDefaultsSuiteName: String? = nil,
        trackerKeychainService: String = "moe.itoapp.ito.tracker.oauth-token",
        pluginSecrets: PluginSecretStore = PluginSecretStore(),
        pluginCookies: PluginCookieJar = PluginCookieJar(),
        pluginTokens: PluginSecretStore = PluginSecretStore(
            keychain: SystemPluginSecretKeychain(service: PluginSecretStore.tokenService)
        ),
        pluginTrust: PluginTrustStore = PluginTrustStore(),
        subtitleCredentials: SubtitleCredentialStore = SubtitleCredentialStore(
            service: SubtitleCredentialStore.productionService
        ),
        offlineChaptersRoot: URL? = nil,
        networkPath: any NetworkPathObserving = NWPathNetworkObserver(),
        backgroundGranting: any BackgroundExecutionGranting = UIKitBackgroundExecutionGranting()
    ) {
        self.dbPool = dbPool
        self.migration = migration
        self.extensions = extensions
        self.scalarConsumerConfiguration = scalarConsumerConfiguration
        self.consumerConstructors = consumerConstructors
        self.onReady = onReady
        self.sourceDatabaseURL = sourceDatabaseURL
        self.installedPluginsDirectory = installedPluginsDirectory
        self.runtimeDefaultsSuiteName = runtimeDefaultsSuiteName
        self.trackerKeychainService = trackerKeychainService
        self.pluginSecrets = pluginSecrets
        self.pluginCookies = pluginCookies
        self.pluginTokens = pluginTokens
        self.pluginTrust = pluginTrust
        self.subtitleCredentials = subtitleCredentials
        self.networkPath = networkPath
        self.backgroundGranting = backgroundGranting
        // One store per installation directory for the whole process: a rebuilt runtime reuses it, so
        // its leases, live attempts and once-only reconciliation are never split across two actors.
        offlineChapterStore = offlineChaptersRoot.map { root in
            OfflineChapterStore(
                root: root,
                database: dbPool,
                fileSystem: LocalOfflineFileSystem(),
                protectedData: UIApplicationProtectedDataAvailability()
            )
        }
        pluginSecrets.configureBeforeMutation { [dbPool] pluginID in
            try dbPool.write { db in
                try PluginImageCacheEpoch.rotate(in: db)
                try PluginCompletionScope.rotate(pluginID: pluginID, in: db)
            }
        }
    }

    public func prepare() async -> Bool {
        if state == .ready { return true }
        if case .awaitingRestoreAcknowledgment = state { return false }
        if let preparationTask { return await preparationTask.value }

        state = .preparing
        let task = Task { @MainActor [weak self] in
            guard let self else { return false }
            do {
                if try await hasPendingRestoreJournalEntries() {
                    try await prepareDurableSources()
                    let runtime = self.runtime ?? makeRuntime()
                    self.runtime = runtime
                    try await recoverCommittedRestores(runtime)
                    preparationTask = nil
                    return false
                }

                if let report = try await journalAccess.loadReadyToPresentReport() {
                    state = .awaitingRestoreAcknowledgment(report)
                    preparationTask = nil
                    return false
                }

                try await prepareDurableSources()
                let runtime = self.runtime ?? makeRuntime()
                self.runtime = runtime
                try await finishOrdinaryPreparation(runtime)
                preparationTask = nil
                return true
            } catch {
                clearRuntime()
                if case BackupRestoreError.restoreCommittedRefreshPending(let operationId) = error {
                    state = .restoreCommittedRefreshPending(operationId: operationId)
                } else {
                    state = .failed(String(describing: error))
                }
                preparationTask = nil
                return false
            }
        }
        preparationTask = task
        return await task.value
    }

    public func retry() async -> Bool {
        if case .awaitingRestoreAcknowledgment = state { return false }
        return await prepare()
    }

    func retryRuntimeInvariantFailure() async -> Bool {
        guard state == .ready, !hasCompleteRuntimeDependencies else {
            return false
        }
        clearRuntime()
        state = .failed(String(localized: "Required runtime services were unavailable.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
        return await retry()
    }

    @discardableResult
    public func acknowledgeRestoreReport() async -> Bool {
        guard case .awaitingRestoreAcknowledgment(let report) = state else {
            return false
        }
        state = .preparing
        do {
            guard try await journalAccess.acknowledgeReadyToPresent(
                operationId: report.operationId
            ) else {
                clearRuntime()
                state = .failed(String(localized: "Restore report was already acknowledged.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
                return false
            }
            if try await hasPendingRestoreJournalEntries() {
                try await prepareDurableSources()
                let runtime = self.runtime ?? makeRuntime()
                self.runtime = runtime
                try await recoverCommittedRestores(runtime)
                return true
            }
            if let next = try await journalAccess.loadReadyToPresentReport() {
                state = .awaitingRestoreAcknowledgment(next)
                return true
            }
            try await prepareDurableSources()
            let runtime = self.runtime ?? makeRuntime()
            self.runtime = runtime
            try await finishOrdinaryPreparation(runtime)
            return true
        } catch {
            clearRuntime()
            if case BackupRestoreError.restoreCommittedRefreshPending(let operationId) = error {
                state = .restoreCommittedRefreshPending(operationId: operationId)
            } else {
                state = .failed(String(describing: error))
            }
            return false
        }
    }

    private var journalAccess: BackupRestoreRefresher {
        let noop: BackupRestoreRefresher.RefreshOperations.Operation = {}
        return BackupRestoreRefresher(
            dbPool: dbPool,
            operations: .init(
                appSettings: noop,
                pluginIdentity: noop,
                pluginSettings: noop,
                repositories: noop,
                userImporterAliases: noop,
                library: noop,
                history: noop,
                readProgress: noop,
                trackerLinks: noop,
                updateBadges: noop,
                storage: noop,
                appearance: noop
            )
        )
    }

    private func prepareDurableSources() async throws {
        guard !sourcesPrepared else { return }
        try await migration()
        for bootstrapExtension in extensions {
            try await bootstrapExtension.prepare(dbPool: dbPool)
        }
        sourcesPrepared = true
    }

    private func makeRuntime() -> Runtime {
        // One live network policy per runtime: the settings store feeds it, and every host context and the
        // download queue read it, so no consumer holds its own copy of the configured values.
        let networkPolicy = NetworkPolicyCenter(path: networkPath)
        let settings = AppSettingsStore(dbPool: dbPool, networkPolicy: networkPolicy)
        let pluginSettings = PluginSettingsStore(
            dbPool: dbPool, secrets: pluginSecrets, cookies: pluginCookies, tokens: pluginTokens, trust: pluginTrust,
            networkPolicy: networkPolicy
        )
        // The runtime's one WebKit user agent: every web view, challenge and transfer of this runtime shares it.
        let webKitUserAgent = WebKitUserAgent()
        let plugins: PluginManager = {
            guard let installedPluginsDirectory else {
                let plugins = PluginManager(pluginSettingsStore: pluginSettings, webKitUserAgent: webKitUserAgent)
                return plugins
            }
            return PluginManager(
                pluginSettingsStore: pluginSettings,
                pluginsDirectory: installedPluginsDirectory,
                webKitUserAgent: webKitUserAgent
            )
        }()
        let deliveryGate = PluginDeliveryGate(dbPool: dbPool)
        let siteAuthority = PluginSiteAuthority(
            settings: pluginSettings,
            consents: PluginOriginConsentStore(dbPool: dbPool)
        ) { pluginID, old, replacement in
            _ = try await deliveryGate.invalidateScope(expected: old, replacement: replacement) { db, scope in
                _ = try PluginCategoryMappingStore.deleteBound(
                    pluginId: pluginID, serverScopeId: scope.serverScopeId, in: db
                )
            }
        }
        plugins.configureSiteAuthority(siteAuthority)
        let library = LibraryManager(dbPool: dbPool)
        let storage = StorageManager(pluginManager: plugins)
        let appearance = AppearanceManager(settingsStore: settings)
        let discord = DiscordRPCManager(libraryManager: library)
        let history = HistoryManager(dbPool: dbPool, libraryManager: library)
        let notifications = NotificationManager()
        let remapper = LibrarySourceRemapper(dbPool: dbPool)
        let updates = UpdateManager(dbPool: dbPool, updateSource: PluginLibraryUpdateSource(pluginManager: plugins))
        let progress = ReadProgressManager(dbPool: dbPool)
        let completionStore = pluginSettings.completionStore
        let completionExecutor = PluginCompletionExecutor(
            store: completionStore,
            cookies: pluginCookies,
            trust: pluginTrust,
            contexts: pluginSettings.networkContexts
        ) { pluginID in
            guard let plugin = plugins.installedPlugins[pluginID] else { throw URLError(.fileDoesNotExist) }
            if let refusal = plugin.compatibilityRefusal(supported: plugins.supportedABI) { throw refusal }
            return plugin.url
        }
        let completionCoordinator = PluginCompletionCoordinator(
            store: completionStore, executor: completionExecutor, gate: deliveryGate
        )
        progress.configureCompletionDelivery(store: completionStore) { [weak completionCoordinator] in
            completionCoordinator?.wake()
        }
        plugins.configureCompletionDelivery(coordinator: completionCoordinator)
        let platform = PluginPlatformServices(
            dbPool: dbPool,
            gate: deliveryGate,
            siteAuthority: siteAuthority,
            pluginSettings: pluginSettings,
            pluginManager: plugins,
            library: library,
            progress: progress,
            stagingRoot: PluginPlatformServices.defaultStagingRoot(),
            locatePlugin: { pluginID in
                guard let plugin = plugins.installedPlugins[pluginID] else { throw URLError(.fileDoesNotExist) }
                if let refusal = plugin.compatibilityRefusal(supported: plugins.supportedABI) { throw refusal }
                return plugin.url
            },
            onActionReconciled: { [weak completionCoordinator] in completionCoordinator?.wake() }
        )
        platform.observeLibraryUpdates(updates.runFinished)
        #if DEBUG
        let usernameDefaults: UserDefaults
        let legacyTokenStore: LegacyTokenStore
        if let runtimeDefaultsSuiteName {
            guard let isolatedDefaults = UserDefaults(suiteName: runtimeDefaultsSuiteName) else {
                fatalError("Failed to create isolated runtime defaults suite.")
            }
            usernameDefaults = isolatedDefaults
            legacyTokenStore = LegacyTokenStore(suiteName: runtimeDefaultsSuiteName)
        } else {
            usernameDefaults = .standard
            legacyTokenStore = LegacyTokenStore()
        }
        #else
        let usernameDefaults = UserDefaults.standard
        let legacyTokenStore = LegacyTokenStore()
        #endif
        let trackerCredentialStore = KeychainTrackerCredentialStore(service: trackerKeychainService)
        let tracker = TrackerManager(
            dbPool: dbPool,
            credentialStore: trackerCredentialStore,
            malCredentialStore: trackerCredentialStore,
            mangaBakaCredentialStore: trackerCredentialStore,
            legacyTokenStore: legacyTokenStore,
            usernameDefaults: usernameDefaults,
            backgroundExecution: .application,
            networkContexts: pluginSettings.networkContexts,
            bangumiCredentialStore: trackerCredentialStore
        )
        let repositories = RepoManager(
            dbPool: dbPool,
            pluginManager: plugins,
            pluginsDirectory: installedPluginsDirectory
        )
        repositories.configure(networkContexts: pluginSettings.networkContexts)
        let resolver = PluginResolver(
            dbPool: dbPool,
            repoManager: repositories,
            installedPluginIds: { Set(plugins.installedPlugins.keys) }
        )

        updates.configure(settingsStore: settings)
        storage.configure(settingsStore: settings)
        discord.configure(settingsStore: settings)
        history.configure(settingsStore: settings)
        notifications.configure(settingsStore: settings)
        notifications.configure(updateManager: updates)
        progress.configure(updateManager: updates)
        library.configure(updateManager: updates)

        let coverThumbnails = LibraryCoverThumbnails(database: dbPool)
        let refresher = BackupRestoreRefresher(
            dbPool: dbPool,
            appSettings: settings,
            pluginManager: plugins,
            pluginSettings: pluginSettings,
            repoManager: repositories,
            pluginResolver: resolver,
            libraryManager: library,
            coverThumbnails: coverThumbnails,
            historyManager: history,
            readProgressManager: progress,
            trackerManager: tracker,
            updateManager: updates,
            storageManager: storage,
            appearanceManager: appearance,
            siteAuthority: siteAuthority
        )
        let backup = BackupManager(
            dbPool: dbPool,
            sourceDatabaseURL: sourceDatabaseURL,
            exportReadiness: { [weak self] in
                let isReady = await MainActor.run {
                    guard let self else { return false }
                    if case .ready = self.state { return true }
                    return false
                }
                guard isReady else {
                    throw BackupExportError.incompleteMigration
                }
                try await plugins.discoverAndPrepareInstalledPlugins(failOnInvalidPlugin: true)
            },
            restoreRefresher: refresher,
            pluginSecrets: pluginSecrets,
            eraseSubtitleCredentials: { [subtitleCredentials] in try await subtitleCredentials.removeAllKeys() },
            onAllReportsAcknowledged: {
                try await plugins.discoverAndPrepareInstalledPlugins(failOnInvalidPlugin: true)
                try pluginSettings.reload()
                try await repositories.reload()
                try await resolver.reload()
                try await library.reload()
                try await history.reload()
                try await progress.reload()
                try await tracker.reload()
                try await updates.reload()
                try storage.reload()
                appearance.reload()
            }
        )
        backup.configure(pluginResolver: resolver)
        completionBarrierObservation = backup.$isRestoring
            .combineLatest(backup.$lastRestoreReport, backup.$committedRefreshPendingOperationId)
            .sink { @MainActor [weak self] restoring, report, pendingRefresh in
                self?.completionRestoreBlocked = restoring || report != nil || pendingRefresh != nil
                self?.refreshCompletionActivity()
            }

        let predecessor = retiredDownloadWork
        retiredDownloadWork = nil
        let automaticLimits = settings.automaticDownloadLimitsMirror
        let downloads = offlineChapterStore.map { store in
            DownloadStack(
                store: store,
                dbPool: dbPool,
                pluginManager: plugins,
                pluginSettings: pluginSettings,
                path: networkPath,
                predecessor: predecessor,
                automaticLimits: { automaticLimits.current }
            )
        }
        // The one production caller of the catalog sink: from here a Library check of a subscribed series is also its
        // rule's check, in the same fetch. The scheduler never runs until the foreground gate below starts it.
        let automatic = downloads.map { stack -> (AutomaticDownloads, SubscriptionCheckScheduler) in
            updates.configure(subscriptionSink: stack.center)
            let limitsChanged = settings.automaticDownloadLimitsChanged
            let scheduler = SubscriptionCheckScheduler(
                store: stack.store,
                center: stack.center,
                coordinator: stack.coordinator,
                updates: updates,
                dbPool: dbPool,
                interval: { TimeInterval(settings.updateInterval.rawValue) * 3_600 },
                limitsChanged: limitsChanged,
                now: Date.init
            )
            scheduler.startObservingReadState(scheduling: DelayedMainActorValueObservationScheduler.mainActor)
            let facade = AutomaticDownloads(
                center: stack.center,
                scheduler: scheduler,
                store: stack.store,
                limits: { settings.automaticDownloadLimits },
                intervalHours: { settings.updateInterval.rawValue },
                installedPluginIDs: plugins.$installedPlugins
                    .map { Set($0.keys) }
                    .removeDuplicates()
                    .eraseToAnyPublisher(),
                limitsChanged: limitsChanged
            )
            let policy = pluginSettings.networkContexts.policy
            let notifier = SubscriptionAttentionNotifier(
                system: UserNotificationSystem(),
                claim: { now in try await stack.store.claimSubscriptionAttention(now: now) },
                readStates: { try await stack.store.subscriptionAttentionStates() },
                isForeground: { policy.isForeground },
                isEnabled: { settings.subscriptionAttentionNotifications }
            )
            stack.center.configure(attentionNotifier: notifier)
            // New limits change what is held back for room: the chapter states are judged again, and the worker looks at the
            // queue, which may have room it did not have.
            limitsChanged
                .sink { @MainActor [weak center = stack.center] in center?.automaticLimitsDidChange() }
                .store(in: &automaticLimitSubscriptions)
            facade.configure(notifier: notifier)
            facade.startObserving(scheduling: DelayedMainActorValueObservationScheduler.mainActor)
            return (facade, scheduler)
        }
        return Runtime(
            settingsStore: settings,
            pluginSettingsStore: pluginSettings,
            readProgressManager: progress,
            trackerManager: tracker,
            updateManager: updates,
            repoManager: repositories,
            pluginResolver: resolver,
            libraryManager: library,
            pluginManager: plugins,
            storageManager: storage,
            appearanceManager: appearance,
            discordRPCManager: discord,
            historyManager: history,
            notificationManager: notifications,
            backupManager: backup,
            librarySourceRemapper: remapper,
            restoreRefresher: refresher,
            recentSearchDefaults: usernameDefaults,
            completionCoordinator: completionCoordinator,
            platform: platform,
            downloads: downloads,
            automaticDownloads: automatic?.0,
            subscriptionScheduler: automatic?.1,
            coverThumbnails: coverThumbnails
        )
    }

    private func finishOrdinaryPreparation(_ runtime: Runtime) async throws {
        try await runtime.settingsStore.reload()
        scalarConsumerConfiguration(runtime.settingsStore)
        try await runtime.pluginManager.discoverAndPrepareInstalledPlugins()
        try await runtime.libraryManager.reload()
        try await runtime.historyManager.reload()
        try await runtime.updateManager.reload()
        try await runtime.readProgressManager.reload()
        try await runtime.trackerManager.reload()
        try await runtime.repoManager.reload()
        try await runtime.pluginResolver.reload()
        try runtime.storageManager.reload()
        runtime.appearanceManager.reload()
        install(runtime)
        if let coordinator = runtime.downloads?.coordinator {
            Task { await coordinator.reconcile() }
        }
        for constructor in consumerConstructors {
            constructor.construct()
        }
        onReady()
        state = .ready
        refreshCompletionActivity()
    }

    private func recoverCommittedRestores(_ runtime: Runtime) async throws {
        _ = try await runtime.restoreRefresher.resumePendingRefreshes()
        try await runtime.restoreRefresher.refreshReadyStateForRelaunch()
        guard let report = try await runtime.restoreRefresher.loadReadyToPresentReport() else {
            throw BackupRestoreJournalError.transitionConflict(operationId: "missingReadyReport")
        }
        state = .awaitingRestoreAcknowledgment(report)
    }

    private func hasPendingRestoreJournalEntries() async throws -> Bool {
        try await dbPool.read { db in
            try BackupRestoreJournalRecord
                .filter(Column("status") == RestoreOperationStatus.pendingRefresh.rawValue)
                .fetchCount(db) > 0
        }
    }

    private func install(_ runtime: Runtime) {
        settingsStore = runtime.settingsStore
        pluginSettingsStore = runtime.pluginSettingsStore
        readProgressManager = runtime.readProgressManager
        trackerManager = runtime.trackerManager
        updateManager = runtime.updateManager
        repoManager = runtime.repoManager
        pluginResolver = runtime.pluginResolver
        libraryManager = runtime.libraryManager
        pluginManager = runtime.pluginManager
        // Site verification needs the WebKit user agent on its first request: start reading it as the app comes up.
        Task { await runtime.pluginManager.webKitUserAgent.warm() }
        storageManager = runtime.storageManager
        discordRPCManager = runtime.discordRPCManager
        historyManager = runtime.historyManager
        notificationManager = runtime.notificationManager
        backupManager = runtime.backupManager
        librarySourceRemapper = runtime.librarySourceRemapper
        completionCoordinator = runtime.completionCoordinator
        downloadCoordinator = runtime.downloads?.coordinator
        subscriptionScheduler = runtime.subscriptionScheduler
        let connectivity = NetworkPathConnectivity(observer: networkPath)
        appScope = AppScope.prepared(
            pluginManager: runtime.pluginManager,
            repoManager: runtime.repoManager,
            pluginResolver: runtime.pluginResolver,
            settingsStore: runtime.settingsStore,
            trackerManager: runtime.trackerManager,
            readProgressManager: runtime.readProgressManager,
            libraryManager: runtime.libraryManager,
            historyManager: runtime.historyManager,
            updateManager: runtime.updateManager,
            backupManager: runtime.backupManager,
            librarySourceRemapper: runtime.librarySourceRemapper,
            themeManager: ThemeManager.shared,
            notificationManager: runtime.notificationManager,
            storageManager: runtime.storageManager,
            discordRPCManager: runtime.discordRPCManager,
            sourceMappingRepository: GRDBSourceMappingRepository(dbWriter: dbPool),
            databasePool: dbPool,
            discoverDetailService: DiscoverManager.shared,
            discoverDetailThemeService: ThemeManager.shared,
            recentSearchDefaults: runtime.recentSearchDefaults,
            browsePluginsDirectory: installedPluginsDirectory,
            completionRecovery: runtime.completionCoordinator,
            platform: runtime.platform,
            downloads: runtime.downloads,
            automaticDownloads: runtime.automaticDownloads,
            connectivity: connectivity,
            coverThumbnails: runtime.coverThumbnails,
            onboarding: .production(
                stateStore: OnboardingStateStore(dbPool: dbPool),
                repoManager: runtime.repoManager,
                pluginManager: runtime.pluginManager,
                connectivity: connectivity,
                platform: runtime.platform
            )
        )
    }

    private func clearRuntime() {
        if let platform = runtime?.platform {
            platform.activity.set(false)
            Task { await platform.stopAll() }
        }
        completionCoordinator?.suspend()
        completionBarrierObservation = nil
        completionCoordinator = nil
        // The worker may still be finishing an attempt's bookkeeping; the next runtime's worker waits
        // for it, so two workers never run attempts at once on the shared store. A runtime cleared
        // before install still holds the chain: its unstarted worker hands back its own predecessor.
        let worker = downloadCoordinator ?? runtime?.downloads?.coordinator
        // The scheduler stops with the runtime: nothing it started may outlive it.
        let scheduler = subscriptionScheduler ?? runtime?.subscriptionScheduler
        scheduler?.setActive(false)
        subscriptionScheduler = nil
        automaticLimitSubscriptions.removeAll()
        retiredDownloadWork = worker?.retire() ?? retiredDownloadWork
        downloadCoordinator = nil
        runtime = nil
        settingsStore = nil
        pluginSettingsStore = nil
        readProgressManager = nil
        trackerManager = nil
        updateManager = nil
        repoManager = nil
        pluginResolver = nil
        libraryManager = nil
        pluginManager = nil
        storageManager = nil
        discordRPCManager = nil
        historyManager = nil
        notificationManager = nil
        backupManager = nil
        librarySourceRemapper = nil
        appScope = nil
    }

    var hasCompleteRuntimeDependencies: Bool {
        settingsStore != nil
            && pluginSettingsStore != nil
            && readProgressManager != nil
            && trackerManager != nil
            && updateManager != nil
            && repoManager != nil
            && pluginResolver != nil
            && libraryManager != nil
            && pluginManager != nil
            && storageManager != nil
            && discordRPCManager != nil
            && historyManager != nil
            && notificationManager != nil
            && backupManager != nil
            && librarySourceRemapper != nil
            && appScope != nil
            && completionCoordinator != nil
    }

    func setCompletionForeground(_ active: Bool) {
        completionForeground = active
        refreshCompletionActivity(finishingInFlightDownload: !active)
    }

    /// - Parameter finishingInFlightDownload: true when the app is leaving the foreground. The attempt in flight then
    ///   finishes under a background grant; any other suspension cancels it at once.
    private func refreshCompletionActivity(finishingInFlightDownload: Bool = false) {
        guard let completionCoordinator else { return }
        let platform = runtime?.platform
        // Actions stay admitted in the background (an upload may be finishing); a restore stops them.
        let admitsActions = state == .ready && !completionRestoreBlocked
        platform?.activity.set(admitsActions)
        if !admitsActions, let platform {
            Task { await platform.actions.cancelAll() }
        }
        if state == .ready, completionForeground, !completionRestoreBlocked {
            completionCoordinator.start()
            platform?.syncCoordinator.start()
            downloadCoordinator?.start()
            subscriptionScheduler?.setActive(true)
            runtime?.automaticDownloads?.sweepAttentionNotifications()
        } else {
            completionCoordinator.suspend()
            platform?.syncCoordinator.suspend()
            subscriptionScheduler?.setActive(false)
            if finishingInFlightDownload {
                downloadCoordinator?.suspend(allowingInFlightCompletion: backgroundGranting)
            } else {
                downloadCoordinator?.suspend()
            }
        }
    }

    static func production(resolveOfflineRoot: () throws -> URL) -> DurableStateBootstrap {
        let domainName: String
        let defaults: UserDefaults
        let launchDefaultsSuiteName: String?
        let trackerKeychainService: String
        let pluginSecrets: PluginSecretStore
        let pluginCookies: PluginCookieJar
        let pluginTokens: PluginSecretStore
        let pluginTrust: PluginTrustStore
        let installedPluginsDirectory: URL?
        let extensions: [any DurableStateBootstrapExtension]
        #if DEBUG
        let launchConfiguration = UITestLaunchConfiguration.current
        if launchConfiguration.isEnabled {
            domainName = UITestLaunchConfiguration.fixtureDefaultsSuiteName
            launchDefaultsSuiteName = domainName
            trackerKeychainService = UITestLaunchConfiguration.fixtureTrackerKeychainService
            // UI tests run without the first-run setup: no default repository to fetch over the network.
            pluginSecrets = PluginSecretStore(
                keychain: SystemPluginSecretKeychain(
                    service: UITestLaunchConfiguration.fixturePluginSecretKeychainService
                )
            )
            pluginCookies = PluginCookieJar(
                keychain: SystemPluginSecretKeychain(
                    service: UITestLaunchConfiguration.fixturePluginCookieKeychainService
                )
            )
            pluginTokens = PluginSecretStore(
                keychain: SystemPluginSecretKeychain(
                    service: UITestLaunchConfiguration.fixturePluginTokenKeychainService
                )
            )
            pluginTrust = PluginTrustStore(
                keychain: SystemPluginSecretKeychain(
                    service: UITestLaunchConfiguration.fixturePluginTrustKeychainService
                )
            )
            guard let fixtureDefaults = UserDefaults(suiteName: domainName) else {
                fatalError("Failed to create UI test defaults suite.")
            }
            if launchConfiguration.resetsStorage {
                fixtureDefaults.removePersistentDomain(forName: domainName)
                guard fixtureDefaults.persistentDomain(forName: domainName)?.isEmpty != false else {
                    fatalError("Failed to reset UI test defaults suite.")
                }
            }
            defaults = fixtureDefaults
            let fixtureRootURL: URL
            do {
                fixtureRootURL = try UITestLaunchConfiguration.fixtureRootURL()
            } catch {
                fatalError("Failed to locate UI test fixture storage.")
            }
            let pluginsDirectory = fixtureRootURL.appendingPathComponent(
                UITestLaunchConfiguration.fixturePluginsDirectoryName,
                isDirectory: true
            )
            installedPluginsDirectory = pluginsDirectory
            extensions = [
                InstalledPluginSuiteBootstrapExtension(pluginsDirectory: pluginsDirectory),
                UITestOnboardingBootstrapExtension(forced: launchConfiguration.onboardingEnabled)
            ]
        } else {
            domainName = Bundle.main.bundleIdentifier ?? "moe.itoapp.ito"
            defaults = .standard
            launchDefaultsSuiteName = nil
            trackerKeychainService = KeychainTrackerCredentialStore.productionService
            pluginSecrets = PluginSecretStore()
            pluginCookies = PluginCookieJar()
            pluginTokens = PluginSecretStore(keychain: SystemPluginSecretKeychain(service: PluginSecretStore.tokenService))
            pluginTrust = PluginTrustStore()
            installedPluginsDirectory = nil
            extensions = [
                InstalledPluginSuiteBootstrapExtension(),
                FirstRunSetupBootstrapExtension(
                    secrets: pluginSecrets, cookies: pluginCookies, tokens: pluginTokens, trust: pluginTrust
                ),
                OnboardingGateBootstrapExtension()
            ]
        }
        #else
        domainName = Bundle.main.bundleIdentifier ?? "moe.itoapp.ito"
        defaults = .standard
        launchDefaultsSuiteName = nil
        trackerKeychainService = KeychainTrackerCredentialStore.productionService
        pluginSecrets = PluginSecretStore()
        pluginCookies = PluginCookieJar()
        pluginTokens = PluginSecretStore(keychain: SystemPluginSecretKeychain(service: PluginSecretStore.tokenService))
        pluginTrust = PluginTrustStore()
        installedPluginsDirectory = nil
        extensions = [
            InstalledPluginSuiteBootstrapExtension(),
            FirstRunSetupBootstrapExtension(
                secrets: pluginSecrets, cookies: pluginCookies, tokens: pluginTokens, trust: pluginTrust
            ),
            OnboardingGateBootstrapExtension()
        ]
        #endif
        let dbPool = AppDatabase.shared.dbPool
        // Offline chapters are composed in every build. Without a resolved root, nothing is composed: no store,
        // worker, offline reader or saved-only route.
        let offlineRoot: URL?
        do {
            offlineRoot = try resolveOfflineRoot()
        } catch {
            AppLogger.database.error("Offline chapters directory unavailable")
            offlineRoot = nil
        }
        let domain = UserDefaultsLegacyDomain(defaults: defaults, domainName: domainName)
        let migrator = LegacyDefaultsMigrator(dbPool: dbPool, domain: domain)
        return DurableStateBootstrap(
            dbPool: dbPool,
            migration: {
                try migrator.migrate()
            },
            extensions: extensions,
            scalarConsumerConfiguration: { _ in },
            sourceDatabaseURL: AppDatabase.shared.databaseURL,
            installedPluginsDirectory: installedPluginsDirectory,
            runtimeDefaultsSuiteName: launchDefaultsSuiteName,
            trackerKeychainService: trackerKeychainService,
            pluginSecrets: pluginSecrets,
            pluginCookies: pluginCookies,
            pluginTokens: pluginTokens,
            pluginTrust: pluginTrust,
            offlineChaptersRoot: offlineRoot
        )
    }
}

enum InstalledPluginSuiteDiscoveryError: Error, LocalizedError {
    case metadataExtractionFailed(filename: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .metadataExtractionFailed(let filename, let reason):
            String(localized: "Could not read installed plugin metadata for \(filename): \(reason)", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
    }
}

struct InstalledPluginSuiteBootstrapExtension: DurableStateBootstrapExtension {
    typealias ExtractDiscovery = @MainActor @Sendable (URL) throws -> PluginSettingsDiscovery

    private let pluginsDirectory: URL?
    private let extractDiscovery: ExtractDiscovery

    init(
        pluginsDirectory: URL? = nil,
        extractDiscovery: @escaping ExtractDiscovery = Self.extractDiscovery(from:)
    ) {
        self.pluginsDirectory = pluginsDirectory
        self.extractDiscovery = extractDiscovery
    }

    func prepare(dbPool: DatabasePool) async throws {
        let fileManager = FileManager.default
        let pluginsDirectory = try pluginsDirectory ?? Self.defaultPluginsDirectory(fileManager)
        #if DEBUG
        if UITestLaunchConfiguration.current.isEnabled {
            try UITestLaunchConfiguration.installPluginFixture(in: pluginsDirectory)
        }
        #endif
        var discoveries: [PluginSettingsDiscovery] = []
        if fileManager.fileExists(atPath: pluginsDirectory.path) {
            let pluginURLs = try fileManager.contentsOfDirectory(
                at: pluginsDirectory,
                includingPropertiesForKeys: nil
            ).filter { $0.pathExtension == "ito" }
            for url in pluginURLs {
                do {
                    discoveries.append(try extractDiscovery(url))
                } catch {
                    throw InstalledPluginSuiteDiscoveryError.metadataExtractionFailed(
                        filename: url.lastPathComponent,
                        reason: String(describing: error)
                    )
                }
            }
        }
        // Discovery metadata only: this store makes no network request, so it takes no live path policy.
        try PluginSettingsStore(dbPool: dbPool, networkPolicy: NetworkPolicyCenter()).prepareForDurableSnapshot(discoveries)
    }

    private static func defaultPluginsDirectory(_ fileManager: FileManager) throws -> URL {
        guard let appSupportDirectory = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw URLError(.cannotFindHost)
        }
        return appSupportDirectory.appendingPathComponent("Plugins")
    }

    private static func extractDiscovery(from url: URL) throws -> PluginSettingsDiscovery {
        let extracted = try ItoRunner.extractPluginInfo(from: url)
        return PluginSettingsDiscovery(
            pluginId: extracted.manifest.info.id,
            manifestId: extracted.manifest.info.id,
            filenameId: url.deletingPathExtension().lastPathComponent,
            source: "installedFileScan"
        )
    }
}
