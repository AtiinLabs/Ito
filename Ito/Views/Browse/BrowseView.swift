import NukeUI
import SwiftUI
import UniformTypeIdentifiers
import ito_runner

extension UTType {
    static var ito: UTType {
        UTType(exportedAs: "moe.itoapp.ito", conformingTo: .zip)
    }
}

// MARK: - BrowseView

// This wrapper deliberately does not observe the model. AppScope owns the stable
// model while the child content view observes it, preserving PaneHost identity.
struct BrowseView: View {
    let viewModel: BrowseViewModel
    @ObservedObject var navigator: PaneNavigator<BrowseDetailSelection>
    let makeRepositoriesView: () -> RepositoriesView
    let makeSourceView: (InstalledPlugin) -> SourceView

    var body: some View {
        PaneHost(
            navigator: navigator,
            placeholder: PanePlaceholder(
                systemImage: "globe",
                title: Text("No Source Selected", comment: "Title shown in the Browse detail column when no source or repositories page is selected"),
                message: Text("Choose a source, or manage repositories.", comment: "Message shown in the Browse detail column when no source or repositories page is selected")
            ),
            listWidthRule: .browse,
            list: { BrowseContentView(viewModel: viewModel, navigator: navigator) },
            detail: { browseDetail(for: $0) }
        )
    }

    @ViewBuilder
    private func browseDetail(for selection: BrowseDetailSelection) -> some View {
        switch selection {
        case let .source(pluginID):
            if let plugin = viewModel.installedPlugin(id: pluginID) {
                makeSourceView(plugin)
            }
        case .repositories:
            makeRepositoriesView()
        }
    }
}

// MARK: - BrowseContentView

private struct BrowseContentView: View {
    @ObservedObject var viewModel: BrowseViewModel
    @ObservedObject var navigator: PaneNavigator<BrowseDetailSelection>

    var body: some View {
        ZStack {
            if viewModel.sortedPlugins.isEmpty {
                emptyStateView
            } else {
                pluginListView
            }
        }
        .paneDetailLink(isEnabled: true)
        .contentShape(Rectangle())
        .onDrop(of: [.item, .fileURL, .ito], isTargeted: nil) { providers in
            handleDrop(providers: providers)
        }
        .onOpenURL { url in
            handleOpenURL(url)
        }
        .task {
            await viewModel.refreshStaleRepositories()
        }
        .navigationTitle("Browse")
        .navigationBarItems(trailing: repositoriesButton)
        .confirmationDialog(
            "Remove Plugin",
            isPresented: $viewModel.showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                Task { await viewModel.confirmDelete() }
            }
            Button("Cancel", role: .cancel) {
                viewModel.cancelDelete()
            }
        } message: {
            Text("This plugin will be permanently removed from your device.")
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Image(systemName: "puzzlepiece.extension")
                .font(.system(size: 56, weight: .thin))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)

