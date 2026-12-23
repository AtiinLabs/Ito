#if DEBUG
import Combine
import Foundation
import GRDB
import OSLog
import ito_runner

struct UITestLaunchConfiguration {
    nonisolated static let resetStorageArgument = "--ui-test-reset-storage"
    nonisolated static let videoPlayerArgument = "--ui-test-video-player"
    nonisolated static let videoFixtureEnvironmentKey = "ITO_UI_TEST_VIDEO_BASE64"
    nonisolated static let videoSecondEpisodeResultEnvironmentKey = "ITO_UI_TEST_VIDEO_SECOND_EPISODE_RESULT"
    /// "auto" or "manual": installs an offline subtitle finder in the video fixture.
    nonisolated static let videoSubtitleFinderEnvironmentKey = "ITO_UI_TEST_VIDEO_SUBTITLE_FINDER"
    nonisolated static let videoFixtureFileName = "video-controls.mp4"
    nonisolated static let videoFixturePluginID = "ui-test-video"
    nonisolated static let videoFixtureAnimeKey = "ui-test-video-anime"
    nonisolated static let videoFixtureEpisodeKey = "ui-test-video-episode"
    nonisolated static let videoFixtureTitle = "Video Controls Fixture"
    nonisolated static let videoFixtureQuality = "Local H.264 fixture"
    nonisolated static let backupWipeArgument = "--ui-test-backup-wipe"
    nonisolated static let repositoryDeepLinkArgument = "--ui-test-repository-deep-link"
    /// Seeds a second series with a rule whose new chapter waits for a decision, so a UI test can open its review.
    nonisolated static let automaticDownloadsArgument = "--ui-test-automatic-downloads"
    /// Runs the first-run onboarding in a fixture build, with the default repository answered by local fixtures.
    nonisolated static let onboardingArgument = "--ui-test-onboarding"
    nonisolated static let repositoryURLString = "https://repository.ui-test.invalid/fixture"
    nonisolated static let fixtureDirectoryName = "UITestFixtures"
    nonisolated static let productionDatabaseDirectoryName = "Database"
    nonisolated static let fixtureDatabaseDirectoryName = "Database"
    nonisolated static let fixturePluginsDirectoryName = "Plugins"
    nonisolated static let fixtureDefaultsSuiteName = "moe.itoapp.ito.ui-tests"
    nonisolated static let fixtureTrackerKeychainService =
        "moe.itoapp.ito.ui-tests.tracker.oauth-token"
    nonisolated static let fixturePluginSecretKeychainService =
        "moe.itoapp.ito.ui-tests.plugin-secret"
    nonisolated static let fixturePluginCookieKeychainService =
        "moe.itoapp.ito.ui-tests.plugin-cookies"
    nonisolated static let fixturePluginTokenKeychainService =
        "moe.itoapp.ito.ui-tests.plugin-tokens"
    nonisolated static let fixturePluginTrustKeychainService =
        "moe.itoapp.ito.ui-tests.plugin-tls-trust"
    nonisolated static let fixtureSubtitleCredentialKeychainService =
        "moe.itoapp.ito.ui-tests.subtitles.credential"

    let resetsStorage: Bool
    let repositoryDeepLinkEnabled: Bool
    let backupWipeEnabled: Bool
    let automaticDownloadsEnabled: Bool
    var videoPlayerEnabled = false
    /// Keeps first-run onboarding on. Fixture builds otherwise complete it before the first render.
    var onboardingEnabled = false

    static var current: Self {
        let arguments = ProcessInfo.processInfo.arguments
        return Self(
            resetsStorage: arguments.contains(resetStorageArgument),
            repositoryDeepLinkEnabled: arguments.contains(repositoryDeepLinkArgument),
            backupWipeEnabled: arguments.contains(backupWipeArgument),
            automaticDownloadsEnabled: arguments.contains(automaticDownloadsArgument),
            videoPlayerEnabled: arguments.contains(resetStorageArgument)
                && arguments.contains(videoPlayerArgument),
            onboardingEnabled: arguments.contains(onboardingArgument)
        )
    }

