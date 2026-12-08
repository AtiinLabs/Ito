import SwiftUI
import ito_runner

/// One pushed management page in the compact navigation stack. The view model's levels (mirroring the
/// session stack) are the single source of truth: a link is active exactly while a deeper level exists, and
/// a system Back or swipe-back pops through `pop(to:)`, which calls `session.back()`.
struct PluginManagementLevelScreen: View {
    @ObservedObject var model: PluginManagementViewModel
    let level: Int
    @State private var snapshot: PluginManagementViewModel.Level?

    /// While a pop animates the level is already gone from the model; keep drawing its last content.
    private var current: PluginManagementViewModel.Level? {
        model.levels.indices.contains(level) ? model.levels[level] : snapshot
    }

    private var isTop: Bool { level == model.depth - 1 }

    var body: some View {
        Group {
            if let current {
                PluginManagementPageList(model: model, level: current, isTop: isTop, showsBrowserDialog: isTop)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(
            NavigationLink(
                destination: PluginManagementLevelScreen(model: model, level: level + 1),
                isActive: Binding(get: { model.depth > level + 1 },
                                  set: { if !$0 { model.pop(to: level + 1) } })) { EmptyView() }
                .hidden())
        .navigationTitle(Text(verbatim: current?.page?.title ?? ""))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                PluginManagementPageActions(model: model, page: current?.page, isTop: isTop)
            }
        }
        .onReceive(model.$levels) { levels in
            if levels.indices.contains(level) { snapshot = levels[level] }
        }
        .task { await model.appear() }
        .onDisappear { if level == model.depth - 1 { model.disappear() } }
    }
}

/// Page-level actions: one action is a text button, several are a visible 44 pt menu.
struct PluginManagementPageActions: View {
    @ObservedObject var model: PluginManagementViewModel
    let page: ManagementPage?
    let isTop: Bool

    var body: some View {
        if let page, !page.actions.isEmpty {
            if page.actions.count == 1, let action = page.actions.first {
                Button { Task { await model.invoke(action) } } label: {
                    Text(verbatim: action.title).frame(minHeight: 44)
                }
                .disabled(!action.enabled || model.runningActionID != nil || !isTop)
            } else {
                PluginManagementActionsMenu(actions: page.actions, label: page.title,
                                            isBusy: model.runningActionID != nil || !isTop) { action in
                    Task { await model.invoke(action) }
                }
            }
        }
    }
}

/// Host confirmation before the approved server opens in the system browser.
struct PluginManagementBrowserDialog: ViewModifier {
    @ObservedObject var model: PluginManagementViewModel
    let enabled: Bool

    func body(content: Content) -> some View {
        content.confirmationDialog(
            Text("Open in your browser?"),
            isPresented: Binding(get: { enabled && model.browserConfirmation != nil },
                                 set: { if !$0 && enabled { model.cancelBrowser() } }),
            titleVisibility: .visible) {
                if let confirmation = model.browserConfirmation {
                    Button("Open in Browser",
                           role: confirmation.requiresInsecureTransportConfirmation ? .destructive : nil) {
                        model.confirmBrowser()
                    }
                    Button("Cancel", role: .cancel) { model.cancelBrowser() }
                }
            } message: {
                if let confirmation = model.browserConfirmation {
                    if confirmation.requiresInsecureTransportConfirmation {
                        Text("Opens \(confirmation.address) in your browser over an unencrypted connection. Ito doesn't sign you in or receive anything back.")
                    } else {
                        Text("Opens \(confirmation.address) in your browser. Ito doesn't sign you in or receive anything back.")
                    }
                }
            }
    }
}

/// The page body: status, filters, sections, paging. Only the top level is interactive.
struct PluginManagementPageList: View {
    @ObservedObject var model: PluginManagementViewModel
    let level: PluginManagementViewModel.Level
    let isTop: Bool
    let showsBrowserDialog: Bool
    /// False where the index column already shows the persistent notice beside this page.
    var showsCheckNotice = true

    private var page: ManagementPage? { level.page }
    private var isBusy: Bool { model.runningActionID != nil || !isTop }

    var body: some View {
        if let page {
            List {
                if isTop { statusSection(page) }
                filtersSection(page)
                ForEach(Array(level.pagination.pages.enumerated()), id: \.offset) { _, batch in
                    ForEach(batch.sections, id: \.id) { section in sectionView(section) }
                }
                if page.sections.allSatisfy({ $0.rows.isEmpty }) { emptySection(page) }
                pagingSection
                if let footer = page.footer {
                    Section { Text(verbatim: footer).font(.footnote).foregroundColor(.secondary) }
                }
            }
            .listStyle(.insetGrouped)
            .refreshable { if isTop { await model.refresh() } }
            .modifier(PluginManagementSearch(
                placeholder: isTop ? page.search?.placeholder : nil,
                text: Binding(get: { model.query }, set: { model.updateQuery($0) })))
            .modifier(PluginManagementBrowserDialog(model: model, enabled: showsBrowserDialog))
        }
    }

    // MARK: Status

