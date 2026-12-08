import XCTest
import ito_runner
@testable import Ito

/// Chapter menu actions: read state, Mark Previous as Read, on-device bookmarks, and server actions.
@MainActor
final class MediaDetailChapterActionsTests: XCTestCase {
    private static let pluginID = "plugin.test"
    private static let identity = MediaIdentity(pluginId: pluginID, canonicalMediaId: "m1", mediaKind: .manga)
    private static let entryRef = EntryRef(kind: .manga, key: "m1")
    private static let context = PluginDeliveryContext(
        entry: PluginDeliveryEntryKey(pluginID: pluginID, mediaKind: .manga, mediaKey: "m1"),
        canonicalMediaID: "m1",
        scope: PluginServerScope(serverScopeId: "scope", serverIdentity: nil, accountGeneration: "generation", epoch: "epoch")
    )
    private static let removeAction = ActionDescriptor(id: "remove", title: "Remove", risk: .safe, inputs: [], enabled: true)

    private struct ChapterActionError: Error {}

    private struct Subject {
        let viewModel: MediaDetailViewModel<Manga>
        let progress: MediaDetailProgressFake
        let bookmarks: MediaDetailBookmarkFake
        let messages: MediaDetailMessageSpy
        let route: MediaRouteHarness<Manga>
    }

    /// Chapters are listed out of reading order so ordering bugs show up.
    private let listedChapters = [
        Manga.Chapter(key: "c3", title: nil, chapter: 3),
        Manga.Chapter(key: "c1", title: nil, chapter: 1),
        Manga.Chapter(key: "c2", title: nil, chapter: 2),
        Manga.Chapter(key: "c4", title: nil, chapter: 4)
    ]

    private func makeSubject(
        chapters: [Manga.Chapter]? = nil,
        progress: MediaDetailProgressFake = MediaDetailProgressFake(),
        bookmarks: MediaDetailBookmarkFake = MediaDetailBookmarkFake(),
        actions: (any PluginActionServicing)? = nil,
        serverState: (any MediaDetailServerStateReading)? = nil
    ) -> Subject {
        let media = Manga(key: "m1", title: "Manga", cover: nil, chapters: chapters ?? listedChapters)
        let route = MediaRouteHarness<Manga>()
        let runner = ItoRunner()
        let messages = MediaDetailMessageSpy()
        let viewModel = MediaDetailViewModel(
            media: media,
            pluginID: Self.pluginID,
            routeContext: MediaDetailRouteContext<Manga>(
                loadDetails: { try await route.load($0, operation: $1) },
                searchForRelink: { try await route.search($0, operationID: $1) },
                makeReaderDestination: { parent, selected in
                    .pages(
                        id: UUID(),
                        content: ReaderContentSource(remote: runner),
                        pluginID: Self.pluginID,
                        entry: .manga(parent),
                        chapter: selected
                    )
                },
                makeDownloadedAlternativeDestination: { _, _, _ in throw UnexpectedDownloadedAlternativeOpening() }
            ),
            dependencies: PreparedMediaDetailDependencies(
                library: MediaDetailLibraryFake(
                    state: MediaDetailLibraryState(
                        records: [MediaDetailLibraryRecord(itemID: "m1", pluginID: Self.pluginID, mediaKind: .manga)],
                        hasCustomCategories: false
                    )
                ),
                progress: progress,
                tracker: MediaDetailTrackerFake(),
                theme: MediaDetailThemeFake(),
                relink: MediaDetailRelinkFake(),
                baseline: MediaDetailBaselineFake(),
                settings: MediaDetailSettingsFake(),
                pluginMetadata: MediaDetailPluginMetadataFake(),
                discord: MediaDetailDiscordFake(),
                downloads: UnavailableMediaDetailDownloads(),
                chapterBookmarks: bookmarks,
                pluginActions: actions ?? UnavailablePluginActions(),
                serverState: serverState ?? UnavailableMediaDetailServerState()
            ),
            messagePresenter: messages,
            presentationLogger: PresentationEventCaptureSpy()
        )
        return Subject(viewModel: viewModel, progress: progress, bookmarks: bookmarks, messages: messages, route: route)
    }

