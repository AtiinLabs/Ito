import Combine
import Foundation
import UIKit
import ito_runner

struct MediaDetailLibraryRecord: Equatable {
    let itemID: String
    let pluginID: String
    let mediaKind: MediaKind
}

struct MediaDetailLibraryState: Equatable {
    let records: [MediaDetailLibraryRecord]
    let hasCustomCategories: Bool

    /// Whether this media is saved. Stored ids are decoded to their media; the plugin's key is
    /// never treated as a stored id, even when it looks like one.
    func isSaved(media: MediaIdentity) -> Bool {
        records.contains {
            MediaIdentity(pluginId: $0.pluginID, itemId: $0.itemID, mediaKind: $0.mediaKind) == media
        }
    }
}

@MainActor
protocol MediaDetailLibraryServing: AnyObject {
    var state: MediaDetailLibraryState { get }
    var statePublisher: AnyPublisher<MediaDetailLibraryState, Never> { get }

    func saveManga(_ manga: Manga, pluginID: String) async throws -> String
    func saveAnime(_ anime: Anime, pluginID: String) async throws -> String
    func saveNovel(_ novel: Novel, pluginID: String) async throws -> String
    func unsave(media: MediaIdentity) async throws
    /// Names the saved details of a saved media, read before its source is asked for fresh ones. Nil when
    /// the media is not saved.
    func snapshotToken(for media: MediaIdentity) async throws -> LibrarySnapshotToken?
    /// Replaces the saved details by a refreshed copy while they are still the ones `token` named.
    func replaceSnapshot(
        _ token: LibrarySnapshotToken,
        payload: Data,
        coverURL: String?,
        chapterRowCount: Int,
        catalog: LibraryCatalogDescription,
        refreshedAt: Date
    ) async throws -> LibrarySnapshotReplaceOutcome
    /// When the saved details were last refreshed; nil when unknown.
    func snapshotRefreshDate(for media: MediaIdentity) async throws -> Date?
    /// What the saved details say about the series' catalog, for the entire-series claim; nil when unknown.
    func snapshotBasis(for media: MediaIdentity) async throws -> LibrarySnapshotBasis?
    func refresh() async throws
}

extension LibraryManager: MediaDetailLibraryServing {
    var state: MediaDetailLibraryState {
        MediaDetailLibraryState(
            records: items.map {
                MediaDetailLibraryRecord(itemID: $0.id, pluginID: $0.pluginId, mediaKind: $0.effectiveType)
            },
            hasCustomCategories: categories.contains { !$0.isSystemCategory }
        )
    }

    var statePublisher: AnyPublisher<MediaDetailLibraryState, Never> {
        Publishers.CombineLatest($items, $categories)
            .map { items, categories in
                MediaDetailLibraryState(
                    records: items.map {
                        MediaDetailLibraryRecord(itemID: $0.id, pluginID: $0.pluginId, mediaKind: $0.effectiveType)
                    },
                    hasCustomCategories: categories.contains { !$0.isSystemCategory }
                )
            }
            .eraseToAnyPublisher()
    }

    func saveManga(_ manga: Manga, pluginID: String) async throws -> String {
        try await saveMangaDurably(manga: manga, pluginId: pluginID)
    }

    func saveAnime(_ anime: Anime, pluginID: String) async throws -> String {
        try await saveAnimeDurably(anime: anime, pluginId: pluginID)
    }

    func saveNovel(_ novel: Novel, pluginID: String) async throws -> String {
        try await saveNovelDurably(novel: novel, pluginId: pluginID)
    }

    func unsave(media: MediaIdentity) async throws {
        try await removeItemDurably(media: media)
    }

    func replaceSnapshot(
        _ token: LibrarySnapshotToken,
        payload: Data,
        coverURL: String?,
        chapterRowCount: Int,
        catalog: LibraryCatalogDescription,
        refreshedAt: Date
    ) async throws -> LibrarySnapshotReplaceOutcome {
        try await replaceSnapshotDurably(
            token,
            payload: payload,
            coverUrl: coverURL,
            chapterRowCount: chapterRowCount,
            catalog: catalog,
            refreshedAt: refreshedAt
        )
    }

