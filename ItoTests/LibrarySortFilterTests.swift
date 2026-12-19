import Combine
import XCTest
import ito_runner
@testable import Ito

@MainActor
final class LibrarySortFilterTests: XCTestCase {
    // MARK: - Order

    func testRecentlyAddedPutsNewestFirstAndUndatedSeriesLastInEitherDirection() {
        let old = item("old", "Alpha", addedAt: date(1))
        let new = item("new", "Beta", addedAt: date(3))
        let undated = item("undated", "Aardvark")
        let items = [undated, old, new]

        let newest = LibrarySortFilterEngine.sorted(items, by: LibrarySort(option: .recentlyAdded, ascending: false), facts: .init())
        XCTAssertEqual(newest.map(\.id), ["new", "old", "undated"])
        let oldest = LibrarySortFilterEngine.sorted(items, by: LibrarySort(option: .recentlyAdded, ascending: true), facts: .init())
        XCTAssertEqual(oldest.map(\.id), ["old", "new", "undated"])
    }

    func testTiesKeepTitleOrder() {
        let items = ["a", "b", "c", "d"].map { item($0, $0.uppercased(), addedAt: date(5)) }
        let sorted = LibrarySortFilterEngine.sorted(items, by: LibrarySort(option: .recentlyAdded, ascending: false), facts: .init())
        XCTAssertEqual(sorted.map(\.id), ["a", "b", "c", "d"])
    }

    func testTitleDescendingReversesTheTitleOrder() {
        let items = [item("a", "Alpha"), item("b", "Beta"), item("c", "Gamma")]
        let sorted = LibrarySortFilterEngine.sorted(items, by: LibrarySort(option: .title, ascending: false), facts: .init())
        XCTAssertEqual(sorted.map(\.id), ["c", "b", "a"])
    }

    func testRecentlyReadAndNewChapterOrdersPutSeriesWithoutThatValueLast() {
        let read = item("read", "Alpha")
        let readLater = item("later", "Beta")
        let never = item("never", "Aardvark")
        var facts = LibrarySortFilterFacts()
        facts.lastRead = [read.mediaIdentity: date(1), readLater.mediaIdentity: date(2)]
        facts.newChapterCounts = [read.mediaIdentity: 4, readLater.mediaIdentity: 0, never.mediaIdentity: 1]
        let items = [never, read, readLater]

        XCTAssertEqual(
            LibrarySortFilterEngine.sorted(items, by: LibrarySort(option: .recentlyRead, ascending: false), facts: facts).map(\.id),
            ["later", "read", "never"]
        )
        // No new chapters counts as no value, so it stays last even with the fewest first.
        XCTAssertEqual(
            LibrarySortFilterEngine.sorted(items, by: LibrarySort(option: .newChapterCount, ascending: true), facts: facts).map(\.id),
            ["never", "read", "later"]
        )
    }

    func testLatestUpdateOrdersByTheLastUpdateThatFoundChapters() {
        var updated = item("updated", "Beta")
        updated.lastUpdatedAt = date(9)
        var earlier = item("earlier", "Gamma")
        earlier.lastUpdatedAt = date(2)
        let items = [item("never", "Alpha"), updated, earlier]
        let sorted = LibrarySortFilterEngine.sorted(items, by: LibrarySort(option: .latestUpdate, ascending: false), facts: .init())
        XCTAssertEqual(sorted.map(\.id), ["updated", "earlier", "never"])
    }

    func testSavedSortValuesRoundTripAndRejectAnythingElse() {
        for option in LibrarySortOption.allCases {
            for ascending in [true, false] {
                let sort = LibrarySort(option: option, ascending: ascending)
                XCTAssertEqual(LibrarySort(rawValue: sort.rawValue), sort)
            }
        }
        for invalid in ["", "title", "title:", "title:up", "newest:descending", "title:ascending:extra"] {
            XCTAssertNil(LibrarySort(rawValue: invalid), invalid)
        }
        XCTAssertEqual(LibrarySort.default.rawValue, "title:ascending")
    }

    // MARK: - Filters