    private func chapter(_ key: String) -> Manga.Chapter {
        listedChapters.first { $0.key == key }!
    }

    /// A subject whose source offers `Remove` on the series and its chapters, bound to the server.
    private func makeServerSubject(
        chapters: [Manga.Chapter]? = nil
    ) -> (subject: Subject, actions: PluginActionServiceFake, state: MediaDetailServerStateFake) {
        let actions = PluginActionServiceFake()
        actions.offers = [Self.removeAction]
        let state = MediaDetailServerStateFake()
        state.context = Self.context
        return (makeSubject(chapters: chapters, actions: actions, serverState: state), actions, state)
    }

    // MARK: Mark Previous preview

    func testPreviewCountsEarlierChaptersInReadingOrderNotListOrder() {
        let progress = MediaDetailProgressFake()
        progress.readChapterIDs[Self.identity] = ["c1"]
        let subject = makeSubject(progress: progress)

        // c3 is listed first, but c1 and c2 come before it in reading order. c1 is already read.
        let preview = subject.viewModel.markPreviousPreview(for: chapter("c3"))

        XCTAssertEqual(
            preview,
            MediaDetailMarkPreviousPreview(
                unreadCount: 1,
                alreadyReadCount: 1,
                ranges: [MediaDetailChapterRange(first: 2, last: 2)]
            )
        )
    }

    func testPreviewListsRunsOfUnreadChaptersAndBreaksThemAtReadOnes() {
        let numbers: [Double] = [6, 2, 1, 5, 4, 3]
        let chapters = numbers.map { Manga.Chapter(key: "k\(Int($0))", title: nil, chapter: $0) }
        let progress = MediaDetailProgressFake()
        progress.readChapterIDs[Self.identity] = ["k3"]
        let subject = makeSubject(chapters: chapters, progress: progress)

        let preview = subject.viewModel.markPreviousPreview(for: chapters[0])

        XCTAssertEqual(preview?.unreadCount, 4)
        XCTAssertEqual(preview?.alreadyReadCount, 1)
        XCTAssertEqual(
            preview?.ranges,
            [MediaDetailChapterRange(first: 1, last: 2), MediaDetailChapterRange(first: 4, last: 5)]
        )
    }

    func testPreviewRangesKeepDecimalChapterNumbers() {
        let chapters = [
            Manga.Chapter(key: "a", title: nil, chapter: 2),
            Manga.Chapter(key: "b", title: nil, chapter: 1.5),
            Manga.Chapter(key: "c", title: nil, chapter: 1)
        ]
        let subject = makeSubject(chapters: chapters)

        XCTAssertEqual(
            subject.viewModel.markPreviousPreview(for: chapters[0])?.ranges,
            [MediaDetailChapterRange(first: 1, last: 1.5)]
        )
    }

    func testPreviewIsNilForUnnumberedChapter() {
        let extra = Manga.Chapter(key: "extra", title: "Extra", chapter: nil)
        let subject = makeSubject(chapters: listedChapters + [extra])

        XCTAssertNil(subject.viewModel.markPreviousPreview(for: extra))
    }

    // MARK: Read state

    func testMarkingOneChapterReadIsATransactionalWriteWithoutMessages() async {
        let subject = makeSubject()

        await subject.viewModel.setChapterRead(true, for: chapter("c1"))

        XCTAssertEqual(
            subject.progress.chapterReadRequests,
            [MediaDetailProgressFake.ChapterReadRequest(
                media: Self.identity,
                mediaKey: "m1",
                chapterKey: "c1",
                read: true,
                knownChapters: [
                    ChapterRef(key: "c1", number: 1),
                    ChapterRef(key: "c2", number: 2),
                    ChapterRef(key: "c3", number: 3),
                    ChapterRef(key: "c4", number: 4)
                ]
            )]
        )
        XCTAssertEqual(subject.messages.messages, [])
    }

