import Foundation
import GRDB

@MainActor
struct PreparedApplicationDependencies {
    let settings: PreparedSettingsDependencies
    let tracking: PreparedTrackingDependencies
    let mediaDetail: PreparedMediaDetailDependencies?
    let mangaReader: PreparedMangaReaderDependencies
    let novelReader: PreparedNovelReaderDependencies
    let videoPlayer: PreparedVideoPlayerDependencies
    let backupSettings: PreparedBackupSettingsDependencies
    let migrationReport: PreparedMigrationReportDependencies
    let library: PreparedLibraryDependencies
    let categoryHistory: PreparedCategoryHistoryDependencies
    let searchExecutor: any SearchPluginExecuting
    let recentSearchStore: any RecentSearchPersisting
    let searchDebounceMilliseconds: Int?
    let presentationLogger: any PresentationEventLogging
    let browseRepositoryManager: any BrowseRepositoryManaging
    let repositoryManagement: PreparedRepositoryManagementDependencies
    let browsePluginManager: any BrowsePluginManaging
    let browseFileOperations: any BrowsePluginFileOperating
    let source: PreparedSourceDependencies
    let discoverDetail: PreparedDiscoverDetailDependencies
    let discoverService: any DiscoverHomeFilterServing
    let discoverCache: any DiscoverCaching
    let discoverClock: any DiscoverClock
    let discoverDebounceMilliseconds: Int?
    let completionRecovery: (any PluginCompletionRecovering)?
    let settingsDiagnostics: (any PluginSettingsDiagnosing)?
    let pluginCookies: PluginCookieJar?
    let pluginTrust: PluginTrustStore?
    /// The 1.9 plugin platform of this runtime; nil in scopes composed without one (tests, previews).
    let platform: PluginPlatformServices?
    /// Verified offline copies, for reading without a source and for saved-only details.
    let offlineReading: any OfflineChapterReading
    let downloadsOverview: (any DownloadsOverviewServing)?
    let downloadsThumbnails: any DownloadsThumbnailServing
    let downloadPresets: DownloadPresetStore?
    /// The commands of automatic downloads; unavailable when there is no offline store.
    let automaticDownloads: any AutomaticDownloadServing
    /// What first-run onboarding reads and writes; unavailable in scopes composed without it, which never onboard.
    let onboarding: PreparedOnboardingDependencies

