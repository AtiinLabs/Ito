import SwiftUI

/// One provider row in Settings › Player: its status, whether it is on, and whether it opens an account screen.
struct SubtitleProviderSettingsRow: Identifiable {
    let provider: SubtitleProviderID
    let status: String
    let isEnabled: Bool
    let hasAccount: Bool

    var id: SubtitleProviderID { provider }
}

/// Settings › Player. Static layout; the host supplies values and actions.
struct PlayerSettingsView: View {
    let providers: [SubtitleProviderSettingsRow]
    let preferredLanguagesSummary: String
    let autoFindSummary: String
    let cacheSummary: String
    @Binding var allowTitleMatching: Bool
    @Binding var preferHearingImpaired: Bool
    @Binding var useQuotaAutomatically: Bool
    @Binding var autoplayNextEpisode: Bool
    let onOpenProvider: (SubtitleProviderID) -> Void
    let onSetProviderEnabled: (SubtitleProviderID, Bool) -> Void
    let onEditLanguages: () -> Void
    let onEditAutoFind: () -> Void
    let onOpenAppearance: () -> Void
    let onClearCache: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var isConfirmingClear = false

    var body: some View {
        List {
            Section {
                Toggle(isOn: $autoplayNextEpisode) {
                    Text("Autoplay Next Episode", comment: "Toggle that plays the next episode automatically when the current one ends")
                }
                .accessibilityIdentifier("player.autoplayNextEpisode")
            } header: {
                Text("Playback", comment: "Settings section header for video playback behavior")
            } footer: {
                Text(
                    "Plays the next episode when one ends. Close or swipe away Next Episode to stay on the current one.",
                    comment: "Footer explaining autoplay of the next episode, and that closing the next episode button in the player cancels it"
                )
            }

            Section {
                ForEach(providers) { row in
                    providerRow(row)
                }
            } header: {
                Text("Subtitle Providers", comment: "Settings section header for subtitle providers")
            } footer: {
                Text(
                    "When subtitles are searched, the show's title and episode number are sent to the providers that are on. Keys are optional.",
                    comment: "Footer explaining what is sent to subtitle providers and that API keys are optional"
                )
            }

            Section {
                Button(action: onEditLanguages) {
                    valueRow(
                        title: Text("Preferred Languages", comment: "Settings row that opens the ordered list of subtitle search languages"),
                        value: preferredLanguagesSummary
                    )
                }
                .accessibilityIdentifier("player.languages")
                Button(action: onEditAutoFind) {
                    valueRow(
                        title: Text("Auto-Find Subtitles", comment: "Settings row that opens the automatic subtitle search options"),
                        value: autoFindSummary
                    )
                }
                .accessibilityIdentifier("player.autoFind")
                Toggle(isOn: $allowTitleMatching) {
                    Text("Allow Matching by Title", comment: "Toggle that lets subtitle search match series by title")
                }
                .accessibilityIdentifier("player.allowTitleMatching")
                Toggle(isOn: $preferHearingImpaired) {
                    Text("Prefer Hearing-Impaired Subtitles", comment: "Toggle that prefers hearing-impaired subtitle files")
                }
                .accessibilityIdentifier("player.preferSDH")
            } header: {
                Text("Language and Search", comment: "Settings section header for subtitle language and search behavior")
            } footer: {
                Text("Titles can match the wrong series. Off uses only your AniList link.", comment: "Footer explaining the title matching toggle")
            }

            Section {
                Toggle(isOn: $useQuotaAutomatically) {
                    Text("Use Download Limits Automatically", comment: "Toggle that lets automatic subtitle search use providers with download limits")
                }
                .accessibilityIdentifier("player.useQuotaAutomatically")
            } header: {
                Text("Downloads", comment: "Settings section header for subtitle download limits")
            } footer: {
                Text(
                    "SubDL has a daily download limit. Off means automatic search skips SubDL downloads; you can still pick SubDL results yourself.",
                    comment: "Footer explaining the SubDL daily download limit and the automatic search setting"
                )
            }

            Section {
                Button(action: onOpenAppearance) {
                    valueRow(
                        title: Text("Subtitle Appearance", comment: "Settings row that opens the subtitle appearance editor"),
                        value: nil
                    )
                }
                .accessibilityIdentifier("player.appearance")
            }

            Section {
                HStack {
                    Text("Subtitle Cache", comment: "Row label for the cached subtitle size")
                    Spacer()
                    Text(verbatim: cacheSummary)
                        .foregroundStyle(.secondary)
                    Button(role: .destructive) {
                        isConfirmingClear = true
                    } label: {
                        Text("Clear", comment: "Button that clears the cached subtitle files")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("player.clearCache")
                }
                .frame(minHeight: 44)
            } footer: {
                Text("Clearing keeps your saved matches.", comment: "Footer stating that clearing the subtitle cache keeps saved matches")
            }
        }
        .navigationTitle(Text("Player", comment: "Title of the Player settings pane"))
        .confirmationDialog(
            Text("Clear Subtitle Cache?", comment: "Title of the confirmation shown before clearing downloaded subtitles"),
            isPresented: $isConfirmingClear,
            titleVisibility: .visible
        ) {
            Button(role: .destructive, action: onClearCache) {
                Text("Clear", comment: "Confirm button that clears the cached subtitle files")
            }
            Button(role: .cancel) {} label: {
                Text("Cancel", comment: "Button that dismisses the clear subtitle cache confirmation")
            }
        } message: {
            Text("Downloaded subtitle files are removed. Saved matches are kept.", comment: "Message explaining what clearing the subtitle cache removes")
        }
    }

    private func providerRow(_ row: SubtitleProviderSettingsRow) -> some View {
        let toggle = Toggle(isOn: Binding(
            get: { row.isEnabled },
            set: { onSetProviderEnabled(row.provider, $0) }
        )) {
            Text(verbatim: row.provider.displayName)
        }
        .accessibilityIdentifier("player.providerToggle.\(row.provider.rawValue)")

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    providerTitle(row)
                    toggle.labelsHidden()
                }
            } else {
                HStack {
                    providerTitle(row)
                    Spacer()
                    toggle.labelsHidden()
                }
            }
        }
        .frame(minHeight: 44)
    }

    @ViewBuilder
    private func providerTitle(_ row: SubtitleProviderSettingsRow) -> some View {
        let label = HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.provider.displayName)
                    .foregroundColor(.primary)
                Text(verbatim: row.status)
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            if row.hasAccount {
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(Color(.tertiaryLabel))
            }
        }
        if row.hasAccount {
            Button {
                onOpenProvider(row.provider)
            } label: {
                label
            }
            .accessibilityIdentifier(Self.accountIdentifier(for: row.provider))
        } else {
            label
                .accessibilityIdentifier(Self.accountIdentifier(for: row.provider))
        }
    }

    private static func accountIdentifier(for provider: SubtitleProviderID) -> String {
        switch provider {
        case .openSubtitlesStremio:
            return "player.opensubtitles"
        case .opensubtitles:
            return "player.opensubtitlesCom"
        case .jimaku:
            return "player.jimaku"
        case .subdl:
            return "player.subdl"
        }
    }

    private func valueRow(title: Text, value: String?) -> some View {
        HStack {
            title
                .foregroundColor(.primary)
            Spacer()
            if let value {
                Text(verbatim: value)
                    .foregroundColor(.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundColor(Color(.tertiaryLabel))
        }
        .frame(minHeight: 44)
    }
}