    func testFailedReadWriteReportsReadFailure() async {
        let progress = MediaDetailProgressFake()
        progress.chapterReadError = ChapterActionError()
        let subject = makeSubject(progress: progress)

        await subject.viewModel.setChapterRead(true, for: chapter("c1"))

        XCTAssertEqual(subject.messages.messages, [.chapterReadFailed])
    }

    func testMarkPreviousSendsTheSelectedChapterKey() async {
        let subject = makeSubject()

        await subject.viewModel.markPreviousAsRead(before: chapter("c3"))

        XCTAssertEqual(subject.progress.markPreviousRequests, ["c3"])
        XCTAssertEqual(subject.messages.messages, [])
    }

    func testFailedMarkPreviousReportsPartialRatherThanRollback() async {
        let progress = MediaDetailProgressFake()
        progress.chapterReadError = ChapterActionError()
        let subject = makeSubject(progress: progress)

        await subject.viewModel.markPreviousAsRead(before: chapter("c3"))

        XCTAssertEqual(subject.messages.messages, [.markPreviousPartial])
    }

    func testReadSyncStatusComesFromTheServerStateAndIsAbsentWhenUnavailable() async {
        let state = MediaDetailServerStateFake()
        state.status = .waiting(2)
        let withState = makeSubject(serverState: state)
        let unavailable = makeSubject()

        let known = await withState.viewModel.readSyncStatus()
        let unknown = await unavailable.viewModel.readSyncStatus()

        XCTAssertEqual(known, .waiting(2))
        XCTAssertNil(unknown)
    }

    // MARK: Bookmarks

    func testBookmarkWriteRecordsTheDesiredStateAndUpdatesTheDisplay() async {
        let subject = makeSubject()
        let target = chapter("c2")
        await subject.viewModel.refreshChapterBookmarks()

        await subject.viewModel.setBookmarked(true, for: target)
        XCTAssertTrue(subject.viewModel.isBookmarked(target))

        await subject.viewModel.setBookmarked(false, for: target)
        XCTAssertFalse(subject.viewModel.isBookmarked(target))

        XCTAssertEqual(subject.bookmarks.writeRequests.map(\.bookmarked), [true, false])
        XCTAssertEqual(subject.messages.messages, [])
    }

    func testUnavailableBookmarkStoreReportsUnavailableAndShowsNoBookmark() async {
        let bookmarks = MediaDetailBookmarkFake()
        bookmarks.writeError = ChapterBookmarkUnavailableError()
        let subject = makeSubject(bookmarks: bookmarks)
        let target = chapter("c2")
        await subject.viewModel.refreshChapterBookmarks()

        await subject.viewModel.setBookmarked(true, for: target)

        XCTAssertFalse(subject.viewModel.isBookmarked(target))
        XCTAssertEqual(subject.messages.messages, [.chapterBookmarkUnavailable])
    }

    func testFailedBookmarkWriteReportsFailure() async {
        let bookmarks = MediaDetailBookmarkFake()
        bookmarks.writeError = ChapterActionError()
        let subject = makeSubject(bookmarks: bookmarks)

        await subject.viewModel.setBookmarked(true, for: chapter("c2"))

        XCTAssertEqual(subject.messages.messages, [.chapterBookmarkFailed])
    }

    func testFailedBookmarkReloadReportsStaleDisplayOnce() async {
        let bookmarks = MediaDetailBookmarkFake()
        let subject = makeSubject(bookmarks: bookmarks)
        await subject.viewModel.refreshChapterBookmarks()
        XCTAssertEqual(subject.messages.messages, [])

        bookmarks.refreshError = ChapterActionError()
        await subject.viewModel.refreshChapterBookmarks()

        XCTAssertEqual(subject.messages.messages, [.chapterBookmarksLoadFailed])
    }

