import SwiftUI

/// Display-only row for one series the person can match a subtitle search to.
struct SubtitleMatchCandidateRow: Identifiable, Hashable {
    let id: String
    let title: String
    /// Pre-formatted detail line, for example "2025 · TV · 13 episodes".
    let subtitle: String
    let year: Int?
    let format: String?
    let episodeCount: Int?
}

/// Lets the person pick the series that subtitle search uses. Pure view: the host runs the search.
struct SubtitleMatchPicker: View {
    let candidates: [SubtitleMatchCandidateRow]
    @Binding var searchText: String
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
                    .autocapitalization(.none)
                    .onSubmit(onSearch)
                    .accessibilityIdentifier("subtitleMatch.searchField")
                }
                if candidates.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("No series found", comment: "Empty state title when a series search has no results")
                                .font(.headline)
                            Text("Try a different title or a shorter name.", comment: "Empty state detail when a series search has no results")
                                .foregroundStyle(.secondary)
                            Button {
                                onSearch()
                            } label: {
                                Text("Search Again", comment: "Button that repeats the series search")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("subtitleMatch.searchAgain")
                        }
                        .padding(.vertical, 4)
                    }
                } else {
                    Section {
                        ForEach(candidates) { row in
                            Button {
                                onSelect(row.id)
                            } label: {
                                HStack(spacing: 12) {
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(Color.secondary.opacity(0.2))
                                        .frame(width: 40, height: 56)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: row.title)
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                        Text(verbatim: row.subtitle)
                                            .font(.footnote)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if row.id == selectedID {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Color.accentColor)
                                            .accessibilityLabel(Text("Selected", comment: "Accessibility label for the selected series row"))
                                    }
                                }
                                .frame(minHeight: 44)
                            }
                            .accessibilityIdentifier("subtitleMatch.row.\(row.id)")
                        }
                    } footer: {
                        Text("Every episode in this entry uses the same subtitles.", comment: "Footer explaining that a series match applies to all its episodes")
                    }
                }
            }
            .navigationTitle(Text("Match Series", comment: "Title of the series match picker sheet"))
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
    }
}