    init(
        settings: PreparedSettingsDependencies,
        tracking: PreparedTrackingDependencies? = nil,
        mediaDetail: PreparedMediaDetailDependencies? = nil,
        mangaReader: PreparedMangaReaderDependencies? = nil,
        novelReader: PreparedNovelReaderDependencies? = nil,
        videoPlayer: PreparedVideoPlayerDependencies? = nil,
        backupSettings: PreparedBackupSettingsDependencies? = nil,
        migrationReport: PreparedMigrationReportDependencies? = nil,
        library: PreparedLibraryDependencies? = nil,
        categoryHistory: PreparedCategoryHistoryDependencies? = nil,
        searchExecutor: any SearchPluginExecuting,
        recentSearchStore: any RecentSearchPersisting,
        searchDebounceMilliseconds: Int?,
        presentationLogger: any PresentationEventLogging,
        browseRepositoryManager: any BrowseRepositoryManaging,
        repositoryManagement: PreparedRepositoryManagementDependencies,
        browsePluginManager: any BrowsePluginManaging,
        browseFileOperations: any BrowsePluginFileOperating,
        source: PreparedSourceDependencies? = nil,
        discoverDetail: PreparedDiscoverDetailDependencies? = nil,
        discoverService: any DiscoverHomeFilterServing = DiscoverManager.shared,
        discoverCache: any DiscoverCaching = InMemoryDiscoverCache(),
        discoverClock: any DiscoverClock = SystemDiscoverClock(),
        discoverDebounceMilliseconds: Int? = DiscoverViewModel.productionDebounceMilliseconds,
        completionRecovery: (any PluginCompletionRecovering)? = nil,
        settingsDiagnostics: (any PluginSettingsDiagnosing)? = nil,
        pluginCookies: PluginCookieJar? = nil,
        pluginTrust: PluginTrustStore? = nil,
        platform: PluginPlatformServices? = nil,
        offlineReading: any OfflineChapterReading = UnavailableOfflineChapterReading(),
        downloadsOverview: (any DownloadsOverviewServing)? = nil,
        downloadsThumbnails: any DownloadsThumbnailServing = UnavailableDownloadsThumbnails(),
        downloadPresets: DownloadPresetStore? = nil,
        automaticDownloads: any AutomaticDownloadServing = UnavailableAutomaticDownloads(),
        onboarding: PreparedOnboardingDependencies? = nil
    ) {
        self.settings = settings
        self.tracking = tracking ?? .unavailable()
        self.mediaDetail = mediaDetail
        self.mangaReader = mangaReader ?? .unavailable()
        self.novelReader = novelReader ?? .unavailable()
        self.videoPlayer = videoPlayer ?? .unavailable()
        self.backupSettings = backupSettings ?? .unavailable()
        self.migrationReport = migrationReport ?? .unavailable()
        self.library = library ?? .unavailable()
        self.categoryHistory = categoryHistory ?? .unavailable()
        self.searchExecutor = searchExecutor
        self.recentSearchStore = recentSearchStore
        self.searchDebounceMilliseconds = searchDebounceMilliseconds
        self.presentationLogger = presentationLogger
        self.browseRepositoryManager = browseRepositoryManager
        self.repositoryManagement = repositoryManagement
        self.browsePluginManager = browsePluginManager
        self.browseFileOperations = browseFileOperations
        self.source = source ?? .unavailable()
        self.discoverDetail = discoverDetail ?? .unavailable()
        self.discoverService = discoverService
        self.discoverCache = discoverCache
        self.discoverClock = discoverClock
        self.discoverDebounceMilliseconds = discoverDebounceMilliseconds
        self.completionRecovery = completionRecovery
        self.settingsDiagnostics = settingsDiagnostics
        self.pluginCookies = pluginCookies
        self.pluginTrust = pluginTrust
        self.platform = platform
        self.offlineReading = offlineReading
        self.downloadsOverview = downloadsOverview
        self.downloadsThumbnails = downloadsThumbnails
        self.downloadPresets = downloadPresets
        self.automaticDownloads = automaticDownloads
        self.onboarding = onboarding ?? .unavailable()
    }

