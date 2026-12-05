import XCTest
import ito_runner
@testable import Ito

@MainActor
final class ListingViewModelTests: XCTestCase {
    func testInitialStateCapturesListingIdentityWithoutLoading() {
        let context = PR7BSourceRunnerContextSpy()
        let viewModel = makeViewModel(context: context)

        XCTAssertEqual(viewModel.phase, .idle)
        XCTAssertEqual(viewModel.paginationState, .idle)
        XCTAssertEqual(viewModel.nextPage, 1)
        XCTAssertTrue(viewModel.hasNextPage)
        XCTAssertTrue(viewModel.isEmpty)
        XCTAssertEqual(viewModel.identity.listingID, "popular")
        XCTAssertEqual(viewModel.identity.pluginID, "plugin.manga")
        XCTAssertTrue(context.listingInvocations.isEmpty)
    }

    func testInitialPageSuccessPublishesInRunnerOrderAndAdvancesPage() async {
        let context = PR7BSourceRunnerContextSpy()
        context.listingResults[1] = .success(MediaPageResult(
            entries: [.manga(Manga(key: "b", title: "B")), .manga(Manga(key: "a", title: "A"))],
            hasNextPage: true
        ))
        let viewModel = makeViewModel(context: context)

        await viewModel.loadInitialIfNeeded()

        XCTAssertEqual(viewModel.phase, .content)
        XCTAssertEqual(viewModel.entries.map(\.key), ["b", "a"])
        XCTAssertEqual(viewModel.nextPage, 2)
        XCTAssertTrue(viewModel.hasNextPage)
        XCTAssertEqual(context.listingInvocations.map(\.page), [1])
    }

    func testInitialPageFailureIsRetryableAndDoesNotAdvancePage() async {
        let context = PR7BSourceRunnerContextSpy()
        context.listingResults[1] = .failure(PR7BTestFailure.failed)
        let viewModel = makeViewModel(context: context)

        await viewModel.loadInitialIfNeeded()

        XCTAssertEqual(viewModel.phase, .failure("fixture failure"))
        XCTAssertEqual(viewModel.nextPage, 1)
        XCTAssertTrue(viewModel.isEmpty)

        context.listingResults[1] = .success(MediaPageResult(
            entries: [.manga(Manga(key: "recovered", title: "Recovered"))],
            hasNextPage: false
        ))
        await viewModel.retry()

        XCTAssertEqual(context.listingInvocations.map(\.page), [1, 1])
        XCTAssertEqual(viewModel.entries.map(\.key), ["recovered"])
        XCTAssertEqual(viewModel.phase, .content)
    }

    func testEmptyInitialPageProducesStableEmptyAndExhaustedState() async {
        let context = PR7BSourceRunnerContextSpy()
        context.listingResults[1] = .success(MediaPageResult(entries: [], hasNextPage: false))
        let viewModel = makeViewModel(context: context)

        await viewModel.loadInitialIfNeeded()

        XCTAssertEqual(viewModel.phase, .empty)
        XCTAssertEqual(viewModel.paginationState, .exhausted)
        XCTAssertFalse(viewModel.hasNextPage)
        await viewModel.loadMore()
        XCTAssertEqual(context.listingInvocations.map(\.page), [1])
    }

    func testEmptyNonterminalFirstPageCanReachSecondPageContent() async {
        let context = PR7BSourceRunnerContextSpy()
        context.listingResults = [
            1: .success(MediaPageResult(entries: [], hasNextPage: true)),
            2: .success(MediaPageResult(
                entries: [.manga(Manga(key: "later", title: "Later"))],
                hasNextPage: false
            ))
        ]
        let viewModel = makeViewModel(context: context)

        await viewModel.loadInitial()
        XCTAssertEqual(viewModel.phase, .empty)
        XCTAssertTrue(viewModel.hasNextPage)
        XCTAssertEqual(viewModel.nextPage, 2)

        await viewModel.loadMore()

        XCTAssertEqual(context.listingInvocations.map(\.page), [1, 2])
        XCTAssertEqual(viewModel.entries.map(\.key), ["later"])
        XCTAssertEqual(viewModel.phase, .content)
        XCTAssertEqual(viewModel.paginationState, .exhausted)
    }

