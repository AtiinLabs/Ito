import Combine
import Foundation
import ito_runner

struct LibraryRootSnapshot: Equatable {
    let items: [LibraryItem]
    let categories: [LibraryCategory]
    let links: [ItemCategoryLink]
    let isLoading: Bool
}

@MainActor
protocol LibraryRootServing: AnyObject {
    var rootSnapshot: LibraryRootSnapshot { get }
    var rootSnapshotPublisher: AnyPublisher<LibraryRootSnapshot, Never> { get }

    func removeItem(itemID: String, pluginID: String, mediaKind: MediaKind) async throws
}

extension LibraryManager: LibraryRootServing {
    var rootSnapshot: LibraryRootSnapshot {
        LibraryRootSnapshot(
            items: items,
            categories: categories,
            links: links,
            isLoading: isLoading
        )
    }

    var rootSnapshotPublisher: AnyPublisher<LibraryRootSnapshot, Never> {
        Publishers.CombineLatest(
            Publishers.CombineLatest3($items, $categories, $links),
            $isLoading
        )
        .map { values, isLoading in
            LibraryRootSnapshot(
                items: values.0,
                categories: values.1,
                links: values.2,
                isLoading: isLoading
            )
        }
        .eraseToAnyPublisher()
    }

    func removeItem(itemID: String, pluginID: String, mediaKind: MediaKind) async throws {
        try await removeItemDurably(itemID: itemID, pluginId: pluginID, mediaKind: mediaKind)
    }
}

/// What the Library shows about downloads, read from the whole inventory and queue at once.
nonisolated struct LibraryDownloadSummary: Equatable, Sendable {
    /// Verified, readable editions per series. Damaged and queued chapters are not counted, and a series
    /// with none is absent.
    let savedCounts: [MediaIdentity: Int]
    /// Every series that holds a copy of any state, or a queue entry. Removing such a series from the Library
    /// leaves something behind to decide about.
    let mediaWithDownloads: Set<MediaIdentity>
    /// The state of every chapter the inventory or the queue holds, without progress, so it changes only when
    /// those tables do. It is the same derivation the Downloads screen uses.
    let chapterStates: [MediaIdentity: [String: ChapterDownloadState]]

    static let empty = Self(savedCounts: [:], mediaWithDownloads: [], chapterStates: [:])

    init(
        savedCounts: [MediaIdentity: Int],
        mediaWithDownloads: Set<MediaIdentity>,
        chapterStates: [MediaIdentity: [String: ChapterDownloadState]]
    ) {
        self.savedCounts = savedCounts
        self.mediaWithDownloads = mediaWithDownloads
        self.chapterStates = chapterStates
    }

    init(copies: [DownloadedChapterRecord], jobs: [DownloadJobRecord]) {
        var counts: [MediaIdentity: Int] = [:]
        var held: Set<MediaIdentity> = []
        for copy in copies {
            let media = MediaIdentity(pluginId: copy.pluginId, canonicalMediaId: copy.canonicalMediaId, mediaKind: copy.mediaKind)
            held.insert(media)
            if copy.state == .verified { counts[media, default: 0] += 1 }
        }
        for job in jobs {
            held.insert(MediaIdentity(pluginId: job.pluginId, canonicalMediaId: job.canonicalMediaId, mediaKind: job.mediaKind))
        }
        self.init(
            savedCounts: counts,
            mediaWithDownloads: held,
            chapterStates: DownloadCenter.states(copies: copies, jobs: jobs, progress: [:])
        )
    }

    func savedCount(for media: MediaIdentity) -> Int {
        savedCounts[media] ?? 0
    }

    func chapterStates(for media: MediaIdentity) -> [String: ChapterDownloadState] {
        self.chapterStates[media] ?? [:]
    }
}

@MainActor
protocol LibraryDownloadServing: AnyObject {
    var downloadSummary: LibraryDownloadSummary { get }
    var downloadSummaryPublisher: AnyPublisher<LibraryDownloadSummary, Never> { get }
    /// Whether the saved-chapter inventory can be read on this build. Without it the Library offers no saved-chapter
    /// filter, because an empty inventory would read as "no saved chapters".
    var isInventoryAvailable: Bool { get }

