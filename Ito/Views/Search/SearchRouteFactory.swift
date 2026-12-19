import SwiftUI
import ito_runner

@MainActor
struct AppViewFactory {
    let rootModels: RootModelStore
    let searchRouteFactory: SearchRouteFactory
    private let repositoryManagement: PreparedRepositoryManagementDependencies
    private let pluginManager: any BrowsePluginManaging
    private let repositoryMessagePresenter: any RepositoryManagementMessagePresenting
    private let sourceDependencies: PreparedSourceDependencies
    private let networkContexts: PluginNetworkContexts
    private let sourceMessagePresenter: any SourceMessagePresenting
    private let discoverDetailDependencies: PreparedDiscoverDetailDependencies
    private let discoverDetailMessagePresenter: any DiscoverDetailMessagePresenting
    private let backupSettingsDependencies: PreparedBackupSettingsDependencies
    private let migrationReportDependencies: PreparedMigrationReportDependencies
    private let libraryDependencies: PreparedLibraryDependencies
    private let offlineReading: any OfflineChapterReading
    private let presentationLogger: any PresentationEventLogging
    private let completionRecovery: (any PluginCompletionRecovering)?
    private let settingsDiagnostics: (any PluginSettingsDiagnosing)?
    private let signIn: PluginSignInSheets
    private let pluginTrust: PluginTrustStore?
    let platform: PluginPlatformServices?
    let categoryHistoryViewFactory: CategoryHistoryViewFactory
    let trackingViewFactory: TrackingViewFactory
    let mediaDetailViewFactory: MediaDetailViewFactory?
    private let downloadsOverview: (any DownloadsOverviewServing)?
    private let downloadsThumbnails: any DownloadsThumbnailServing
    private let downloadPresets: DownloadPresetStore?
    private let automaticDownloads: any AutomaticDownloadServing
    private let settingsDependencies: PreparedSettingsDependencies?
    let panes: AppPaneNavigators

    var hasDownloads: Bool { downloadsOverview != nil }
    /// Whether the management screen of automatic downloads is offered: they are composed with the offline store.
    var hasAutomaticDownloads: Bool { automaticDownloads.isAvailable && settingsDependencies != nil }