    func testTitlesRepeatedOnLaterPagesStayWhereTheyFirstAppeared() async {
        let context = PR7BSourceRunnerContextSpy()
        context.listingResults = [
            1: .success(MediaPageResult(
                entries: [.manga(Manga(key: "a", title: "A")), .manga(Manga(key: "b", title: "B"))],
                hasNextPage: true
            )),
            2: .success(MediaPageResult(
                entries: [.manga(Manga(key: "b", title: "B")), .manga(Manga(key: "c", title: "C")),
                          .manga(Manga(key: "c", title: "C"))],
                hasNextPage: true
            ))
        ]
        let viewModel = makeViewModel(context: context)

        await viewModel.loadInitial()
        await viewModel.loadMore()

        XCTAssertEqual(viewModel.entries.map(\.key), ["a", "b", "c"])
        XCTAssertEqual(viewModel.paginationState, .idle)
    }

    func testAPageOfOnlyRepeatedTitlesWaitsForTheReaderToContinue() async {
        let context = PR7BSourceRunnerContextSpy()
        context.listingResults = [
            1: .success(MediaPageResult(entries: [.manga(Manga(key: "a", title: "A"))], hasNextPage: true)),
            2: .success(MediaPageResult(entries: [.manga(Manga(key: "a", title: "A"))], hasNextPage: true))
        ]
        let viewModel = makeViewModel(context: context)

        await viewModel.loadInitial()
        await viewModel.loadMore()

        XCTAssertEqual(viewModel.entries.map(\.key), ["a"])
        XCTAssertEqual(viewModel.paginationState, .continuationRequired(page: 3))
    }

    func testEmptyNonterminalPaginationFailureRetriesSameSecondPage() async {
        let context = PR7BSourceRunnerContextSpy()
        context.listingResults = [
            1: .success(MediaPageResult(entries: [], hasNextPage: true)),
            2: .failure(PR7BTestFailure.failed)
        ]
        let viewModel = makeViewModel(context: context)

        await viewModel.loadInitial()
        await viewModel.loadMore()
        context.listingResults[2] = .success(MediaPageResult(
            entries: [.manga(Manga(key: "recovered", title: "Recovered"))],
            hasNextPage: false
        ))
        await viewModel.retry()

        XCTAssertEqual(context.listingInvocations.map(\.page), [1, 2, 2])
        XCTAssertEqual(viewModel.entries.map(\.key), ["recovered"])
        XCTAssertEqual(viewModel.nextPage, 3)
        XCTAssertEqual(viewModel.paginationState, .exhausted)
    }

    func testPaginationAppendsInOrderAndAdvancesOnlyAfterSuccess() async {
        let context = PR7BSourceRunnerContextSpy()
        context.listingResults[1] = .success(MediaPageResult(
            entries: [.manga(Manga(key: "one", title: "One"))],
            hasNextPage: true
        ))
        context.listingResults[2] = .success(MediaPageResult(
            entries: [.manga(Manga(key: "two", title: "Two"))],
            hasNextPage: true
        ))
        let viewModel = makeViewModel(context: context)

        await viewModel.loadInitialIfNeeded()
        await viewModel.loadMore()

        XCTAssertEqual(viewModel.entries.map(\.key), ["one", "two"])
        XCTAssertEqual(viewModel.nextPage, 3)
        XCTAssertEqual(viewModel.paginationState, .idle)
        XCTAssertEqual(context.listingInvocations.map(\.page), [1, 2])
    }

