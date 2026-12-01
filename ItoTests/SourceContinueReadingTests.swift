import Combine
import XCTest
import ito_runner
@testable import Ito

@MainActor
final class SourceContinueReadingTests: XCTestCase {
    func testBrowseAllStartsAnEmptyQueryEvenWithoutFilterValues() async {
        let context = PR7BSourceRunnerContextSpy()
        context.capabilitiesResult = .success(.init(flags: [.browse], sort: nil, sections: []))
        let viewModel = makeViewModel(provider: PR7BSourceRunnerProviderSpy(contexts: [context]))
        await viewModel.loadIfNeeded()
        let searched = expectation(description: "Empty-query browse completed")
        let subscription = viewModel.$searchPhase
            .dropFirst()
            .filter { $0 == .empty }
            .sink { _ in searched.fulfill() }

        viewModel.browseAll()
        await fulfillment(of: [searched], timeout: 2)

        XCTAssertEqual(context.searchInvocations.last?.query, "")
        XCTAssertEqual(context.searchInvocations.last?.filterCount, 0)
        subscription.cancel()
        viewModel.cancelActiveOperations()
    }

    func testHomeFilterMapsOnlyAdvertisedCompatibleWireValues() async {
        let context = PR7BSourceRunnerContextSpy()
        let toggle = Control(id: "enabled", title: "Enabled", kind: .toggle(.init(defaultValue: false)))
        context.capabilitiesResult = .success(.init(
            flags: [.browse],
            sort: nil,
            sections: [.init(id: "filters", title: "Filters", controls: [toggle])]
        ))
        context.searchResult = .success(.init(
            entries: [.manga(Manga(key: "result", title: "Result"))],
            hasNextPage: false
        ))
        let viewModel = makeViewModel(provider: PR7BSourceRunnerProviderSpy(contexts: [context]))
        await viewModel.loadIfNeeded()
        let searched = expectation(description: "Home filter browse completed")
        let subscription = viewModel.$searchPhase
            .dropFirst()
            .filter { $0 == .content }
            .sink { _ in searched.fulfill() }

        XCTAssertTrue(viewModel.applyHomeFilter(FilterItem(type: "toggle", name: "enabled", value: .boolean(true))))
        await fulfillment(of: [searched], timeout: 2)
        XCTAssertEqual(context.searchInvocations.last?.filterCount, 1)
        XCTAssertFalse(viewModel.applyHomeFilter(FilterItem(type: "integer", name: "enabled", value: .int(1))))
        subscription.cancel()
        viewModel.cancelActiveOperations()
    }

    func testSelectionIsSavedSourceAndKindScopedNewestFirstAndCarriesResumeGroup() async throws {
        let manga = try sourceItem(
            key: "shared",
            kind: .manga,
            plugin: "source",
            storedID: "source\u{1F}manga\u{1F}shared"
        )
        let anime = try sourceItem(key: "shared", kind: .anime, plugin: "source")
        let otherSource = try sourceItem(key: "other", kind: .novel, plugin: "other")
        let history = [
            historyEntry(key: "shared", kind: .manga, plugin: "source", date: 1, title: "Older"),
            historyEntry(key: "shared", kind: .anime, plugin: "source", date: 3, title: "Episode", groupID: "dub-id"),
            historyEntry(key: "shared", kind: .manga, plugin: "source", date: 4, title: "Newest", groupID: "scan-id"),
            historyEntry(key: "missing", kind: .manga, plugin: "source", date: 5, title: "Not saved"),
            historyEntry(key: "other", kind: .novel, plugin: "other", date: 6, title: "Other source")
        ]

        let result = await SourceContinueReadingBuilder.make(
            pluginID: "source",
            libraryItems: [manga, anime, otherSource],
            history: history,
            progress: HistoryProgressFake()
        )

        XCTAssertEqual(result.map(\.mediaIdentity), [manga.mediaIdentity, anime.mediaIdentity])
        XCTAssertEqual(result.map(\.subtitle), ["Newest", "Episode"])
        XCTAssertEqual(result[0].openIntent.preferredScanlatorID, "scan-id")
        XCTAssertEqual(result[1].openIntent.preferredScanlatorID, "dub-id")
        guard case .manga(let mangaEntry) = result[0].entry,
              case .anime(let animeEntry) = result[1].entry else {
            return XCTFail("Continuation entries must preserve their media kind")
        }
        XCTAssertEqual(mangaEntry.key, "shared")
        XCTAssertEqual(animeEntry.key, "shared")
    }