    func refresh() async throws {
        try await reload()
    }
}

@MainActor
protocol MediaDetailProgressServing: PluginCompletionScopeCapturing, AnyObject {
    var progressPublisher: AnyPublisher<Void, Never> { get }

    func isRead(media: MediaIdentity, chapterID: String, chapterNumber: Float?) -> Bool
    func lastReadChapter(for media: MediaIdentity) -> String?
    func readChapterNumbers(for media: MediaIdentity) -> Set<Float>
    func markReadUpTo(
        media: MediaIdentity,
        maximumChapterNumber: Float,
        availableChapterNumbers: Set<Float>
    ) async throws
    func setChapterRead(
        _ read: Bool,
        media: MediaIdentity,
        mediaKey: String,
        chapterKey: String,
        knownChapters: [ChapterRef]
    ) async throws
    func markPreviousChaptersRead(
        media: MediaIdentity,
        mediaKey: String,
        beforeChapterKey: String,
        orderedKnownChapters: [ChapterRef]
    ) async throws
    func refresh() async throws
}

extension ReadProgressManager: MediaDetailProgressServing {
    var progressPublisher: AnyPublisher<Void, Never> {
        objectWillChange.map { _ in () }.eraseToAnyPublisher()
    }

    func isRead(
        media: MediaIdentity,
        chapterID: String,
        chapterNumber: Float?
    ) -> Bool {
        isRead(media: media, chapterId: chapterID, chapterNum: chapterNumber)
    }

    func markReadUpTo(
        media: MediaIdentity,
        maximumChapterNumber: Float,
        availableChapterNumbers: Set<Float>
    ) async throws {
        try await markReadUpTo(
            media: media,
            maxChapterNum: maximumChapterNumber,
            availableChapterNumbers: availableChapterNumbers
        )
    }

    func setChapterRead(
        _ read: Bool,
        media: MediaIdentity,
        mediaKey: String,
        chapterKey: String,
        knownChapters: [ChapterRef]
    ) async throws {
        let context = captureCompletionContext(media: media, mediaKey: mediaKey)
        try await setRead(read, context: context, chapterKey: chapterKey, knownChapters: knownChapters)
    }

    func markPreviousChaptersRead(
        media: MediaIdentity,
        mediaKey: String,
        beforeChapterKey: String,
        orderedKnownChapters: [ChapterRef]
    ) async throws {
        let context = captureCompletionContext(media: media, mediaKey: mediaKey)
        try await markPreviousRead(context: context, before: beforeChapterKey, orderedKnownChapters: orderedKnownChapters)
    }

    func refresh() async throws {
        try await reload()
    }
}

@MainActor
protocol MediaDetailBookmarkServing: AnyObject {
    var bookmarksPublisher: AnyPublisher<Void, Never> { get }
    var bookmarkedChapterKeys: Set<String> { get }
    func refresh(for media: MediaIdentity) async throws
    func setChapterBookmarked(
        _ bookmarked: Bool,
        media: MediaIdentity,
        mediaKey: String,
        chapterKey: String
    ) async throws
}

extension ChapterBookmarkManager: MediaDetailBookmarkServing {
    var bookmarksPublisher: AnyPublisher<Void, Never> {
        objectWillChange.map { _ in () }.eraseToAnyPublisher()
    }

    func setChapterBookmarked(
        _ bookmarked: Bool,
        media: MediaIdentity,
        mediaKey: String,
        chapterKey: String
    ) async throws {
        _ = try await setBookmarked(bookmarked, media: media, mediaKey: mediaKey, chapterKey: chapterKey)
    }
}

@MainActor
protocol MediaDetailThemeServing: DiscoverDetailThemeServing {}

extension ThemeManager: MediaDetailThemeServing {}

struct MediaDetailTrackerState: Equatable {
    let isAvailable: Bool
    let isTracked: Bool
    let anilistID: String?
}