    /// Deletes every saved chapter and queue entry of one series and records the deletion as deliberate.
    /// Throws when the downloads could not be deleted.
    func deleteDownloads(of media: MediaIdentity) async throws
}

extension DownloadCenter: LibraryDownloadServing {
    var downloadSummary: LibraryDownloadSummary { librarySummary }
    var isInventoryAvailable: Bool { true }

    var downloadSummaryPublisher: AnyPublisher<LibraryDownloadSummary, Never> {
        $librarySummary.eraseToAnyPublisher()
    }

    func deleteDownloads(of media: MediaIdentity) async throws {
        try await deleteMedia(media, suppress: true)
    }
}

private enum UnavailableLibraryDownloadsError: Error {
    case unavailable
}

/// Used when the offline store is unavailable: no counts, so no card shows one.
@MainActor
final class UnavailableLibraryDownloads: LibraryDownloadServing {
    var downloadSummary: LibraryDownloadSummary { .empty }
    var isInventoryAvailable: Bool { false }

    var downloadSummaryPublisher: AnyPublisher<LibraryDownloadSummary, Never> {
        Just(.empty).eraseToAnyPublisher()
    }

    func deleteDownloads(of media: MediaIdentity) async throws {
        _ = media
        throw UnavailableLibraryDownloadsError.unavailable
    }
}

/// The proof observation: the saved-details and edition-policy rows, read on their own.
@MainActor
protocol LibraryOfflineProofServing: AnyObject {
    var offlineProofSnapshot: LibraryOfflineProofSnapshot { get }
    var offlineProofSnapshotPublisher: AnyPublisher<LibraryOfflineProofSnapshot, Never> { get }
}

extension LibraryManager: LibraryOfflineProofServing {
    var offlineProofSnapshotPublisher: AnyPublisher<LibraryOfflineProofSnapshot, Never> {
        $offlineProofSnapshot.eraseToAnyPublisher()
    }
}

/// Used when the proof observation is not wired: no entire-series claim anywhere.
@MainActor
final class UnavailableLibraryOfflineProofs: LibraryOfflineProofServing {
    var offlineProofSnapshot: LibraryOfflineProofSnapshot { .unavailable }

    var offlineProofSnapshotPublisher: AnyPublisher<LibraryOfflineProofSnapshot, Never> {
        Just(.unavailable).eraseToAnyPublisher()
    }
}

@MainActor
protocol LibraryLayoutPersisting: AnyObject {
    var storedLibraryLayoutStyle: Int { get }
    var storedLibraryLayoutStylePublisher: AnyPublisher<Int, Never> { get }

    func persistLibraryLayoutStyle(_ rawValue: Int) async throws
}

extension AppSettingsStore: LibraryLayoutPersisting {
    var storedLibraryLayoutStyle: Int { libraryLayoutStyle }

    var storedLibraryLayoutStylePublisher: AnyPublisher<Int, Never> {
        $libraryLayoutStyle.eraseToAnyPublisher()
    }

    func persistLibraryLayoutStyle(_ rawValue: Int) async throws {
        try await set(rawValue, for: AppPreferenceCatalog.libraryLayoutStyle)
    }
}

/// The Library's saved order, stored as `LibrarySort.rawValue`.
@MainActor
protocol LibrarySortPersisting: AnyObject {
    var storedLibrarySort: String { get }
    var storedLibrarySortPublisher: AnyPublisher<String, Never> { get }

    func persistLibrarySort(_ rawValue: String) async throws
}

extension AppSettingsStore: LibrarySortPersisting {
    var storedLibrarySort: String { librarySort }

    var storedLibrarySortPublisher: AnyPublisher<String, Never> {
        $librarySort.eraseToAnyPublisher()
    }

    func persistLibrarySort(_ rawValue: String) async throws {
        try await set(rawValue, for: AppPreferenceCatalog.librarySort)
    }
}

/// Keeps the order for this session only: nothing is saved without the composition root's settings store.
@MainActor
final class UnavailableLibrarySortPreference: LibrarySortPersisting {
    let storedLibrarySort = LibrarySort.default.rawValue

