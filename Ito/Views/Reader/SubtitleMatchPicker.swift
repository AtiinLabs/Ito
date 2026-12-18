import SwiftUI

/// Display-ready row for one series the person can match a subtitle search to. Titles and the cover URL are
/// display text only and are never logged.
struct SubtitleMatchCandidateRow: Identifiable, Hashable {
    let id: String
    /// Preferred display title: English when AniList has one, otherwise romaji.
    let title: String
    /// The other title, shown only when it differs from `title`.
    let alternateTitle: String?
    let year: Int?
    let format: AnimeFormat?
    let episodeCount: Int?
    let coverURL: URL?
}

/// Where the series search is, so the picker can tell "not searched yet" from "searched and found nothing".
enum SubtitleMatchSearchPhase: Equatable {
    case idle
    case searching
    case results
    case noResults
    case failed
}

/// Lets the person pick the series that subtitle search uses. Pure view: the host runs the search.
struct SubtitleMatchPicker: View {
    let candidates: [SubtitleMatchCandidateRow]
    @Binding var searchText: String
    let phase: SubtitleMatchSearchPhase
    let selectedID: String?
    let onSelect: (String) -> Void
    let onSearch: () -> Void

    var body: some View {
        NavigationView {
            List {
                Section {
                    TextField(
                        text: $searchText,
                        prompt: Text("Series title", comment: "Placeholder in the series search field")
                    ) {
                        Text("Series title", comment: "Accessibility label for the series search field")
                    }
                    .disableAutocorrection(true)
                    .textInputAutocapitalization(.never)
                    .submitLabel(.search)
                    .onSubmit(onSearch)
                    .accessibilityIdentifier("subtitleMatch.searchField")
                }
                resultSection
            }
            .navigationTitle(Text("Match Series", comment: "Title of the series match picker sheet"))
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
    }

    @ViewBuilder
    private var resultSection: some View {
        switch phase {
        case .idle:
            EmptyView()
        case .searching:
            Section {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Searching…", comment: "Status while the series search is running")
                }
                .frame(minHeight: 44)
            }
        case .noResults:
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No series found", comment: "Empty state title when a series search has no results")
                        .font(.headline)
                    Text("Try a different title or a shorter name.", comment: "Empty state detail when a series search has no results")
                        .foregroundStyle(.secondary)
                    searchAgainButton
                }
                .padding(.vertical, 4)
            }
        case .failed:
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Couldn't search series.", comment: "Error when the series search for subtitle matching fails")
                        .foregroundStyle(.secondary)
                    searchAgainButton
                }
                .padding(.vertical, 4)
            }
        case .results:
            Section {
                ForEach(candidates) { row in
                    rowButton(row)
                }
            } footer: {
                Text("Every episode in this entry uses the same subtitles.", comment: "Footer explaining that a series match applies to all its episodes")
            }
        }
    }

    private var searchAgainButton: some View {
        Button {
            onSearch()
        } label: {
            Text("Search Again", comment: "Button that repeats the series search")
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("subtitleMatch.searchAgain")
    }

    private func rowButton(_ row: SubtitleMatchCandidateRow) -> some View {
        let isSelected = row.id == selectedID
        return Button {
            onSelect(row.id)
        } label: {
            HStack(spacing: 12) {
                SubtitleMatchCover(url: row.coverURL)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: row.title)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    if let alternateTitle = row.alternateTitle {
                        Text(verbatim: alternateTitle)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    detailLine(row)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .accessibilityIdentifier("subtitleMatch.row.\(row.id)")
    }

    @ViewBuilder
    private func detailLine(_ row: SubtitleMatchCandidateRow) -> some View {
        HStack(spacing: 6) {
            if let year = row.year {
                Text(verbatim: String(year))
            }
            if let format = row.format {
                Self.formatLabel(format)
            }
            if let episodeCount = row.episodeCount {
                Text("\(episodeCount) episodes", comment: "Episode count for a series in the match picker; the number is the count")
            }
        }
    }

    /// AniList format names, localized for display. Acronyms that are the same in every language stay verbatim.
    static func formatLabel(_ format: AnimeFormat) -> Text {
        switch format {
        case .tv: return Text(verbatim: "TV")
        case .tvShort: return Text("TV Short", comment: "AniList format: a short television series")
        case .movie: return Text("Movie", comment: "AniList format: a feature film")
        case .special: return Text("Special", comment: "AniList format: a special or one-off episode")
        case .ova: return Text(verbatim: "OVA")
        case .ona: return Text(verbatim: "ONA")
        case .music: return Text("Music", comment: "AniList format: a music video or music release")
        }
    }
}

/// Cover thumbnail for a match row. Shows a neutral block while loading or when there is no image.
private struct SubtitleMatchCover: View {
    let url: URL?

    var body: some View {
        AsyncImage(url: url) { phase in
            switch phase {
            case let .success(image):
                image
                    .resizable()
                    .scaledToFill()
            default:
                Color.secondary.opacity(0.2)
            }
        }
        .frame(width: 40, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
    }
}
