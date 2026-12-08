import Foundation
import ito_runner
@testable import Ito

enum MangaReaderTestError: LocalizedError {
    case expected

    var errorDescription: String? { "expected reader failure" }
}

@MainActor
final class MangaReaderEventRecorder {
    private(set) var events: [String] = []

    func record(_ event: String) {
        events.append(event)
    }
}

@MainActor
final class MangaPageLoaderFake: MangaPageLoading {
    enum Response {
        case pages([Page])
        case failure(any Error)
        case suspended
    }

    private struct Pending {
        let chapterKey: String
        let continuation: CheckedContinuation<[Page], any Error>
    }

    var responses: [String: [Response]] = [:]
    private(set) var requestedChapterKeys: [String] = []
    private(set) var requestedEntries: [MediaEntry] = []
    private var pending: [Pending] = []
    private var pendingWaiters: [(String, Int, CheckedContinuation<Void, Never>)] = []
    private var completedRequestCount = 0
    private var completionWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    /// The operation of each page request, in order.
    private(set) var operations: [PluginNetworkOperation] = []
    func enqueue(_ response: Response, for chapterKey: String) {
        responses[chapterKey, default: []].append(response)
    }

    func pages(for entry: MediaEntry, chapter: Chapter, operation: PluginNetworkOperation) async throws -> [Page] {
        operations.append(operation)
        requestedEntries.append(entry)
        requestedChapterKeys.append(chapter.key)
        defer {
            completedRequestCount += 1
            let satisfied = completionWaiters.filter { completedRequestCount >= $0.0 }
            completionWaiters.removeAll { completedRequestCount >= $0.0 }
            satisfied.forEach { $0.1.resume() }
        }
        let response = responses[chapter.key]?.isEmpty == false
            ? responses[chapter.key]?.removeFirst()
            : .pages([])
        switch response ?? .pages([]) {
        case .pages(let pages):
            return pages
        case .failure(let error):
            throw error
        case .suspended:
            return try await withCheckedThrowingContinuation { continuation in
                pending.append(
                    Pending(chapterKey: chapter.key, continuation: continuation)
                )
                let satisfied = pendingWaiters.filter { pendingCount(for: $0.0) >= $0.1 }
                pendingWaiters.removeAll { pendingCount(for: $0.0) >= $0.1 }
                satisfied.forEach { $0.2.resume() }
            }
        }
    }

    func callCount(for chapterKey: String) -> Int {
        requestedChapterKeys.filter { $0 == chapterKey }.count
    }

    /// Returns once at least `count` requests for the chapter are waiting for an answer.
    func waitForPendingCount(_ count: Int, for chapterKey: String) async {
        guard pendingCount(for: chapterKey) < count else { return }
        await withCheckedContinuation { continuation in
            pendingWaiters.append((chapterKey, count, continuation))
        }
    }

    func pendingCount(for chapterKey: String) -> Int {
        pending.filter { $0.chapterKey == chapterKey }.count
    }

    /// Waits until the loader call has returned, including a resumed suspended call.
    func waitForCompletedCallCount(_ count: Int) async {
        guard completedRequestCount < count else { return }
        await withCheckedContinuation { continuation in
            completionWaiters.append((count, continuation))
        }
    }

    func resolveFirst(
        for chapterKey: String,
        with result: Result<[Page], any Error>
    ) {
        guard let index = pending.firstIndex(where: {
            $0.chapterKey == chapterKey
        }) else { return }
        pending.remove(at: index).continuation.resume(with: result)
    }
}

@MainActor
final class MangaReaderProgressFake: MangaReaderProgressTracking {
    struct Request {
        let context: PluginCompletionContext
        let chapterID: String
        let chapterNumber: Float?
    }

    let events: MangaReaderEventRecorder
    var error: (any Error)?
    private(set) var requests: [Request] = []
    private(set) var capturedContexts: [PluginCompletionContext] = []
    var originatingEpoch: String? = "epoch"
    /// Pages the reader starts at, keyed by chapter.
    var savedPages: [String: Int] = [:]
    private(set) var savedPageWrites: [(chapterID: String, page: Int)] = []
    var onPageSaved: ((String, Int) -> Void)?
    var savedViewer: Manga.Viewer?
    private(set) var savedViewerWrites: [Manga.Viewer] = []
    /// Chapters the progress store reports as read.
    var readChapterKeys: Set<String> = []
    /// Media and key of each reader-close flush, in order.
    private(set) var flushRequests: [(media: MediaIdentity, mediaKey: String)] = []

    init(events: MangaReaderEventRecorder) {
        self.events = events
    }

    func flushPageProgress(media: MediaIdentity, mediaKey: String) async throws {
        flushRequests.append((media: media, mediaKey: mediaKey))
    }

    func captureCompletionContext(
        media: MediaIdentity,
        mediaKey: String
    ) -> PluginCompletionContext {
        let context = PluginCompletionContext(
            media: media,
            mediaKey: mediaKey,
            originatingEpoch: originatingEpoch
        )
        capturedContexts.append(context)
        return context
    }