@MainActor
protocol MediaDetailTrackerServing: AnyObject {
    var statePublisher: AnyPublisher<Void, Never> { get }
    /// - Parameter isAnime: Anime can be tracked only on trackers that list anime.
    func state(for media: MediaIdentity, isAnime: Bool) -> MediaDetailTrackerState
    func refresh() async throws
}

@MainActor
final class TrackingMediaDetailAdapter: MediaDetailTrackerServing {
    private let sheetService: any TrackerSheetServicing

    init(sheetService: any TrackerSheetServicing) {
        self.sheetService = sheetService
    }

    var statePublisher: AnyPublisher<Void, Never> {
        sheetService.sheetStatePublisher
    }

    func state(for media: MediaIdentity, isAnime: Bool) -> MediaDetailTrackerState {
        MediaDetailTrackerState(
            isAvailable: sheetService.authenticatedProviders().contains { !isAnime || $0.tracksAnime },
            isTracked: sheetService.hasAuthenticatedLink(for: media),
            anilistID: sheetService.remoteMediaID(for: media, providerID: "anilist")
        )
    }

    func refresh() async throws {
        try await sheetService.refreshState()
    }
}

@MainActor
protocol MediaDetailRelinkServing: AnyObject {
    /// Moves the series to its new entry. Returns how many download jobs the move cancelled (queued, waiting,
    /// downloading or failed). Stored copies move with the series and are not counted.
    func relink(
        pluginID: String,
        mediaKind: MediaKind,
        possibleSourceItemIDs: [String],
        destinationItemID: String,
        title: String,
        coverURL: String?,
        rawPayload: Data
    ) async throws -> Int
}

extension LibrarySourceRemapper: MediaDetailRelinkServing {
    func relink(
        pluginID: String,
        mediaKind: MediaKind,
        possibleSourceItemIDs: [String],
        destinationItemID: String,
        title: String,
        coverURL: String?,
        rawPayload: Data
    ) async throws -> Int {
        try await relink(
            pluginId: pluginID,
            mediaKind: mediaKind,
            possibleSourceItemIds: possibleSourceItemIDs,
            destinationItemId: destinationItemID,
            title: title,
            coverUrl: coverURL,
            rawPayload: rawPayload
        ).cancelledDownloadJobCount
    }
}

@MainActor
protocol MediaDetailBaselineAdvancing: AnyObject {
    func advanceBaseline(media: MediaIdentity, knownChapterCount: Int) async throws
    func refresh() async throws
}

extension UpdateManager: MediaDetailBaselineAdvancing {
    func refresh() async throws {
        try await reload()
    }
}

@MainActor
protocol MediaDetailSettingsReading: ReaderContinuationSettingsReading {
    var alwaysShowCategoryPicker: Bool { get }
    var autoSyncTrackersToLocal: Bool { get }
}

extension AppSettingsStore: MediaDetailSettingsReading {}

@MainActor
protocol MediaDetailHistoryReading: AnyObject {
    func recordedGroup(media: MediaIdentity, chapterKey: String) async throws -> ReaderContinuationGroup?
}

extension HistoryManager: MediaDetailHistoryReading {}

@MainActor
protocol MediaDetailPluginMetadataProviding: AnyObject {
    func displayName(for pluginID: String) -> String?
}

extension PluginManager: MediaDetailPluginMetadataProviding {
    func displayName(for pluginID: String) -> String? {
        installedPlugins[pluginID]?.info.name
    }
}

struct MediaDetailDiscordActivity: Equatable {
    let details: String
    let state: String
    let activityType: Int
    let detailsURL: String?
    let largeImageText: String
    let imageURL: String?
    let resetTimer: Bool
}

@MainActor
protocol MediaDetailDiscordPresenting: AnyObject {
    func present(_ activity: MediaDetailDiscordActivity)
    func clear()
}

extension DiscordRPCManager: MediaDetailDiscordPresenting {
    func present(_ activity: MediaDetailDiscordActivity) {
        setActivity(
            details: activity.details,
            state: activity.state,
            activityType: activity.activityType,
            detailsUrl: activity.detailsURL,
            largeImageText: activity.largeImageText,
            imageUrl: activity.imageURL,
            resetTimer: activity.resetTimer
        )
    }