    init(
        rootModels: RootModelStore,
        repositoryManagement: PreparedRepositoryManagementDependencies,
        pluginManager: any BrowsePluginManaging,
        repositoryMessagePresenter: any RepositoryManagementMessagePresenting,
        sourceDependencies: PreparedSourceDependencies,
        sourceMessagePresenter: any SourceMessagePresenting,
        discoverDetailDependencies: PreparedDiscoverDetailDependencies,
        discoverDetailMessagePresenter: any DiscoverDetailMessagePresenting,
        trackingDependencies: PreparedTrackingDependencies,
        trackingMessagePresenter: any TrackingMessagePresenting,
        mediaDetailDependencies: PreparedMediaDetailDependencies?,
        mangaReaderDependencies: PreparedMangaReaderDependencies,
        novelReaderDependencies: PreparedNovelReaderDependencies = .unavailable(),
        videoPlayerDependencies: PreparedVideoPlayerDependencies = .unavailable(),
        offlineReading: any OfflineChapterReading = UnavailableOfflineChapterReading(),
        backupSettingsDependencies: PreparedBackupSettingsDependencies,
        migrationReportDependencies: PreparedMigrationReportDependencies,
        mediaDetailMessagePresenter: any MediaDetailMessagePresenting,
        libraryDependencies: PreparedLibraryDependencies,
        categoryHistoryDependencies: PreparedCategoryHistoryDependencies,
        categoryHistoryMessagePresenter: any CategoryHistoryMessagePresenting,
        presentationLogger: any PresentationEventLogging,
        searchRouteFactory: SearchRouteFactory? = nil,
        completionRecovery: (any PluginCompletionRecovering)? = nil,
        settingsDiagnostics: (any PluginSettingsDiagnosing)? = nil,
        pluginCookies: PluginCookieJar? = nil,
        pluginTrust: PluginTrustStore? = nil,
        platform: PluginPlatformServices? = nil,
        downloadsOverview: (any DownloadsOverviewServing)? = nil,
        downloadsThumbnails: any DownloadsThumbnailServing = UnavailableDownloadsThumbnails(),
        downloadPresets: DownloadPresetStore? = nil,
        automaticDownloads: any AutomaticDownloadServing = UnavailableAutomaticDownloads(),
        settingsDependencies: PreparedSettingsDependencies? = nil,
        panes: AppPaneNavigators
    ) {
        self.rootModels = rootModels
        self.repositoryManagement = repositoryManagement
        self.pluginManager = pluginManager
        self.repositoryMessagePresenter = repositoryMessagePresenter
        self.sourceDependencies = sourceDependencies
        self.networkContexts = sourceDependencies.networkContexts
        self.sourceMessagePresenter = sourceMessagePresenter
        self.discoverDetailDependencies = discoverDetailDependencies
        self.discoverDetailMessagePresenter = discoverDetailMessagePresenter
        self.backupSettingsDependencies = backupSettingsDependencies
        self.migrationReportDependencies = migrationReportDependencies
        self.libraryDependencies = libraryDependencies
        self.offlineReading = offlineReading
        self.presentationLogger = presentationLogger
        self.completionRecovery = completionRecovery
        self.settingsDiagnostics = settingsDiagnostics
        let runnerProvider = sourceDependencies.runnerProvider
        let signIn = PluginSignInSheets(
            pluginCookies: pluginCookies,
            installedPlugin: { pluginManager.installedPlugins[$0] },
            siteAuthority: platform?.siteAuthority,
            evictRunner: { runnerProvider.evictSourceRunner(for: $0) }
        )
        self.signIn = signIn
        self.pluginTrust = pluginTrust
        self.platform = platform
        self.downloadsOverview = downloadsOverview
        self.downloadsThumbnails = downloadsThumbnails
        self.downloadPresets = downloadPresets
        self.automaticDownloads = automaticDownloads
        self.settingsDependencies = settingsDependencies
        self.panes = panes
        let categoryHistoryViewFactory = CategoryHistoryViewFactory(
            dependencies: categoryHistoryDependencies,
            messagePresenter: categoryHistoryMessagePresenter,
            presentationLogger: presentationLogger
        )
        self.categoryHistoryViewFactory = categoryHistoryViewFactory
        let trackingViewFactory = TrackingViewFactory(
            dependencies: trackingDependencies,
            messagePresenter: trackingMessagePresenter,
            presentationLogger: presentationLogger
        )
        self.trackingViewFactory = trackingViewFactory
        let mediaDetailViewFactory = mediaDetailDependencies.map {
            MediaDetailViewFactory(
                dependencies: $0,
                mangaReaderDependencies: mangaReaderDependencies,
                novelReaderDependencies: novelReaderDependencies,
                videoPlayerDependencies: videoPlayerDependencies,
                offlineReading: offlineReading,
                messagePresenter: mediaDetailMessagePresenter,
                presentationLogger: presentationLogger,
                trackingViewFactory: trackingViewFactory,
                categoryHistoryViewFactory: categoryHistoryViewFactory,
                networkContexts: sourceDependencies.networkContexts,
                signIn: signIn
            )
        }
        self.mediaDetailViewFactory = mediaDetailViewFactory
        self.searchRouteFactory = searchRouteFactory ?? SearchRouteFactory(
            mediaDetailViewFactory: mediaDetailViewFactory
        )
    }

    var sourceCoverRequests: SourceCoverRequests { SourceCoverRequests(contexts: networkContexts) }

    func makeSearchView() -> SearchView {
        SearchView(
            viewModel: rootModels.searchViewModel,
            routeFactory: searchRouteFactory,
            makePluginSettings: { makePluginSettingsSheet(pluginID: $0) },
            signInTarget: { signInTarget(pluginID: $0) },
            makePluginSignIn: { makePluginSignInSheet(target: $0) },
            pendingTrust: { pendingTrust(for: $0) },
            trustAction: { request, retry in trustAction(for: request, retry: retry) }
        )
    }

