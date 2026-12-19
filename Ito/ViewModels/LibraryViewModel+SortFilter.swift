import Foundation
import OSLog
import ito_runner

/// A source the Library holds series from, for the source filter.
struct LibrarySourceChoice: Identifiable, Equatable {
    let id: String
    let name: String
}

extension LibraryViewModel {
    /// Whether anything besides search narrows the Library.
    var isFiltering: Bool { offlineFacet != .all || filters.isActive }

    /// What the sort and filters read about each series.
    var sortFilterFacts: LibrarySortFilterFacts {
        var started = Set(lastReadByMedia.keys)
        for item in snapshot.items where (seriesProgress[item.id]?.readCount ?? 0) > 0 {
            started.insert(item.mediaIdentity)
        }
        return LibrarySortFilterFacts(
            lastRead: lastReadByMedia,
            newChapterCounts: updateSnapshot.badgeCounts,
            tracked: trackedMedia,
            started: started
        )
    }

    /// The kinds of series in the Library, in a fixed order. The type filter is offered only with more than one.
    var availableKinds: [MediaKind] {
        let present = Set(snapshot.items.map(\.effectiveType))
        return [MediaKind.anime, .manga, .novel].filter { present.contains($0) }
    }

    /// The sources the Library holds series from, by name. A source that is no longer installed shows its ID.
    var availableSources: [LibrarySourceChoice] {
        Set(snapshot.items.map(\.pluginId))
            .map { LibrarySourceChoice(id: $0, name: sourceNames[$0] ?? $0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Picks an option in its natural direction: A to Z for titles, newest or most first otherwise.
    func selectSortOption(_ option: LibrarySortOption) {
        guard option != sort.option else { return }
        applySort(LibrarySort(option: option, ascending: option.defaultAscending))
    }

    func setSortAscending(_ ascending: Bool) {
        guard ascending != sort.ascending else { return }
        applySort(LibrarySort(option: sort.option, ascending: ascending))
    }

    func setFilters(_ newFilters: LibraryFilters) {
        guard newFilters != filters else { return }
        filters = newFilters
    }

    /// Clears every filter, including saved chapters. Search and the order stay.
    func resetFilters() {
        setFilters(LibraryFilters())
        selectOfflineFacet(.all)
    }

    func recomputeLastRead(_ entries: [HistoryEntry]) {
        var latest: [MediaIdentity: Date] = [:]
        for entry in entries {
            let media = entry.seriesKey.mediaIdentity
            if let known = latest[media], known >= entry.record.readAt { continue }
            latest[media] = entry.record.readAt
        }
        if latest != lastReadByMedia { lastReadByMedia = latest }
    }

    /// Takes the saved order unless this screen is still saving its own choice.
    func applyStoredSort(_ rawValue: String) {
        guard sortWriteID == nil else { return }
        let stored = LibrarySort(rawValue: rawValue) ?? .default
        if stored != sort { sort = stored }
    }

    private func applySort(_ newSort: LibrarySort) {
        sort = newSort
        persistSort(newSort)
    }

    /// Saves the order. When the newest write finishes, the stored order is the authority: a failed save returns to it
    /// and says so, and a restore that landed meanwhile wins.
    private func persistSort(_ sort: LibrarySort) {
        let writeID = UUID()
        sortWriteID = writeID
        let preference = sortPreference
        Task { @MainActor [weak self] in
            var failed = false
            do {
                try await preference.persistLibrarySort(sort.rawValue)
            } catch {
                failed = true
                AppLogger.general.error("[Library] Could not save the sort order: \(error)")
            }
            guard let self, sortWriteID == writeID else { return }
            sortWriteID = nil
            if failed { libraryMessages.present(.sortPersistenceFailed) }
            applyStoredSort(preference.storedLibrarySort)
        }
    }
}
