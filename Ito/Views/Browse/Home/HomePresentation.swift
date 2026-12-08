import Foundation
import ito_runner

/// A source home as the screen lays it out: the featured carousel (the hero) and the shelves that remain.
///
/// `SourceViewModel` builds it once when it publishes `homeLayout`, so no view body re-derives which component
/// leads the home. It reads the media models, which are main-actor isolated, so it is main-actor too.
@MainActor
struct HomePresentation {
    let featured: FeaturedSection?
    let shelves: [HomeShelf]
    let wideRows: [HomeShelfRow]

    static func make(_ layout: HomeLayout) -> HomePresentation {
        let components = layout.components
        let nativeIndex = components.firstIndex { $0.value.nativeFeatured?.items.isEmpty == false }
        let bigIndex = components.indices.first { index in
            guard components[index].value.nativeFeatured == nil else { return false }
            return !components[index].value.bigScrollerEntries.isEmpty
        }
        let featured: FeaturedSection?
        if let nativeIndex, let native = components[nativeIndex].value.nativeFeatured {
            featured = FeaturedSection(
                items: uniqueFeatured(native.items.map(FeaturedCard.init(item:))),
                autoAdvance: FeaturedSection.autoAdvance(from: native.autoAdvance),
                listing: native.listing
            )
        } else if let bigIndex {
            let value = components[bigIndex].value
            featured = FeaturedSection(
                items: uniqueFeatured(value.bigScrollerEntries.map { FeaturedCard(item: FeaturedItem(entry: $0)) }),
                autoAdvance: value.bigScrollerInterval,
                listing: nil
            )
        } else {
            featured = nil
        }

        let heroIndex = nativeIndex ?? bigIndex
        let shelves = components.indices.compactMap { index -> HomeShelf? in
            guard index != heroIndex else { return nil }
            return HomeShelf.make(id: index, component: components[index])
        }
        return HomePresentation(featured: featured, shelves: shelves, wideRows: HomeShelfRow.paired(from: shelves))
    }

    /// The presentation for a source that can or cannot apply its filters. Filter shelves only work when the source
    /// can browse, so they are dropped otherwise, and the two-column rows are paired again from what remains.
    func applyingFilterAvailability(canApplyFilters: Bool) -> HomePresentation {
        guard !canApplyFilters, shelves.contains(where: \.isFilters) else { return self }
        let kept = shelves.filter { !$0.isFilters }
        return HomePresentation(featured: featured, shelves: kept, wideRows: HomeShelfRow.paired(from: kept))
    }
}

/// A normalized component. Items are de-duplicated by kind and key within this source shelf.
@MainActor
struct HomeShelf: Identifiable {
    let id: Int
    let component: HomeComponent
    let style: HomeShelfStyle
    let items: [HomeShelfItem]
    let tiles: [HomeShelfTile]
    let banners: [FeaturedCard]

    var isCompactColumn: Bool { style == .rows || style == .ranked || style == .updates }

    var isFilters: Bool {
        if case .filters = component.value { return true }
        return false
    }

    fileprivate static func make(id: Int, component: HomeComponent) -> HomeShelf? {
        let value = component.value
        if case .featured(let featured) = value {
            let banners = featured.items.map(FeaturedCard.init(item:))
            guard !banners.isEmpty else { return nil }
            return HomeShelf(id: id, component: component, style: .wide, items: [], tiles: [], banners: uniqueFeatured(banners))
        }

        let normalized = value.normalizedItems
        switch value {
        case .shelf(let shelf):
            let style = HomeShelfStyle(wireValue: shelf.style)
            let items = uniqueEntries(shelf.items.map {
                HomeShelfItem(
                    entry: $0.entry,
                    rank: $0.rank.flatMap { (1...999).contains($0) ? Int($0) : nil },
                    rating: $0.rating.flatMap { $0.isFinite && (0...10).contains($0) ? $0 : nil },
                    updates: $0.updates.compactMap(HomeShelfUpdate.init),
                    banner: validWebURL($0.banner),
                    caption: nonEmptyText($0.caption)
                )
            })
            guard !items.isEmpty else { return nil }
            return HomeShelf(id: id, component: component, style: style, items: items, tiles: [], banners: [])
        case .tiles(let values):
            let tiles = values.enumerated().map { index, tile in
                HomeShelfTile(id: index, title: tile.title, value: tile.value, image: validWebURL(tile.image), accent: validAccent(tile.accent), filter: nil)
            }
            guard !tiles.isEmpty else { return nil }
            return HomeShelf(id: id, component: component, style: .tiles, items: [], tiles: tiles, banners: [])
        case .links(let links):
            let tiles = links.enumerated().map { index, link in
                HomeShelfTile(id: index, title: link.title, value: link.value, image: nil, accent: nil, filter: nil)
            }
            guard !tiles.isEmpty else { return nil }
            return HomeShelf(id: id, component: component, style: .tiles, items: [], tiles: tiles, banners: [])
        case .filters(let filters):
            guard !filters.isEmpty else { return nil }
            let tiles = filters.enumerated().map { index, filter in
                HomeShelfTile(id: index, title: filter.name, value: nil, image: nil, accent: nil, filter: filter)
            }
            return HomeShelf(id: id, component: component, style: .tiles, items: [], tiles: tiles, banners: [])
        default:
            guard !normalized.items.isEmpty else { return nil }
            return HomeShelf(
                id: id,
                component: component,
                style: normalized.style,
                items: uniqueEntries(normalized.items),
                tiles: [],
                banners: []
            )
        }
    }
}