    func clear() {
        clearActivity()
    }
}

enum MediaDetailMessage: Equatable {
    case detailLoadFailed
    case saveFailed
    case unsaveFailed
    case trackerProgressFailed
    /// History asked for a chapter the source no longer lists.
    case chapterUnavailable(isEpisode: Bool)
    /// History asked for a chapter that is now locked.
    case chapterLocked(isEpisode: Bool)
    /// A chapter was opened that has no offline copy and cannot be loaded: a saved-only series, or a device
    /// with no network.
    case chapterNotDownloaded
    /// The chapter cannot be downloaded: it is locked, or its kind or source cannot be stored.
    case downloadRefused
    /// A Download, Cancel, Retry or Delete did not reach the store.
    case downloadActionFailed
    /// The saved copy cannot be replaced: its source settings changed after it was saved, or it was saved under another series.
    case replacementUnavailable
    /// A download was asked for while another batch was still being queued; nothing was queued for this one.
    case downloadBatchBusy
    /// A preset queued chapters. `alreadyStored` counts the chapters of its range that were saved or queued.
    case downloadsQueued(queued: Int, alreadyStored: Int)
    /// Download More queued chapters. `requested` is the number asked for; `storedMeanwhile` counts the chapters of
    /// the request that became saved or queued before the commit. Chapters passed over earlier are not part of it.
    case downloadsQueuedMore(requested: Int, queued: Int, storedMeanwhile: Int)
    /// A preset found nothing new to queue.
    case nothingToDownload
    /// The scanlator choice could not be remembered for the series; it applies to this download only.
    case editionChoiceNotRemembered
    /// The scanlator choice made on its own could not be saved.
    case editionChoiceNotSaved
    /// The choice stored for the series cannot be read by this build; the download is reviewed first.
    case editionChoiceUnreadable
    /// Reading the stored choice failed this time. `reviewing` says the download goes on to a preview.
    case editionChoiceReadFailed(reviewing: Bool)
    /// The source, catalog or edition policy changed after a choice or preview was shown, so nothing was
    /// stored or queued and the user reviews again.
    case editionChoiceChanged
    /// The remembered preferred group has no chapters in the source's current list, so nothing was queued.
    case preferredGroupNotListed
    /// A chapter bookmark write failed; the bookmark was not saved.
    case chapterBookmarkFailed
    /// Chapter bookmarks are not wired in this build, so the write was refused.
    case chapterBookmarkUnavailable
    /// A chapter read or unread write failed.
    case chapterReadFailed
    /// Mark Previous as Read stopped partway; some earlier chapters may be marked.
    case markPreviousPartial
    /// The series' chapter bookmarks could not be reloaded; the bookmark states shown may be out of date.
    case chapterBookmarksLoadFailed
    /// This series is not bound to the server, so no server action can address it.
    case serverActionsNotBound
    /// The server's offered actions could not be loaded; nothing ran.
    case serverActionsLoadFailed
    /// The server offers no action for the chosen chapters.
    case serverActionsNoneOffered
    /// A server action finished and reported done.
    case serverActionDone
    /// A server action finished and reported that it changed nothing.
    case serverActionNoChange
    /// The server accepted the action as work that continues; it is not finished.
    case serverActionStarted
    /// A server action finished for some items and failed for others.
    case serverActionPartial(succeeded: Int, failed: Int)
    /// The server's result could not be confirmed, so the action may or may not have applied.
    case serverActionUnknown
    /// The action did not return a result; it may or may not have reached the server.
    case serverActionNotFinished
}

@MainActor
protocol MediaDetailMessagePresenting: AnyObject {
    func present(_ message: MediaDetailMessage)
    func presentSaved(itemID: String)
}

@MainActor
final class AppMessageMediaDetailPresenter: MediaDetailMessagePresenting {
    private let messageCenter: AppMessageCenter

    init(messageCenter: AppMessageCenter) {
        self.messageCenter = messageCenter
    }