    func makeLibraryView() -> LibraryView {
        LibraryView(
            viewModel: rootModels.libraryViewModel,
            navigator: panes.library,
            viewFactory: self
        )
    }

    func makeCategoryAssignmentSheet(itemID: String) -> CategoryAssignmentSheet {
        categoryHistoryViewFactory.makeCategoryAssignmentSheet(itemID: itemID)
    }

    func makeCategorySettingsView() -> CategorySettingsView {
        categoryHistoryViewFactory.makeCategorySettingsView()
    }

    func makeHistoryView() -> HistoryView {
        categoryHistoryViewFactory.makeHistoryView(navigator: panes.library)
    }

    @ViewBuilder
    func makeDownloadsView() -> some View {
        if let downloadsOverview {
            DownloadsView(
                viewModel: DownloadsViewModel(
                    service: downloadsOverview,
                    library: libraryDependencies.library,
                    thumbnails: downloadsThumbnails,
                    sourceName: { pluginManager.installedPlugins[$0]?.info.name ?? $0 }
                ),
                viewFactory: self
            )
        }
    }

    @ViewBuilder
    func makeAutomaticDownloadsView() -> some View {
        if let settingsDependencies {
            AutomaticDownloadsView(
                viewModel: AutomaticDownloadsViewModel(
                    service: automaticDownloads,
                    settingsStore: settingsDependencies.settingsStore,
                    notificationAuthorization: settingsDependencies.notificationAuthorization,
                    applicationSettingsOpener: settingsDependencies.applicationSettingsOpener
                )
            )
        }
    }

    func makeDeferredPluginViewModel(item: LibraryItem, openIntent: MediaDetailOpenIntent? = nil) -> DeferredPluginViewModel {
        DeferredPluginViewModel(
            item: item,
            openIntent: openIntent,
            plugins: libraryDependencies.plugins,
            installer: libraryDependencies.installer,
            payloadDecoder: libraryDependencies.payloadDecoder,
            offlineReading: offlineReading,
            coverThumbnails: libraryDependencies.coverThumbnails,
            presentationLogger: presentationLogger
        )
    }

    func makeDeferredPluginView(item: LibraryItem, openIntent: MediaDetailOpenIntent? = nil) -> DeferredPluginView {
        DeferredPluginView(
            session: DeferredPluginSession(viewModel: makeDeferredPluginViewModel(item: item, openIntent: openIntent)),
            viewFactory: self
        )
    }

    /// The detail column for a series selected in the library pane.
    func makeLibraryDetail(_ selection: LibraryDetailSelection) -> DeferredPluginView {
        makeDeferredPluginView(item: selection.item, openIntent: selection.openIntent)
    }

    @ViewBuilder
    func makeDeferredPluginDestination(
        _ destination: DeferredPluginDestination,
        openIntent: MediaDetailOpenIntent? = nil
    ) -> some View {
        switch destination {
        case .manga(let pluginID, let runner, let media):
            makeMangaDetailView(
                runner: runner,
                media: media,
                pluginID: pluginID,
                openIntent: openIntent,
                loader: runner.map { mangaUpdateLoader($0, pluginID: pluginID) }
            )
        case .anime(let pluginID, let runner, let media):
            makeAnimeDetailView(
                runner: runner,
                media: media,
                pluginID: pluginID,
                openIntent: openIntent
            ) { anime, operation in
                let context = networkContexts.context(pluginID: pluginID, operation)
                return try await pluginCall {
                    try await runner.getMediaUpdate(.anime(anime), context: context).expecting(\.anime)
                }
            }
        case .novel(let pluginID, let runner, let media):
            makeNovelDetailView(
                runner: runner,
                media: media,
                pluginID: pluginID,
                openIntent: openIntent,
                loader: runner.map { novelUpdateLoader($0, pluginID: pluginID) }
            )
        }
    }

    /// The host context of one detail export of a source a route holds, under the caller's operation.
    func networkContext(pluginID: String, _ operation: PluginNetworkOperation) -> NetworkOperationContext {
        networkContexts.context(pluginID: pluginID, operation)
    }