    var isEnabled: Bool {
        resetsStorage || repositoryDeepLinkEnabled || backupWipeEnabled || automaticDownloadsEnabled
            || videoPlayerEnabled || onboardingEnabled
    }

    nonisolated static func fixtureRootURL(fileManager: FileManager = .default) throws -> URL {
        let appSupportURL = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return appSupportURL.appendingPathComponent(fixtureDirectoryName, isDirectory: true)
    }

    static var repositoryDeepLink: URL {
        var components = URLComponents()
        components.scheme = "ito"
        components.host = "repo"
        components.path = "/add"
        components.queryItems = [
            URLQueryItem(name: "url", value: repositoryURLString)
        ]
        return components.url!
    }

    /// Installs the bundled local source used by settings and search UI tests into isolated storage.
    nonisolated static func installPluginFixture(in directory: URL) throws {
        guard let encoded = ProcessInfo.processInfo.environment["ITO_UI_TEST_PLUGIN_BASE64"] else { return }
        guard let data = Data(base64Encoded: encoded) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent("rich-settings.ito"), options: .atomic)
    }

    nonisolated static func repositoryIndexData(for url: URL) throws -> Data {
        switch url.absoluteString {
        case "\(repositoryURLString)/index.json":
            return indexData(
                repositoryURL: repositoryURLString,
                packages: [archivedPackage, availablePackage(), olderVersionPackage]
            )
        case "\(RepoManager.defaultRepositoryURL)/index.json":
            // What the onboarding's Choose a Plugin step lists: the archived entry is hidden, one visible
            // package publishes a summary and the other falls back to its kind label.
            return indexData(
                repositoryURL: RepoManager.defaultRepositoryURL,
                packages: [
                    archivedPackage,
                    availablePackage(summary: "Read and watch from your own server."),
                    """
                    {
                      "id": "ui.test.second",
                      "name": "Second Fixture",
                      "version": "1.0.0",
                      "min_app_version": "1.0.0",
                      "download_url": "second.ito",
                      "sha256": "",
                      "type": "manga",
                      "archived": false
                    }
                    """
                ]
            )
        default:
            throw URLError(.unsupportedURL)
        }
    }

    private nonisolated static let archivedPackage = """
        {
          "id": "ui.test.archived",
          "name": "Archived Fixture",
          "version": "1.0.0",
          "min_app_version": "1.0.0",
          "download_url": "archived.ito",
          "sha256": "",
          "type": "anime",
          "archived": true,
          "archived_reason": "The website is no longer available."
        }
        """

    /// The newest version needs a far newer Ito than any test build, so the repository serves the older one.
    private nonisolated static let olderVersionPackage = """
        {
          "id": "ui.test.older",
          "name": "Older Fixture",
          "version": "99.0.0",
          "min_app_version": "99.0.0",
          "download_url": "older-99.ito",
          "sha256": "",
          "type": "manga",
          "archived": false,
          "versions": [
            {"version": "99.0.0", "min_app_version": "99.0.0", "download_url": "older-99.ito", "sha256": ""},
            {"version": "1.0.0", "min_app_version": "1.0.0", "download_url": "older-1.ito", "sha256": ""}
          ]
        }
        """

    private nonisolated static func availablePackage(summary: String? = nil) -> String {
        let summaryField = summary.map { "\n  \"summary\": \"\($0)\"," } ?? ""
        return """
            {\(summaryField)
              "id": "ui.test.available",
              "name": "Available Fixture",
              "version": "1.0.0",
              "min_app_version": "1.0.0",
              "download_url": "available.ito",
              "sha256": "",
              "type": "anime",
              "archived": false
            }
            """
    }

    private nonisolated static func indexData(repositoryURL: String, packages: [String]) -> Data {
        Data(
            """
            {
              "repo_name": "UI Test Repository",
              "repo_url": "\(repositoryURL)",
              "description": "Disposable local UI test fixture",
              "packages": [\(packages.joined(separator: ","))]
            }
            """.utf8
        )
    }
}

