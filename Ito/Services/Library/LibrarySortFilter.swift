import Foundation
import ito_runner

/// What the Library is ordered by.
nonisolated enum LibrarySortOption: String, CaseIterable, Sendable {
    case title
    case recentlyAdded
    case recentlyRead
    case latestUpdate
    case newChapterCount

    /// The direction an option starts in: A to Z, and newest or most first.
    var defaultAscending: Bool { self == .title }
}

/// The Library's order: an option and its direction. Stored as `option:ascending` or `option:descending`.
nonisolated struct LibrarySort: Equatable, Sendable {
    var option: LibrarySortOption
    var ascending: Bool

    static let `default` = LibrarySort(option: .title, ascending: true)

    init(option: LibrarySortOption, ascending: Bool) {
        self.option = option
        self.ascending = ascending
    }

    init?(rawValue: String) {
        let parts = rawValue.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let option = LibrarySortOption(rawValue: String(parts[0])) else { return nil }
        switch parts[1] {
        case "ascending": self.init(option: option, ascending: true)
        case "descending": self.init(option: option, ascending: false)
        default: return nil
        }
    }

    var rawValue: String { "\(option.rawValue):\(ascending ? "ascending" : "descending")" }
}

/// A yes/no filter that can also be off.
nonisolated enum LibraryTriStateFilter: String, CaseIterable, Sendable {
    case any
    case yes
    case no

    func matches(_ value: Bool) -> Bool {
        switch self {
        case .any: true
        case .yes: value
        case .no: !value
        }
    }
}

/// The Library filters besides search, the list and saved chapters. All of them must match.
nonisolated struct LibraryFilters: Equatable, Sendable {
    /// Empty means every kind.
    var kinds: Set<MediaKind> = []
    /// Plugin IDs; empty means every source.
    var sources: Set<String> = []
    var newChaptersOnly = false
    var tracked: LibraryTriStateFilter = .any
    var started: LibraryTriStateFilter = .any

    var isActive: Bool { self != LibraryFilters() }
}

/// What sorting and filtering read about each series, gathered from the Library's other observations.
nonisolated struct LibrarySortFilterFacts: Sendable {
    /// When each series was last read or watched, from History.
    var lastRead: [MediaIdentity: Date] = [:]
    /// New chapters or episodes found by the last update checks.
    var newChapterCounts: [MediaIdentity: Int] = [:]
    /// Series linked to any tracker.
    var tracked: Set<MediaIdentity> = []
    /// Series with a chapter or episode opened or marked read.
    var started: Set<MediaIdentity> = []
}

nonisolated enum LibrarySortFilterEngine {
    static func matches(_ item: LibraryItem, filters: LibraryFilters, facts: LibrarySortFilterFacts) -> Bool {
        let media = item.mediaIdentity
        if !filters.kinds.isEmpty, !filters.kinds.contains(item.effectiveType) { return false }
        if !filters.sources.isEmpty, !filters.sources.contains(item.pluginId) { return false }
        if filters.newChaptersOnly, (facts.newChapterCounts[media] ?? 0) <= 0 { return false }
        return filters.tracked.matches(facts.tracked.contains(media))
            && filters.started.matches(facts.started.contains(media))
    }

    /// Orders `items`, which arrive in title order. Series without the sorted value (never read, never updated,
    /// no add date) come last in either direction; ties keep title order.
    static func sorted(_ items: [LibraryItem], by sort: LibrarySort, facts: LibrarySortFilterFacts) -> [LibraryItem] {
        if sort.option == .title {
            return sort.ascending ? items : items.reversed()
        }
        let keyed = items.enumerated().map { index, item in (index: index, item: item, key: key(item, sort.option, facts)) }
        return keyed.sorted { lhs, rhs in
            switch (lhs.key, rhs.key) {
            case let (left?, right?) where left != right:
                return sort.ascending ? left < right : left > right
            case (nil, .some):
                return false
            case (.some, nil):
                return true
            default:
                return lhs.index < rhs.index
            }
        }.map(\.item)
    }

    private static func key(_ item: LibraryItem, _ option: LibrarySortOption, _ facts: LibrarySortFilterFacts) -> Double? {
        let media = item.mediaIdentity
        switch option {
        case .title: return nil
        case .recentlyAdded: return item.addedAt?.timeIntervalSinceReferenceDate
        case .recentlyRead: return facts.lastRead[media]?.timeIntervalSinceReferenceDate
        case .latestUpdate: return item.lastUpdatedAt?.timeIntervalSinceReferenceDate
        case .newChapterCount:
            guard let count = facts.newChapterCounts[media], count > 0 else { return nil }
            return Double(count)
        }
    }
}