    /// Refreshes a series through its installed source. A saved-only destination has no runner, so it
    /// passes no loader and nothing is refreshed.
    private func mangaUpdateLoader(
        _ runner: ItoRunner,
        pluginID: String
    ) -> (Manga, PluginNetworkOperation) async throws -> Manga {
        let contexts = networkContexts
        return { manga, operation in
            let context = contexts.context(pluginID: pluginID, operation)
            return try await pluginCall {
                try await runner.getMediaUpdate(.manga(manga), context: context).expecting(\.manga)
            }
        }
    }

    private func novelUpdateLoader(
        _ runner: ItoRunner,
        pluginID: String
    ) -> (Novel, PluginNetworkOperation) async throws -> Novel {
        let contexts = networkContexts
        return { novel, operation in
            let context = contexts.context(pluginID: pluginID, operation)
            return try await pluginCall {
                try await runner.getMediaUpdate(.novel(novel), context: context).expecting(\.novel)
            }
        }
    }

    func makeBrowseView() -> BrowseView {
        BrowseView(
            viewModel: rootModels.browseViewModel,
            navigator: panes.browse,
            makeRepositoriesView: makeRepositoriesView,
            makeSourceView: makeSourceView
        )
    }

    func makeSourceView(plugin: InstalledPlugin) -> SourceView {
        SourceView(
            viewModel: makeSourceViewModel(plugin: plugin),
            viewFactory: self
        )
    }

    func makeSourceViewModel(plugin: InstalledPlugin) -> SourceViewModel {
        SourceViewModel(
            plugin: plugin,
            runnerProvider: sourceDependencies.runnerProvider,
            pluginStatePublisher: sourceDependencies.pluginStatePublisher,
            fileDeletion: sourceDependencies.fileDeletion,
            messagePresenter: sourceMessagePresenter,
            continueReadingDependencies: sourceDependencies.continueReading
        )
    }

    func makeListingView(destination: SourceListingDestination) -> ListingView {
        ListingView(
            viewModel: makeListingViewModel(destination: destination),
            routeFactory: searchRouteFactory
        )
    }

    func makeListingViewModel(destination: SourceListingDestination) -> ListingViewModel {
        ListingViewModel(destination: destination, runnerProvider: sourceDependencies.runnerProvider)
    }

    func makePluginSettingsView(destination: SourceSettingsDestination) -> PluginSettingsView {
        PluginSettingsView(
            viewModel: makePluginSettingsViewModel(destination: destination)
        )
    }

    func makePluginSettingsViewModel(
        destination: SourceSettingsDestination
    ) -> PluginSettingsViewModel {
        PluginSettingsViewModel(
            plugin: destination.plugin,
            surface: destination.surface,
            runnerProvider: sourceDependencies.runnerProvider,
            settingsStore: sourceDependencies.settingsStore,
            messagePresenter: sourceMessagePresenter,
            completionRecovery: completionRecovery,
            diagnostics: settingsDiagnostics
        )
    }

    func makePluginSettingsSheet(pluginID: String) -> PluginSettingsRecoverySheet {
        PluginSettingsRecoverySheet(
            viewModel: PluginSettingsLoaderViewModel(
                plugin: pluginManager.installedPlugins[pluginID],
                runnerProvider: sourceDependencies.runnerProvider
            ),
            viewFactory: self
        )
    }

    /// The source's website for signing in, or nil when it has none or sign-in isn't available.
    func signInTarget(pluginID: String) -> PluginSignInTarget? {
        signIn.target(pluginID: pluginID)
    }

    /// The sign-in sheet for `target`; nil when sign-in isn't available in this app scope.
    func makePluginSignInSheet(target: PluginSignInTarget) -> PluginSignInSheet? {
        signIn.sheet(for: target)
    }

    func pendingTrust(for pluginID: String) -> PendingTrust? {
        pluginTrust?.pending(pluginID: pluginID)
    }