    var storedLibrarySortPublisher: AnyPublisher<String, Never> {
        Just(storedLibrarySort).eraseToAnyPublisher()
    }

    func persistLibrarySort(_ rawValue: String) async throws {}
}

/// No series counts as tracked without the composition root's tracker manager.
@MainActor
final class UnavailableLibraryTrackerLinks: HistorySeriesLinking {
    var trackerLinksPublisher: AnyPublisher<[MediaIdentity: [String: String]], Never> {
        Just([:]).eraseToAnyPublisher()
    }
}

/// Volatile presentation state: a source can fail some series while others still update.
struct LibraryUpdateFailure: Identifiable, Equatable, Sendable {
    let pluginID: String
    let reason: String
    let needsSettings: Bool
    /// The source needs a sign-in on its website.
    let needsLogin: Bool
    /// An untrusted certificate waiting for user confirmation, if any.
    let pendingTrust: PendingTrust?

    init(pluginID: String, reason: String, needsSettings: Bool, needsLogin: Bool = false, pendingTrust: PendingTrust? = nil) {
        self.pluginID = pluginID
        self.reason = reason
        self.needsSettings = needsSettings
        self.needsLogin = needsLogin
        self.pendingTrust = pendingTrust
    }

    var isActionable: Bool { needsSettings || needsLogin || pendingTrust != nil }

    var id: String { pluginID }
}

struct LibraryUpdateSnapshot: Equatable {
    let isRefreshing: Bool
    let current: Int
    let total: Int
    let badgeCounts: [MediaIdentity: Int]
    var sourceFailures: [LibraryUpdateFailure] = []

    func badgeCount(for media: MediaIdentity) -> Int {
        max(0, badgeCounts[media] ?? 0)
    }
}

@MainActor
protocol LibraryUpdateServing: AnyObject {
    var libraryUpdateSnapshot: LibraryUpdateSnapshot { get }
    var libraryUpdateSnapshotPublisher: AnyPublisher<LibraryUpdateSnapshot, Never> { get }

    func checkLibraryForUpdates() async throws
    func clearLibraryBadge(for media: MediaIdentity) async throws
}

extension UpdateManager: LibraryUpdateServing {
    var libraryUpdateSnapshot: LibraryUpdateSnapshot {
        LibraryUpdateSnapshot(
            isRefreshing: isRefreshing,
            current: itemsCheckedCurrentRun,
            total: totalItemsToCheck,
            badgeCounts: libraryBadgeCountsSnapshot,
            sourceFailures: sourceFailures
        )
    }

    var libraryUpdateSnapshotPublisher: AnyPublisher<LibraryUpdateSnapshot, Never> {
        Publishers.CombineLatest3(
            Publishers.CombineLatest3($isRefreshing, $itemsCheckedCurrentRun, $totalItemsToCheck),
            libraryBadgeCountsPublisher,
            $sourceFailures
        )
        .map { values, badgeCounts, sourceFailures in
            LibraryUpdateSnapshot(
                isRefreshing: values.0,
                current: values.1,
                total: values.2,
                badgeCounts: badgeCounts,
                sourceFailures: sourceFailures
            )
        }
        .eraseToAnyPublisher()
    }

    func checkLibraryForUpdates() async throws {
        try await checkForUpdates()
    }

    func clearLibraryBadge(for media: MediaIdentity) async throws {
        try await clearBadge(for: media)
    }
}

struct LibraryExportArtifact {
    let document: BackupDocument
    let defaultFilename: String
    /// Chapter bookmarks and category mappings the backup left out because their keys are too long.
    var omittedPluginSyncRows = 0
}

@MainActor
protocol LibraryExportServing: AnyObject {
    func generateLibraryExport() async throws -> LibraryExportArtifact
}

extension BackupManager: LibraryExportServing {
    func generateLibraryExport() async throws -> LibraryExportArtifact {
        let fileURL = try await createBackupFile()
        return LibraryExportArtifact(
            document: BackupDocument(url: fileURL),
            defaultFilename: fileURL.lastPathComponent,
            omittedPluginSyncRows: lastExportReport?.omittedPluginSyncRowCount ?? 0
        )
    }
}