    @ViewBuilder private func statusSection(_ page: ManagementPage) -> some View {
        let hasStatus = page.subtitle != nil || model.result != nil || model.staleFailure != nil || (showsCheckNotice && model.needsServerCheck)
            || model.runningActionID != nil || model.awaitingStatusRefresh || model.isRefreshPaused
        if hasStatus {
            Section {
                if let subtitle = page.subtitle {
                    Label { Text(verbatim: subtitle) } icon: { Image(systemName: "info.circle.fill") }
                        .font(.subheadline)
                }
                if model.runningActionID != nil {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Working on the server…").font(.subheadline)
                    }
                    .accessibilityElement(children: .combine)
                }
                if showsCheckNotice && model.needsServerCheck {
                    PluginServerNeedsCheckBanner(isReleasing: model.isReleasingOutcome) {
                        Task { await model.acknowledgeUnknownOutcome() }
                    }
                }
                if let result = model.result {
                    PluginActionResultBanner(presentation: result, dismiss: model.dismissResult,
                                             checkStatus: { Task { await model.refresh() } })
                }
                if let failure = model.staleFailure { staleBanner(failure) }
                if model.isRefreshPaused { pauseBanner }
                if model.awaitingStatusRefresh {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Finished in your browser? Refresh to check the server's current state.")
                            .font(.subheadline)
                        Button("Refresh Status") { Task { await model.refresh() } }
                            .frame(minHeight: 44)
                    }
                }
            }
        }
    }

    private func staleBanner(_ failure: PluginManagementFailure) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text("Couldn't refresh. Showing what loaded earlier.")
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
            }
            .font(.subheadline)
            Text(PluginManagementViewModel.message(for: failure)).font(.footnote).foregroundColor(.secondary)
            Button("Retry") { Task { await model.retry() } }.frame(minHeight: 44)
        }
    }

    private var pauseBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Automatic refresh paused", systemImage: "pause.circle.fill").font(.subheadline)
            Button("Resume") { Task { await model.resumeRefresh() } }.frame(minHeight: 44)
        }
    }

    // MARK: Filters

    private struct FilterChoice: Identifiable {
        let id: String
        let title: String
        let options: [ActionChoiceOption]
    }

    @ViewBuilder private func filtersSection(_ page: ManagementPage) -> some View {
        let choices = page.filters.compactMap { spec -> FilterChoice? in
            if case .choice(let id, let title, let options, _) = spec {
                return FilterChoice(id: id, title: title, options: options)
            }
            return nil
        }
        if !choices.isEmpty {
            Section {
                ForEach(choices) { choice in
                    Picker(selection: Binding<String>(
                        get: { model.filterSelection[choice.id] ?? "" },
                        set: { value in
                            Task { await model.selectFilter(id: choice.id, value: value.isEmpty ? nil : value) }
                        }),
                           label: Text(verbatim: choice.title)) {
                        Text("All").tag("")
                        ForEach(choice.options, id: \.value) { Text(verbatim: $0.label).tag($0.value) }
                    }
                    .pickerStyle(.menu)
                    .frame(minHeight: 44)
                    .disabled(!isTop)
                }
            }
        }
    }

    // MARK: Sections

    private func sectionView(_ section: ito_runner.Section) -> some View {
        Section {
            if section.layout == .grid {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 12, alignment: .top)], spacing: 16) {
                    ForEach(section.rows, id: \.id) { row in
                        PluginManagementGridCell(
                            row: row, pluginID: model.pluginID, isBusy: isBusy,
                            canActivate: canActivate(row), activate: { activate(row) },
                            run: { action in Task { await model.invoke(action, row: row) } })
                    }
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            } else {
                ForEach(section.rows, id: \.id) { row in
                    PluginManagementRowView(
                        row: row, pluginID: model.pluginID, isBusy: isBusy,
                        canActivate: canActivate(row), activate: { activate(row) },
                        run: { action in Task { await model.invoke(action, row: row) } },
                        toggle: { actionID in Task { await model.setToggle(row: row, actionID: actionID) } })
                }
            }
        } header: {
            HStack {
                if let title = section.title { Text(verbatim: title) }
                Spacer()
                if !section.actions.isEmpty {
                    PluginManagementActionsMenu(actions: section.actions, label: section.title ?? "",
                                                isBusy: isBusy) { action in
                        Task { await model.invoke(action) }
                    }
                }
            }
        } footer: {
            if let footer = section.footer { Text(verbatim: footer) }
        }
    }

    private func canActivate(_ row: Row) -> Bool {
        guard isTop else { return false }
        if model.canActivate(row.navigation) { return true }
        return primaryAction(of: row) != nil
    }

    private func primaryAction(of row: Row) -> ActionDescriptor? {
        guard let id = row.primaryAction else { return nil }
        return row.actions.first { $0.id == id && $0.enabled }
    }

    private func activate(_ row: Row) {
        if let navigation = row.navigation, model.canActivate(navigation) {
            Task { await model.select(navigation) }
        } else if let action = primaryAction(of: row) {
            Task { await model.invoke(action, row: row) }
        }
    }

    private func emptySection(_ page: ManagementPage) -> some View {
        Section {
            VStack(spacing: 8) {
                if let name = page.empty?.icon?.symbolName {
                    Image(systemName: name).font(.largeTitle).foregroundColor(.secondary).accessibilityHidden(true)
                }
                if let empty = page.empty {
                    Text(verbatim: empty.title).font(.headline)
                    if let message = empty.message {
                        Text(verbatim: message).font(.subheadline).foregroundColor(.secondary)
                    }
                } else {
                    Text("Nothing to show.").font(.headline)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 120)
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder private var pagingSection: some View {
        if level.pagination.nextCursor != nil || level.pagination.stopReason != nil {
            Section {
                if level.pagination.nextCursor != nil {
                    Button { Task { await model.loadMore() } } label: {
                        HStack {
                            Text("Load More")
                            if model.isLoadingMore { ProgressView() }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .disabled(model.isLoadingMore || !isTop)
                } else {
                    Label("Ito stopped loading more results. This list may be incomplete.",
                          systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
        }
    }
}

/// Applies the system search field only when the page declares search.
struct PluginManagementSearch: ViewModifier {
    let placeholder: String?
    @Binding var text: String

    func body(content: Content) -> some View {
        if let placeholder {
            content.searchable(text: $text, placement: .navigationBarDrawer(displayMode: .always),
                               prompt: Text(verbatim: placeholder))
        } else {
            content
        }
    }
}