    func testEmptyNonterminalLaterPageExposesContinuationAndReachesFollowingContent() async {
        let context = PR7BSourceRunnerContextSpy()
        context.listingResults = [
            1: .success(MediaPageResult(
                entries: [.manga(Manga(key: "one", title: "One"))],
                hasNextPage: true
            )),
            2: .success(MediaPageResult(entries: [], hasNextPage: true)),
            3: .success(MediaPageResult(
                entries: [.manga(Manga(key: "three", title: "Three"))],
                hasNextPage: false
            ))
        ]
        let viewModel = makeViewModel(context: context)

        await viewModel.loadInitialIfNeeded()
        await viewModel.loadMore()

        XCTAssertEqual(viewModel.entries.map(\.key), ["one"])
        XCTAssertEqual(viewModel.nextPage, 3)
        XCTAssertEqual(viewModel.paginationState, .continuationRequired(page: 3))
        XCTAssertEqual(viewModel.phase, .content)

        await viewModel.loadMore()

        XCTAssertEqual(context.listingInvocations.map(\.page), [1, 2, 3])
        XCTAssertEqual(viewModel.entries.map(\.key), ["one", "three"])
        XCTAssertEqual(viewModel.nextPage, 4)
        XCTAssertEqual(viewModel.paginationState, .exhausted)
    }

    func testEndOfListRemainsStableAndSuppressesFurtherRequests() async {
        let context = PR7BSourceRunnerContextSpy()
        context.listingResults[1] = .success(MediaPageResult(
            entries: [.manga(Manga(key: "one", title: "One"))],
            hasNextPage: true
        ))
        context.listingResults[2] = .success(MediaPageResult(
            entries: [.manga(Manga(key: "two", title: "Two"))],
            hasNextPage: false
        ))
        let viewModel = makeViewModel(context: context)

        await viewModel.loadInitialIfNeeded()
        await viewModel.loadMore()
        await viewModel.loadMore()

        XCTAssertEqual(context.listingInvocations.map(\.page), [1, 2])
        XCTAssertEqual(viewModel.paginationState, .exhausted)
        XCTAssertFalse(viewModel.hasNextPage)
        XCTAssertEqual(viewModel.nextPage, 3)
    }

    func testRapidDuplicatePaginationTriggersIssueOneEquivalentRequest() async {
        let context = PR7BSourceRunnerContextSpy()
        context.listingResults[1] = .success(MediaPageResult(
            entries: [.manga(Manga(key: "one", title: "One"))],
            hasNextPage: true
        ))
        context.suspendedListingPages = [2]
        let viewModel = makeViewModel(context: context)
        await viewModel.loadInitialIfNeeded()

        let first = Task { await viewModel.loadMore() }
        await pr7bWaitUntil { context.pendingListings.count == 1 }
        await viewModel.loadMore()

        XCTAssertEqual(context.listingInvocations.map(\.page), [1, 2])
        context.completeListing(
            page: 2,
            with: .success(MediaPageResult(
                entries: [.manga(Manga(key: "two", title: "Two"))],
                hasNextPage: false
            ))
        )
        await first.value
        XCTAssertEqual(viewModel.entries.map(\.key), ["one", "two"])
    }

    func testPaginationFailureDoesNotAdvanceAndRetryUsesSamePage() async {
        let context = PR7BSourceRunnerContextSpy()
        context.listingResults[1] = .success(MediaPageResult(
            entries: [.manga(Manga(key: "one", title: "One"))],
            hasNextPage: true
        ))
        context.listingResults[2] = .failure(PR7BTestFailure.failed)
        let viewModel = makeViewModel(context: context)
        await viewModel.loadInitialIfNeeded()

        await viewModel.loadMore()
        XCTAssertEqual(viewModel.paginationState, .failure(page: 2, reason: "fixture failure"))
        XCTAssertEqual(viewModel.nextPage, 2)
        XCTAssertEqual(viewModel.entries.map(\.key), ["one"])

        context.listingResults[2] = .success(MediaPageResult(
            entries: [.manga(Manga(key: "retry", title: "Retry"))],
            hasNextPage: false
        ))
        await viewModel.retry()

        XCTAssertEqual(context.listingInvocations.map(\.page), [1, 2, 2])
        XCTAssertEqual(viewModel.entries.map(\.key), ["one", "retry"])
    }

