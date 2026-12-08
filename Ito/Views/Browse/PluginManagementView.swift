import SwiftUI
import ito_runner

/// Generic renderer for a source's server-management pages. Everything it draws is data from the plugin;
/// every action is routed through the shared action service, which owns confirmation and native steps.
/// Compact widths use the native push stack (system Back and swipe-back pop the session stack); regular
/// widths show the index as a sidebar beside the selected page.
struct PluginManagementView: View {
    @StateObject private var model: PluginManagementViewModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.sizeCategory) private var sizeCategory

    init(viewModel: PluginManagementViewModel) {
        _model = StateObject(wrappedValue: viewModel)
    }

    private var isSplit: Bool { sizeClass == .regular }
    private var showsSplitBack: Bool { isSplit && model.depth > 1 }

    var body: some View {
        content
            .navigationTitle(isSplit ? (model.page.map { Text(verbatim: $0.title) } ?? Text("Manage Server"))
                                     : Text("Manage Server"))
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(showsSplitBack)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if showsSplitBack {
                        Button { model.back() } label: {
                            Label("Back", systemImage: "chevron.left").frame(minWidth: 44, minHeight: 44)
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if isSplit { PluginManagementPageActions(model: model, page: model.page, isTop: true) }
                }
            }
            .modifier(PluginManagementBrowserDialog(model: model, enabled: isSplit || model.depth == 0))
            .task {
                await model.appear()
                await selectFirstEntryIfSplit()
            }
            .onDisappear {
                // A pushed page keeps the screen visible; only leaving the whole destination hides it.
                if isSplit || model.depth == 0 { model.disappear() }
            }
            .onChange(of: scenePhase) { model.setActive($0 == .active) }
            .onChange(of: sizeClass) { _ in Task { await selectFirstEntryIfSplit() } }
    }

    private func selectFirstEntryIfSplit() async {
        guard isSplit, !model.isShowingPage, let first = model.index?.entries.first else { return }
        await model.openEntry(first.id)
    }

    // MARK: Layout

    @ViewBuilder private var content: some View {
        if case .failed(let failure) = model.loadState, !model.hasContent {
            failureView(failure)
        } else if isSplit {
            HStack(spacing: 0) {
                indexList.frame(width: 320)
                Divider()
                detail.frame(maxWidth: .infinity)
            }
        } else {
            indexList.background(
                NavigationLink(
                    destination: PluginManagementLevelScreen(model: model, level: 0),
                    isActive: Binding(get: { model.depth > 0 }, set: { if !$0 { model.pop(to: 0) } })) { EmptyView() }
                    .hidden())
        }
    }

    @ViewBuilder private var detail: some View {
        if let level = model.levels.last {
            PluginManagementPageList(model: model, level: level, isTop: true, showsBrowserDialog: false,
                                     showsCheckNotice: !isSplit)
        } else if model.isRefreshing || model.loadState == .loading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Text("Choose a section.").foregroundColor(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Index

    private var indexList: some View {
        List {
            if let header = model.header {
                Section { serverCard(header) }
            }
            if model.needsServerCheck {
                Section {
                    PluginServerNeedsCheckBanner(isReleasing: model.isReleasingOutcome) {
                        Task { await model.acknowledgeUnknownOutcome() }
                    }
                }
            }
            if let failure = model.staleFailure, !model.isShowingPage {
                Section { indexFailureBanner(failure) }
            }
            if let index = model.index {
                Section {
                    ForEach(index.entries, id: \.id) { entry in entryRow(entry) }
                }
            } else if model.loadState == .loading {
                Section { ProgressView().frame(maxWidth: .infinity, minHeight: 80) }
            }
        }
        .listStyle(.insetGrouped)
        .overlay { if model.isRefreshing && !model.isShowingPage && model.index != nil { ProgressView() } }
        .refreshable { await model.refresh() }
    }

    private func indexFailureBanner(_ failure: PluginManagementFailure) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text("Couldn't open this section.")
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
            }
            .font(.subheadline)
            Text(PluginManagementViewModel.message(for: failure)).font(.footnote).foregroundColor(.secondary)
            Button("Retry") { Task { await model.retry() } }.frame(minHeight: 44)
        }
    }

    private func entryRow(_ entry: ManagementEntry) -> some View {
        let selected = isSplit && model.selectedEntryID == entry.id
        let stacked = sizeCategory.isAccessibilityCategory
        return Button { Task { await model.openEntry(entry.id) } } label: {
            Group {
                if stacked {
                    VStack(alignment: .leading, spacing: 6) { entryItems(entry, stacked: true) }
                } else {
                    HStack(spacing: 12) { entryItems(entry, stacked: false) }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(selected ? Color.accentColor.opacity(0.15) : nil)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func entryItems(_ entry: ManagementEntry, stacked: Bool) -> some View {
        if let name = entry.icon?.symbolName {
            Image(systemName: name).foregroundColor(.accentColor).frame(width: 28).accessibilityHidden(true)
        }
        Text(verbatim: entry.title).foregroundColor(.primary)
        if !stacked { Spacer(minLength: 8) }
        if let subtitle = entry.subtitle {
            Text(verbatim: subtitle).font(.subheadline).foregroundColor(.secondary)
        }
        if let badge = entry.badge { PluginManagementBadge(badge: badge) }
        if !isSplit && !stacked {
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundColor(.secondary)
                .accessibilityHidden(true)
        }
    }

    private func serverCard(_ header: PluginManagementServerHeader) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "server.rack").foregroundColor(.accentColor).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Server").font(.caption).foregroundColor(.secondary).textCase(.uppercase)
                Text(verbatim: header.address).font(.subheadline.weight(.semibold))
                if let account = header.account {
                    Text("Account: \(account)").font(.subheadline)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private func failureView(_ failure: PluginManagementFailure) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundColor(.secondary)
                .accessibilityHidden(true)
            Text(PluginManagementViewModel.message(for: failure)).multilineTextAlignment(.center)
            if failure != .unsupported {
                Button("Retry") { Task { await model.retry() } }.frame(minHeight: 44)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