enum HomeShelfStyle: Equatable {
    case posters
    case ranked
    case updates
    case wide
    case rows
    case tiles

    init(wireValue: Int32) {
        switch wireValue {
        case 1: self = .ranked
        case 2: self = .updates
        case 3: self = .wide
        default: self = .posters
        }
    }
}

@MainActor
struct HomeShelfItem: Identifiable {
    let entry: MediaEntry
    let id: MediaEntryIdentity
    let title: String
    let cover: URL?
    let rank: Int?
    let rating: Double?
    /// Newest first; at most `maxUpdates` are kept.
    let updates: [HomeShelfUpdate]
    let banner: URL?
    let caption: String?

    static let maxUpdates = 4

    init(entry: MediaEntry, rank: Int? = nil, rating: Double? = nil, updates: [HomeShelfUpdate] = [], banner: URL? = nil, caption: String? = nil) {
        self.entry = entry
        id = entry.catalogIdentity
        switch entry {
        case .manga(let media): title = media.title; cover = validCoverURL(media.cover)
        case .anime(let media): title = media.title; cover = validCoverURL(media.cover)
        case .novel(let media): title = media.title; cover = validCoverURL(media.cover)
        }
        self.rank = rank
        self.rating = rating
        self.updates = Array(updates.prefix(Self.maxUpdates))
        self.banner = banner
        self.caption = caption
    }
}

struct HomeShelfUpdate {
    let number: Double?
    let title: String?
    let date: Date?
    let locked: Bool

    init?(_ update: ShelfUpdate) {
        number = update.number.flatMap { $0.isFinite && (0...1_000_000).contains($0) ? $0 : nil }
        title = nonEmptyText(update.title)
        date = update.date.flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
        locked = update.locked
        guard number != nil || title != nil || date != nil else { return nil }
    }
}

struct HomeShelfTile: Identifiable {
    let id: Int
    let title: String
    let value: LinkValue?
    let image: URL?
    let accent: UInt32?
    let filter: FilterItem?
}

@MainActor
struct HomeShelfRow: Identifiable {
    let id: Int
    let shelves: [HomeShelf]

    static func paired(from shelves: [HomeShelf]) -> [HomeShelfRow] {
        var rows: [HomeShelfRow] = []
        var index = 0
        while index < shelves.count {
            if shelves[index].isCompactColumn, index + 1 < shelves.count, shelves[index + 1].isCompactColumn {
                rows.append(HomeShelfRow(id: shelves[index].id, shelves: [shelves[index], shelves[index + 1]]))
                index += 2
            } else {
                rows.append(HomeShelfRow(id: shelves[index].id, shelves: [shelves[index]]))
                index += 1
            }
        }
        return rows
    }
}

@MainActor
private func uniqueEntries(_ items: [HomeShelfItem]) -> [HomeShelfItem] {
    var seen: Set<MediaEntryIdentity> = []
    return items.filter { seen.insert($0.id).inserted }
}

@MainActor
private func uniqueFeatured(_ items: [FeaturedCard]) -> [FeaturedCard] {
    var seen: Set<MediaEntryIdentity> = []
    return items.filter { seen.insert($0.id).inserted }
}

private func validWebURL(_ text: String?) -> URL? {
    guard let text, let url = URL(string: text), url.host != nil, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
    return url
}

private func validCoverURL(_ text: String?) -> URL? {
    guard let text, let url = URL(string: text), url.host != nil,
          ["http", "https", "ito"].contains(url.scheme?.lowercased() ?? "") else { return nil }
    return url
}

private func validAccent(_ value: UInt32?) -> UInt32? {
    value.flatMap { $0 <= 0xFFFFFF ? $0 : nil }
}

private func nonEmptyText(_ text: String?) -> String? {
    guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return text
}

private extension HomeComponentValue {
    var nativeFeatured: FeaturedComponent? {
        if case .featured(let featured) = self { return featured }
        return nil
    }