    /// The sheet shows, and Trust approves, the certificate the source is waiting on now: a
    /// later request may have met a rotated certificate since `request` was captured.
    func trustAction(for request: PendingTrust, retry: @escaping () -> Void) -> TrustCertificateAction {
        let current = pluginTrust?.pending(pluginID: request.pluginID) ?? request
        return TrustCertificateAction(
            request: current,
            sourceName: sourceName(pluginID: current.pluginID),
            confirm: { [pluginTrust, pluginManager, sourceDependencies] in
                guard let pluginTrust, pluginManager.installedPlugins[current.pluginID] != nil else {
                    throw PluginTrustConfirmationError.staleRequest
                }
                try pluginTrust.confirm(current)
                sourceDependencies.runnerProvider.evictSourceRunner(for: current.pluginID)
            },
            onSuccess: retry
        )
    }

    func sourceName(pluginID: String) -> String {
        pluginManager.installedPlugins[pluginID]?.info.name ?? pluginID
    }

    func makeRepositoriesView() -> RepositoriesView {
        RepositoriesView(
            viewModel: RepositoriesViewModel(
                repositoryManager: repositoryManagement.repositoryListManager,
                messagePresenter: repositoryMessagePresenter
            ),
            makeRepoDetailViewModel: makeRepoDetailViewModel
        )
    }

    func makeRepoDetailViewModel(repositoryURL: String) -> RepoDetailViewModel {
        RepoDetailViewModel(
            repositoryURL: repositoryURL,
            repositoryManager: repositoryManagement.repositoryDetailManager,
            pluginManager: pluginManager,
            messagePresenter: repositoryMessagePresenter
        )
    }

    func makeDiscoverView() -> DiscoverView {
        DiscoverView(
            viewModel: rootModels.discoverViewModel,
            viewFactory: self
        )
    }

    func makeDiscoverDetailView(media: DiscoverMedia) -> DiscoverDetailView {
        DiscoverDetailView(
            viewModel: makeDiscoverDetailViewModel(media: media),
            viewFactory: self
        )
    }

    func makeDiscoverDetailViewModel(media: DiscoverMedia) -> DiscoverDetailViewModel {
        let resolver = SourceResolverViewModel(
            media: media,
            repository: discoverDetailDependencies.sourceMappingRepository,
            pluginProvider: discoverDetailDependencies.pluginProvider,
            routeFactory: discoverDetailDependencies.sourceRouteFactory,
            libraryObserver: discoverDetailDependencies.libraryObserver,
            trackerLinker: discoverDetailDependencies.trackerLinker
        )
        return DiscoverDetailViewModel(
            media: media,
            detailService: discoverDetailDependencies.detailService,
            themeService: discoverDetailDependencies.themeService,
            messagePresenter: discoverDetailMessagePresenter,
            pluginProvider: discoverDetailDependencies.pluginProvider,
            sourceResolver: resolver
        )
    }

    func makeSourceDestinationView(
        resolverViewModel: SourceResolverViewModel
    ) -> SourceDestinationHost {
        SourceDestinationHost(resolverViewModel: resolverViewModel, viewFactory: self)
    }

    @ViewBuilder
    func makeMangaDetailView(
        runner: ItoRunner?,
        media: Manga,
        pluginID: String,
        openIntent: MediaDetailOpenIntent? = nil,
        loader: ((Manga, PluginNetworkOperation) async throws -> Manga)?
    ) -> some View {
        if let mediaDetailViewFactory {
            mediaDetailViewFactory.makeMangaView(
                runner: runner,
                media: media,
                pluginID: pluginID,
                loader: loader,
                openIntent: openIntent
            )
        } else {
            Text("Media details are unavailable.")
        }
    }

    @ViewBuilder
    func makeAnimeDetailView(
        runner: ItoRunner,
        media: Anime,
        pluginID: String,
        openIntent: MediaDetailOpenIntent? = nil,
        loader: @escaping (Anime, PluginNetworkOperation) async throws -> Anime
    ) -> some View {
        if let mediaDetailViewFactory {
            mediaDetailViewFactory.makeAnimeView(
                runner: runner,
                media: media,
                pluginID: pluginID,
                loader: loader,
                openIntent: openIntent
            )
        } else {
            Text("Media details are unavailable.")
        }
    }

