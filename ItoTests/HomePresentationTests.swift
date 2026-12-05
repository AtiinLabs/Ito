import XCTest
import ito_runner
@testable import Ito

@MainActor
final class HomePresentationTests: XCTestCase {
    func testFirstBigScrollerPromotesToFeaturedOnlyWhenNoNativeFeaturedExists() {
        let layout = HomeLayout(components: [
            HomeComponent(title: "Featured", value: .bigScroller([manga("b1"), manga("b2")], nil)),
            HomeComponent(title: "Later", value: .bigScroller([manga("b3")], 8))
        ])

        let presentation = HomePresentation.make(layout)

        XCTAssertEqual(presentation.featured?.items.map(\.title), ["b1", "b2"])
        XCTAssertNil(presentation.featured?.autoAdvance)
        XCTAssertEqual(presentation.shelves.map(\.id), [1])
        XCTAssertEqual(presentation.shelves.first?.style, .posters)
    }

    func testLegacyBigScrollerShelvesArePosterShelvesNotWideCards() {
        let presentation = HomePresentation.make(HomeLayout(components: [
            HomeComponent(title: "Featured", value: .bigScroller([manga("hero")], nil)),
            HomeComponent(title: "Recommended", value: .bigScroller([manga("r1"), manga("r2")], nil)),
            HomeComponent(title: "Anime", value: .animeBigScroller([anime("a1")], nil)),
            HomeComponent(title: "Media", value: .mediaBigScroller([MediaEntry.manga(manga("m1"))], nil))
        ]))

        XCTAssertEqual(presentation.featured?.items.map(\.title), ["hero"])
        XCTAssertEqual(presentation.shelves.map(\.id), [1, 2, 3])
        XCTAssertEqual(presentation.shelves.map(\.style), [.posters, .posters, .posters])
        XCTAssertEqual(presentation.shelves.map { $0.items.count }, [2, 1, 1])
    }

    func testScrollersAndListsNeverBecomeTheCarousel() {
        let layout = HomeLayout(components: [
            HomeComponent(title: "Latest", value: .scroller([manga("a"), manga("b"), manga("c")], nil)),
            HomeComponent(title: "Anime", value: .animeList(false, nil, (1...7).map { anime("n\($0)") }, nil)),
            HomeComponent(title: "Also a list", value: .mangaList(true, nil, [manga("r")], nil))
        ])
        let presentation = HomePresentation.make(layout)

        XCTAssertNil(presentation.featured)
        XCTAssertEqual(presentation.shelves.map(\.id), [0, 1, 2])
        XCTAssertEqual(presentation.shelves.last?.style, .rows)
    }

    func testIntervalIsHonoredOnlyWhenFiniteAndBetweenTwoAndSixtySeconds() {
        XCTAssertEqual(FeaturedSection.autoAdvance(from: 8), 8)
        XCTAssertEqual(FeaturedSection.autoAdvance(from: 2), 2)
        XCTAssertEqual(FeaturedSection.autoAdvance(from: 60), 60)
        XCTAssertNil(FeaturedSection.autoAdvance(from: nil))
        XCTAssertNil(FeaturedSection.autoAdvance(from: 1))
        XCTAssertNil(FeaturedSection.autoAdvance(from: 61))
        XCTAssertNil(FeaturedSection.autoAdvance(from: .nan))
        XCTAssertNil(FeaturedSection.autoAdvance(from: .infinity))
        XCTAssertNil(FeaturedSection(items: [], autoAdvance: nil).autoAdvance)
        XCTAssertEqual(FeaturedSection(items: [], autoAdvance: 5).autoAdvance, 5)
        XCTAssertNil(FeaturedSection(items: [], autoAdvance: 61).autoAdvance)
    }

    func testEmptyHomeHasNoHeroAndNoShelves() {
        let presentation = HomePresentation.make(HomeLayout(components: []))

        XCTAssertNil(presentation.featured)
        XCTAssertTrue(presentation.shelves.isEmpty)
    }
    func testEmptyComponentsAreFiltered() {
        let presentation = HomePresentation.make(HomeLayout(components: [
            HomeComponent(title: "Empty posters", value: .scroller([], nil)),
            HomeComponent(title: "Empty links", value: .links([])),
            HomeComponent(title: "Empty filters", value: .filters([])),
            HomeComponent(title: "Empty shelf", value: .shelf(ShelfComponent(style: 0, items: []))),
            HomeComponent(title: "Empty tiles", value: .tiles([])),
            HomeComponent(title: "Content", value: .scroller([manga("one")], nil))
        ]))

        XCTAssertEqual(presentation.shelves.map(\.id), [5])
    }