    /// A reload for the series the screen left is still running when the relink's own reload starts. Whatever it
    /// finally leaves in the store, only keys loaded for the new series are ever shown.
    func testALateBookmarkReloadAfterARelinkNeverShowsTheOldSeriesKeys() async {
        let oldSeries = Self.identity
        let newSeries = MediaIdentity(pluginId: Self.pluginID, canonicalMediaId: "m2", mediaKind: .manga)
        let bookmarks = MediaDetailBookmarkFake()
        bookmarks.keysByMedia = [oldSeries: ["old"], newSeries: ["new"]]
        bookmarks.hold(oldSeries)
        let subject = makeSubject(bookmarks: bookmarks)
        // The first load for the old series is under way inside the service.
        await bookmarks.waitUntilRefreshing(oldSeries)

        let relinked = Manga(key: "m2", title: "Linked", cover: nil, chapters: [Manga.Chapter(key: "new", title: nil, chapter: 1)])
        subject.route.loadResponses = [.value(relinked)]
        subject.viewModel.openRelink()
        await subject.viewModel.performRelink(with: relinked)
        XCTAssertEqual(subject.viewModel.mediaIdentity, newSeries)

        // The old reload finishes late and writes its keys into the service.
        bookmarks.release(oldSeries)
        await subject.viewModel.refreshChapterBookmarks()

        let oldKey = Manga.Chapter(key: "old", title: nil, chapter: 1)
        let newKey = Manga.Chapter(key: "new", title: nil, chapter: 1)
        XCTAssertFalse(subject.viewModel.isBookmarked(oldKey))
        XCTAssertTrue(subject.viewModel.isBookmarked(newKey))
        XCTAssertEqual(bookmarks.refreshRequests, [oldSeries, newSeries])
        XCTAssertEqual(subject.messages.messages, [])
    }

    // MARK: Server actions: availability

    func testWithoutAnActionServiceNoServerSurfaceAppearsAndNothingRuns() async {
        let subject = makeSubject()

        await subject.viewModel.probeServerActions()

        XCTAssertFalse(subject.viewModel.serverActions.sourceSupportsActions)
        XCTAssertTrue(subject.viewModel.serverActions.entryActions.isEmpty)
        XCTAssertFalse(subject.viewModel.serverActions.offersChapterActions)
        subject.viewModel.serverActions.beginSelection()
        XCTAssertFalse(subject.viewModel.serverActions.isSelecting)

        await subject.viewModel.chooseServerActions(for: chapter("c1"))
        XCTAssertNil(subject.viewModel.serverActions.picker)
        XCTAssertEqual(subject.messages.messages, [.serverActionsLoadFailed])
    }

    func testProbeLoadsEntryActionsForTheSeriesAndProbesChaptersWithTheFirstOne() async {
        let server = makeServerSubject()

        await server.subject.viewModel.probeServerActions()

        XCTAssertEqual(server.subject.viewModel.serverActions.entryActions, [Self.removeAction])
        XCTAssertTrue(server.subject.viewModel.serverActions.sourceSupportsActions)
        XCTAssertTrue(server.subject.viewModel.serverActions.offersChapterActions)
        XCTAssertEqual(
            server.actions.offeredQueries.map(\.target),
            [
                .entry(entry: Self.entryRef),
                .chapters(entry: Self.entryRef, chapters: [ChapterRef(key: "c1", number: 1)])
            ]
        )
    }

    func testASourceThatOffersNoChapterActionsHasNoSelectionMode() async {
        let server = makeServerSubject()
        server.actions.offers = []

        await server.subject.viewModel.probeServerActions()
        server.subject.viewModel.serverActions.beginSelection()

        XCTAssertFalse(server.subject.viewModel.serverActions.offersChapterActions)
        XCTAssertFalse(server.subject.viewModel.serverActions.isSelecting)
    }

    // MARK: Server actions: selection mode