@MainActor
protocol LibraryDiscordPresenting: AnyObject {
    func presentLibrary(categoryName: String?)
}

extension DiscordRPCManager: LibraryDiscordPresenting {
    func presentLibrary(categoryName: String?) {
        updateLibraryStatus(categoryName: categoryName)
    }
}

@MainActor
protocol LibraryPluginServing: AnyObject {
    var libraryPluginSnapshot: LibraryPluginSnapshot { get }
    var libraryPluginSnapshotPublisher: AnyPublisher<LibraryPluginSnapshot, Never> { get }

    func libraryRunner(
        for plugin: LibraryInstalledPluginIdentity,
        publicationRevision: UInt64
    ) async throws -> ItoRunner
}

struct LibraryInstalledPluginIdentity: Equatable {
    let id: String
    /// The source's display name, shown by the Library's source filter.
    let name: String
    let version: String
    let supportedKinds: Set<MediaKind>
    let fileIdentity: URL
}

struct LibraryPluginSnapshot: Equatable {
    let publicationRevision: UInt64
    let plugins: [String: LibraryInstalledPluginIdentity]
}

private enum LibraryPluginBoundaryError: Error {
    case authorityChanged
}

extension PluginManager: LibraryPluginServing {
    var libraryPluginSnapshot: LibraryPluginSnapshot {
        LibraryPluginSnapshot(
            publicationRevision: installedPluginsPublicationRevision,
            plugins: installedPlugins.mapValues(Self.libraryIdentity)
        )
    }

    var libraryPluginSnapshotPublisher: AnyPublisher<LibraryPluginSnapshot, Never> {
        $installedPluginsPublicationRevision
            .map { [weak self] publicationRevision in
                LibraryPluginSnapshot(
                    publicationRevision: publicationRevision,
                    plugins: self?.installedPlugins.mapValues(Self.libraryIdentity) ?? [:]
                )
            }
            .eraseToAnyPublisher()
    }

    func libraryRunner(
        for plugin: LibraryInstalledPluginIdentity,
        publicationRevision: UInt64
    ) async throws -> ItoRunner {
        guard libraryPluginSnapshot.publicationRevision == publicationRevision,
              libraryPluginSnapshot.plugins[plugin.id] == plugin else {
            throw LibraryPluginBoundaryError.authorityChanged
        }
        let runner = try await getRunner(for: plugin.id)
        guard libraryPluginSnapshot.publicationRevision == publicationRevision,
              libraryPluginSnapshot.plugins[plugin.id] == plugin else {
            throw LibraryPluginBoundaryError.authorityChanged
        }
        return runner
    }

    private static func libraryIdentity(
        _ plugin: InstalledPlugin
    ) -> LibraryInstalledPluginIdentity {
        LibraryInstalledPluginIdentity(
            id: plugin.id,
            name: plugin.info.name,
            version: plugin.info.version,
            supportedKinds: Set(plugin.info.supportedKinds),
            fileIdentity: plugin.url.standardizedFileURL
        )
    }
}

struct DeferredPluginPackageCandidate: Equatable {
    let package: RepoPackage
    let repositoryURL: String
    /// Why the package can't run here, or nil when it can.
    let incompatibility: PluginIncompatibility?

    var supportedKinds: [MediaKind] { package.supportedKinds }
}

extension DeferredPluginPackageCandidate {
    /// The candidate to offer for a plugin several repositories list, by the ranking every install surface shares:
    /// declared-compatible listings first, then listings with an unknown ABI, then refused ones; within a tier the newer
    /// version, then the earlier repository. A refused candidate is offered only when nothing else is listed, so the
    /// screen never reports "no compatible update" while another listing could run.
    static func preferred(among candidates: [DeferredPluginPackageCandidate]) -> DeferredPluginPackageCandidate? {
        RepositoryListingRanking.preferredIndex(
            among: candidates.map { (package: $0.package, refusal: $0.incompatibility) }
        ).map { candidates[$0] }
    }
}