    @ViewBuilder
    func makeNovelDetailView(
        runner: ItoRunner?,
        media: Novel,
        pluginID: String,
        openIntent: MediaDetailOpenIntent? = nil,
        loader: ((Novel, PluginNetworkOperation) async throws -> Novel)?
    ) -> some View {
        if let mediaDetailViewFactory {
            mediaDetailViewFactory.makeNovelView(
                runner: runner,
                media: media,
                pluginID: pluginID,
                loader: loader,
                openIntent: openIntent
            )
        } else {
            Text("Media details are unavailable.")
        }
    }

    func makeSettingsView() -> SettingsView {
        SettingsView(viewFactory: self, navigator: panes.settings)
    }

    @ViewBuilder
    func makeSettingsDestination(for destination: SettingsDestination) -> some View {
        switch destination {
        case .appearance:
            makeAppearanceSettingsView()
        case .language:
            makeLanguageSettingsView()
        case .library:
            makeLibrarySettingsView()
        case .privacy:
            makePrivacySettingsView()
        case .trackers:
            makeTrackerSettingsView()
        case .backup:
            makeBackupSettingsView()
        case .storage:
            makeStorageSettingsView()
        case .network:
            makeNetworkSettingsView()
        case .debugLogs:
            makeDebugLogView()
        case .player:
            makePlayerSettingsView()
        }
    }

    func makeAppearanceSettingsView() -> AppearanceSettingsView {
        AppearanceSettingsView(viewModel: rootModels.appearanceSettingsViewModel)
    }

    func makeLanguageSettingsView() -> LanguageSettingsView {
        LanguageSettingsView(controller: AppLanguageController.shared)
    }

    func makeLanguageSettingsRowDetail() -> LanguageSettingsRowDetail {
        LanguageSettingsRowDetail(controller: AppLanguageController.shared)
    }

    func makeLibrarySettingsView() -> LibrarySettingsView {
        LibrarySettingsView(viewModel: rootModels.librarySettingsViewModel)
    }

    func makePrivacySettingsView() -> PrivacySettingsView {
        PrivacySettingsView(viewModel: rootModels.privacySettingsViewModel)
    }

    func makeStorageSettingsView() -> StorageSettingsView {
        StorageSettingsView(viewModel: rootModels.storageSettingsViewModel, viewFactory: self)
    }

    @ViewBuilder
    func makePlayerSettingsView() -> some View {
        if let settingsDependencies {
            let credentials = SubtitleCredentialStore()
            PlayerSettingsScreen(
                settingsStore: settingsDependencies.settingsStore,
                keys: credentials,
                cache: Self.makeSubtitleCache(),
                credentials: credentials,
                openSubtitlesVerifier: Self.makeOpenSubtitlesSession(credentials: credentials)
            )
        }
    }

    /// Verifies an optional OpenSubtitles sign-in from Player settings; a user-started request outside playback.
    private static func makeOpenSubtitlesSession(credentials: SubtitleCredentialStore) -> OpenSubtitlesSession {
        OpenSubtitlesSession(credentials: credentials) { request, limit in
            try await PolicyHTTPTransport().boundedData(for: request, limit: limit)
        }
    }

    /// Nil when the cache folder cannot be opened; Player settings then shows the cache as unavailable.
    private static func makeSubtitleCache() -> (any SubtitleCacheStoring)? {
        do {
            return SubtitleFileCache(rootDirectory: try SubtitleFileCache.defaultRootDirectory())
        } catch {
            return nil
        }
    }

    /// The custom download presets editor. Nil when downloads are not composed, so no entry point leads here.
    func makeDownloadPresetsView() -> DownloadPresetsSettingsView? {
        downloadPresets.map { DownloadPresetsSettingsView(store: $0) }
    }

    func makeNetworkSettingsView() -> NetworkSettingsView {
        NetworkSettingsView(viewModel: rootModels.networkSettingsViewModel)
    }