    var bigScrollerEntries: [MediaEntry] {
        switch self {
        case .bigScroller(let values, _): values.map(MediaEntry.manga)
        case .animeBigScroller(let values, _): values.map(MediaEntry.anime)
        case .novelBigScroller(let values, _): values.map(MediaEntry.novel)
        case .mediaBigScroller(let values, _): values
        default: []
        }
    }

    var bigScrollerInterval: TimeInterval? {
        switch self {
        case .bigScroller(_, let interval), .animeBigScroller(_, let interval), .novelBigScroller(_, let interval), .mediaBigScroller(_, let interval):
            guard let interval, interval.isFinite, (2...60).contains(interval) else { return nil }
            return TimeInterval(interval)
        default: return nil
        }
    }

    var normalizedItems: (style: HomeShelfStyle, items: [HomeShelfItem]) {
        switch self {
        case .scroller(let values, _): (.posters, values.map { HomeShelfItem(entry: .manga($0)) })
        case .animeScroller(let values, _): (.posters, values.map { HomeShelfItem(entry: .anime($0)) })
        case .novelScroller(let values, _): (.posters, values.map { HomeShelfItem(entry: .novel($0)) })
        case .mediaScroller(let values, _): (.posters, values.map { HomeShelfItem(entry: $0) })
        case .mangaList(_, _, let values, _): (.rows, values.map { HomeShelfItem(entry: .manga($0)) })
        case .animeList(_, _, let values, _): (.rows, values.map { HomeShelfItem(entry: .anime($0)) })
        case .novelList(_, _, let values, _): (.rows, values.map { HomeShelfItem(entry: .novel($0)) })
        case .mediaList(_, _, let values, _): (.rows, values.map { HomeShelfItem(entry: $0) })
        case .mangaChapterList(_, let values, _):
            (.updates, values.map { HomeShelfItem(entry: .manga($0.manga), updates: HomeShelfUpdate.legacy(number: $0.chapter.chapterNumber.map(Double.init), title: $0.chapter.title)) })
        case .animeEpisodeList(_, let values, _):
            (.updates, values.map { HomeShelfItem(entry: .anime($0.anime), updates: HomeShelfUpdate.legacy(number: $0.episode.episode.map(Double.init), title: $0.episode.title)) })
        case .novelChapterList(_, let values, _):
            (.updates, values.map { HomeShelfItem(entry: .novel($0.novel), updates: HomeShelfUpdate.legacy(number: $0.chapter.chapterNumber.map(Double.init), title: $0.chapter.title)) })
        // Legacy BigScrollers carry series without a banner, so they are poster shelves, never wide cards.
        case .bigScroller, .animeBigScroller, .novelBigScroller, .mediaBigScroller:
            (.posters, bigScrollerEntries.map { HomeShelfItem(entry: $0) })
        default: (.posters, [])
        }
    }
}

private extension HomeShelfUpdate {
    /// Legacy chapter and episode lists carry only the latest update: no date, never locked.
    static func legacy(number: Double?, title: String?) -> [HomeShelfUpdate] {
        HomeShelfUpdate(ShelfUpdate(number: number, title: title)).map { [$0] } ?? []
    }
}

@MainActor
struct FeaturedSection {
    static let defaultAutoAdvance: TimeInterval = 5
    let items: [FeaturedCard]
    let autoAdvance: TimeInterval?
    let listing: Listing?

    init(items: [FeaturedCard], autoAdvance: TimeInterval? = nil, listing: Listing? = nil) {
        self.items = items
        self.autoAdvance = autoAdvance.flatMap { $0.isFinite && (2...60).contains($0) ? $0 : nil }
        self.listing = listing
    }

    static func autoAdvance(from interval: Float32?) -> TimeInterval? {
        guard let interval, interval.isFinite, (2...60).contains(interval) else { return nil }
        return TimeInterval(interval)
    }
}

/// One item of the carousel. The entry is what the user opens; a native item adds the presentation around it.
@MainActor
struct FeaturedCard: Identifiable {
    let id: MediaEntryIdentity
    let entry: MediaEntry
    let title: String
    /// The entry's 2:3 cover.
    let cover: URL?
    /// The item's wide backdrop, about 16:9. Nil when the item has none.
    let banner: URL?
    /// Transparent title art. It replaces the title text once it loads.
    let logo: URL?
    let tagline: String?
    /// The item's own summary, or the entry's description when the item has none.
    let summary: String?
    /// The source's status, already localized by the media model.
    let status: String?
    /// The source's tags, as plugin text.
    let genres: [String]
    /// The chapters or episodes the source listed, when it listed any.
    let unitCount: Int?
    let badge: FeaturedBadgeDisplay?
    /// The item's structured facts. When empty, the hero shows the status and genres instead.
    let chips: [FeaturedChipDisplay]
    /// A tint for the primary button, `0xRRGGBB`. Nil unless white text reads on it at WCAG AA contrast.
    let accent: UInt32?
    let action: FeaturedAction