    static func production(
        pluginManager: PluginManager,
        repoManager: RepoManager,
        pluginResolver: PluginResolver,
        settingsStore: AppSettingsStore,
        trackerManager: TrackerManager,
        readProgressManager: ReadProgressManager,
        libraryManager: LibraryManager,
        historyManager: HistoryManager,
        updateManager: UpdateManager,
        backupManager: BackupManager,
        librarySourceRemapper: LibrarySourceRemapper,
        themeManager: ThemeManager,
        notificationManager: NotificationManager,
        storageManager: StorageManager,
        discordRPCManager: DiscordRPCManager,
        sourceMappingRepository: any SourceMappingRepository,
        databasePool: DatabasePool,
        discoverDetailService: any DiscoverDetailServing,
        discoverDetailThemeService: any DiscoverDetailThemeServing,
        recentSearchDefaults: UserDefaults = .standard,
        browsePluginsDirectory: URL? = nil,
        completionRecovery: (any PluginCompletionRecovering)? = nil,
        platform: PluginPlatformServices? = nil,
        /// The offline store, worker and download center, composed together or not at all.
        downloads: DownloadStack? = nil,
        /// The commands of automatic downloads, composed with the download stack; none without it.
        automaticDownloads: (any AutomaticDownloadServing)? = nil,
        /// Whether the device is offline; never offline when not composed.
        connectivity: (any ConnectivityServing)? = nil,
        /// Durable Library covers; none when not composed.
        coverThumbnails: (any LibraryCoverThumbnailServing)? = nil,
        onboarding: PreparedOnboardingDependencies? = nil
    ) -> Self {
        let fileOperations = LocalBrowsePluginFileOperations(
            pluginsDirectory: browsePluginsDirectory
        )
        let tracking = PreparedTrackingDependencies.production(
            trackerManager: trackerManager,
            settingsStore: settingsStore,
            readProgressManager: readProgressManager
        )
        let presentationLogger = OSLogPresentationEventLogger()
        // One pipeline for every reader, so both read the store's leases through the same cache.
        let offlinePipeline = downloads.map { OfflineImagePipeline.make(reader: $0.store) }
        let covers = coverThumbnails ?? UnavailableLibraryCoverThumbnails()
        return Self(
            settings: PreparedSettingsDependencies(
                settingsStore: settingsStore,
                notificationAuthorization: notificationManager,
                applicationSettingsOpener: SystemApplicationSettingsOpener(),
                storageAccess: storageManager,
                discordRPCManager: discordRPCManager,
                logReader: SystemDebugLogReader(),
                clipboardWriter: SystemClipboardWriter(),
                siteDataClearer: SystemSiteDataClearer(
                    pluginCookies: pluginManager.pluginSettingsStore.cookies,
                    pluginTokens: pluginManager.pluginSettingsStore.tokens,
                    websites: pluginManager.websiteContexts,
                    derivedMaterialCache: pluginManager.derivedMaterialCache,
                    verification: pluginManager.verificationCoordinator
                )
            ),
            tracking: tracking,
            mediaDetail: .production(
                libraryManager: libraryManager,
                readProgressManager: readProgressManager,
                tracking: tracking,
                themeManager: themeManager,
                librarySourceRemapper: librarySourceRemapper,
                updateManager: updateManager,
                settingsStore: settingsStore,
                pluginManager: pluginManager,
                discordRPCManager: discordRPCManager,
                downloads: downloads.map { $0.center as any MediaDetailDownloadServing }
                    ?? UnavailableMediaDetailDownloads(),
                downloadPresets: downloads?.presets,
                connectivity: connectivity ?? UnavailableConnectivity(),
                historyManager: historyManager,
                automaticDownloads: automaticDownloads ?? UnavailableAutomaticDownloads(),
                chapterBookmarks: platform?.bookmarks,
                pluginActions: platform?.actions,
                serverState: platform.map { PluginSyncMediaDetailServerState(service: $0.syncService) }
            ),
            mangaReader: .production(
                readProgressManager: readProgressManager,
                historyManager: historyManager,
                trackerManager: trackerManager,
                settingsStore: settingsStore,
                discordRPCManager: discordRPCManager,
                pluginManager: pluginManager,
                presentationLogger: presentationLogger,
                offlinePipeline: offlinePipeline
            ),
            novelReader: .production(
                readProgressManager: readProgressManager,
                historyManager: historyManager,
                trackerManager: trackerManager,
                settingsStore: settingsStore,
                discordRPCManager: discordRPCManager,
                pluginManager: pluginManager,
                presentationLogger: presentationLogger,
                offlinePipeline: offlinePipeline
            ),
            videoPlayer: .production(
                readProgressManager: readProgressManager,
                historyManager: historyManager,
                trackerManager: trackerManager,
                settingsStore: settingsStore,
                discordRPCManager: discordRPCManager,
                pluginManager: pluginManager,
                presentationLogger: presentationLogger,
                databasePool: databasePool,
                pictureInPictureHost: VideoPictureInPictureHandoff()
            ),
            backupSettings: .production(backupManager: backupManager),
            migrationReport: .production(
                repoManager: repoManager,
                pluginManager: pluginManager,
                librarySourceRemapper: librarySourceRemapper,
                pluginResolver: pluginResolver
            ),
            library: .production(
                libraryManager: libraryManager,
                settingsStore: settingsStore,
                updateManager: updateManager,
                backupManager: backupManager,
                discordRPCManager: discordRPCManager,
                pluginManager: pluginManager,
                repoManager: repoManager,
                connectivity: connectivity ?? UnavailableConnectivity(),
                coverThumbnails: covers,
                downloads: downloads?.center ?? UnavailableLibraryDownloads(),
                readProgress: readProgressManager,
                recentHistory: historyManager,
                historyLookup: libraryManager,
                trackerLinks: trackerManager
            ),
            categoryHistory: .production(
                libraryManager: libraryManager,
                historyManager: historyManager,
                pluginManager: pluginManager,
                readProgressManager: readProgressManager,
                trackerManager: trackerManager
            ),
            searchExecutor: PluginManagerSearchExecutor(pluginManager: pluginManager),
            recentSearchStore: UserDefaultsRecentSearchStore(defaults: recentSearchDefaults),
            searchDebounceMilliseconds: SearchViewModel.automaticSearchDebounceMilliseconds,
            presentationLogger: presentationLogger,
            browseRepositoryManager: repoManager,
            repositoryManagement: PreparedRepositoryManagementDependencies(
                repositoryListManager: repoManager,
                repositoryDetailManager: repoManager
            ),
            browsePluginManager: pluginManager,
            browseFileOperations: fileOperations,
            source: PreparedSourceDependencies(
                runnerProvider: pluginManager,
                settingsStore: pluginManager.pluginSettingsStore,
                pluginStatePublisher: pluginManager,
                fileDeletion: fileOperations,
                networkContexts: pluginManager.pluginSettingsStore.networkContexts,
                continueReading: .production(
                    libraryManager: libraryManager,
                    historyManager: historyManager,
                    readProgressManager: readProgressManager,
                    settingsStore: settingsStore
                )
            ),
            discoverDetail: PreparedDiscoverDetailDependencies(
                sourceMappingRepository: sourceMappingRepository,
                pluginProvider: pluginManager,
                detailService: discoverDetailService,
                themeService: discoverDetailThemeService,
                sourceRouteFactory: SourceRouteFactory(),
                libraryObserver: libraryManager,
                trackerLinker: trackerManager
            ),
            completionRecovery: completionRecovery,
            settingsDiagnostics: PluginSettingsDiagnosticService(
                settingsStore: pluginManager.pluginSettingsStore,
                locatePlugin: { pluginID in
                    guard let plugin = pluginManager.installedPlugins[pluginID] else {
                        throw URLError(.fileDoesNotExist)
                    }
                    if let refusal = plugin.compatibilityRefusal(supported: pluginManager.supportedABI) { throw refusal }
                    return plugin.url
                }
            ),
            pluginCookies: pluginManager.pluginSettingsStore.cookies,
            pluginTrust: pluginManager.pluginSettingsStore.trust,
            platform: platform,
            offlineReading: downloads?.store ?? UnavailableOfflineChapterReading(),
            downloadsOverview: downloads.map { LiveDownloadsOverview(center: $0.center, store: $0.store) },
            downloadsThumbnails: LibraryDownloadsThumbnails(covers: covers),
            downloadPresets: downloads?.presets,
            automaticDownloads: automaticDownloads ?? UnavailableAutomaticDownloads(),
            onboarding: onboarding
        )
    }
}