/// Decides first-run onboarding for a fixture build. UI tests start with no onboarding unless a test asks for it,
/// so the suites written before it existed still begin on the Library. A requested onboarding is left as the
/// database found it (`notStarted` on a reset, wherever an earlier launch got to otherwise) and gets the default
/// repository row first-run setup would have added, with no index: Choose a Plugin fetches it from the fixtures.
nonisolated struct UITestOnboardingBootstrapExtension: DurableStateBootstrapExtension {
    let forced: Bool

    func prepare(dbPool: DatabasePool) async throws {
        guard forced else {
            try await OnboardingStateStore(dbPool: dbPool).record(.completed)
            return
        }
        let repositoryURL = RepoManager.defaultRepositoryURL
        try await dbPool.write { db in
            try db.execute(
                sql: "INSERT OR IGNORE INTO repository (url, lastFetched, indexPayload) VALUES (?, NULL, NULL)",
                arguments: [repositoryURL]
            )
        }
    }
}

@MainActor
final class UITestLaunchFixtureCoordinator: ObservableObject {
    enum BackupFixtureState: String {
        case unavailable = "Backup fixture unavailable"
        case preparing = "Preparing backup fixture"
        case itemPresent = "Fixture item present"
        case itemRemoved = "Fixture item removed"
        case failed = "Backup fixture failed"
    }

    static let shared = UITestLaunchFixtureCoordinator()
    nonisolated static let backupFixtureItemID = "ui-test-backup-fixture-item"

    @Published private(set) var backupURL: URL?
    @Published private(set) var backupFixtureState: BackupFixtureState = .unavailable

    private var hasPrepared = false

    private init() {}

    func prepareIfNeeded(
        appScope: AppScope,
        backupManager: BackupManager,
        libraryManager: LibraryManager
    ) async {
        let configuration = UITestLaunchConfiguration.current
        guard configuration.isEnabled, !hasPrepared else { return }
        hasPrepared = true

        if configuration.repositoryDeepLinkEnabled {
            appScope.router.handleRepositoryDeepLink(UITestLaunchConfiguration.repositoryDeepLink)
        }

        if configuration.automaticDownloadsEnabled, let automatic = appScope.dependencies.automaticDownloads as? AutomaticDownloads {
            do {
                try await automatic.seedUITestAttentionFixture()
            } catch {
                AppLogger.general.error("The automatic downloads UI test fixture could not be seeded")
            }
        }

        if configuration.backupWipeEnabled {
            await prepareBackupFixture(
                backupManager: backupManager,
                libraryManager: libraryManager
            )
        }
    }

    func redeliverRepositoryDeepLink(using router: AppRouter) {
        guard UITestLaunchConfiguration.current.repositoryDeepLinkEnabled else { return }
        router.handleRepositoryDeepLink(UITestLaunchConfiguration.repositoryDeepLink)
    }

    func refreshBackupFixtureState() async {
        guard UITestLaunchConfiguration.current.backupWipeEnabled else { return }
        do {
            let exists = try await AppDatabase.shared.dbPool.read { database in
                try LibraryItem.fetchOne(
                    database,
                    key: Self.backupFixtureItemID
                ) != nil
            }
            backupFixtureState = exists ? .itemPresent : .itemRemoved
        } catch {
            backupFixtureState = .failed
        }
    }

