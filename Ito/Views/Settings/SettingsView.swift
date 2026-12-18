import SwiftUI

enum SettingsDestination: CaseIterable, Hashable {
    case appearance
    case language
    case library
    case privacy
    case trackers
    case backup
    case storage
    case network
    case debugLogs
    case player
}

private enum CommunityLink {
    static let discord = URL(string: "https://discord.gg/kewAMeJypQ")!
    static let newGitHubIssue = URL(string: "https://github.com/AtiinLabs/Ito/issues/new")!
}

struct SettingsView: View {
    let viewFactory: AppViewFactory
    @ObservedObject var navigator: PaneNavigator<SettingsDestination>

    var body: some View {
        PaneHost(
            navigator: navigator,
            placeholder: PanePlaceholder(
                systemImage: "gearshape",
                title: Text("No Setting Selected", comment: "Title shown in the Settings detail column when no category is selected"),
                message: Text("Choose a category.", comment: "Message shown in the Settings detail column when no category is selected")
            ),
            listWidthRule: .settings,
            list: { settingsList },
            detail: { viewFactory.makeSettingsDestination(for: $0) }
        )
    }

    private var settingsList: some View {
        List {
            Section(header: Text("General")) {
                categoryRow(.appearance, title: "Appearance", systemImage: "paintpalette")
                categoryRow(.language, title: "Language", systemImage: "globe") {
                    viewFactory.makeLanguageSettingsRowDetail()
                }
                .accessibilityIdentifier("settingsLanguageRow")
                categoryRow(.library, title: "Library", systemImage: "books.vertical")
                categoryRow(.privacy, title: "Privacy", systemImage: "hand.raised")
            }

            Section(header: Text("Player")) {
                categoryRow(.player, title: "Player", systemImage: "play.rectangle")
            }

            Section(header: Text("Data")) {
                categoryRow(.storage, title: "Storage", systemImage: "internaldrive")
                categoryRow(.network, title: "Network", systemImage: "wifi")
                categoryRow(.trackers, title: "Trackers", systemImage: "arrow.triangle.2.circlepath")
                categoryRow(.backup, title: "Backup & Restore", systemImage: "externaldrive.badge.timemachine")
            }

            Section(header: Text("Developer")) {
                categoryRow(.debugLogs, title: "Debug Logs", systemImage: "ladybug")
            }

            Section(header: Text("Community")) {
                Link(destination: CommunityLink.discord) {
                    Label("Join the Ito Discord", systemImage: "bubble.left.and.bubble.right")
                }
                Menu {
                    Link(destination: CommunityLink.discord) {
                        Label("Ask on Discord", systemImage: "bubble.left.and.bubble.right")
                    }
                    Link(destination: CommunityLink.newGitHubIssue) {
                        Label("Report on GitHub", systemImage: "exclamationmark.bubble")
                    }
                } label: {
                    Label("Get Help or Report a Bug", systemImage: "questionmark.circle")
                }
            }

            Section(header: Text("About")) {
                HStack {
                    Text("Version")
                    Spacer()
                    Text(verbatim: "\(AppVersion.marketing) (\(AppVersion.build))")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Settings")
        .paneDetailLink(isEnabled: true)
    }

    private func categoryRow(_ destination: SettingsDestination, title: LocalizedStringKey, systemImage: String) -> some View {
        PaneSelectionButton(
            isSelected: navigator.selection == destination,
            action: { navigator.select(destination) }
        ) {
            Label {
                Text(title).foregroundStyle(.primary)
            } icon: {
                Image(systemName: systemImage)
            }
        }
    }

    /// A category row with a secondary value before the disclosure chevron, such as the current language.
    private func categoryRow<Detail: View>(
        _ destination: SettingsDestination,
        title: LocalizedStringKey,
        systemImage: String,
        @ViewBuilder detail: () -> Detail
    ) -> some View {
        let detailView = detail()
        return PaneSelectionButton(
            isSelected: navigator.selection == destination,
            action: { navigator.select(destination) }
        ) {
            HStack {
                Label {
                    Text(title).foregroundStyle(.primary)
                } icon: {
                    Image(systemName: systemImage)
                }
                Spacer(minLength: ItoSpacing.sm)
                detailView
            }
        }
    }
}