@MainActor
protocol DeferredPluginInstalling: AnyObject {
    func findPackage(forExactPluginID pluginID: String) async throws
        -> DeferredPluginPackageCandidate?
    func install(_ candidate: DeferredPluginPackageCandidate) async throws
}

extension RepoManager: DeferredPluginInstalling {
    func findPackage(forExactPluginID pluginID: String) async throws
        -> DeferredPluginPackageCandidate? {
        try await refreshAllReportingFailures()

        let candidates = repositories.compactMap { repository -> DeferredPluginPackageCandidate? in
            guard let package = repository.index?.packages.first(where: {
                $0.id == pluginID && !$0.isArchived
            }) else {
                return nil
            }
            return DeferredPluginPackageCandidate(
                package: package,
                repositoryURL: repository.url,
                incompatibility: compatibilityRefusal(for: package)
            )
        }
        return DeferredPluginPackageCandidate.preferred(among: candidates)
    }

    func install(_ candidate: DeferredPluginPackageCandidate) async throws {
        try await installPackage(
            candidate.package,
            repositoryUrl: candidate.repositoryURL
        )
    }
}

enum DeferredPluginMedia {
    case manga(Manga)
    case anime(Anime)
    case novel(Novel)
}

protocol DeferredPluginPayloadDecoding {
    func decode(_ item: LibraryItem) async throws -> DeferredPluginMedia
}

private enum DeferredPluginPayloadError: Error {
    case inconsistentMediaType
}

struct JSONDeferredPluginPayloadDecoder: DeferredPluginPayloadDecoding {
    func decode(_ item: LibraryItem) async throws -> DeferredPluginMedia {
        if let pluginType = item.pluginType,
           (pluginType == .anime) != item.isAnime {
            throw DeferredPluginPayloadError.inconsistentMediaType
        }
        let object = try JSONSerialization.jsonObject(with: item.rawPayload)
        guard let payload = object as? [String: Any] else {
            throw DeferredPluginPayloadError.inconsistentMediaType
        }
        switch item.effectiveType {
        case .manga:
            guard payload["viewer"] != nil else {
                throw DeferredPluginPayloadError.inconsistentMediaType
            }
            return .manga(try JSONDecoder().decode(Manga.self, from: item.rawPayload))
        case .anime:
            guard payload["viewer"] == nil else {
                throw DeferredPluginPayloadError.inconsistentMediaType
            }
            return .anime(try JSONDecoder().decode(Anime.self, from: item.rawPayload))
        case .novel:
            guard payload["viewer"] == nil else {
                throw DeferredPluginPayloadError.inconsistentMediaType
            }
            return .novel(try JSONDecoder().decode(Novel.self, from: item.rawPayload))
        }
    }
}

enum LibraryMessage: Equatable {
    case layoutPersistenceFailed
    /// The chosen order could not be saved; the Library returned to the saved order.
    case sortPersistenceFailed
    case itemRemovalFailed
    /// The series left the Library, but its downloads could not be deleted.
    case downloadsNotDeleted
    case updateFailed
    case noUpdateSources
}

@MainActor
protocol LibraryMessagePresenting: AnyObject {
    func present(_ message: LibraryMessage)
}

@MainActor
final class AppMessageLibraryPresenter: LibraryMessagePresenting {
    private let messageCenter: AppMessageCenter

    init(messageCenter: AppMessageCenter) {
        self.messageCenter = messageCenter
    }

    func present(_ message: LibraryMessage) {
        switch message {
        case .layoutPersistenceFailed:
            messageCenter.publish(.libraryLayoutPersistenceFailed)
        case .sortPersistenceFailed:
            messageCenter.publish(.librarySortPersistenceFailed)
        case .itemRemovalFailed:
            messageCenter.publish(.libraryItemRemovalFailed)
        case .downloadsNotDeleted:
            messageCenter.publish(.libraryDownloadsNotDeleted)
        case .updateFailed:
            messageCenter.publish(.libraryUpdateFailed)
        case .noUpdateSources:
            messageCenter.publish(.libraryNoUpdateSources)
        }
    }
}