    /// Read-only, like production: it never records a capture.
    func currentCompletionEpoch(media: MediaIdentity, mediaKey: String) -> String? { originatingEpoch }

    func markChapterRead(
        context: PluginCompletionContext,
        chapterID: String,
        chapterNumber: Float?
    ) async throws {
        events.record("progress:\(chapterID)")
        requests.append(
            Request(
                context: context,
                chapterID: chapterID,
                chapterNumber: chapterNumber
            )
        )
        if let error { throw error }
    }

    func savedPage(media: MediaIdentity, chapterID: String) -> Int? {
        _ = media
        return savedPages[chapterID]
    }

    func savePage(_ page: Int, media: MediaIdentity, chapterID: String) async throws {
        _ = media
        savedPageWrites.append((chapterID, page))
        savedPages[chapterID] = page
        onPageSaved?(chapterID, page)
    }

    func savedViewer(media: MediaIdentity) -> Manga.Viewer? {
        _ = media
        return savedViewer
    }

    func saveViewer(_ viewer: Manga.Viewer, media: MediaIdentity, chapterID: String) async throws {
        _ = media
        _ = chapterID
        savedViewerWrites.append(viewer)
        savedViewer = viewer
    }

    func isChapterRead(media: MediaIdentity, chapterID: String, chapterNumber: Float?) -> Bool {
        _ = media
        _ = chapterNumber
        return readChapterKeys.contains(chapterID)
    }
}

@MainActor
final class MangaReaderHistoryFake: MangaReaderHistoryRecording {
    struct Request {
        let entry: MediaEntry
        let chapterKey: String
        let chapterTitle: String?
        let chapterNumber: Float?
        let scanlator: String?
        let format: HistoryReaderFormat
        let pluginID: String
    }

    let events: MangaReaderEventRecorder
    private(set) var requests: [Request] = []

    init(events: MangaReaderEventRecorder) {
        self.events = events
    }

    func recordChapter(of entry: MediaEntry, chapter: HistoryChapter, pluginID: String) {
        events.record("history:\(chapter.key)")
        requests.append(
            Request(
                entry: entry,
                chapterKey: chapter.key,
                chapterTitle: chapter.title,
                chapterNumber: chapter.number,
                scanlator: chapter.scanlator,
                format: chapter.format,
                pluginID: pluginID
            )
        )
    }
}

@MainActor
final class MangaReaderTrackerFake: MangaReaderTrackerUpdating {
    struct Request {
        let media: MediaIdentity
        let progress: Int
    }

    let events: MangaReaderEventRecorder
    var anilistIDs: [MediaIdentity: String] = [:]
    private(set) var requests: [Request] = []

    init(events: MangaReaderEventRecorder) {
        self.events = events
    }

    func anilistID(for media: MediaIdentity) -> String? {
        anilistIDs[media]
    }

    func updateMangaProgress(media: MediaIdentity, progress: Int) async {
        events.record("tracker:\(progress)")
        requests.append(Request(media: media, progress: progress))
    }
}

@MainActor
final class MangaReaderSettingsFake: MangaReaderSettingsAccessing {
    var askBeforeSwitchingGroups = false {
        didSet { readerContinuationSettingsRevision &+= 1 }
    }
    private(set) var readerContinuationSettingsRevision: UInt64 = 0
    func setAskBeforeSwitchingGroups(_ value: Bool) async throws {
        if let error { throw error }
        askBeforeSwitchingGroups = value
    }
    var mangaReaderPreloadImageCount: Int
    /// Deliberately has no change publisher: tests revoke before the queued UI invalidation can run.
    var policyPath = NetworkPathSnapshot(status: .satisfied) {
        didSet { pathGeneration += 1 }
    }
    private var pathGeneration: UInt64 = 0
    var mangaReaderPrefetchEpoch: NetworkPrefetchEpoch {
        .init(speculativeRevision: UInt64(mangaReaderPreloadImageCount), pathGeneration: pathGeneration)
    }
    private var effective: NetworkEffectiveProjection {
        var configuration = NetworkPolicyConfiguration.defaults
        configuration.preloadImageCount = mangaReaderPreloadImageCount
        return NetworkPolicy.projection(configuration: configuration, path: policyPath)
    }
    var mangaReaderEffectivePreloadImageCount: Int { effective.imagePreloadCount }
    var mangaReaderAdjacentPrefetchCount: Int { effective.adjacentChapterPrefetch }
    var error: (any Error)?
    private(set) var writtenValues: [Int] = []

    init(preloadImageCount: Int = 5) {
        mangaReaderPreloadImageCount = preloadImageCount
    }

    func setMangaReaderPreloadImageCount(_ value: Int) async throws {
        writtenValues.append(value)
        if let error { throw error }
        mangaReaderPreloadImageCount = value
    }
}

@MainActor
final class MangaReaderPresenceFake: MangaReaderPresencePresenting {
    enum Event: Equatable {
        case present(MangaReaderPresence)
        case clear
    }