    func testEveryFilterMustMatch() {
        let anime = item("anime", "Alpha", pluginID: "one", kind: .anime)
        let manga = item("manga", "Beta", pluginID: "two", kind: .manga)
        var facts = LibrarySortFilterFacts()
        facts.newChapterCounts = [anime.mediaIdentity: 2]
        facts.tracked = [anime.mediaIdentity]
        facts.started = [manga.mediaIdentity]

        func matching(_ filters: LibraryFilters) -> [String] {
            [anime, manga].filter { LibrarySortFilterEngine.matches($0, filters: filters, facts: facts) }.map(\.id)
        }

        XCTAssertEqual(matching(LibraryFilters()), ["anime", "manga"])
        XCTAssertEqual(matching(LibraryFilters(kinds: [.manga])), ["manga"])
        XCTAssertEqual(matching(LibraryFilters(sources: ["one"])), ["anime"])
        XCTAssertEqual(matching(LibraryFilters(newChaptersOnly: true)), ["anime"])
        XCTAssertEqual(matching(LibraryFilters(tracked: .no)), ["manga"])
        XCTAssertEqual(matching(LibraryFilters(started: .yes)), ["manga"])
        XCTAssertEqual(matching(LibraryFilters(kinds: [.anime], started: .yes)), [])
    }

    func testTurningSwitchesOffAndBackOnReturnsToShowingEverything() {
        let all: Set = ["a", "b", "c"]
        let withoutB = LibrarySortFilterSheet.toggled([], "b", isOn: false, all: all)
        XCTAssertEqual(withoutB, ["a", "c"])
        let withoutBC = LibrarySortFilterSheet.toggled(withoutB, "c", isOn: false, all: all)
        XCTAssertEqual(withoutBC, ["a"])
        // Everything selected again stores "all", so sources added later are shown too.
        let restored = LibrarySortFilterSheet.toggled(
            LibrarySortFilterSheet.toggled(withoutBC, "c", isOn: true, all: all), "b", isOn: true, all: all
        )
        XCTAssertEqual(restored, [])
    }

    func testTheLastShownSwitchCannotBeTurnedOff() {
        let all: Set = ["a", "b"]
        XCTAssertEqual(LibrarySortFilterSheet.toggled(["a"], "a", isOn: false, all: all), ["a"])
        XCTAssertTrue(LibrarySortFilterSheet.isLastShown("a", in: ["a"], all: all))
        XCTAssertFalse(LibrarySortFilterSheet.isLastShown("a", in: [], all: all))
        XCTAssertTrue(LibrarySortFilterSheet.isLastShown("a", in: [], all: ["a"]))
    }

    // MARK: - Library screen

    func testAFailedSaveReturnsToTheSavedOrderAndSaysSo() async {
        let old = item("old", "Alpha", addedAt: date(1))
        let new = item("new", "Beta", addedAt: date(2))
        let subject = makeSubject(items: [old, new])
        subject.sort.fails = true

        subject.viewModel.selectSortOption(.recentlyAdded)
        XCTAssertEqual(subject.viewModel.filteredItems.map(\.id), ["new", "old"])
        await waitUntil { subject.messages.messages == [.sortPersistenceFailed] }
        XCTAssertEqual(subject.viewModel.sort, .default)
        XCTAssertEqual(subject.viewModel.filteredItems.map(\.id), ["old", "new"])
    }

    func testTheSavedOrderIsUsedAtLaunchAndAChosenOrderIsSaved() async {
        let old = item("old", "Alpha", addedAt: date(1))
        let new = item("new", "Beta", addedAt: date(2))
        let subject = makeSubject(items: [old, new], storedSort: "recentlyAdded:descending")
        XCTAssertEqual(subject.viewModel.filteredItems.map(\.id), ["new", "old"])

        subject.viewModel.selectSortOption(.title)
        XCTAssertEqual(subject.viewModel.filteredItems.map(\.id), ["old", "new"])
        await waitUntil { subject.sort.saved == ["title:ascending"] }

        subject.viewModel.setSortAscending(false)
        XCTAssertEqual(subject.viewModel.filteredItems.map(\.id), ["new", "old"])
        await waitUntil { subject.sort.saved == ["title:ascending", "title:descending"] }
    }

    func testAnUnreadableSavedOrderFallsBackToTitles() {
        let subject = makeSubject(items: [item("b", "Beta"), item("a", "Alpha")], storedSort: "sideways")
        XCTAssertEqual(subject.viewModel.sort, .default)
    }