@MainActor
final class RootModelStore {
    private let makeSearchViewModel: () -> SearchViewModel
    private let makeLibraryViewModel: () -> LibraryViewModel
    private let makeBrowseViewModel: () -> BrowseViewModel
    private let makeDiscoverViewModel: () -> DiscoverViewModel
    private let makeAppearanceSettingsViewModel: () -> AppearanceSettingsViewModel
    private let makeLibrarySettingsViewModel: () -> LibrarySettingsViewModel
    private let makePrivacySettingsViewModel: () -> PrivacySettingsViewModel
    private let makeStorageSettingsViewModel: () -> StorageSettingsViewModel
    private let makeNetworkSettingsViewModel: () -> NetworkSettingsViewModel
    private let makeDebugLogViewModel: () -> DebugLogViewModel
    private let makeOnboardingModel: () -> OnboardingFlowModel
    private var storedSearchViewModel: SearchViewModel?
    private var storedLibraryViewModel: LibraryViewModel?
    private var storedBrowseViewModel: BrowseViewModel?
    private var storedDiscoverViewModel: DiscoverViewModel?
    private var storedAppearanceSettingsViewModel: AppearanceSettingsViewModel?
    private var storedLibrarySettingsViewModel: LibrarySettingsViewModel?
    private var storedPrivacySettingsViewModel: PrivacySettingsViewModel?
    private var storedStorageSettingsViewModel: StorageSettingsViewModel?
    private var storedNetworkSettingsViewModel: NetworkSettingsViewModel?
    private var storedDebugLogViewModel: DebugLogViewModel?
    private var storedOnboardingModel: OnboardingFlowModel?