@MainActor
struct PreparedLibraryDependencies {
    let library: any LibraryRootServing
    let layout: any LibraryLayoutPersisting
    let updates: any LibraryUpdateServing
    let export: any LibraryExportServing
    let discord: any LibraryDiscordPresenting
    let plugins: any LibraryPluginServing
    let installer: any DeferredPluginInstalling
    let payloadDecoder: any DeferredPluginPayloadDecoding
    /// Never offline unless the composition root passes the live observer.
    var connectivity: any ConnectivityServing = UnavailableConnectivity()
    /// No durable covers unless the composition root passes the live service.
    var coverThumbnails: any LibraryCoverThumbnailServing = UnavailableLibraryCoverThumbnails()
    /// No saved-chapter counts, and nothing to delete, unless the composition root passes the live download center.
    var downloads: any LibraryDownloadServing = UnavailableLibraryDownloads()
    /// No entire-series proofs unless the composition root passes the live library manager.
    var offlineProofs: any LibraryOfflineProofServing = UnavailableLibraryOfflineProofs()
    /// No read progress unless the composition root passes the live read-progress manager.
    var readProgress: any LibraryReadProgressServing = UnavailableLibraryReadProgress()
    /// No Continue card unless the composition root passes the live history manager.
    var recentHistory: any LibraryRecentHistoryServing = UnavailableLibraryRecentHistory()
    /// Resolves History records to Library items; without it the Continue card stays hidden.
    var historyLookup: any HistoryLibraryLookup = UnavailableHistoryLibraryLookup()
    /// The saved order; without it the Library keeps the order for the session only.
    var sortPreference: any LibrarySortPersisting = UnavailableLibrarySortPreference()
    /// Tracker links for the tracked filter; without them no series counts as tracked.
    var trackerLinks: any HistorySeriesLinking = UnavailableLibraryTrackerLinks()

    static func production(
        libraryManager: LibraryManager,
        settingsStore: AppSettingsStore,
        updateManager: UpdateManager,
        backupManager: BackupManager,
        discordRPCManager: DiscordRPCManager,
        pluginManager: PluginManager,
        repoManager: RepoManager,
        connectivity: any ConnectivityServing = UnavailableConnectivity(),
        coverThumbnails: any LibraryCoverThumbnailServing = UnavailableLibraryCoverThumbnails(),
        downloads: any LibraryDownloadServing = UnavailableLibraryDownloads(),
        readProgress: any LibraryReadProgressServing,
        recentHistory: any LibraryRecentHistoryServing,
        historyLookup: any HistoryLibraryLookup,
        trackerLinks: any HistorySeriesLinking
    ) -> Self {
        Self(
            library: libraryManager,
            layout: settingsStore,
            updates: updateManager,
            export: backupManager,
            discord: discordRPCManager,
            plugins: pluginManager,
            installer: repoManager,
            payloadDecoder: JSONDeferredPluginPayloadDecoder(),
            connectivity: connectivity,
            coverThumbnails: coverThumbnails,
            downloads: downloads,
            offlineProofs: libraryManager,
            readProgress: readProgress,
            recentHistory: recentHistory,
            historyLookup: historyLookup,
            sortPreference: settingsStore,
            trackerLinks: trackerLinks
        )
    }

    static func unavailable() -> Self {
        let unavailable = UnavailableLibraryDependency()
        return Self(
            library: unavailable,
            layout: unavailable,
            updates: unavailable,
            export: unavailable,
            discord: unavailable,
            plugins: unavailable,
            installer: unavailable,
            payloadDecoder: unavailable
        )
    }
}

private enum UnavailableLibraryDependencyError: Error {
    case unavailable
}

/// Read progress for Library series. The publisher fires before a read is stored, so observers recount on the next
/// run loop turn.
@MainActor
protocol LibraryReadProgressServing: AnyObject {
    var progressPublisher: AnyPublisher<Void, Never> { get }
    func isRead(media: MediaIdentity, chapterID: String, chapterNumber: Float?) -> Bool
}

extension ReadProgressManager: LibraryReadProgressServing {}

