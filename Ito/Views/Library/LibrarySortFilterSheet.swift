import SwiftUI
import ito_runner

/// The Library's order and filters. Every filter must match, together with the search and the selected list.
struct LibrarySortFilterSheet: View {
    @ObservedObject var viewModel: LibraryViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // Read once per render: each switch's binding needs the whole set.
        let kinds = viewModel.availableKinds
        let sources = viewModel.availableSources
        NavigationView {
            Form {
                sortSection
                filterSection(kinds: kinds)
                // A filter that is on stays visible, even when the Library no longer holds more than one value.
                if sources.count > 1 || !viewModel.filters.sources.isEmpty {
                    sourceSection(sources)
                }
                Section {
                    Button(role: .destructive) {
                        viewModel.resetFilters()
                    } label: {
                        Text("Reset Filters", comment: "Library Sort & Filter: clears every filter; the order and the search stay.")
                    }
                    .disabled(!viewModel.isFiltering)
                    .accessibilityIdentifier("libraryResetFilters")
                }
            }
            .navigationTitle(Text("Sort & Filter", comment: "Title of the Library sheet that orders and filters the series."))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Text("Done", comment: "Button that closes the Library Sort & Filter sheet")
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var sortSection: some View {
        Section {
            Picker(selection: sortOptionBinding) {
                ForEach(LibrarySortOption.allCases, id: \.self) { option in
                    Self.title(for: option).tag(option)
                }
            } label: {
                Text("Sort By", comment: "Library Sort & Filter: header of the list of orders.")
            }
            .pickerStyle(.inline)
            .labelsHidden()
            .accessibilityIdentifier("librarySortOption")
            Picker(selection: ascendingBinding) {
                ForEach(Self.directions(for: viewModel.sort.option), id: \.ascending) { direction in
                    direction.title.tag(direction.ascending)
                }
            } label: {
                Text("Order", comment: "Library Sort & Filter: picker for the direction of the order, such as newest or oldest first.")
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("librarySortDirection")
        } header: {
            Text("Sort By", comment: "Library Sort & Filter: header of the list of orders.")
        }
    }

    private func filterSection(kinds: [MediaKind]) -> some View {
        let showsKinds = kinds.count > 1 || !viewModel.filters.kinds.isEmpty
        return Section {
            if showsKinds {
                ForEach(kinds, id: \.self) { kind in
                    let binding = selectionBinding(\.kinds, kind, all: Set(kinds))
                    Toggle(isOn: binding) { Self.title(for: kind) }
                        .disabled(Self.isLastShown(kind, in: viewModel.filters.kinds, all: Set(kinds)))
                        .accessibilityIdentifier("libraryFilterKind.\(kind.rawValue)")
                }
            }
            Toggle(isOn: filterBinding(\.newChaptersOnly)) {
                Text("Has New Chapters", comment: "Library filter: only series where the last update check found new chapters or episodes.")
            }
            .accessibilityIdentifier("libraryFilterNewChapters")
            Picker(selection: filterBinding(\.started)) {
                Text("Any", comment: "Library filter choice: the filter is off.").tag(LibraryTriStateFilter.any)
                Text("Has Progress", comment: "Library filter: series with a chapter or episode opened or marked read.").tag(LibraryTriStateFilter.yes)
                Text("No Progress", comment: "Library filter: series with no chapter or episode opened or marked read.").tag(LibraryTriStateFilter.no)
            } label: {
                Text("Reading Progress", comment: "Library filter label: whether any chapter or episode of the series was opened or marked read.")
            }
            .accessibilityIdentifier("libraryFilterStarted")
            Picker(selection: filterBinding(\.tracked)) {
                Text("Any", comment: "Library filter choice: the filter is off.").tag(LibraryTriStateFilter.any)
                Text("Tracked", comment: "Library filter: series linked to a tracker.").tag(LibraryTriStateFilter.yes)
                Text("Not Tracked", comment: "Library filter: series not linked to any tracker.").tag(LibraryTriStateFilter.no)
            } label: {
                Text("Tracking", comment: "Library filter label: whether the series is linked to a tracker.")
            }
            .accessibilityIdentifier("libraryFilterTracked")
            if viewModel.supportsOfflineFacets {
                Picker(selection: offlineFacetBinding) {
                    ForEach(LibraryOfflineFacet.allCases, id: \.self) { facet in
                        Self.title(for: facet).tag(facet)
                    }
                } label: {
                    Text("Saved Chapters", comment: "Library filter label: which series to show by the chapters saved on this device.")
                }
                .accessibilityIdentifier("libraryFilterSaved")
            }
        } header: {
            Text("Filter By", comment: "Library Sort & Filter: header of the filters.")
        } footer: {
            if showsKinds {
                Text("Turn a content type off to hide it.", comment: "Library Sort & Filter: explains the content type switches.")
            }
        }
    }

    private func sourceSection(_ sources: [LibrarySourceChoice]) -> some View {
        let all = Set(sources.map(\.id))
        return Section {
            ForEach(sources) { source in
                Toggle(source.name, isOn: selectionBinding(\.sources, source.id, all: all))
                    .disabled(Self.isLastShown(source.id, in: viewModel.filters.sources, all: all))
                    .accessibilityIdentifier("libraryFilterSource.\(source.id)")
            }
        } header: {
            Text("Sources", comment: "Library Sort & Filter: header of the switches that show or hide each source's series.")
        }
    }

    // MARK: - Bindings

    private var ascendingBinding: Binding<Bool> {
        Binding(get: { viewModel.sort.ascending }, set: { viewModel.setSortAscending($0) })
    }

    private var sortOptionBinding: Binding<LibrarySortOption> {
        Binding(get: { viewModel.sort.option }, set: { viewModel.selectSortOption($0) })
    }

    private var offlineFacetBinding: Binding<LibraryOfflineFacet> {
        Binding(get: { viewModel.offlineFacet }, set: { viewModel.selectOfflineFacet($0) })
    }

    private func filterBinding<Value>(_ keyPath: WritableKeyPath<LibraryFilters, Value>) -> Binding<Value> {
        Binding(
            get: { viewModel.filters[keyPath: keyPath] },
            set: { value in
                var filters = viewModel.filters
                filters[keyPath: keyPath] = value
                viewModel.setFilters(filters)
            }
        )
    }

    /// On while the value is shown. An empty selection shows every value, so the first switch turned off selects the rest.
    private func selectionBinding<Element: Hashable>(
        _ keyPath: WritableKeyPath<LibraryFilters, Set<Element>>,
        _ element: Element,
        all: Set<Element>
    ) -> Binding<Bool> {
        Binding(
            get: { viewModel.filters[keyPath: keyPath].isEmpty || viewModel.filters[keyPath: keyPath].contains(element) },
            set: { isOn in
                var filters = viewModel.filters
                filters[keyPath: keyPath] = Self.toggled(filters[keyPath: keyPath], element, isOn: isOn, all: all)
                viewModel.setFilters(filters)
            }
        )
    }

    /// The selection after one switch changes. Selecting everything again stores the empty "all" selection, so the
    /// filter turns off and later sources or kinds are shown too. The last value shown cannot be hidden: an empty
    /// selection would mean "all" and turn every switch back on.
    static func toggled<Element: Hashable>(_ selection: Set<Element>, _ element: Element, isOn: Bool, all: Set<Element>) -> Set<Element> {
        var result = selection.isEmpty ? all : selection
        if isOn { result.insert(element) } else { result.remove(element) }
        if result.isEmpty { return selection }
        return result.isSuperset(of: all) ? [] : result
    }

    /// Whether this is the only value still shown, whose switch is then disabled.
    static func isLastShown<Element: Hashable>(_ element: Element, in selection: Set<Element>, all: Set<Element>) -> Bool {
        let shown = selection.isEmpty ? all : selection
        return shown == [element]
    }

    // MARK: - Titles

    static func title(for option: LibrarySortOption) -> Text {
        switch option {
        case .title: Text("Title", comment: "Library order: by series title.")
        case .recentlyAdded: Text("Recently Added", comment: "Library order: by when the series was added to the Library.")
        case .recentlyRead: Text("Recently Read", comment: "Library order: by when a chapter or episode of the series was last read or watched.")
        case .latestUpdate: Text("Latest Update", comment: "Library order: by when the last update check found new chapters or episodes.")
        case .newChapterCount: Text("Most New Chapters", comment: "Library order: by how many new chapters or episodes the last update check found.")
        }
    }

    private struct Direction {
        let ascending: Bool
        let title: Text
    }

    /// The two directions of an order, the natural one first.
    private static func directions(for option: LibrarySortOption) -> [Direction] {
        switch option {
        case .title:
            [
                Direction(ascending: true, title: Text("A to Z", comment: "Library order direction: titles from A to Z.")),
                Direction(ascending: false, title: Text("Z to A", comment: "Library order direction: titles from Z to A."))
            ]
        case .recentlyAdded, .recentlyRead, .latestUpdate:
            [
                Direction(ascending: false, title: Text("Newest First", comment: "Sort direction: the most recent first.")),
                Direction(ascending: true, title: Text("Oldest First", comment: "Sort direction: the oldest first."))
            ]
        case .newChapterCount:
            [
                Direction(ascending: false, title: Text("Most First", comment: "Library order direction: series with the most new chapters first.")),
                Direction(ascending: true, title: Text("Fewest First", comment: "Library order direction: series with the fewest new chapters first."))
            ]
        }
    }

    static func title(for kind: MediaKind) -> Text {
        switch kind {
        case .anime: Text("Anime", comment: "History filter")
        case .manga: Text("Manga", comment: "History filter")
        case .novel: Text("Novels", comment: "History filter")
        }
    }

    /// The name of a saved-chapter filter, shown in the sheet.
    static func title(for facet: LibraryOfflineFacet) -> Text {
        switch facet {
        case .all:
            Text("All Series", comment: "Library filter: every series in the Library, whether or not any of its chapters is saved.")
        case .anyVerified:
            Text("Has Saved Chapters", comment: "Library filter: series with at least one chapter saved on this device.")
        case .noneVerified:
            Text("No Saved Chapters", comment: "Library filter: series with no chapter saved on this device. Series whose downloads are only queued, damaged or failed count here.")
        case .entireKnownSeries:
            Text("Entire Series Offline", comment: "Library filter: series whose every chapter is saved on this device, and the source recently confirmed its chapter list is complete.")
        }
    }
}