    private func prepareBackupFixture(
        backupManager: BackupManager,
        libraryManager: LibraryManager
    ) async {
        backupFixtureState = .preparing
        do {
            // The v9 migration guarantees the system list.
            let categoryID = try await AppDatabase.shared.dbPool.read { database in
                try String.fetchOne(
                    database,
                    sql: "SELECT id FROM libraryCategory WHERE isSystemCategory = 1"
                )
            }
            guard let categoryID else {
                backupFixtureState = .failed
                return
            }
            let backupURL = try await backupManager.createBackupFile()
            try await AppDatabase.shared.dbPool.write { database in
                let item = LibraryItem(
                    id: Self.backupFixtureItemID,
                    title: "Disposable Backup Fixture",
                    coverUrl: nil,
                    pluginId: "ui-test-plugin",
                    isAnime: false,
                    pluginType: .manga,
                    rawPayload: Data(),
                    anilistId: nil
                )
                try item.insert(database)
                try ItemCategoryLink(itemId: item.id, categoryId: categoryID)
                    .insert(database)
            }
            try await libraryManager.reload()
            self.backupURL = backupURL
            backupFixtureState = .itemPresent
        } catch {
            backupFixtureState = .failed
        }
    }
}

@MainActor
enum VideoPlayerUITestFixture {
    static func prepare() throws -> URL {
        guard UITestLaunchConfiguration.current.videoPlayerEnabled,
              let encodedClip = ProcessInfo.processInfo.environment[
                UITestLaunchConfiguration.videoFixtureEnvironmentKey
              ],
              let clip = Data(base64Encoded: encodedClip) else {
            throw CocoaError(.fileReadCorruptFile)
        }

        let rootURL = try UITestLaunchConfiguration.fixtureRootURL()
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let clipURL = rootURL.appendingPathComponent(
            UITestLaunchConfiguration.videoFixtureFileName,
            isDirectory: false
        )
        try clip.write(to: clipURL, options: .atomic)
        return clipURL
    }

    static func playerView(url: URL) -> VideoPlayerView {
        let episode = Anime.Episode(
            key: UITestLaunchConfiguration.videoFixtureEpisodeKey,
            title: UITestLaunchConfiguration.videoFixtureTitle,
            episode: 1
        )
        let nextEpisode = Anime.Episode(key: "ui-test-episode-2", title: "Episode 2", episode: 2)
        let anime = Anime(
            key: UITestLaunchConfiguration.videoFixtureAnimeKey,
            title: UITestLaunchConfiguration.videoFixtureTitle,
            episodes: [episode, nextEpisode]
        )
        var dependencies = PreparedVideoPlayerDependencies.unavailable(
            makePlaybackCoordinator: { AVPlayerVideoPlaybackCoordinator() }
        )
        let preferences = LocalVideoSubtitlePreferences()
        dependencies.subtitleAppearanceUpdates = preferences.$rawValue.eraseToAnyPublisher()
        dependencies.saveSubtitleAppearance = { preferences.rawValue = $0 }
        if let mode = ProcessInfo.processInfo.environment[UITestLaunchConfiguration.videoSubtitleFinderEnvironmentKey] {
            LocalSubtitleFinder.install(into: &dependencies, automatic: mode == "auto")
        }
        let viewModel = VideoPlayerViewModel(
            streamLoader: LocalVideoStreamLoader(
                url: url,
                secondEpisodeResult: ProcessInfo.processInfo.environment[
                    UITestLaunchConfiguration.videoSecondEpisodeResultEnvironmentKey
                ]
            ),
            pluginID: UITestLaunchConfiguration.videoFixturePluginID,
            anime: anime,
            episode: episode,
            dependencies: dependencies,
            aniSkip: LocalAniSkipLoader(),
            malID: 1
        )
        return VideoPlayerView(viewModel: viewModel)
    }
}

@MainActor
private final class LocalVideoSubtitlePreferences {
    @Published var rawValue = ""
}

@MainActor
private final class LocalVideoStreamLoader: VideoStreamLoading {
    private let url: URL
    private let secondEpisodeResult: String?

    init(url: URL, secondEpisodeResult: String?) {
        self.url = url
        self.secondEpisodeResult = secondEpisodeResult
    }