    func testCancellationSuppressesNonCooperativeFirstPagePublication() async {
        let context = PR7BSourceRunnerContextSpy()
        context.suspendedListingPages = [1]
        let viewModel = makeViewModel(context: context)

        let task = Task { await viewModel.loadInitialIfNeeded() }
        await pr7bWaitUntil { context.pendingListings.count == 1 }
        viewModel.cancel()
        context.completeListing(
            page: 1,
            with: .success(MediaPageResult(
                entries: [.manga(Manga(key: "obsolete", title: "Obsolete"))],
                hasNextPage: true
            ))
        )
        await task.value

        XCTAssertEqual(viewModel.phase, .cancelled)
        XCTAssertTrue(viewModel.entries.isEmpty)
        XCTAssertEqual(viewModel.nextPage, 1)
    }

    func testCallerCancellationEndingInCancelledHostErrorLeavesInitialListingCancelled() async {
        let context = PR7BSourceRunnerContextSpy()
        context.suspendedListingPages = [1]
        defer { context.completeListing(page: 1, with: .failure(CancellationError())) }
        let suspended = expectation(description: "Listing request is suspended")
        context.onListingSuspended = { page in
            if page == 1 { suspended.fulfill() }
        }
        let viewModel = makeViewModel(context: context)

        let task = Task { await viewModel.loadInitialIfNeeded() }
        await fulfillment(of: [suspended], timeout: 2)
        task.cancel()
        context.completeListing(page: 1, with: .failure(URLError(.cancelled)))
        await task.value

        XCTAssertEqual(viewModel.phase, .cancelled)
        XCTAssertTrue(viewModel.entries.isEmpty)
    }

    func testCallerCancellationEndingInCancelledHostErrorDoesNotBlockLaterPages() async {
        let context = PR7BSourceRunnerContextSpy()
        context.listingResults[1] = .success(MediaPageResult(
            entries: [.manga(Manga(key: "one", title: "One"))],
            hasNextPage: true
        ))
        context.listingResults[2] = .success(MediaPageResult(
            entries: [.manga(Manga(key: "two", title: "Two"))],
            hasNextPage: false
        ))
        context.suspendedListingPages = [2]
        defer { context.completeListing(page: 2, with: .failure(CancellationError())) }
        let suspended = expectation(description: "Page two request is suspended")
        context.onListingSuspended = { page in
            if page == 2 { suspended.fulfill() }
        }
        let viewModel = makeViewModel(context: context)
        await viewModel.loadInitialIfNeeded()

        let page = Task { await viewModel.loadMore() }
        await fulfillment(of: [suspended], timeout: 2)
        page.cancel()
        context.completeListing(page: 2, with: .failure(URLError(.cancelled)))
        await page.value

        XCTAssertEqual(viewModel.paginationState, .continuationRequired(page: 2))
        XCTAssertEqual(viewModel.entries.map(\.key), ["one"])

        context.suspendedListingPages = []
        await viewModel.loadMore()

        XCTAssertEqual(context.listingInvocations.map(\.page), [1, 2, 2])
        XCTAssertEqual(viewModel.entries.map(\.key), ["one", "two"])
        XCTAssertEqual(viewModel.paginationState, .exhausted)
    }

    func testTypedMediaRoutePreservesContextPluginAndPayload() async throws {
        let context = PR7BSourceRunnerContextSpy()
        let viewModel = makeViewModel(context: context)
        let media = Manga(key: "manga-key", title: "Manga")

        let destination = viewModel.destination(for: media)
        guard case .manga(let pluginID, let routeContext, let payload) = destination else {
            return XCTFail("Expected typed manga destination")
        }
        XCTAssertEqual(pluginID, "plugin.manga")
        XCTAssertTrue(routeContext === context)
        XCTAssertEqual(payload.key, media.key)

        let route = SearchRouteFactory().route(for: destination)
        guard case .manga(let routePluginID, let runner, let routeMedia, let loader) = route else {
            return XCTFail("Expected manga detail route")
        }
        XCTAssertEqual(routePluginID, "plugin.manga")
        XCTAssertTrue(runner === context.runner)
        XCTAssertEqual(routeMedia.key, media.key)
        _ = try await loader(routeMedia, makeTestNetworkOperation(.seriesMetadata))
        XCTAssertEqual(context.mangaDetailLoadCount, 1)
    }