    init(
        preparedDependencies: PreparedApplicationDependencies,
        repositoryIntentRouter: any BrowseRepositoryIntentRouting,
        browseDetailRouter: any BrowseDetailRouting,
        libraryTabRouter: any LibraryTabRouting,
        browseMessagePresenter: any BrowseMessagePresenting,
        debugLogMessagePresenter: any DebugLogMessagePresenting,
        libraryMessagePresenter: any LibraryMessagePresenting,
        onboardingRouter: any OnboardingDestinationRouting
    ) {
        makeLibraryViewModel = {
            LibraryViewModel(
                dependencies: preparedDependencies.library,
                tabRouter: libraryTabRouter,
                messagePresenter: libraryMessagePresenter,
                presentationLogger: preparedDependencies.presentationLogger
            )
        }
        makeSearchViewModel = {
            SearchViewModel(
                searchExecutor: preparedDependencies.searchExecutor,
                recentSearchStore: preparedDependencies.recentSearchStore,
                debounceMilliseconds: preparedDependencies.searchDebounceMilliseconds,
                presentationLogger: preparedDependencies.presentationLogger
            )
        }
        makeBrowseViewModel = {
            BrowseViewModel(
                repositoryManager: preparedDependencies.browseRepositoryManager,
                pluginManager: preparedDependencies.browsePluginManager,
                fileOperations: preparedDependencies.browseFileOperations,
                messagePresenter: browseMessagePresenter,
                repositoryIntentRouter: repositoryIntentRouter,
                detailRouter: browseDetailRouter
            )
        }
        makeDiscoverViewModel = {
            DiscoverViewModel(
                service: preparedDependencies.discoverService,
                cache: preparedDependencies.discoverCache,
                clock: preparedDependencies.discoverClock,
                debounceMilliseconds: preparedDependencies.discoverDebounceMilliseconds
            )
        }
        makeAppearanceSettingsViewModel = {
            AppearanceSettingsViewModel(
                settingsStore: preparedDependencies.settings.settingsStore
            )
        }
        makeLibrarySettingsViewModel = {
            LibrarySettingsViewModel(
                settingsStore: preparedDependencies.settings.settingsStore,
                notificationAuthorization: preparedDependencies.settings.notificationAuthorization,
                applicationSettingsOpener: preparedDependencies.settings.applicationSettingsOpener
            )
        }
        makePrivacySettingsViewModel = {
            PrivacySettingsViewModel(
                settingsStore: preparedDependencies.settings.settingsStore,
                discordRPCManager: preparedDependencies.settings.discordRPCManager
            )
        }
        makeStorageSettingsViewModel = {
            StorageSettingsViewModel(
                settingsStore: preparedDependencies.settings.settingsStore,
                storageAccess: preparedDependencies.settings.storageAccess,
                downloads: preparedDependencies.downloadsOverview
            )
        }
        makeNetworkSettingsViewModel = {
            NetworkSettingsViewModel(
                settingsStore: preparedDependencies.settings.settingsStore,
                siteDataClearer: preparedDependencies.settings.siteDataClearer
            )
        }
        makeOnboardingModel = {
            OnboardingFlowModel(
                dependencies: preparedDependencies.onboarding,
                restoreService: preparedDependencies.backupSettings.service,
                router: onboardingRouter
            )
        }
        makeDebugLogViewModel = {
            DebugLogViewModel(
                logReader: preparedDependencies.settings.logReader,
                clipboardWriter: preparedDependencies.settings.clipboardWriter,
                messagePresenter: debugLogMessagePresenter
            )
        }
    }