    func testOrderAppliesInsideEachList() {
        let first = item("first", "Alpha", addedAt: date(1))
        let second = item("second", "Beta", addedAt: date(2))
        let subject = makeSubject(items: [first, second], storedSort: "recentlyAdded:descending")
        XCTAssertEqual(subject.viewModel.groups.first?.items.map(\.id), ["second", "first"])
    }

    func testRecentlyReadAndStartedFollowHistory() {
        let read = item("read", "Alpha")
        let unread = item("unread", "Beta")
        let subject = makeSubject(items: [read, unread], storedSort: "recentlyRead:descending")
        subject.history.send([entry(for: read, at: date(4)), entry(for: read, at: date(2))])

        XCTAssertEqual(subject.viewModel.lastReadByMedia[read.mediaIdentity], date(4))
        XCTAssertEqual(subject.viewModel.filteredItems.map(\.id), ["read", "unread"])
        subject.viewModel.setFilters(LibraryFilters(started: .no))
        XCTAssertEqual(subject.viewModel.filteredItems.map(\.id), ["unread"])
    }

    func testTrackedAndNewChapterFiltersCombineWithSearchAndHideEmptyLists() {
        let tracked = item("tracked", "Alpha")
        let other = item("other", "Beta")
        let subject = makeSubject(items: [tracked, other])
        subject.links.send([tracked.mediaIdentity: ["anilist": "1"], other.mediaIdentity: [:]])

        subject.viewModel.setFilters(LibraryFilters(tracked: .yes))
        XCTAssertEqual(subject.viewModel.filteredItems.map(\.id), ["tracked"])
        XCTAssertTrue(subject.viewModel.isFiltering)

        subject.viewModel.searchText = "Beta"
        XCTAssertTrue(subject.viewModel.filteredItems.isEmpty)
        XCTAssertTrue(subject.viewModel.showsNoResults)
        XCTAssertTrue(subject.viewModel.groups.isEmpty, "A filtered Library hides lists with nothing to show")

        subject.viewModel.searchText = ""
        subject.updates.publish(badges: [other.mediaIdentity: 3])
        subject.viewModel.setFilters(LibraryFilters(newChaptersOnly: true))
        XCTAssertEqual(subject.viewModel.filteredItems.map(\.id), ["other"])

        subject.viewModel.resetFilters()
        XCTAssertFalse(subject.viewModel.isFiltering)
        XCTAssertEqual(subject.viewModel.filteredItems.map(\.id), ["tracked", "other"])
    }

    func testSourcesAreListedByNameWithUninstalledSourcesByID() {
        let subject = makeSubject(items: [
            item("a", "Alpha", pluginID: "zeta"),
            item("b", "Beta", pluginID: "gone"),
            item("c", "Gamma", pluginID: "zeta")
        ])
        subject.plugins.publish(["zeta": "Aardvark Source"])
        XCTAssertEqual(subject.viewModel.availableSources.map(\.name), ["Aardvark Source", "gone"])
    }

    // MARK: - Support

    private struct Subject {
        let viewModel: LibraryViewModel
        let sort: SortPreferenceFake
        let history: CurrentValueSubject<[HistoryEntry], Never>
        let links: CurrentValueSubject<[MediaIdentity: [String: String]], Never>
        let updates: FakeLibraryUpdates
        let plugins: NamedPluginsFake
        let messages: FakeLibraryMessages
    }

    private func makeSubject(items: [Ito.LibraryItem], storedSort: String = LibrarySort.default.rawValue) -> Subject {
        let system = LibraryCategory(id: "system", name: "Uncategorized", sortOrder: 0, isSystemCategory: true, createdAt: date(0))
        let snapshot = LibraryRootSnapshot(
            items: items,
            categories: [system],
            links: items.map { ItemCategoryLink(itemId: $0.id, categoryId: system.id, addedAt: date(0)) },
            isLoading: false
        )
        let sort = SortPreferenceFake(rawValue: storedSort)
        let history = RecentHistoryFake()
        let links = TrackerLinksFake()
        let updates = FakeLibraryUpdates()
        let plugins = NamedPluginsFake()
        var dependencies = PreparedLibraryDependencies(
            library: FakeLibraryRoot(snapshot: snapshot),
            layout: FakeLibraryLayout(rawValue: LibraryLayoutStyle.sectioned.rawValue),
            updates: updates,
            export: FakeLibraryExport(),
            discord: FakeLibraryDiscord(),
            plugins: plugins,
            installer: FakeDeferredInstaller(),
            payloadDecoder: FakeDeferredDecoder()
        )
        dependencies.recentHistory = history
        dependencies.sortPreference = sort
        dependencies.trackerLinks = links
        let messages = FakeLibraryMessages()
        let viewModel = LibraryViewModel(
            dependencies: dependencies,
            tabRouter: AppRouter(),
            messagePresenter: messages,
            presentationLogger: PresentationEventCaptureSpy()
        )
        return Subject(viewModel: viewModel, sort: sort, history: history.subject, links: links.subject, updates: updates, plugins: plugins, messages: messages)
    }