    private(set) var events: [Event] = []

    func presentMangaReaderPresence(_ presence: MangaReaderPresence) {
        events.append(.present(presence))
    }

    func clearMangaReaderPresence() {
        events.append(.clear)
    }

    var presented: [MangaReaderPresence] {
        events.compactMap {
            if case .present(let presence) = $0 { return presence }
            return nil
        }
    }
}

@MainActor
final class MangaReaderPluginMetadataFake: MangaReaderPluginMetadataProviding {
    var names: [String: String] = [:]

    func displayName(for pluginID: String) -> String? {
        names[pluginID]
    }
}

@MainActor
final class MangaReaderImagePrefetcherFake: MangaReaderImagePrefetching {
    let imageSession: ReaderPageImageSession
    private(set) var batches: [[Page]] = []
    private(set) var stopCount = 0

    init(imageSession: ReaderPageImageSession) {
        self.imageSession = imageSession
    }

    func prefetch(_ pages: [Page]) {
        batches.append(pages)
    }

    func stopPrefetching() {
        stopCount += 1
    }
}

@MainActor
struct MangaReaderTestSubject {
    let viewModel: MangaReaderViewModel
    let loader: MangaPageLoaderFake
    let preparer: LoaderBackedChapterPreparer
    let session: ReaderRouteSession
    let events: MangaReaderEventRecorder
    let progress: MangaReaderProgressFake
    let history: MangaReaderHistoryFake
    let tracker: MangaReaderTrackerFake
    let settings: MangaReaderSettingsFake
    let presence: MangaReaderPresenceFake
    let metadata: MangaReaderPluginMetadataFake
    let imagePrefetcher: MangaReaderImagePrefetcherFake
    let logger: PresentationEventCaptureSpy
    let dependencies: PreparedMangaReaderDependencies
}

@MainActor
func makeMangaReaderSubject(
    entry: MediaEntry,
    initialChapter: Chapter,
    preloadImageCount: Int = 5,
    imageSession: ReaderPageImageSession = ReaderPageImageSession(),
    offlineAvailability: any ReaderOfflineAvailability = UnavailableReaderOfflineAvailability(),
    isSavedOnly: Bool = false,
    session: ReaderRouteSession? = nil,
    visitID: UUID = UUID(),
    mode: ReaderPresentationMode = .live
) -> MangaReaderTestSubject {
    let events = MangaReaderEventRecorder()
    let loader = MangaPageLoaderFake()
    let progress = MangaReaderProgressFake(events: events)
    let history = MangaReaderHistoryFake(events: events)
    let tracker = MangaReaderTrackerFake(events: events)
    let settings = MangaReaderSettingsFake(preloadImageCount: preloadImageCount)
    let presence = MangaReaderPresenceFake()
    let metadata = MangaReaderPluginMetadataFake()
    let imagePrefetcher = MangaReaderImagePrefetcherFake(imageSession: imageSession)
    let logger = PresentationEventCaptureSpy()
    let dependencies = PreparedMangaReaderDependencies(
        progress: progress,
        history: history,
        tracker: tracker,
        settings: settings,
        presence: presence,
        pluginMetadata: metadata,
        makeImagePrefetcher: { _ in imagePrefetcher },
        presentationLogger: logger
    )
    let preparer = LoaderBackedChapterPreparer(manga: loader)
    let routeSession = session ?? makeReaderRouteSession(entry: entry, scope: progress)
    let viewModel = MangaReaderViewModel(
        chapterPreparer: preparer,
        routeSession: routeSession,
        routeVisitID: visitID,
        presentationMode: mode,
        pluginID: "plugin.test",
        entry: entry,
        initialChapter: initialChapter,
        dependencies: dependencies,
        offline: ReaderOfflineContext(availability: offlineAvailability, isSavedOnly: isSavedOnly)
    )
    return MangaReaderTestSubject(
        viewModel: viewModel,
        loader: loader,
        preparer: preparer,
        session: routeSession,
        events: events,
        progress: progress,
        history: history,
        tracker: tracker,
        settings: settings,
        presence: presence,
        metadata: metadata,
        imagePrefetcher: imagePrefetcher,
        logger: logger,
        dependencies: dependencies
    )
}

@MainActor
func makeMangaReaderSubject(
    manga: Manga,
    initialChapter: Manga.Chapter,
    preloadImageCount: Int = 5,
    imageSession: ReaderPageImageSession = ReaderPageImageSession(),
    offlineAvailability: any ReaderOfflineAvailability = UnavailableReaderOfflineAvailability(),
    isSavedOnly: Bool = false
) -> MangaReaderTestSubject {
    makeMangaReaderSubject(
        entry: .manga(manga),
        initialChapter: initialChapter,
        preloadImageCount: preloadImageCount,
        imageSession: imageSession,
        offlineAvailability: offlineAvailability,
        isSavedOnly: isSavedOnly
    )
}