    var searchViewModel: SearchViewModel {
        if let storedSearchViewModel { return storedSearchViewModel }
        let viewModel = makeSearchViewModel()
        storedSearchViewModel = viewModel
        return viewModel
    }

    var libraryViewModel: LibraryViewModel {
        if let storedLibraryViewModel { return storedLibraryViewModel }
        let viewModel = makeLibraryViewModel()
        storedLibraryViewModel = viewModel
        return viewModel
    }

    var hasLoadedLibraryViewModel: Bool {
        storedLibraryViewModel != nil
    }

    var hasLoadedSearchViewModel: Bool {
        storedSearchViewModel != nil
    }

    var browseViewModel: BrowseViewModel {
        if let storedBrowseViewModel { return storedBrowseViewModel }
        let viewModel = makeBrowseViewModel()
        storedBrowseViewModel = viewModel
        return viewModel
    }

    var hasLoadedBrowseViewModel: Bool {
        storedBrowseViewModel != nil
    }

    var discoverViewModel: DiscoverViewModel {
        if let storedDiscoverViewModel { return storedDiscoverViewModel }
        let viewModel = makeDiscoverViewModel()
        storedDiscoverViewModel = viewModel
        return viewModel
    }

    var hasLoadedDiscoverViewModel: Bool {
        storedDiscoverViewModel != nil
    }

    var appearanceSettingsViewModel: AppearanceSettingsViewModel {
        if let storedAppearanceSettingsViewModel { return storedAppearanceSettingsViewModel }
        let viewModel = makeAppearanceSettingsViewModel()
        storedAppearanceSettingsViewModel = viewModel
        return viewModel
    }

    var hasLoadedAppearanceSettingsViewModel: Bool {
        storedAppearanceSettingsViewModel != nil
    }

    var librarySettingsViewModel: LibrarySettingsViewModel {
        if let storedLibrarySettingsViewModel { return storedLibrarySettingsViewModel }
        let viewModel = makeLibrarySettingsViewModel()
        storedLibrarySettingsViewModel = viewModel
        return viewModel
    }

    var hasLoadedLibrarySettingsViewModel: Bool {
        storedLibrarySettingsViewModel != nil
    }

    var privacySettingsViewModel: PrivacySettingsViewModel {
        if let storedPrivacySettingsViewModel { return storedPrivacySettingsViewModel }
        let viewModel = makePrivacySettingsViewModel()
        storedPrivacySettingsViewModel = viewModel
        return viewModel
    }

    var hasLoadedPrivacySettingsViewModel: Bool {
        storedPrivacySettingsViewModel != nil
    }

    var storageSettingsViewModel: StorageSettingsViewModel {
        if let storedStorageSettingsViewModel { return storedStorageSettingsViewModel }
        let viewModel = makeStorageSettingsViewModel()
        storedStorageSettingsViewModel = viewModel
        return viewModel
    }

    var hasLoadedStorageSettingsViewModel: Bool {
        storedStorageSettingsViewModel != nil
    }

    var networkSettingsViewModel: NetworkSettingsViewModel {
        if let storedNetworkSettingsViewModel { return storedNetworkSettingsViewModel }
        let viewModel = makeNetworkSettingsViewModel()
        storedNetworkSettingsViewModel = viewModel
        return viewModel
    }

    var hasLoadedNetworkSettingsViewModel: Bool {
        storedNetworkSettingsViewModel != nil
    }

    var debugLogViewModel: DebugLogViewModel {
        if let storedDebugLogViewModel { return storedDebugLogViewModel }
        let viewModel = makeDebugLogViewModel()
        storedDebugLogViewModel = viewModel
        return viewModel
    }

    var hasLoadedDebugLogViewModel: Bool {
        storedDebugLogViewModel != nil
    }