    func testOnlyFreshCompleteCatalogCanProveAllLogicalUnitsConsumed() async throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let catalog = ChapterCatalog(scope: .allEligible, completeness: .complete)
        let manga = Manga(
            key: "series",
            title: "Series",
            chapters: [
                Chapter(key: "one-a", chapter: 1, scanlator: "A", scanlatorID: "a", logicalUnitID: "unit-1"),
                Chapter(key: "one-b", chapter: 1, scanlator: "B", scanlatorID: "b", logicalUnitID: "unit-1"),
                Chapter(key: "two", chapter: 2, scanlator: "A", scanlatorID: "a", logicalUnitID: "unit-2")
            ],
            catalog: catalog
        )
        let item = Ito.LibraryItem(
            id: "series",
            title: "Series",
            coverUrl: nil,
            pluginId: "source",
            isAnime: false,
            pluginType: .manga,
            rawPayload: try JSONEncoder().encode(manga),
            anilistId: nil
        )
        let history = historyEntry(
            key: "series", kind: .manga, plugin: "source", date: 1, title: "Last"
        )
        let basis = LibrarySnapshotBasis(
            snapshot: SeriesOfflineSnapshot(
                catalogScope: .complete,
                payloadSHA256: "current",
                refreshedAt: now
            ),
            currentPayloadSHA256: "current",
            catalog: [
                ChapterFacts(key: "one-a", number: 1, logicalUnitID: "unit-1"),
                ChapterFacts(key: "one-b", number: 1, logicalUnitID: "unit-1"),
                ChapterFacts(key: "two", number: 2, logicalUnitID: "unit-2")
            ]
        )
        let progress = HistoryProgressFake()
        progress.finishedChapterKeys = ["one-a", "two"]

        let completed = await SourceContinueReadingBuilder.make(
            pluginID: "source",
            libraryItems: [item],
            history: [history],
            progress: progress,
            snapshotBasis: { $0 == item.mediaIdentity ? basis : nil },
            now: now
        )
        XCTAssertTrue(completed.isEmpty)

        progress.finishedChapterKeys.remove("two")
        let unread = await SourceContinueReadingBuilder.make(
            pluginID: "source",
            libraryItems: [item],
            history: [history],
            progress: progress,
            snapshotBasis: { _ in basis },
            now: now
        )
        XCTAssertEqual(unread.count, 1)