    private func item(
        _ id: String,
        _ title: String,
        pluginID: String = "plugin",
        kind: MediaKind = .manga,
        addedAt: Date? = nil
    ) -> Ito.LibraryItem {
        var item = Ito.LibraryItem(
            id: id,
            title: title,
            coverUrl: nil,
            pluginId: pluginID,
            isAnime: kind == .anime,
            pluginType: kind,
            rawPayload: Data(),
            anilistId: nil
        )
        item.addedAt = addedAt
        return item
    }

    private func entry(for item: Ito.LibraryItem, at readAt: Date) -> HistoryEntry {
        HistoryEntry(record: ReadingHistoryRecord(
            mediaKey: item.id,
            title: item.title,
            coverUrl: nil,
            pluginId: item.pluginId,
            mediaKind: item.effectiveType,
            chapterKey: "chapter-\(readAt.timeIntervalSince1970)",
            chapterTitle: nil,
            readAt: readAt
        ))
    }

    private func date(_ day: Int) -> Date {
        Date(timeIntervalSince1970: TimeInterval(day) * 86_400)
    }

    private func waitUntil(timeout: TimeInterval = 2, _ condition: @escaping @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            await Task.yield()
        }
        XCTAssertTrue(condition())
    }
}

@MainActor
private final class SortPreferenceFake: LibrarySortPersisting {
    private let subject: CurrentValueSubject<String, Never>
    private(set) var saved: [String] = []
    var fails = false

    init(rawValue: String) {
        subject = CurrentValueSubject(rawValue)
    }

    var storedLibrarySort: String { subject.value }
    var storedLibrarySortPublisher: AnyPublisher<String, Never> { subject.eraseToAnyPublisher() }

    func persistLibrarySort(_ rawValue: String) async throws {
        if fails { throw CancellationError() }
        saved.append(rawValue)
        subject.send(rawValue)
    }
}

@MainActor
private final class RecentHistoryFake: LibraryRecentHistoryServing {
    let subject = CurrentValueSubject<[HistoryEntry], Never>([])
    var historySnapshotPublisher: AnyPublisher<[HistoryEntry], Never> { subject.eraseToAnyPublisher() }
}

@MainActor
private final class TrackerLinksFake: HistorySeriesLinking {
    let subject = CurrentValueSubject<[MediaIdentity: [String: String]], Never>([:])
    var trackerLinksPublisher: AnyPublisher<[MediaIdentity: [String: String]], Never> { subject.eraseToAnyPublisher() }
}

@MainActor
private final class NamedPluginsFake: LibraryPluginServing {
    private let subject = CurrentValueSubject<LibraryPluginSnapshot, Never>(
        LibraryPluginSnapshot(publicationRevision: 0, plugins: [:])
    )

    var libraryPluginSnapshot: LibraryPluginSnapshot { subject.value }
    var libraryPluginSnapshotPublisher: AnyPublisher<LibraryPluginSnapshot, Never> { subject.eraseToAnyPublisher() }

    func publish(_ names: [String: String]) {
        let plugins = names.reduce(into: [String: LibraryInstalledPluginIdentity]()) { result, pair in
            result[pair.key] = LibraryInstalledPluginIdentity(
                id: pair.key,
                name: pair.value,
                version: "1.0.0",
                supportedKinds: [.manga],
                fileIdentity: URL(fileURLWithPath: "/test/\(pair.key).ito")
            )
        }
        subject.send(LibraryPluginSnapshot(publicationRevision: subject.value.publicationRevision + 1, plugins: plugins))
    }

    func libraryRunner(for plugin: LibraryInstalledPluginIdentity, publicationRevision: UInt64) async throws -> ItoRunner {
        throw CancellationError()
    }
}