    /// The first-run flow every window of the app mirrors. Created once, on first read.
    var onboardingModel: OnboardingFlowModel {
        if let storedOnboardingModel { return storedOnboardingModel }
        let model = makeOnboardingModel()
        storedOnboardingModel = model
        return model
    }
}

@MainActor
final class AppScope {
    let dependencies: PreparedApplicationDependencies
    let rootModels: RootModelStore
    let viewFactory: AppViewFactory
    let router: AppRouter
    let messageCenter: AppMessageCenter
    let debugLogMessagePresenter: any DebugLogMessagePresenting
    let repositoryManagementMessagePresenter: any RepositoryManagementMessagePresenting
    let sourceMessagePresenter: any SourceMessagePresenting
    let discoverDetailMessagePresenter: any DiscoverDetailMessagePresenting
    let trackingMessagePresenter: any TrackingMessagePresenting
    let mediaDetailMessagePresenter: any MediaDetailMessagePresenting
    let libraryMessagePresenter: any LibraryMessagePresenting
    let categoryHistoryMessagePresenter: any CategoryHistoryMessagePresenting

    init(
        preparedDependencies: PreparedApplicationDependencies,
        router: AppRouter = AppRouter(),
        messageCenter: AppMessageCenter = AppMessageCenter()
    ) {
        dependencies = preparedDependencies
        self.router = router
        self.messageCenter = messageCenter
        let debugLogMessagePresenter = AppMessageDebugLogMessagePresenter(
            messageCenter: messageCenter
        )
        self.debugLogMessagePresenter = debugLogMessagePresenter
        let repositoryManagementMessagePresenter = AppMessageRepositoryManagementPresenter(
            messageCenter: messageCenter
        )
        self.repositoryManagementMessagePresenter = repositoryManagementMessagePresenter
        let sourceMessagePresenter = AppMessageSourcePresenter(messageCenter: messageCenter)
        self.sourceMessagePresenter = sourceMessagePresenter
        let discoverDetailMessagePresenter = AppMessageDiscoverDetailPresenter(
            messageCenter: messageCenter
        )
        self.discoverDetailMessagePresenter = discoverDetailMessagePresenter
        let trackingMessagePresenter = AppMessageTrackingPresenter(messageCenter: messageCenter)
        self.trackingMessagePresenter = trackingMessagePresenter
        let mediaDetailMessagePresenter = AppMessageMediaDetailPresenter(
            messageCenter: messageCenter
        )
        self.mediaDetailMessagePresenter = mediaDetailMessagePresenter
        let libraryMessagePresenter = AppMessageLibraryPresenter(messageCenter: messageCenter)
        self.libraryMessagePresenter = libraryMessagePresenter
        let categoryHistoryMessagePresenter = AppMessageCategoryHistoryPresenter(
            messageCenter: messageCenter
        )
        self.categoryHistoryMessagePresenter = categoryHistoryMessagePresenter
        let rootModels = RootModelStore(
            preparedDependencies: preparedDependencies,
            repositoryIntentRouter: router,
            browseDetailRouter: router.panes.browse,
            libraryTabRouter: router,
            browseMessagePresenter: AppMessageBrowseMessagePresenter(messageCenter: messageCenter),
            debugLogMessagePresenter: debugLogMessagePresenter,
            libraryMessagePresenter: libraryMessagePresenter,
            onboardingRouter: router
        )
        self.rootModels = rootModels
        self.viewFactory = AppViewFactory(
            rootModels: rootModels,
            repositoryManagement: preparedDependencies.repositoryManagement,
            pluginManager: preparedDependencies.browsePluginManager,
            repositoryMessagePresenter: repositoryManagementMessagePresenter,
            sourceDependencies: preparedDependencies.source,
            sourceMessagePresenter: sourceMessagePresenter,
            discoverDetailDependencies: preparedDependencies.discoverDetail,
            discoverDetailMessagePresenter: discoverDetailMessagePresenter,
            trackingDependencies: preparedDependencies.tracking,
            trackingMessagePresenter: trackingMessagePresenter,
            mediaDetailDependencies: preparedDependencies.mediaDetail,
            mangaReaderDependencies: preparedDependencies.mangaReader,
            novelReaderDependencies: preparedDependencies.novelReader,
            videoPlayerDependencies: preparedDependencies.videoPlayer,
            offlineReading: preparedDependencies.offlineReading,
            backupSettingsDependencies: preparedDependencies.backupSettings,
            migrationReportDependencies: preparedDependencies.migrationReport,
            mediaDetailMessagePresenter: mediaDetailMessagePresenter,
            libraryDependencies: preparedDependencies.library,
            categoryHistoryDependencies: preparedDependencies.categoryHistory,
            categoryHistoryMessagePresenter: categoryHistoryMessagePresenter,
            presentationLogger: preparedDependencies.presentationLogger,
            completionRecovery: preparedDependencies.completionRecovery,
            settingsDiagnostics: preparedDependencies.settingsDiagnostics,
            pluginCookies: preparedDependencies.pluginCookies,
            pluginTrust: preparedDependencies.pluginTrust,
            platform: preparedDependencies.platform,
            downloadsOverview: preparedDependencies.downloadsOverview,
            downloadsThumbnails: preparedDependencies.downloadsThumbnails,
            downloadPresets: preparedDependencies.downloadPresets,
            automaticDownloads: preparedDependencies.automaticDownloads,
            settingsDependencies: preparedDependencies.settings,
            panes: router.panes
        )
    }