    func present(_ message: MediaDetailMessage) {
        switch message {
        case .detailLoadFailed:
            messageCenter.publish(.mediaDetailLoadFailed)
        case .saveFailed:
            messageCenter.publish(.mediaDetailSaveFailed)
        case .unsaveFailed:
            messageCenter.publish(.mediaDetailUnsaveFailed)
        case .trackerProgressFailed:
            messageCenter.publish(.mediaDetailTrackerProgressFailed)
        case .chapterUnavailable(let isEpisode):
            messageCenter.publish(.mediaDetailChapterUnavailable(isEpisode: isEpisode))
        case .chapterLocked(let isEpisode):
            messageCenter.publish(.mediaDetailChapterLocked(isEpisode: isEpisode))
        case .chapterNotDownloaded:
            messageCenter.publish(.mediaDetailChapterNotDownloaded)
        case .downloadRefused:
            messageCenter.publish(.mediaDetailDownloadRefused)
        case .downloadActionFailed:
            messageCenter.publish(.mediaDetailDownloadActionFailed)
        case .replacementUnavailable:
            messageCenter.publish(.mediaDetailReplacementUnavailable)
        case .downloadBatchBusy:
            messageCenter.publish(.mediaDetailDownloadBatchBusy)
        case .downloadsQueued(let queued, let alreadyStored):
            messageCenter.publish(.mediaDetailDownloadsQueued(queued: queued, alreadyStored: alreadyStored))
        case .downloadsQueuedMore(let requested, let queued, let storedMeanwhile):
            messageCenter.publish(.mediaDetailDownloadsQueuedMore(
                requested: requested, queued: queued, storedMeanwhile: storedMeanwhile
            ))
        case .nothingToDownload:
            messageCenter.publish(.mediaDetailNothingToDownload)
        case .editionChoiceNotRemembered:
            messageCenter.publish(.mediaDetailEditionChoiceNotRemembered)
        case .editionChoiceNotSaved:
            messageCenter.publish(.mediaDetailEditionChoiceNotSaved)
        case .editionChoiceUnreadable:
            messageCenter.publish(.mediaDetailEditionChoiceUnreadable)
        case .editionChoiceReadFailed(let reviewing):
            messageCenter.publish(.mediaDetailEditionChoiceReadFailed(reviewing: reviewing))
        case .editionChoiceChanged:
            messageCenter.publish(.mediaDetailEditionChoiceChanged)
        case .preferredGroupNotListed:
            messageCenter.publish(.mediaDetailPreferredGroupNotListed)
        case .chapterBookmarkFailed:
            messageCenter.publish(.mediaDetailChapterBookmarkFailed)
        case .chapterBookmarkUnavailable:
            messageCenter.publish(.mediaDetailChapterBookmarkUnavailable)
        case .chapterReadFailed:
            messageCenter.publish(.mediaDetailChapterReadFailed)
        case .markPreviousPartial:
            messageCenter.publish(.mediaDetailMarkPreviousPartial)
        case .chapterBookmarksLoadFailed:
            messageCenter.publish(.mediaDetailChapterBookmarksLoadFailed)
        case .serverActionsNotBound:
            messageCenter.publish(.mediaDetailServerActionsNotBound)
        case .serverActionsLoadFailed:
            messageCenter.publish(.mediaDetailServerActionsLoadFailed)
        case .serverActionsNoneOffered:
            messageCenter.publish(.mediaDetailServerActionsNoneOffered)
        case .serverActionDone:
            messageCenter.publish(.mediaDetailServerActionDone)
        case .serverActionNoChange:
            messageCenter.publish(.mediaDetailServerActionNoChange)
        case .serverActionStarted:
            messageCenter.publish(.mediaDetailServerActionStarted)
        case .serverActionPartial(let succeeded, let failed):
            messageCenter.publish(.mediaDetailServerActionPartial(succeeded: succeeded, failed: failed))
        case .serverActionUnknown:
            messageCenter.publish(.mediaDetailServerActionUnknown)
        case .serverActionNotFinished:
            messageCenter.publish(.mediaDetailServerActionNotFinished)
        }
    }

    func presentSaved(itemID: String) {
        messageCenter.publishMediaDetailSaved(itemID: itemID)
    }
}