    /// The image behind the item: its banner when it has one, else its cover.
    var backdrop: URL? { banner ?? cover }

    init(item: FeaturedItem) {
        switch item.entry {
        case .manga(let media): self.init(item: item, media: media)
        case .anime(let media): self.init(item: item, media: media)
        case .novel(let media): self.init(item: item, media: media)
        }
    }

    private init<Media: MediaDisplayable>(item: FeaturedItem, media: Media) {
        entry = item.entry
        id = item.entry.catalogIdentity
        title = media.title
        cover = media.cover.flatMap { URL(string: $0) }
        banner = item.banner.flatMap { URL(string: $0) }
        logo = item.logo.flatMap { URL(string: $0) }
        tagline = nonEmptyText(item.tagline)
        summary = nonEmptyText(item.summary) ?? nonEmptyText(media.description?.strippingHTML())
        status = media.displayStatus
        genres = media.tags ?? []
        let listed = media.chapterList?.count ?? 0
        unitCount = listed > 0 ? listed : nil
        badge = item.badge.flatMap { FeaturedBadgeDisplay($0) }
        chips = item.chips.compactMap { FeaturedChipDisplay($0) }
        accent = item.accent.flatMap { Self.readableAccent($0) }
        action = FeaturedAction(native: item.action)
    }

    /// White text must read on the tint at WCAG AA (4.5:1). A lighter tint is dropped rather than darkened, so
    /// the button keeps the app's accent instead of an unreadable color.
    private static func readableAccent(_ rgb: UInt32) -> UInt32? {
        guard rgb <= 0xFFFFFF else { return nil }
        let whiteContrast = 1.05 / (relativeLuminance(rgb) + 0.05)
        return whiteContrast >= 4.5 ? rgb : nil
    }

    /// The WCAG relative luminance of a `0xRRGGBB` color.
    private static func relativeLuminance(_ rgb: UInt32) -> Double {
        func linear(_ shift: UInt32) -> Double {
            let channel = Double((rgb >> shift) & 0xFF) / 255
            return channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(16) + 0.7152 * linear(8) + 0.0722 * linear(0)
    }
}

/// What the primary button of a featured item does.
enum FeaturedAction: Equatable {
    /// Opens the series' details.
    case details
    /// Opens the series at its first unread or unwatched unit.
    case start

    /// The SDK sends `1` for start and `0` for details. Any other value is details, the safe choice for a value a
    /// later SDK adds.
    init(native action: Int32) {
        self = action == 1 ? .start : .details
    }
}

/// A badge over a featured item. The kinds the SDK defines are shown localized; a custom label is the plugin's text.
enum FeaturedBadgeDisplay: Equatable {
    case new
    /// The rank is shown only when it is in the SDK's 1 to 999 range.
    case trending(rank: Int?)
    case popular
    case updated
    /// Plugin text, shown verbatim.
    case custom(String)

    init?(_ badge: FeaturedBadge) {
        let label = nonEmptyText(badge.label)
        switch badge.kind {
        case 0:
            guard let label else { return nil }
            self = .custom(label)
        case 1: self = .new
        case 2:
            let rank = badge.rank.flatMap { (1...999).contains($0) ? Int($0) : nil }
            self = .trending(rank: rank)
        case 3: self = .popular
        case 4: self = .updated
        default:
            // A kind a later SDK adds keeps its label. Without one there is nothing honest to show.
            guard let label else { return nil }
            self = .custom(label)
        }
    }
}

/// A structured fact about a featured item. Each case is shown as its own text, never joined with others.
enum FeaturedChipDisplay: Equatable {
    case year(Int)
    /// The SDK's 0 to 10 score.
    case rating(Double)
    /// A count of the source's units. The view words it for the entry's kind.
    case units(Int)
    case genre(String)
    case format(String)
    case text(String)

    init?(_ chip: FeaturedChip) {
        if let typed = Self.typed(chip) {
            self = typed
        } else if let text = nonEmptyText(chip.text) {
            // A known kind whose number is missing or out of range, and an unknown kind, both show their text.
            self = .text(text)
        } else {
            return nil
        }
    }

    private static func typed(_ chip: FeaturedChip) -> FeaturedChipDisplay? {
        let text = nonEmptyText(chip.text)
        let number = chip.number.flatMap { $0.isFinite ? $0 : nil }
        switch chip.kind {
        case 1:
            guard let number, number.rounded() == number, (1800...2200).contains(number) else { return nil }
            return .year(Int(number))
        case 2:
            guard let number, (0...10).contains(number) else { return nil }
            return .rating(number)
        case 3:
            guard let number, number.rounded() == number, (0...1_000_000).contains(number) else { return nil }
            return .units(Int(number))
        case 4: return text.map { .genre($0) }
        case 5: return text.map { .format($0) }
        default: return nil
        }
    }
}