            Text("No Plugins Installed")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Drop a .ito plugin file here, or browse repositories to find and install plugins.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Button(action: viewModel.openRepositories) {
                Label("Browse Repositories", systemImage: "globe")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(Color.accentColor)
                    .foregroundColor(.itoOnAccent)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var pluginListView: some View {
        List {
            if !viewModel.availableUpdates.isEmpty {
                Section {
                    ForEach(viewModel.availableUpdates) { updateItem in
                        UpdateRowView(
                            updateItem: updateItem,
                            isInstalling: viewModel.isInstallingUpdate == updateItem.id
                        ) {
                            Task { await viewModel.installUpdate(updateItem) }
                        }
                    }
                } header: {
                    HStack {
                        Text("Updates Available")
                        Spacer()
                        Text("\(viewModel.availableUpdates.count)")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.accentColor)
                            .foregroundColor(.itoOnAccent)
                            .clipShape(Capsule())
                    }
                }
            }

            Section {
                ForEach(viewModel.sortedPlugins, id: \.id) { plugin in
                    PaneSelectionButton(
                        isSelected: navigator.selection == .source(pluginID: plugin.id),
                        action: { navigator.select(.source(pluginID: plugin.id)) }
                    ) {
                        PluginRowView(plugin: plugin)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            viewModel.requestDelete(plugin)
                        } label: {
                            Label("Remove", systemImage: "trash")
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Installed")
                    Spacer()
                    Text("\(viewModel.sortedPlugins.count)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .refreshable {
            await viewModel.refreshRepositories()
        }
    }

    private var repositoriesButton: some View {
        Button(action: viewModel.openRepositories) {
            Image(systemName: "globe")
        }
        .accessibilityLabel("Repositories")
        .accessibilityHint("Manage plugin repositories")
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first,
              let typeIdentifier = supportedTypeIdentifier(for: provider) else {
            return false
        }

        provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, error in
            Task { @MainActor in
                guard let url else {
                    viewModel.reportDropLoadingFailure(error)
                    return
                }
                _ = await viewModel.importPluginFile(at: url, source: .drop)
            }
        }
        return true
    }

    private func supportedTypeIdentifier(for provider: NSItemProvider) -> String? {
        [
            UTType.ito.identifier,
            UTType.archive.identifier,
            UTType.zip.identifier,
            UTType.fileURL.identifier
        ].first(where: provider.hasItemConformingToTypeIdentifier)
    }

    private func handleOpenURL(_ url: URL) {
        guard url.isFileURL || url.pathExtension.lowercased() == "ito" else { return }

        Task { @MainActor in
            let secured = url.startAccessingSecurityScopedResource()
            defer {
                if secured { url.stopAccessingSecurityScopedResource() }
            }
            _ = await viewModel.importPluginFile(at: url, source: .openURL)
        }
    }
}

// MARK: - UpdateRowView

private struct UpdateRowView: View {
    let updateItem: BrowseViewModel.UpdateItem
    let isInstalling: Bool
    let onUpdate: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if let icon = updateItem.pkg.iconUrl,
               let url = URL(string: "\(updateItem.repoURL)/\(icon)") {
                LazyImage(url: url) { state in
                    if let image = state.image {
                        image.resizable().scaledToFill()
                    } else {
                        Color.secondary.opacity(0.2)
                    }
                }
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Image(systemName: "puzzlepiece.extension.fill")
                    .foregroundStyle(Color.accentColor)
                    .imageScale(.large)
                    .frame(width: 40, height: 40)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(updateItem.pkg.name)
                    .font(.headline)
                if updateItem.isSourceUpdate {
                    Text(
                        "Compatible build v\(updateItem.pkg.version) available",
                        comment: "Subtitle of an update row for a compatible build of a source this version of Ito can't run. Installing it replaces the installed file. The version is substituted."
                    )
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Text("v\(updateItem.pkg.version) available")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if isInstalling {
                ProgressView()
                    .progressViewStyle(.circular)
                    .frame(width: 70)
            } else {
                if updateItem.isSourceUpdate {
                    Button(action: onUpdate) {
                        Text(
                            "Update Source",
                            comment: "Button that installs a compatible build of a source this version of Ito can't run, replacing the installed file."
                        )
                    }
                    .itoProminentButtonStyle()
                    .controlSize(.small)
                } else {
                    Button("Update", action: onUpdate)
                        .itoProminentButtonStyle()
                        .controlSize(.small)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - PluginRowView

struct PluginRowView: View {
    let plugin: InstalledPlugin

    var body: some View {
        if #available(iOS 16.0, *) {
            // Keeps the name on one line for as long as possible: titled badges beside it,
            // then icon-only badges, and only then badges moved below the name.
            ViewThatFits(in: .horizontal) {
                row(showsBadgeTitles: true, badgesBelowName: false)
                row(showsBadgeTitles: false, badgesBelowName: false)
                row(showsBadgeTitles: true, badgesBelowName: true)
            }
        } else {
            row(showsBadgeTitles: true, badgesBelowName: false)
        }
    }

    @ViewBuilder
    private func row(showsBadgeTitles: Bool, badgesBelowName: Bool) -> some View {
        HStack(spacing: 12) {
            if let iconData = plugin.iconData, let uiImage = UIImage(data: iconData) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Image(systemName: "puzzlepiece.extension.fill")
                    .foregroundStyle(Color.accentColor)
                    .imageScale(.large)
                    .frame(width: 40, height: 40)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(plugin.info.name)
                    .font(.headline)
                    .lineLimit(1)
                Text("v\(plugin.info.version) • \(plugin.info.author ?? String(localized: "Unknown", bundle: AppLocalization.bundle, locale: AppLocalization.locale))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if plugin.info.archived ?? false {
                    Label("Archived", systemImage: "archivebox.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .padding(.top, 2)
                }
                if badgesBelowName {
                    badges(showsTitles: true)
                        .padding(.top, 2)
                }
            }

            if !badgesBelowName {
                Spacer(minLength: 8)
                badges(showsTitles: showsBadgeTitles)
            }
        }
        .padding(.vertical, 4)
    }

    private func badges(showsTitles: Bool) -> some View {
        HStack(spacing: 4) {
            ForEach(plugin.info.distinctKinds, id: \.self) { kind in
                PluginTypeBadge(type: kind, showsTitle: showsTitles)
            }
        }
    }
}

// MARK: - PluginTypeBadge

extension MediaKind {
    /// The translated name of the kind ("Manga"), shared by the badges and the onboarding plugin rows.
    var localizedKindTitle: String {
        switch self {
        case .anime: return String(localized: "Anime", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .manga: return String(localized: "Manga", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .novel: return String(localized: "Novel", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
    }
}

struct PluginTypeBadge: View {
    let type: MediaKind
    var showsTitle = true

    private var style: (title: String, icon: String, color: Color) {
        switch type {
        case .anime: return (type.localizedKindTitle, "play.tv", .purple)
        case .manga: return (type.localizedKindTitle, "book.closed", .orange)
        case .novel: return (type.localizedKindTitle, "text.book.closed", .green)
        }
    }

    var body: some View {
        Group {
            if showsTitle {
                Label(style.title, systemImage: style.icon)
                    .labelStyle(.titleAndIcon)
            } else {
                Image(systemName: style.icon)
                    .accessibilityLabel(style.title)
            }
        }
        .font(.caption2.weight(.semibold))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(style.color.opacity(0.15))
        .foregroundStyle(style.color)
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }
}

// MARK: - Preview

struct BrowseView_Previews: PreviewProvider {
    static var previews: some View {
        Text("BrowseView requires a prepared runtime")
    }
}