    func testSelectionSendsExactlyTheSelectedChapterKeysInReadingOrder() async {
        let server = makeServerSubject()
        let model = server.subject.viewModel.serverActions
        await server.subject.viewModel.probeServerActions()

        model.beginSelection()
        model.toggleSelection("c3")
        model.toggleSelection("c1")
        model.toggleSelection("c2")
        model.toggleSelection("c2")
        XCTAssertEqual(server.subject.viewModel.selectedServerChapterKeys, ["c1", "c3"])

        await server.subject.viewModel.chooseServerActionsForSelection()

        XCTAssertEqual(
            server.actions.offeredQueries.last?.target,
            .chapters(entry: Self.entryRef, chapters: [ChapterRef(key: "c1", number: 1), ChapterRef(key: "c3", number: 3)])
        )
        XCTAssertEqual(model.picker?.target, .chapters(["c1", "c3"]))
        XCTAssertEqual(model.picker?.actions, [Self.removeAction])
    }

    func testRunningAnActionOnTheSelectionUsesTheBoundContextAndEndsSelection() async {
        let server = makeServerSubject()
        let model = server.subject.viewModel.serverActions
        server.actions.results = [ActionResult(outcome: .done, effects: [])]
        await server.subject.viewModel.probeServerActions()
        model.beginSelection()
        model.toggleSelection("c4")

        await model.perform(actionID: "remove", target: .chapters(["c4"]))

        XCTAssertEqual(server.actions.invocations.count, 1)
        XCTAssertEqual(server.actions.invocations.first?.actionID, "remove")
        XCTAssertEqual(server.actions.invocations.first?.entry, Self.context)
        XCTAssertEqual(
            server.actions.invocations.first?.query.target,
            .chapters(entry: Self.entryRef, chapters: [ChapterRef(key: "c4", number: 4)])
        )
        XCTAssertEqual(server.subject.messages.messages, [.serverActionDone])
        XCTAssertFalse(model.isSelecting)
        XCTAssertTrue(model.selectedKeys.isEmpty)
    }

    func testSelectionDropsChaptersTheSeriesNoLongerLists() async {
        let server = makeServerSubject()
        let model = server.subject.viewModel.serverActions
        await server.subject.viewModel.probeServerActions()
        model.beginSelection()
        model.selectAll(["c1", "c2", "c3"])

        model.prune(toListed: ["c1", "c3"])

        XCTAssertEqual(model.selectedKeys, ["c1", "c3"])
    }

    // MARK: Server actions: results

    func testAnActionOnAnUnboundSeriesRunsNothing() async {
        let server = makeServerSubject()
        server.state.context = nil

        await server.subject.viewModel.serverActions.perform(actionID: "remove", target: .entry)

        XCTAssertTrue(server.actions.invocations.isEmpty)
        XCTAssertEqual(server.subject.messages.messages, [.serverActionsNotBound])
    }

    func testAnActionThatReturnsNoResultIsNeverReportedAsDone() async {
        let server = makeServerSubject()
        server.actions.invokeError = PluginActionServiceFake.Failure()

        await server.subject.viewModel.serverActions.perform(actionID: "remove", target: .entry)

        XCTAssertEqual(server.subject.messages.messages, [.serverActionNotFinished])
        XCTAssertNil(server.subject.viewModel.serverActions.banner)
    }

    func testStartedIsReportedAsStartedNotAsDone() async {
        let server = makeServerSubject()
        server.actions.results = [ActionResult(outcome: .started, effects: [])]

        await server.subject.viewModel.serverActions.perform(actionID: "remove", target: .entry)

        XCTAssertEqual(server.subject.messages.messages, [.serverActionStarted])
        XCTAssertNil(server.subject.viewModel.serverActions.banner)
    }