        progress.finishedChapterKeys.insert("two")
        let staleBasis = LibrarySnapshotBasis(
            snapshot: SeriesOfflineSnapshot(
                catalogScope: .complete,
                payloadSHA256: "current",
                refreshedAt: now.addingTimeInterval(-SeriesOfflineCoverage.freshnessWindow - 1)
            ),
            currentPayloadSHA256: "current",
            catalog: basis.catalog
        )
        let stale = await SourceContinueReadingBuilder.make(
            pluginID: "source",
            libraryItems: [item],
            history: [history],
            progress: progress,
            snapshotBasis: { _ in staleBasis },
            now: now
        )
        XCTAssertEqual(stale.count, 1)
    }
    func testSelectionCapsNewestUniqueMediaEntriesAtTen() async throws {
        let items = try (0..<12).map { try sourceItem(key: "series-\($0)", kind: .manga, plugin: "source") }
        let history = (0..<12).map {
            historyEntry(key: "series-\($0)", kind: .manga, plugin: "source", date: TimeInterval($0), title: "Chapter")
        }

        let result = await SourceContinueReadingBuilder.make(
            pluginID: "source",
            libraryItems: items,
            history: history,
            progress: HistoryProgressFake()
        )

        XCTAssertEqual(result.count, 10)
        XCTAssertEqual(result.first?.mediaIdentity.canonicalMediaId, items[11].mediaIdentity.canonicalMediaId)
    }
    func testSubtitleFallsBackToLocalizedFactualUnitNumber() async throws {
        let manga = try sourceItem(key: "manga", kind: .manga, plugin: "source")
        let anime = try sourceItem(key: "anime", kind: .anime, plugin: "source")
        let history = [
            historyEntry(
                key: "manga", kind: .manga, plugin: "source", date: 1,
                title: nil, chapterNumber: 2.5
            ),
            historyEntry(
                key: "anime", kind: .anime, plugin: "source", date: 2,
                title: nil, chapterNumber: 12
            )
        ]

        let result = await SourceContinueReadingBuilder.make(
            pluginID: "source",
            libraryItems: [manga, anime],
            history: history,
            progress: HistoryProgressFake()
        )

        XCTAssertEqual(result.map(\.subtitle), ["Episode 12", "Chapter 2.5"])
    }

    func testIncognitoHidesContinueReadingAndClearedHistoryCannotBeResurrectedByProgressUpdates() async throws {
        let pluginID = pr7bPlugin().id
        let item = try sourceItem(key: "saved", kind: .manga, plugin: pluginID)
        let record = historyEntry(
            key: "saved", kind: .manga, plugin: pluginID, date: 1, title: "Chapter"
        )
        let library = CurrentValueSubject<[Ito.LibraryItem], Never>([item])
        let history = HistoryServiceFake(history: [record])
        let privacy = CurrentValueSubject<Bool, Never>(false)
        let progress = SourceContinueReadingProgressFake()
        let dependencies = PreparedSourceContinueReadingDependencies(
            libraryItems: library.eraseToAnyPublisher(),
            history: history,
            progress: progress,
            incognitoMode: privacy.eraseToAnyPublisher(),
            snapshotBasis: { _ in nil }
        )
        let viewModel = makeViewModel(
            provider: PR7BSourceRunnerProviderSpy(),
            continueReadingDependencies: dependencies
        )

        let populated = expectation(description: "Initial history is published")
        let populatedSubscription = viewModel.$continueReading
            .dropFirst()
            .filter { !$0.isEmpty }
            .sink { _ in populated.fulfill() }
        await fulfillment(of: [populated], timeout: 2)
        populatedSubscription.cancel()

        let cleared = expectation(description: "Cleared history removes continuation")
        let clearedSubscription = viewModel.$continueReading
            .dropFirst()
            .filter(\.isEmpty)
            .sink { _ in cleared.fulfill() }
        history.publish([])
        progress.publishChange()
        await fulfillment(of: [cleared], timeout: 2)
        clearedSubscription.cancel()
        XCTAssertTrue(viewModel.continueReading.isEmpty)

        let repopulated = expectation(description: "History publisher updates are observed")
        let repopulatedSubscription = viewModel.$continueReading
            .dropFirst()
            .filter { !$0.isEmpty }
            .sink { _ in repopulated.fulfill() }
        history.publish([record])
        await fulfillment(of: [repopulated], timeout: 2)
        repopulatedSubscription.cancel()

        let hidden = expectation(description: "Incognito hides persisted history")
        let hiddenSubscription = viewModel.$continueReading
            .dropFirst()
            .filter(\.isEmpty)
            .sink { _ in hidden.fulfill() }
        privacy.send(true)
        await fulfillment(of: [hidden], timeout: 2)
        hiddenSubscription.cancel()
        XCTAssertTrue(viewModel.continueReading.isEmpty)
    }

    func testASuspendedSnapshotBasisCannotPublishAfterHistoryClearsOrIncognitoStarts() async throws {
        let pluginID = pr7bPlugin().id
        let catalog = ChapterCatalog(scope: .allEligible, completeness: .complete)
        let manga = Manga(
            key: "saved",
            title: "Saved",
            chapters: [Chapter(key: "one", chapter: 1, scanlator: "A", scanlatorID: "a")],
            catalog: catalog
        )
        let item = Ito.LibraryItem(
            id: "saved",
            title: "Saved",
            coverUrl: nil,
            pluginId: pluginID,
            isAnime: false,
            pluginType: .manga,
            rawPayload: try JSONEncoder().encode(manga),
            anilistId: nil
        )
        let stale = historyEntry(key: "saved", kind: .manga, plugin: pluginID, date: 1, title: "Stale")
        let fresh = historyEntry(key: "saved", kind: .manga, plugin: pluginID, date: 2, title: "Fresh")
        let library = CurrentValueSubject<[Ito.LibraryItem], Never>([item])
        let history = HistoryServiceFake(history: [stale])
        let privacy = CurrentValueSubject<Bool, Never>(false)
        let entered = expectation(description: "Snapshot basis lookup was entered")
        let snapshot = SuspendedSnapshotBasisSpy(entered: entered)
        let dependencies = PreparedSourceContinueReadingDependencies(
            libraryItems: library.eraseToAnyPublisher(),
            history: history,
            progress: SourceContinueReadingProgressFake(),
            incognitoMode: privacy.eraseToAnyPublisher(),
            snapshotBasis: { await snapshot.snapshotBasis($0) }
        )
        let viewModel = makeViewModel(
            provider: PR7BSourceRunnerProviderSpy(),
            continueReadingDependencies: dependencies
        )
        var published: [[String?]] = []
        let subscription = viewModel.$continueReading.sink { published.append($0.map(\.subtitle)) }
        defer {
            snapshot.release()
            subscription.cancel()
        }

        await fulfillment(of: [entered], timeout: 2)
        history.publish([])
        privacy.send(true)
        snapshot.release()

        let refreshed = expectation(description: "Fresh history publishes after the stale build resumes")
        let refreshedSubscription = viewModel.$continueReading
            .filter { $0.map(\.subtitle) == ["Fresh"] }
            .sink { _ in refreshed.fulfill() }
        defer { refreshedSubscription.cancel() }
        privacy.send(false)
        history.publish([fresh])
        await fulfillment(of: [refreshed], timeout: 2)

        XCTAssertFalse(
            published.contains { $0.contains("Stale") },
            "A suspended snapshot must not publish after its history was cleared or incognito started"
        )
        XCTAssertEqual(viewModel.continueReading.map(\.subtitle), ["Fresh"])
    }

    func testProgressIsReportedOnlyWhenChapterCompletionOrTextLengthProvesIt() async throws {
        let novel = try sourceItem(key: "novel", kind: .novel, plugin: "source")
        let manga = try sourceItem(key: "manga", kind: .manga, plugin: "source")
        let textRecord = historyEntry(
            key: "novel", kind: .novel, plugin: "source", date: 2,
            title: "Text", format: .text, textLength: 200
        )
        let pageRecord = historyEntry(
            key: "manga", kind: .manga, plugin: "source", date: 1,
            title: "Pages", format: .pages
        )
        let progress = HistoryProgressFake()
        progress.positions[textRecord.record.chapterKey] = 75
        progress.positions[pageRecord.record.chapterKey] = 4

        let result = await SourceContinueReadingBuilder.make(
            pluginID: "source",
            libraryItems: [novel, manga],
            history: [textRecord, pageRecord],
            progress: progress
        )

        XCTAssertEqual(result.first?.progress, 0.375)
        XCTAssertNil(result.last?.progress)
        progress.finishedChapterKeys.insert(pageRecord.record.chapterKey)
        let completed = await SourceContinueReadingBuilder.make(
            pluginID: "source",
            libraryItems: [novel, manga],
            history: [pageRecord],
            progress: progress
        )
        XCTAssertEqual(completed.first?.progress, 1)
    }

    func testRefreshFailureRetainsPublishedHomeAndReportsNonblockingError() async {
        let context = PR7BSourceRunnerContextSpy()
        context.homeResult = .success(pr7bHome(ids: ["initial"]))
        let viewModel = makeViewModel(provider: PR7BSourceRunnerProviderSpy(contexts: [context]))
        await viewModel.loadIfNeeded()
        let retainedHome = viewModel.homeLayout
        context.homeResult = .failure(PluginCallError(kind: .needsSettings, message: "Rejected"))

        await viewModel.refresh()

        XCTAssertEqual(viewModel.phase, .content)
        XCTAssertEqual(viewModel.homeLayout?.components.first?.title, retainedHome?.components.first?.title)
        XCTAssertNotNil(viewModel.refreshError)
        XCTAssertTrue(viewModel.failureNeedsSettings)
        XCTAssertFalse(viewModel.isRefreshing)
    }

    func testSupersededRefreshFailureCannotReplaceNewHome() async {
        let initial = PR7BSourceRunnerContextSpy()
        initial.homeResult = .success(pr7bHome(ids: ["initial"]))
        let stale = PR7BSourceRunnerContextSpy()
        stale.suspendsHome = true
        let staleSuspended = expectation(description: "Stale refresh suspended")
        stale.onHomeSuspended = { staleSuspended.fulfill() }
        let fresh = PR7BSourceRunnerContextSpy()
        fresh.homeResult = .success(pr7bHome(ids: ["fresh"]))
        let provider = PR7BSourceRunnerProviderSpy(contexts: [initial])
        let viewModel = makeViewModel(provider: provider)
        await viewModel.loadIfNeeded()
        provider.contexts = [stale, fresh]

        let staleRefresh = Task { await viewModel.refresh() }
        await fulfillment(of: [staleSuspended], timeout: 2)
        XCTAssertTrue(viewModel.isRefreshing)
        await viewModel.refresh()
        stale.completeHome(with: .failure(PR7BTestFailure.failed))
        await staleRefresh.value

        XCTAssertEqual(viewModel.phase, .content)
        XCTAssertEqual(viewModel.homeLayout?.components.first?.title, "fresh")
        XCTAssertNil(viewModel.refreshError)
        XCTAssertFalse(viewModel.isRefreshing)
    }

    func testCancellingRefreshSettlesSpinnerAndKeepsHome() async {
        let context = PR7BSourceRunnerContextSpy()
        context.homeResult = .success(pr7bHome(ids: ["initial"]))
        let viewModel = makeViewModel(provider: PR7BSourceRunnerProviderSpy(contexts: [context]))
        await viewModel.loadIfNeeded()
        let retainedHome = viewModel.homeLayout
        context.suspendsHome = true
        let refreshSuspended = expectation(description: "Refresh suspended")
        context.onHomeSuspended = { refreshSuspended.fulfill() }
        let settled = expectation(description: "Refresh indicator settled")
        let subscription = viewModel.$isRefreshing
            .dropFirst()
            .filter { !$0 }
            .sink { _ in settled.fulfill() }

        let refresh = Task { await viewModel.refresh() }
        await fulfillment(of: [refreshSuspended], timeout: 2)
        XCTAssertTrue(viewModel.isRefreshing)
        refresh.cancel()
        await fulfillment(of: [settled], timeout: 2)
        context.completeHome(with: .failure(CancellationError()))
        await refresh.value
        subscription.cancel()

        XCTAssertEqual(viewModel.phase, .content)
        XCTAssertEqual(viewModel.homeLayout?.components.first?.title, retainedHome?.components.first?.title)
        XCTAssertFalse(viewModel.isRefreshing)
        XCTAssertNil(viewModel.refreshError)
    }

    func testSettingsInvalidationCannotCreateListingFromRetiredContext() async {
        let initial = PR7BSourceRunnerContextSpy()
        initial.homeResult = .success(pr7bHome(ids: ["initial"]))
        let fresh = PR7BSourceRunnerContextSpy()
        fresh.suspendsHome = true
        let refreshSuspended = expectation(description: "Settings refresh suspended")
        fresh.onHomeSuspended = { refreshSuspended.fulfill() }
        let provider = PR7BSourceRunnerProviderSpy(contexts: [initial])
        let viewModel = makeViewModel(provider: provider)
        await viewModel.loadIfNeeded()
        provider.contexts = [fresh]

        let settingsRefresh = Task { await viewModel.reloadAfterSettingsChange() }
        await fulfillment(of: [refreshSuspended], timeout: 2)

        XCTAssertNil(viewModel.listingDestination(
            listing: Listing(id: "listing", name: "Listing", kind: MediaKind.manga.wireValue),
            title: "Listing",
            operationID: UUID()
        ))
        fresh.completeHome(with: .success(pr7bHome(ids: ["fresh"])))
        await settingsRefresh.value
        XCTAssertEqual(viewModel.homeLayout?.components.first?.title, "fresh")
    }

    private func makeViewModel(
        provider: PR7BSourceRunnerProviderSpy,
        continueReadingDependencies: PreparedSourceContinueReadingDependencies? = nil
    ) -> SourceViewModel {
        let publisher = PR7BPluginStatePublisherSpy()
        publisher.currentPlugins[pr7bPlugin().id] = pr7bPlugin()
        return SourceViewModel(
            plugin: pr7bPlugin(),
            runnerProvider: provider,
            pluginStatePublisher: publisher,
            fileDeletion: PR7BFileDeletionSpy(),
            messagePresenter: PR7BMessagePresenterSpy(),
            searchDebounceNanoseconds: nil,
            continueReadingDependencies: continueReadingDependencies
        )
    }

    private func sourceItem(
        key: String,
        kind: MediaKind,
        plugin: String,
        storedID: String? = nil
    ) throws -> Ito.LibraryItem {
        let payload: Data
        switch kind {
        case .manga: payload = try JSONEncoder().encode(Manga(key: key, title: key))
        case .anime: payload = try JSONEncoder().encode(Anime(key: key, title: key))
        case .novel: payload = try JSONEncoder().encode(Novel(key: key, title: key))
        }
        return Ito.LibraryItem(
            id: storedID ?? key,
            title: key,
            coverUrl: nil,
            pluginId: plugin,
            isAnime: kind == .anime,
            pluginType: kind,
            rawPayload: payload,
            anilistId: nil
        )
    }

    private func historyEntry(
        key: String,
        kind: MediaKind,
        plugin: String,
        date: TimeInterval,
        title: String?,
        chapterNumber: Double? = nil,
        groupID: String? = nil,
        format: HistoryReaderFormat? = nil,
        textLength: Int? = nil
    ) -> HistoryEntry {
        HistoryEntry(record: ReadingHistoryRecord(
            mediaKey: key,
            title: key,
            coverUrl: nil,
            pluginId: plugin,
            mediaKind: kind,
            chapterKey: "chapter-\(key)-\(date)",
            chapterTitle: title,
            chapterNumber: chapterNumber,
            scanlatorID: groupID,
            format: format,
            textLength: textLength,
            readAt: Date(timeIntervalSince1970: date)
        ))
    }
}

@MainActor
private final class SourceContinueReadingProgressFake: HistoryProgressReading {
    private let subject = PassthroughSubject<Void, Never>()
    var progressWillChange: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }

    func publishChange() {
        subject.send()
    }

    func isFinished(_ series: HistorySeriesKey, chapterKey: String, chapterNumber: Float?) -> Bool {
        false
    }

    func savedPosition(_ series: HistorySeriesKey, chapterKey: String) -> Double? {
        nil
    }
}

@MainActor
private final class SuspendedSnapshotBasisSpy {
    private let entered: XCTestExpectation
    private var releaseGate: CheckedContinuation<Void, Never>?
    private var isGated = true
    private var isReleased = false

    init(entered: XCTestExpectation) {
        self.entered = entered
    }

    func snapshotBasis(_: MediaIdentity) async -> LibrarySnapshotBasis? {
        guard isGated else { return nil }
        isGated = false
        entered.fulfill()
        guard !isReleased else { return nil }
        await withCheckedContinuation { releaseGate = $0 }
        return nil
    }

    func release() {
        isReleased = true
        releaseGate?.resume()
        releaseGate = nil
    }
}