    func makeTrackerSettingsView() -> TrackerSettingsView {
        trackingViewFactory.makeTrackerSettingsView()
    }

    func makeBackupSettingsViewModel() -> BackupSettingsViewModel {
        BackupSettingsViewModel(
            dependencies: backupSettingsDependencies,
            presentationLogger: presentationLogger
        )
    }

    func makeBackupSettingsView() -> BackupSettingsView {
        BackupSettingsView(
            viewModel: makeBackupSettingsViewModel(),
            makeMigrationReportViewModel: { makeMigrationReportViewModel(report: $0) }
        )
    }

    func makeMigrationReportViewModel(report: MigrationReport) -> MigrationReportViewModel {
        MigrationReportViewModel(
            report: report,
            dependencies: migrationReportDependencies,
            presentationLogger: presentationLogger
        )
    }

    func makeDebugLogView() -> DebugLogView {
        DebugLogView(viewModel: rootModels.debugLogViewModel)
    }
}

struct SearchRouteFactory {
    private let mediaDetailViewFactory: MediaDetailViewFactory?

    init(mediaDetailViewFactory: MediaDetailViewFactory? = nil) {
        self.mediaDetailViewFactory = mediaDetailViewFactory
    }

    func route(for destination: SearchDestination) -> SearchDetailRoute {
        switch destination {
        case .manga(let pluginID, let context, let media):
            return .manga(
                pluginID: pluginID,
                runner: context.runner,
                media: media,
                loader: context.loadManga
            )
        case .anime(let pluginID, let context, let media):
            return .anime(
                pluginID: pluginID,
                runner: context.runner,
                media: media,
                loader: context.loadAnime
            )
        case .novel(let pluginID, let context, let media):
            return .novel(
                pluginID: pluginID,
                runner: context.runner,
                media: media,
                loader: context.loadNovel
            )
        }
    }

    func destination(for destination: SearchDestination, openIntent: MediaDetailOpenIntent? = nil) -> some View {
        SearchDestinationHost(
            route: route(for: destination),
            mediaDetailViewFactory: mediaDetailViewFactory,
            openIntent: openIntent
        )
    }
}

enum SearchDetailRoute {
    case manga(
        pluginID: String,
        runner: ItoRunner,
        media: Manga,
        loader: (Manga, PluginNetworkOperation) async throws -> Manga
    )
    case anime(
        pluginID: String,
        runner: ItoRunner,
        media: Anime,
        loader: (Anime, PluginNetworkOperation) async throws -> Anime
    )
    case novel(
        pluginID: String,
        runner: ItoRunner,
        media: Novel,
        loader: (Novel, PluginNetworkOperation) async throws -> Novel
    )
}

private struct SearchDestinationHost: View {
    let route: SearchDetailRoute
    let mediaDetailViewFactory: MediaDetailViewFactory?
    var openIntent: MediaDetailOpenIntent?

    @ViewBuilder
    var body: some View {
        switch route {
        case .manga(let pluginID, let runner, let media, let loader):
            if let mediaDetailViewFactory {
                mediaDetailViewFactory.makeMangaView(
                    runner: runner,
                    media: media,
                    pluginID: pluginID,
                    loader: loader,
                    openIntent: openIntent
                )
            } else {
                Text("Media details are unavailable.")
            }
        case .anime(let pluginID, let runner, let media, let loader):
            if let mediaDetailViewFactory {
                mediaDetailViewFactory.makeAnimeView(
                    runner: runner,
                    media: media,
                    pluginID: pluginID,
                    loader: loader,
                    openIntent: openIntent
                )
            } else {
                Text("Media details are unavailable.")
            }
        case .novel(let pluginID, let runner, let media, let loader):
            if let mediaDetailViewFactory {
                mediaDetailViewFactory.makeNovelView(
                    runner: runner,
                    media: media,
                    pluginID: pluginID,
                    loader: loader,
                    openIntent: openIntent
                )
            } else {
                Text("Media details are unavailable.")
            }
        }
    }
}