/// Explicit unavailable seam: no bookmarks are known and every write is refused.
@MainActor
final class UnavailableChapterBookmarks: MediaDetailBookmarkServing {
    let bookmarksPublisher = Empty<Void, Never>().eraseToAnyPublisher()
    var bookmarkedChapterKeys: Set<String> { [] }

    func refresh(for media: MediaIdentity) async throws {}

    func setChapterBookmarked(
        _ bookmarked: Bool,
        media: MediaIdentity,
        mediaKey: String,
        chapterKey: String
    ) async throws {
        throw ChapterBookmarkUnavailableError()
    }
}

struct ChapterBookmarkUnavailableError: Error {}

@MainActor
struct PreparedMediaDetailDependencies {
    let library: any MediaDetailLibraryServing
    let progress: any MediaDetailProgressServing
    let tracker: any MediaDetailTrackerServing
    let theme: any MediaDetailThemeServing
    let relink: any MediaDetailRelinkServing
    let baseline: any MediaDetailBaselineAdvancing
    let settings: any MediaDetailSettingsReading
    let pluginMetadata: any MediaDetailPluginMetadataProviding
    let discord: any MediaDetailDiscordPresenting
    /// The live download center where offline chapters are composed, otherwise an explicit unavailable seam.
    let downloads: any MediaDetailDownloadServing
    /// The saved custom presets. Empty unless the composition root passes the live store.
    var downloadPresets: any DownloadPresetProviding = NoDownloadPresets()
    /// Never offline unless the composition root passes the live observer.
    var connectivity: any ConnectivityServing = UnavailableConnectivity()
    var history: (any MediaDetailHistoryReading)?
    /// The rule of automatic downloads of this series. Unavailable unless the composition root passes the live facade.
    var automaticDownloads: any AutomaticDownloadServing = UnavailableAutomaticDownloads()
    /// Unavailable unless the composition root passes the live chapter bookmark manager.
    var chapterBookmarks: any MediaDetailBookmarkServing = UnavailableChapterBookmarks()
    /// Server actions, offered and run by the shared action service. Unavailable unless the composition root passes the live service.
    var pluginActions: any PluginActionServicing = UnavailablePluginActions()
    /// Server facts and the bind-and-pull hook after a live load. Unavailable unless composed.
    var serverState: any MediaDetailServerStateReading = UnavailableMediaDetailServerState()

    static func production(
        libraryManager: LibraryManager,
        readProgressManager: ReadProgressManager,
        tracking: PreparedTrackingDependencies,
        themeManager: ThemeManager,
        librarySourceRemapper: LibrarySourceRemapper,
        updateManager: UpdateManager,
        settingsStore: AppSettingsStore,
        pluginManager: PluginManager,
        discordRPCManager: DiscordRPCManager,
        downloads: any MediaDetailDownloadServing,
        downloadPresets: (any DownloadPresetProviding)? = nil,
        connectivity: any ConnectivityServing = UnavailableConnectivity(),
        historyManager: HistoryManager? = nil,
        automaticDownloads: any AutomaticDownloadServing = UnavailableAutomaticDownloads(),
        chapterBookmarks: (any MediaDetailBookmarkServing)? = nil,
        pluginActions: (any PluginActionServicing)? = nil,
        serverState: (any MediaDetailServerStateReading)? = nil
    ) -> Self {
        Self(
            library: libraryManager,
            progress: readProgressManager,
            tracker: TrackingMediaDetailAdapter(
                sheetService: tracking.sheetService
            ),
            theme: themeManager,
            relink: librarySourceRemapper,
            baseline: updateManager,
            settings: settingsStore,
            pluginMetadata: pluginManager,
            discord: discordRPCManager,
            downloads: downloads,
            downloadPresets: downloadPresets ?? NoDownloadPresets(),
            connectivity: connectivity,
            history: historyManager,
            automaticDownloads: automaticDownloads,
            chapterBookmarks: chapterBookmarks ?? UnavailableChapterBookmarks(),
            pluginActions: pluginActions ?? UnavailablePluginActions(),
            serverState: serverState ?? UnavailableMediaDetailServerState()
        )
    }
}
