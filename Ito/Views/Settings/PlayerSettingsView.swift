import SwiftUI

/// Settings › Player. Static layout; the host supplies values and actions.
struct PlayerSettingsView: View {
    let jimakuConnected: Bool
    let subdlConnected: Bool
    let openSubtitlesSummary: String
    let preferredLanguagesSummary: String
    let autoFindSummary: String
    let cacheSummary: String
    @Binding var allowTitleMatching: Bool
    @Binding var preferHearingImpaired: Bool
    let onOpenJimaku: () -> Void
    let onOpenOpenSubtitles: () -> Void
    let onOpenSubDL: () -> Void
    let onEditLanguages: () -> Void
    let onEditAutoFind: () -> Void
    let onOpenAppearance: () -> Void
    let onClearCache: () -> Void

    var body: some View {
        List {
            Section {
                Button(action: onOpenOpenSubtitles) {
                    valueRow(title: Text(verbatim: "OpenSubtitles"), value: openSubtitlesSummary)
                }
                .accessibilityIdentifier("player.opensubtitles")
                providerRow(title: "Jimaku", connected: jimakuConnected, identifier: "player.jimaku", action: onOpenJimaku)
                providerRow(title: "SubDL", connected: subdlConnected, identifier: "player.subdl", action: onOpenSubDL)
            } header: {
                Text("Subtitle Search", comment: "Settings section header for subtitle search accounts")
            } footer: {
                Text("Ito finds subtitles with your own accounts. Keys stay in the Keychain on this device.", comment: "Footer explaining that subtitle provider keys are stored in the Keychain")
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
                    Button(role: .destructive, action: onClearCache) {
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
    }

    private func providerRow(title: String, connected: Bool, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(verbatim: title)
                    .foregroundColor(.primary)
                Spacer()
                if connected {
                    Text("Connected", comment: "Status when a subtitle provider key is saved and accepted")
                        .foregroundColor(.secondary)
                } else {
                    Text("Add Key", comment: "Action label when no subtitle provider key is saved")
                        .foregroundColor(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(Color(.tertiaryLabel))
            }
            .frame(minHeight: 44)
        }
        .accessibilityIdentifier(identifier)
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