    func videos(
        for anime: Anime,
        episode: Anime.Episode,
        operation: PluginNetworkOperation
    ) async throws -> [Anime.Video] {
        _ = anime
        if episode.key == "ui-test-episode-2" {
            if secondEpisodeResult == "empty" { return [] }
            if secondEpisodeResult == "error" { throw CocoaError(.fileReadUnknown) }
        }
        _ = operation
        return [Anime.Video(url: url.absoluteString, quality: UITestLaunchConfiguration.videoFixtureQuality)]
    }
}

private nonisolated struct LocalAniSkipLoader: AniSkipLoading {
    func segments(for episode: AniSkipEpisode, duration: Double) async throws -> [AniSkipSegment] {
        [
            AniSkipSegment(kind: .intro, start: 0, end: 4),
            AniSkipSegment(kind: .outro, start: 10, end: 12)
        ]
    }
}

/// Offline subtitle finder for UI tests: canned results, a real SRT payload, no network.
private nonisolated struct LocalSubtitleFinder: SubtitleFinding {
    @MainActor
    static func install(into dependencies: inout PreparedVideoPlayerDependencies, automatic: Bool) {
        dependencies.subtitleFinder = LocalSubtitleFinder()
        dependencies.subtitleProviderConfigured = { true }
        dependencies.subtitleFinderPreferences = {
            SubtitleFinderPreferences(autoFindMode: automatic ? .always : .off, languages: [.english], allowTitleMatching: true)
        }
        dependencies.subtitleSeriesResolver = SubtitleSeriesResolver(
            savedChoice: { _ in nil },
            trackerAniList: { _ in nil },
            trackerMAL: { _ in nil },
            malToAniList: { _ in nil },
            bangumiMAL: { _ in .none },
            titleMatch: { _ in .none }
        )
        dependencies.subtitleSeriesSearch = { _ in
            [
                AniListSeriesCandidate(
                    aniListID: 1, title: "Video Controls Fixture", romajiTitle: "Video Controls Fixture",
                    englishTitle: nil, year: 2024, format: .tv, episodeCount: 12, coverURL: nil
                ),
                AniListSeriesCandidate(
                    aniListID: 2, title: "Video Controls Fixture Season 2", romajiTitle: nil,
                    englishTitle: nil, year: 2025, format: .tv, episodeCount: 12, coverURL: nil
                )
            ]
        }
    }

    func search(_ request: SubtitleSearchRequest) async -> [SubtitleProviderOutcome] {
        [
            .candidates(.openSubtitlesStremio, [
                Self.candidate("en-1", "Video.Controls.Fixture.S01E01.WEB.en.srt", .english),
                Self.candidate("es-1", "Video.Controls.Fixture.S01E01.WEB.es.srt", SubtitleLanguage(code: "es"))
            ]),
            .skipped(.jimaku, .needsKey),
            .skipped(.subdl, .needsKey)
        ]
    }

    func download(_ candidate: SubtitleCandidate) async throws -> SubtitlePayload {
        let text = "1\n00:00:00,500 --> 00:00:06,000\nFound subtitles are showing.\n\n"
            + "2\n00:00:06,500 --> 00:00:12,500\nThis line comes from the offline finder.\n"
        return SubtitlePayload(candidate: candidate, bytes: Data(text.utf8))
    }

    private static func candidate(_ id: String, _ name: String, _ language: SubtitleLanguage) -> SubtitleCandidate {
        var candidate = SubtitleCandidate(
            id: SubtitleCandidateID(provider: .openSubtitlesStremio, value: id),
            provider: .openSubtitlesStremio,
            displayName: name,
            language: language,
            languageEvidence: .provider,
            format: .srt,
            episode: .exact,
            flags: [],
            downloadCount: 1200,
            fetch: .providerFile(id: id),
            providerScore: nil
        )
        candidate.featureTitle = UITestLaunchConfiguration.videoFixtureTitle
        return candidate
    }
}
#endif