    static func prepared(
        pluginManager: PluginManager,
        repoManager: RepoManager,
        pluginResolver: PluginResolver,
        settingsStore: AppSettingsStore,
        trackerManager: TrackerManager,
        readProgressManager: ReadProgressManager,
        libraryManager: LibraryManager,
        historyManager: HistoryManager,
        updateManager: UpdateManager,
        backupManager: BackupManager,
        librarySourceRemapper: LibrarySourceRemapper,
        themeManager: ThemeManager,
        notificationManager: NotificationManager,
        storageManager: StorageManager,
        discordRPCManager: DiscordRPCManager,
        sourceMappingRepository: any SourceMappingRepository,
        databasePool: DatabasePool,
        discoverDetailService: any DiscoverDetailServing,
        discoverDetailThemeService: any DiscoverDetailThemeServing,
        recentSearchDefaults: UserDefaults = .standard,
        browsePluginsDirectory: URL? = nil,
        completionRecovery: (any PluginCompletionRecovering)? = nil,
        platform: PluginPlatformServices? = nil,
        downloads: DownloadStack? = nil,
        automaticDownloads: (any AutomaticDownloadServing)? = nil,
        connectivity: (any ConnectivityServing)? = nil,
        coverThumbnails: (any LibraryCoverThumbnailServing)? = nil,
        onboarding: PreparedOnboardingDependencies? = nil
    ) -> AppScope {
        AppScope(
            preparedDependencies: .production(
                pluginManager: pluginManager,
                repoManager: repoManager,
                pluginResolver: pluginResolver,
                settingsStore: settingsStore,
                trackerManager: trackerManager,
                readProgressManager: readProgressManager,
                libraryManager: libraryManager,
                historyManager: historyManager,
                updateManager: updateManager,
                backupManager: backupManager,
                librarySourceRemapper: librarySourceRemapper,
                themeManager: themeManager,
                notificationManager: notificationManager,
                storageManager: storageManager,
                discordRPCManager: discordRPCManager,
                sourceMappingRepository: sourceMappingRepository,
                databasePool: databasePool,
                discoverDetailService: discoverDetailService,
                discoverDetailThemeService: discoverDetailThemeService,
                recentSearchDefaults: recentSearchDefaults,
                browsePluginsDirectory: browsePluginsDirectory,
                completionRecovery: completionRecovery,
                platform: platform,
                downloads: downloads,
                automaticDownloads: automaticDownloads,
                connectivity: connectivity,
                coverThumbnails: coverThumbnails,
                onboarding: onboarding
            )
        )
    }
}