    func testMixedListingEntriesPublishInOrderAndRoutePerKind() async throws {
        let context = PR7BSourceRunnerContextSpy()
        let manga = Manga(key: "m1", title: "Manga 1")
        let anime = Anime(key: "a1", title: "Anime 1")
        let novel = Novel(key: "n1", title: "Novel 1")
        context.listingResults[1] = .success(MediaPageResult(
            entries: [.manga(manga), .anime(anime), .novel(novel)],
            hasNextPage: false
        ))
        let viewModel = makeViewModel(context: context)

        await viewModel.loadInitialIfNeeded()

        XCTAssertEqual(viewModel.phase, .content)
        XCTAssertEqual(viewModel.entries.map(\.key), ["m1", "a1", "n1"])
        XCTAssertEqual(viewModel.entries.map(\.kind), [.manga, .anime, .novel])

        guard case .manga(let mangaPlugin, _, let mangaPayload) = viewModel.destination(for: .manga(manga)) else {
            return XCTFail("Expected manga destination")
        }
        XCTAssertEqual(mangaPlugin, "plugin.manga")
        XCTAssertEqual(mangaPayload.key, "m1")

        guard case .anime(let animePlugin, _, let animePayload) = viewModel.destination(for: .anime(anime)) else {
            return XCTFail("Expected anime destination")
        }
        XCTAssertEqual(animePlugin, "plugin.manga")
        XCTAssertEqual(animePayload.key, "a1")

        guard case .novel(let novelPlugin, _, let novelPayload) = viewModel.destination(for: .novel(novel)) else {
            return XCTFail("Expected novel destination")
        }
        XCTAssertEqual(novelPlugin, "plugin.manga")
        XCTAssertEqual(novelPayload.key, "n1")
    }

    func testListingIdentityDoesNotRelyOnPrimaryKind() {
        let context = PR7BSourceRunnerContextSpy()
        let mangaDestination = makeDestination(context: context)
        let animePlugin = pr7bPlugin(id: "plugin.manga", type: .anime)
        let animeDestination = SourceListingDestination(
            plugin: animePlugin,
            context: context,
            listing: mangaDestination.listing,
            title: mangaDestination.title,
            operationID: UUID()
        )
        let mangaVM = ListingViewModel(destination: mangaDestination, runnerProvider: PR7BSourceRunnerProviderSpy())
        let animeVM = ListingViewModel(destination: animeDestination, runnerProvider: PR7BSourceRunnerProviderSpy())
        XCTAssertEqual(mangaVM.identity, animeVM.identity)
    }

    func testMigratedListingLayerContainsNoGlobalsAdHocDestinationOrAnyView() throws {
        for path in [
            "Ito/ViewModels/ListingViewModel.swift",
            "Ito/Views/Browse/ListingView.swift"
        ] {
            let source = try sourceFile(path)
            for forbidden in [
                "PluginManager.shared", "RepoManager.shared", "SnackBarManager.shared",
                "AppDatabase.shared", "URLSession.shared", "FileManager.default",
                "UIApplication.shared", "UserDefaults.standard", "AppLogger", "AnyView",
                "MediaDetailView(", "configure("
            ] {
                XCTAssertFalse(source.contains(forbidden), "Forbidden \(forbidden) in \(path)")
            }
        }
    }

    private func makeViewModel(context: PR7BSourceRunnerContextSpy) -> ListingViewModel {
        ListingViewModel(destination: makeDestination(context: context), runnerProvider: PR7BSourceRunnerProviderSpy())
    }

    private func makeDestination(
        context: PR7BSourceRunnerContextSpy,
        listingID: String = "popular",
        title: String = "Popular"
    ) -> SourceListingDestination {
        SourceListingDestination(
            plugin: pr7bPlugin(),
            context: context,
            listing: Listing(id: listingID, name: title, kind: 1),
            title: title,
            operationID: UUID()
        )
    }

    private func sourceFile(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }
}