    func testLegacyLinksKeepMissingAndActionableTargetsDistinct() throws {
        let listing = Listing(id: "latest", name: "Latest", kind: 0)
        let presentation = HomePresentation.make(HomeLayout(components: [
            HomeComponent(title: "Links", value: .links([
                Link(title: "Unavailable", value: nil),
                Link(title: "Latest", value: .listing(listing))
            ]))
        ]))
        let tiles = try XCTUnwrap(presentation.shelves.first?.tiles)

        XCTAssertNil(tiles[0].value)
        guard case .listing(let target)? = tiles[1].value else {
            return XCTFail("Expected the listing target to remain actionable")
        }
        XCTAssertEqual(target.id, listing.id)
    }

    func testNewShelfStyleMetadataAndIdentityAreNormalized() throws {
        let first = ShelfItem(
            entry: .manga(manga("same")),
            rank: 3,
            rating: 8.5,
            updates: [ShelfUpdate(number: 12.5, title: "A new chapter", date: 1_700_000_000)],
            banner: "https://example.com/banner.jpg",
            caption: "Plugin caption"
        )
        let duplicate = ShelfItem(entry: .manga(manga("same")))
        let otherKind = ShelfItem(entry: .anime(anime("same")))
        let presentation = HomePresentation.make(HomeLayout(components: [
            HomeComponent(title: "Ranked", value: .shelf(ShelfComponent(style: 1, items: [first, duplicate, otherKind])))
        ]))
        let shelf = try XCTUnwrap(presentation.shelves.first)

        XCTAssertEqual(shelf.style, .ranked)
        XCTAssertEqual(shelf.items.count, 2)
        XCTAssertEqual(shelf.items[0].rank, 3)
        XCTAssertEqual(shelf.items[0].rating, 8.5)
        XCTAssertEqual(shelf.items[0].updates.first?.number, 12.5)
        XCTAssertEqual(shelf.items[0].updates.first?.date, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(shelf.items[0].banner?.absoluteString, "https://example.com/banner.jpg")
        XCTAssertEqual(shelf.items[0].caption, "Plugin caption")
        XCTAssertNotEqual(shelf.items[0].id, shelf.items[1].id)
    }

    func testShelfUpdatesKeepSourceOrderAndLockedState() throws {
        let item = ShelfItem(entry: .manga(manga("series")), updates: [
            ShelfUpdate(number: 10, date: 1_700_000_000, locked: true),
            ShelfUpdate(number: 12, title: "Bonus", locked: false),
            ShelfUpdate(number: 11)
        ])
        let presentation = HomePresentation.make(HomeLayout(components: [
            HomeComponent(title: "Updates", value: .shelf(ShelfComponent(style: 2, items: [item])))
        ]))
        let updates = try XCTUnwrap(presentation.shelves.first?.items.first?.updates)

        XCTAssertEqual(updates.map(\.number), [10, 12, 11])
        XCTAssertEqual(updates.map(\.locked), [true, false, false])
        XCTAssertEqual(updates[1].title, "Bonus")
    }

    func testShelfUpdatesDropInvalidEntriesBeforeCappingAtFour() throws {
        let valid = (1...5).map { ShelfUpdate(number: Double($0)) }
        let item = ShelfItem(entry: .manga(manga("series")), updates: [ShelfUpdate()] + valid)
        let presentation = HomePresentation.make(HomeLayout(components: [
            HomeComponent(title: "Updates", value: .shelf(ShelfComponent(style: 2, items: [item])))
        ]))
        let updates = try XCTUnwrap(presentation.shelves.first?.items.first?.updates)

        XCTAssertEqual(updates.map(\.number), [1, 2, 3, 4])
    }

    func testLegacyChapterListBecomesOneUnlockedUpdate() throws {
        let chapter = Manga.Chapter(key: "c1", title: "Latest")
        let presentation = HomePresentation.make(HomeLayout(components: [
            HomeComponent(title: "Legacy", value: .mangaChapterList(nil, [MangaWithChapter(manga: manga("series"), chapter: chapter)], nil))
        ]))
        let updates = try XCTUnwrap(presentation.shelves.first?.items.first?.updates)

        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(updates.first?.title, "Latest")
        XCTAssertEqual(updates.first?.locked, false)
        XCTAssertNil(updates.first?.date)
    }

    func testUnknownShelfStyleFallsBackToPosters() {
        let presentation = HomePresentation.make(HomeLayout(components: [
            HomeComponent(title: "Future style", value: .shelf(ShelfComponent(style: 99, items: [ShelfItem(entry: .manga(manga("m")))]))),
            HomeComponent(title: "Out-of-range style", value: .shelf(ShelfComponent(style: 4, items: [ShelfItem(entry: .manga(manga("other")))])))
        ]))

        XCTAssertEqual(presentation.shelves.map(\.style), [.posters, .posters])
    }

    func testEveryNewShelfStyleAndTileDecorationIsNormalized() {
        let presentation = HomePresentation.make(HomeLayout(components: [
            HomeComponent(title: "Posters", value: .shelf(ShelfComponent(style: 0, items: [ShelfItem(entry: .manga(manga("poster")))]))),
            HomeComponent(title: "Ranked", value: .shelf(ShelfComponent(style: 1, items: [ShelfItem(entry: .manga(manga("rank")))]))),
            HomeComponent(title: "Updates", value: .shelf(ShelfComponent(style: 2, items: [ShelfItem(entry: .manga(manga("update")))]))),
            HomeComponent(title: "Wide", value: .shelf(ShelfComponent(style: 3, items: [ShelfItem(entry: .manga(manga("wide")))]))),
            HomeComponent(title: "Links", value: .tiles([
                Tile(title: "Read", value: .manga(manga("tile")), image: "https://example.com/tile.jpg", accent: 0x123456)
            ]))
        ]))

        XCTAssertEqual(presentation.shelves.map(\.style), [.posters, .ranked, .updates, .wide, .tiles])
        XCTAssertEqual(presentation.shelves.last?.tiles.first?.image?.absoluteString, "https://example.com/tile.jpg")
        XCTAssertEqual(presentation.shelves.last?.tiles.first?.accent, 0x123456)
    }

    func testWideRowsPairOnlyAdjacentCompactSectionsInSourceOrder() {
        let presentation = HomePresentation.make(HomeLayout(components: [
            HomeComponent(title: "Posters", value: .scroller([manga("p")], nil)),
            HomeComponent(title: "Rows 1", value: .mangaList(false, nil, [manga("r1")], nil)),
            HomeComponent(title: "Updates", value: .shelf(ShelfComponent(style: 2, items: [ShelfItem(entry: .manga(manga("u")))]))),
            HomeComponent(title: "Rows 2", value: .mangaList(false, nil, [manga("r2")], nil))
        ]))

        XCTAssertEqual(presentation.wideRows.map { $0.shelves.map(\.id) }, [[0], [1, 2], [3]])
    }

    func testFiltersOnlyHomeHasNoHeroButKeepsItsShelf() {
        let layout = HomeLayout(components: [
            HomeComponent(title: "Filters", value: .filters([FilterItem(type: "genre", name: "Genre", value: .string("Action"))]))
        ])

        let presentation = HomePresentation.make(layout)

        XCTAssertNil(presentation.featured)
        XCTAssertEqual(presentation.shelves.map(\.id), [0])
        XCTAssertEqual(presentation.shelves.first?.tiles.first?.title, "Genre")
    }

    func testFilterShelvesAreHiddenWhenTheSourceCannotBrowse() {
        let presentation = HomePresentation.make(HomeLayout(components: [
            HomeComponent(title: "Filters", value: .filters([FilterItem(type: "genre", name: "Genre", value: .string("Action"))])),
            HomeComponent(title: "Posters", value: .scroller([manga("p")], nil)),
            HomeComponent(title: "Rows", value: .mangaList(false, nil, [manga("r")], nil))
        ]))

        XCTAssertEqual(presentation.applyingFilterAvailability(canApplyFilters: true).shelves.map(\.id), [0, 1, 2])
        let withoutFilters = presentation.applyingFilterAvailability(canApplyFilters: false)
        XCTAssertEqual(withoutFilters.shelves.map(\.id), [1, 2])
        XCTAssertEqual(withoutFilters.wideRows.flatMap { $0.shelves.map(\.id) }, [1, 2])
    }

    func testAHomeWithOnlyFilterShelvesIsEmptyWhenTheSourceCannotBrowse() {
        let presentation = HomePresentation.make(HomeLayout(components: [
            HomeComponent(title: "Filters", value: .filters([FilterItem(type: "genre", name: "Genre", value: .string("Action"))]))
        ]))

        XCTAssertEqual(presentation.shelves.map(\.id), [0])
        XCTAssertTrue(presentation.applyingFilterAvailability(canApplyFilters: false).shelves.isEmpty)
    }

    func testCardMetadataComesFromTheEntry() {
        let card = FeaturedCard(item: FeaturedItem(entry: .manga(Manga(key: "m", title: "Title", description: "Summary", tags: ["Action"]))))

        XCTAssertEqual(card.title, "Title")
        XCTAssertEqual(card.summary, "Summary")
        XCTAssertEqual(card.genres, ["Action"])
        XCTAssertNil(card.unitCount)
        XCTAssertEqual(card.id, MediaEntryIdentity(kind: .manga, key: "m"))
    }

    func testLayoutMetricsUseWidthAndAccessibilitySizeInsteadOfOrientation() {
        XCTAssertEqual(HomeLayoutMode.make(width: 600, isAccessibilitySize: false), .wide)
        XCTAssertEqual(HomeLayoutMode.make(width: 950, isAccessibilitySize: true), .narrow)
        XCTAssertEqual(HomeLayoutMetrics.sectionColumns(forWidth: 900, isAccessibilitySize: false), 2)
        XCTAssertEqual(HomeLayoutMetrics.sectionColumns(forWidth: 950, isAccessibilitySize: true), 1)
        XCTAssertEqual(HomeLayoutMetrics.posterWidth(forWidth: 390), 109)
        XCTAssertEqual(HomeLayoutMetrics.posterWidth(forWidth: 2000), 144)
    }

    func testHeroHeightIsCappedOnShortViewports() {
        XCTAssertEqual(HomeLayoutMetrics.heroHeight(forWidth: 390, viewportHeight: 900), 480)
        XCTAssertEqual(HomeLayoutMetrics.heroHeight(forWidth: 820, viewportHeight: 900), 420)
        XCTAssertEqual(HomeLayoutMetrics.heroHeight(forWidth: 390, viewportHeight: 500), 375)
        XCTAssertEqual(HomeLayoutMetrics.heroHeight(forWidth: 844, viewportHeight: 300), 280)
    }

    func testNativeFeaturedLeadsAndTheBigScrollerBesideItStaysAShelf() {
        let listing = Listing(id: "latest", name: "Latest", kind: 0)
        let layout = HomeLayout(components: [
            HomeComponent(title: "Featured", value: .bigScroller([manga("b1"), manga("b2")], nil)),
            HomeComponent(title: "Home", value: .featured(FeaturedComponent(
                items: [FeaturedItem(entry: .manga(Manga(key: "n1", title: "n1")))],
                autoAdvance: 10,
                listing: listing
            )))
        ])

        let presentation = HomePresentation.make(layout)

        XCTAssertEqual(presentation.featured?.items.map(\.title), ["n1"])
        XCTAssertEqual(presentation.featured?.autoAdvance, 10)
        XCTAssertEqual(presentation.featured?.listing?.id, "latest")
        XCTAssertEqual(presentation.featured?.listing?.name, "Latest")
        XCTAssertEqual(presentation.shelves.first?.style, .posters)
    }

    func testLaterNativeFeaturedStaysInlineAsBannersWithItsItems() {
        let layout = HomeLayout(components: [
            HomeComponent(title: "Home", value: .featured(FeaturedComponent(
                items: [FeaturedItem(entry: .manga(Manga(key: "a", title: "a")))]
            ))),
            HomeComponent(title: "Later", value: .featured(FeaturedComponent(
                items: [
                    FeaturedItem(entry: .manga(Manga(key: "b", title: "b")), banner: "https://example.com/banner.jpg", tagline: "Coming soon"),
                    FeaturedItem(entry: .anime(Anime(key: "c", title: "c")))
                ]
            )))
        ])

        let presentation = HomePresentation.make(layout)

        XCTAssertEqual(presentation.featured?.items.map(\.title), ["a"])
        XCTAssertEqual(presentation.shelves.map(\.id), [1])
        XCTAssertEqual(presentation.shelves.first?.banners.first?.banner?.absoluteString, "https://example.com/banner.jpg")
        XCTAssertEqual(presentation.shelves.first?.banners.first?.tagline, "Coming soon")
    }

    func testNativeFeaturedWithoutItemsDoesNotLeadTheHome() {
        let layout = HomeLayout(components: [
            HomeComponent(title: "Empty", value: .featured(FeaturedComponent(items: []))),
            HomeComponent(title: "Shelf", value: .scroller([manga("a"), manga("b"), manga("c")], nil))
        ])

        let presentation = HomePresentation.make(layout)

        XCTAssertNil(presentation.featured)
        XCTAssertEqual(presentation.shelves.map(\.id), [1])
    }

    func testBadgeKindsMapToTheirOwnDisplayAndUnknownKindsKeepOnlyPluginText() {
        XCTAssertEqual(FeaturedBadgeDisplay(FeaturedBadge(kind: 1)), .new)
        XCTAssertEqual(FeaturedBadgeDisplay(FeaturedBadge(kind: 2, rank: 5)), .trending(rank: 5))
        XCTAssertEqual(FeaturedBadgeDisplay(FeaturedBadge(kind: 2, rank: 1000)), .trending(rank: nil))
        XCTAssertEqual(FeaturedBadgeDisplay(FeaturedBadge(kind: 2)), .trending(rank: nil))
        XCTAssertEqual(FeaturedBadgeDisplay(FeaturedBadge(kind: 3)), .popular)
        XCTAssertEqual(FeaturedBadgeDisplay(FeaturedBadge(kind: 4)), .updated)
        XCTAssertEqual(FeaturedBadgeDisplay(FeaturedBadge(kind: 0, label: "Limited")), .custom("Limited"))
        XCTAssertNil(FeaturedBadgeDisplay(FeaturedBadge(kind: 0)))
        XCTAssertEqual(FeaturedBadgeDisplay(FeaturedBadge(kind: 9, label: "Later kind")), .custom("Later kind"))
        XCTAssertNil(FeaturedBadgeDisplay(FeaturedBadge(kind: 9)))
    }

    func testChipKindsMapToTypedDisplayAndDegradeToTheirTextWhenTheNumberIsUnusable() {
        XCTAssertEqual(FeaturedChipDisplay(FeaturedChip(kind: 1, number: 2024)), .year(2024))
        XCTAssertEqual(FeaturedChipDisplay(FeaturedChip(kind: 1, number: 1800)), .year(1800))
        XCTAssertEqual(FeaturedChipDisplay(FeaturedChip(kind: 1, number: 2200)), .year(2200))
        XCTAssertEqual(FeaturedChipDisplay(FeaturedChip(kind: 1, number: 1799, text: "1799")), .text("1799"))
        XCTAssertEqual(FeaturedChipDisplay(FeaturedChip(kind: 1, number: 2024.5, text: "2024")), .text("2024"))
        XCTAssertNil(FeaturedChipDisplay(FeaturedChip(kind: 1, number: 2024.5)))
        XCTAssertEqual(FeaturedChipDisplay(FeaturedChip(kind: 2, number: 8.5)), .rating(8.5))
        XCTAssertEqual(FeaturedChipDisplay(FeaturedChip(kind: 2, number: 11, text: "11/10")), .text("11/10"))
        XCTAssertEqual(FeaturedChipDisplay(FeaturedChip(kind: 3, number: 12)), .units(12))
        XCTAssertEqual(FeaturedChipDisplay(FeaturedChip(kind: 4, text: "Action")), .genre("Action"))
        XCTAssertEqual(FeaturedChipDisplay(FeaturedChip(kind: 5, text: "TV")), .format("TV"))
        XCTAssertEqual(FeaturedChipDisplay(FeaturedChip(kind: 0, text: "Plain")), .text("Plain"))
        XCTAssertEqual(FeaturedChipDisplay(FeaturedChip(kind: 99, text: "Future")), .text("Future"))
        XCTAssertNil(FeaturedChipDisplay(FeaturedChip(kind: 99)))
        XCTAssertNil(FeaturedChipDisplay(FeaturedChip(kind: 4, text: "  ")))
    }

    func testActionOneStartsAndEveryOtherValueIsDetails() {
        XCTAssertEqual(FeaturedAction(native: 1), .start)
        XCTAssertEqual(FeaturedAction(native: 0), .details)
        XCTAssertEqual(FeaturedAction(native: 7), .details)
    }

    func testAccentIsKeptOnlyWhenWhiteTextReadsOnIt() {
        func card(accent: UInt32) -> FeaturedCard {
            FeaturedCard(item: FeaturedItem(entry: .manga(Manga(key: "a", title: "a")), accent: accent))
        }

        XCTAssertEqual(card(accent: 0x1565C0).accent, 0x1565C0)
        XCTAssertNil(card(accent: 0x1E88E5).accent)
        XCTAssertNil(card(accent: 0xFFFFFF).accent)
        XCTAssertNil(card(accent: 0x1000000).accent)
    }

    func testBackdropPrefersTheBannerThenTheCover() {
        let withBanner = FeaturedCard(item: FeaturedItem(
            entry: .manga(Manga(key: "a", title: "a", cover: "https://example.com/cover.jpg")),
            banner: "https://example.com/banner.jpg"
        ))
        let coverOnly = FeaturedCard(item: FeaturedItem(
            entry: .manga(Manga(key: "b", title: "b", cover: "https://example.com/cover.jpg"))
        ))
        let neither = FeaturedCard(item: FeaturedItem(entry: .manga(Manga(key: "c", title: "c"))))

        XCTAssertEqual(withBanner.backdrop?.absoluteString, "https://example.com/banner.jpg")
        XCTAssertEqual(coverOnly.backdrop?.absoluteString, "https://example.com/cover.jpg")
        XCTAssertNil(neither.backdrop)
    }

    func testShelfCoversPreservePluginImageLocatorsForEveryMediaKind() throws {
        let locator = "ito://com.atiinlabs.suwayomi/api/v1/manga/2/thumbnail?v=123"
        let entries: [MediaEntry] = [
            .manga(Manga(key: "m", title: "Manga", cover: locator)),
            .anime(Anime(key: "a", title: "Anime", cover: locator)),
            .novel(Novel(key: "n", title: "Novel", cover: locator))
        ]
        let presentation = HomePresentation.make(HomeLayout(components: [
            HomeComponent(title: "Library", value: .shelf(ShelfComponent(
                style: 0, items: entries.map { ShelfItem(entry: $0) }
            )))
        ]))
        let shelf = try XCTUnwrap(presentation.shelves.first)

        XCTAssertEqual(shelf.items.map { $0.cover?.absoluteString }, Array(repeating: locator, count: 3))
    }

    func testShelfCoversAcceptWebImagesButRejectOtherSchemesAndRelativePaths() {
        for cover in ["http://example.com/cover.jpg", "https://example.com/cover.jpg"] {
            let item = HomeShelfItem(entry: .manga(Manga(key: "m", title: "Manga", cover: cover)))
            XCTAssertEqual(item.cover?.absoluteString, cover)
        }
        for cover in ["file:///tmp/cover.jpg", "data:image/png;base64,abc", "/cover.jpg", "ito:cover", ""] {
            let item = HomeShelfItem(entry: .manga(Manga(key: "m", title: "Manga", cover: cover)))
            XCTAssertNil(item.cover, "Unexpected cover accepted: \(cover)")
        }
    }

    private func manga(_ key: String) -> Manga {
        Manga(key: key, title: key)
    }

    private func anime(_ key: String) -> Anime {
        Anime(key: key, title: key)
    }
}