    func testAPartialResultOffersARetryForExactlyTheFailedChapters() async {
        let server = makeServerSubject()
        let model = server.subject.viewModel.serverActions
        server.actions.results = [
            ActionResult(
                outcome: .partial(succeeded: 1, failed: 1, failures: [ItemFailure(id: "c3", code: "x")]),
                effects: []
            ),
            ActionResult(outcome: .done, effects: [])
        ]

        await model.perform(actionID: "remove", target: .chapters(["c1", "c3"]))

        XCTAssertEqual(server.subject.messages.messages, [.serverActionPartial(succeeded: 1, failed: 1)])
        XCTAssertEqual(
            model.banner,
            .partial(succeeded: 1, failed: 1, retry: MediaDetailServerRetry(actionID: "remove", target: .chapter("c3")))
        )

        await model.retryFailed()

        XCTAssertEqual(
            server.actions.invocations.last?.query.target,
            .chapter(entry: Self.entryRef, chapter: ChapterRef(key: "c3", number: 3))
        )
        XCTAssertNil(model.banner)
    }

    func testAPartialResultNamingUnknownItemsOffersNoRetry() async {
        let server = makeServerSubject()
        let model = server.subject.viewModel.serverActions
        server.actions.results = [
            ActionResult(
                outcome: .partial(succeeded: 1, failed: 1, failures: [ItemFailure(id: "other", code: "x")]),
                effects: []
            )
        ]

        await model.perform(actionID: "remove", target: .chapters(["c1", "c3"]))

        XCTAssertEqual(model.banner, .partial(succeeded: 1, failed: 1, retry: nil))
    }

    func testAnUnconfirmedResultLocksServerActionsAndSendsNothingMore() async {
        let server = makeServerSubject()
        let model = server.subject.viewModel.serverActions
        server.actions.results = [ActionResult(outcome: .unknown, effects: [.reloadEntry])]

        await model.perform(actionID: "remove", target: .entry)

        XCTAssertEqual(server.subject.messages.messages, [.serverActionUnknown])
        XCTAssertEqual(model.banner, .unconfirmed)
        XCTAssertFalse(model.canStartAction)

        let offeredBefore = server.actions.offeredQueries.count
        await model.perform(actionID: "remove", target: .entry)
        await model.chooseActions(for: .chapter("c1"))

        XCTAssertEqual(server.actions.invocations.count, 1)
        XCTAssertEqual(server.actions.offeredQueries.count, offeredBefore)
    }

    // MARK: Binding the series to its server

    func testALiveLoadedSeriesIsReportedToTheServerSeamWithItsChapterKeys() async {
        let state = MediaDetailServerStateFake()
        let subject = makeSubject(serverState: state)
        let loaded = Manga(key: "m1", title: "Manga", cover: nil, chapters: listedChapters)

        await subject.viewModel.bindServerEntry(loaded: loaded)

        XCTAssertEqual(
            state.detailLoads,
            [MediaDetailServerStateFake.DetailLoad(media: Self.identity, mediaKey: "m1", chapterKeys: ["c3", "c1", "c2", "c4"])]
        )
        XCTAssertEqual(subject.messages.messages, [])
    }

    func testBookmarksReloadAfterTheSeriesIsTiedToItsServer() async {
        let bookmarks = MediaDetailBookmarkFake()
        let subject = makeSubject(bookmarks: bookmarks, serverState: MediaDetailServerStateFake())
        await subject.viewModel.refreshChapterBookmarks()
        let before = bookmarks.refreshRequests.count

        await subject.viewModel.bindServerEntry(loaded: Manga(key: "m1", title: "Manga", cover: nil, chapters: listedChapters))

        XCTAssertEqual(bookmarks.refreshRequests.count, before + 1)
    }

    func testWithoutAServerSeamTheLoadBindsNothingAndShowsNoError() async {
        let subject = makeSubject()

        await subject.viewModel.bindServerEntry(loaded: Manga(key: "m1", title: "Manga", cover: nil, chapters: listedChapters))

        XCTAssertEqual(subject.messages.messages, [])
    }
}