/// The History entries, newest first, that the Library's Continue card reads from.
@MainActor
protocol LibraryRecentHistoryServing: AnyObject {
    var historySnapshotPublisher: AnyPublisher<[HistoryEntry], Never> { get }
}

extension HistoryManager: LibraryRecentHistoryServing {}

@MainActor
private final class UnavailableLibraryReadProgress: LibraryReadProgressServing {
    var progressPublisher: AnyPublisher<Void, Never> { Empty().eraseToAnyPublisher() }

    func isRead(media: MediaIdentity, chapterID: String, chapterNumber: Float?) -> Bool { false }
}

@MainActor
private final class UnavailableLibraryRecentHistory: LibraryRecentHistoryServing {
    var historySnapshotPublisher: AnyPublisher<[HistoryEntry], Never> { Just([]).eraseToAnyPublisher() }
}

@MainActor
private final class UnavailableHistoryLibraryLookup: HistoryLibraryLookup {
    func libraryItem(for record: ReadingHistoryRecord) -> LibraryItem? { nil }
}

@MainActor
private final class UnavailableLibraryDependency: LibraryRootServing,
    LibraryLayoutPersisting, LibraryUpdateServing, LibraryExportServing,
    LibraryDiscordPresenting, LibraryPluginServing, DeferredPluginInstalling,
    DeferredPluginPayloadDecoding {
    let rootSnapshot = LibraryRootSnapshot(
        items: [],
        categories: [],
        links: [],
        isLoading: false
    )
    let storedLibraryLayoutStyle = LibraryLayoutStyle.sectioned.rawValue
    let libraryUpdateSnapshot = LibraryUpdateSnapshot(
        isRefreshing: false,
        current: 0,
        total: 0,
        badgeCounts: [:]
    )
    let libraryPluginSnapshot = LibraryPluginSnapshot(
        publicationRevision: 0,
        plugins: [:]
    )

    var rootSnapshotPublisher: AnyPublisher<LibraryRootSnapshot, Never> {
        Just(rootSnapshot).eraseToAnyPublisher()
    }

    var storedLibraryLayoutStylePublisher: AnyPublisher<Int, Never> {
        Just(storedLibraryLayoutStyle).eraseToAnyPublisher()
    }

    var libraryUpdateSnapshotPublisher: AnyPublisher<LibraryUpdateSnapshot, Never> {
        Just(libraryUpdateSnapshot).eraseToAnyPublisher()
    }

    var libraryPluginSnapshotPublisher: AnyPublisher<LibraryPluginSnapshot, Never> {
        Just(libraryPluginSnapshot).eraseToAnyPublisher()
    }

    func removeItem(itemID: String, pluginID: String, mediaKind: MediaKind) async throws {
        _ = itemID
        _ = pluginID
        throw UnavailableLibraryDependencyError.unavailable
    }

    func persistLibraryLayoutStyle(_ rawValue: Int) async throws {
        _ = rawValue
        throw UnavailableLibraryDependencyError.unavailable
    }

    func checkLibraryForUpdates() async throws {
        throw UnavailableLibraryDependencyError.unavailable
    }

    func clearLibraryBadge(for media: MediaIdentity) async throws {
        _ = media
        throw UnavailableLibraryDependencyError.unavailable
    }

    func generateLibraryExport() async throws -> LibraryExportArtifact {
        throw UnavailableLibraryDependencyError.unavailable
    }

    func presentLibrary(categoryName: String?) {
        _ = categoryName
    }

    func libraryRunner(
        for plugin: LibraryInstalledPluginIdentity,
        publicationRevision: UInt64
    ) async throws -> ItoRunner {
        _ = plugin
        _ = publicationRevision
        throw UnavailableLibraryDependencyError.unavailable
    }

    func findPackage(forExactPluginID pluginID: String) async throws
        -> DeferredPluginPackageCandidate? {
        _ = pluginID
        return nil
    }

    func install(_ candidate: DeferredPluginPackageCandidate) async throws {
        _ = candidate
        throw UnavailableLibraryDependencyError.unavailable
    }

    func decode(_ item: LibraryItem) async throws -> DeferredPluginMedia {
        _ = item
        throw UnavailableLibraryDependencyError.unavailable
    }
}
