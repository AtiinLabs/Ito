import SwiftUI
import ito_runner

extension PluginInfo {
    public var isArchived: Bool { archived ?? false }

    public var archiveNotice: String {
        if let reason = archivedReason {
            return String(localized: "This plugin is no longer maintained.\nReason: \(reason)", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
        return String(localized: "This plugin is no longer maintained.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
    }
}

struct SourceView: View {
    @StateObject private var viewModel: SourceViewModel
    private let viewFactory: AppViewFactory
    @Environment(\.dismiss) private var dismiss
    @State private var trustAction: TrustCertificateAction?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showsSearch = false
    @FocusState private var isSearchFocused: Bool
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var isHeroVisible = true
    @State private var webPage: SourceHomeWebPage?
    @State private var listingRoute: SourceListingDestination?
    @State private var showsListingUnavailable = false
    @State private var showsFilterUnavailable = false
    @State private var showsServerAccess = false
    @State private var showsSyncSettings = false
    @State private var showsManagement = false
    /// Read again whenever consent, the server or the account may have changed; the menu never reads it live.
    @State private var platformOffers = PluginPlatformOffers.none

    init(viewModel: SourceViewModel, viewFactory: AppViewFactory) {
        self._viewModel = StateObject(wrappedValue: viewModel)
        self.viewFactory = viewFactory
    }

    var body: some View {
        sourceScreen
            .background(listingNavigation)
            .background(managementNavigation)
            .environment(\.imageSourceID, viewModel.plugin.id)
            .navigationTitle(viewModel.plugin.info.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button {
                        showsSearch = true
                        isSearchFocused = true
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel(Text("Search source", comment: "Opens search within the current source."))
                    if viewModel.hasActiveSearch {
                        searchControls
                    }
                    Menu {
                        if !viewModel.hasActiveSearch {
                            searchControls
                        }
                        if viewModel.hasSettings {
                            Button {
                                viewModel.showSettings = true
                            } label: {
                                Label("Source settings", systemImage: "gear")
                            }
                        }
                        if platformOffers.serverAccess {
                            Divider()
                            Button {
                                showsServerAccess = true
                            } label: {
                                Label(
                                    String(localized: "Server Access", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Source menu item that reviews or changes the source's server connection."),
                                    systemImage: "server.rack"
                                )
                            }
                        }
                        if platformOffers.pages {
                            Button {
                                showsManagement = true
                            } label: {
                                Label(
                                    String(localized: "Manage Server", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Source menu item that opens the source's server management pages."),
                                    systemImage: "slider.horizontal.3"
                                )
                            }
                        }
                        if platformOffers.sync {
                            Button {
                                showsSyncSettings = true
                            } label: {
                                Label(
                                    String(localized: "Sync Settings", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Source menu item that opens what Ito syncs with the source's server."),
                                    systemImage: "arrow.triangle.2.circlepath"
                                )
                            }
                        }
                        if !viewModel.hasActiveSearch {
                            Divider()
                            Button {
                                Task { await viewModel.refresh() }
                            } label: {
                                Label("Refresh Home", systemImage: "arrow.clockwise")
                            }
                            .disabled(viewModel.isRefreshing)
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel(Text("Source options", comment: "Menu containing this source's browsing controls and settings."))
                }
            }
            .sheet(isPresented: $viewModel.showSettings, onDismiss: {
                Task {
                    await viewModel.reloadAfterSettingsChange()
                    refreshPlatformOffers()
                }
            }) {
                if let destination = viewModel.settingsDestination {
                    viewFactory.makePluginSettingsView(destination: destination)
                } else if let reason = viewModel.settingsUnavailableReason {
                    SourceSettingsUnavailableView(pluginName: viewModel.plugin.info.name, reason: reason)
                }
            }
            .sheet(isPresented: $viewModel.showSearchFilters) {
                if let capabilities = viewModel.searchCapabilities {
                    SearchFilterSheet(
                        capabilities: capabilities,
                        values: viewModel.filterValues,
                        optionCatalog: { viewModel.makeOptionCatalogModel($0) },
                        onApply: { viewModel.applyFilters($0) }
                    )
                }
            }
            .sheet(isPresented: $viewModel.showSignIn, onDismiss: {
                // Reload the source, and repeat the search if that was what asked for a sign-in.
                let searchNeededSignIn = viewModel.searchFailureNeedsLogin
                Task {
                    await viewModel.retry()
                    refreshPlatformOffers()
                    if searchNeededSignIn {
                        viewModel.performSearch(query: viewModel.searchQuery)
                    }
                }
            }) {
                if let target = signInTarget {
                    viewFactory.makePluginSignInSheet(target: target)
                }
            }
            .sheet(item: $webPage) { page in
                SourceHomeWebView(page: page)
            }
            .sheet(isPresented: $showsServerAccess, onDismiss: refreshPlatformOffers) {
                if let platformViews = viewFactory.platformViews {
                    platformViews.consentSheet(pluginID: viewModel.plugin.id) { showsServerAccess = false }
                }
            }
            .sheet(isPresented: $showsSyncSettings) {
                if let platformViews = viewFactory.platformViews {
                    platformViews.syncSettingsSheet(pluginID: viewModel.plugin.id, pluginName: viewModel.plugin.info.name)
                }
            }
            .sheet(item: $trustAction) { action in
                PluginCertificateConfirmationSheet(
                    sourceName: action.sourceName,
                    request: action.request,
                    onTrust: {
                        try action.confirm()
                        action.onSuccess()
                    }
                )
            }
            .onChange(of: viewModel.searchQuery) { query in
                viewModel.performSearch(query: query)
            }
            .onSubmit(of: .search) { viewModel.submitSearch() }
            .onChange(of: viewModel.shouldDismiss) { shouldDismiss in
                if shouldDismiss { dismiss() }
            }
            .alert(Text("Filter unavailable", comment: "Title of the alert shown when a home filter cannot be applied because the source cannot browse."), isPresented: $showsFilterUnavailable) {
                Button("OK") { showsFilterUnavailable = false }
            } message: {
                Text("This source cannot apply that filter. Use its search filters to choose supported options.", comment: "A legacy home filter could not be matched safely to the source's advertised search controls.")
            }
            .alert(Text("Source not ready", comment: "Title of the alert shown when a listing is opened before the source's home has loaded."), isPresented: $showsListingUnavailable) {
                Button("Refresh Home") {
                    Task { await viewModel.refresh() }
                }
                Button("Cancel", role: .cancel) { showsListingUnavailable = false }
            } message: {
                Text("Refresh this source's home before opening its catalog.", comment: "A listing link was selected while its source runner was unavailable.")
            }
            .alert("Remove \(viewModel.plugin.info.name)?", isPresented: $viewModel.showArchivedPluginDeleteConfirmation) {
                Button("Cancel", role: .cancel) {
                    viewModel.cancelArchivedPluginDeletion()
                }
                Button("Remove", role: .destructive) {
                    Task { await viewModel.confirmArchivedPluginDeletion() }
                }
            } message: {
                Text("This permanently removes the archived plugin from this device.")
            }
            .task {
                await viewModel.loadIfNeeded()
                refreshPlatformOffers()
            }
            .onChange(of: showsManagement) { _ in refreshPlatformOffers() }
            .paneLifecycle(
                owner: viewModel,
                onAppear: {},
                onDisappear: { viewModel.cancelActiveOperations() }
            )
            .paneHold(
                viewModel.showSettings
                    || viewModel.showSearchFilters
                    || viewModel.showSignIn
                    || trustAction != nil
                    || webPage != nil
                    || showsListingUnavailable
                    || showsFilterUnavailable
                    || viewModel.showArchivedPluginDeleteConfirmation
                    || showsServerAccess
                    || showsSyncSettings
            )
    }

    private var sourceScreen: some View {
        VStack(spacing: 0) {
            if showsSearch || viewModel.hasActiveSearchQuery {
                HStack(spacing: 12) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        TextField("Search source...", text: $viewModel.searchQuery)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .submitLabel(.search)
                            .focused($isSearchFocused)
                            .accessibilityIdentifier("source-search-field")
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .background(Color(.secondarySystemBackground), in: Capsule())
                    Button("Cancel") {
                        isSearchFocused = false
                        showsSearch = false
                        viewModel.returnToHome()
                    }
                    .frame(minHeight: 44)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .task { isSearchFocused = true }
            }
            sourceContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var sourceContent: some View {
        switch viewModel.phase {
        case .idle, .loading:
            SourceHomeLoadingView()
        case .failure(let error):
            failureView(
                message: String(localized: "Error: \(error)", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                opensSettings: viewModel.failureOffersSettings,
                offersSignIn: viewModel.failureNeedsLogin && signInTarget != nil,
                pendingTrust: viewModel.failurePendingTrust
            ) {
                Task { await viewModel.retry() }
            }
        case .cancelled:
            failureView(message: String(localized: "Source loading was cancelled.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)) {
                Task { await viewModel.retry() }
            }
        case .content, .empty:
            if !viewModel.hasActiveSearch {
                homeContent
            } else {
                searchContent
            }
        }
    }

    private var homeContent: some View {
        GeometryReader { proxy in
            homeScrollView(viewport: proxy.size)
        }
        .clipShape(TrailingEdgeClip(layoutDirection: layoutDirection))
        .coordinateSpace(name: HomeLayoutMetrics.coordinateSpaceName)
        .onPreferenceChange(HomeHeroVisibilityKey.self) { isHeroVisible = $0 }
        .accessibilityIdentifier("source-home-layout")
    }

    private var canBrowse: Bool { viewModel.searchCapabilities?.flags.contains(.browse) == true }

    /// The home as this source can present it: filter shelves are dropped when it cannot browse.
    private var displayedHome: HomePresentation? {
        viewModel.homePresentation?.applyingFilterAvailability(canApplyFilters: canBrowse)
    }

    private func homeScrollView(viewport: CGSize) -> some View {
        let mode = HomeLayoutMode.make(
            width: viewport.width,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
        )
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 28) {
                if let reason = viewModel.refreshError {
                    failureView(
                        message: reason,
                        opensSettings: viewModel.failureOffersSettings,
                        offersSignIn: viewModel.failureNeedsLogin && signInTarget != nil,
                        pendingTrust: viewModel.failurePendingTrust
                    ) {
                        Task { await viewModel.refresh() }
                    }
                    .padding(20)
                }
                if let featured = viewModel.homePresentation?.featured {
                    heroView(
                        featured,
                        layoutMode: mode,
                        width: viewport.width,
                        height: HomeLayoutMetrics.heroHeight(forWidth: viewport.width, viewportHeight: viewport.height),
                        viewport: viewport
                    )
                }
                if !viewModel.continueReading.isEmpty {
                    SourceContinueReadingShelf(items: viewModel.continueReading, width: viewport.width) { item in
                        mediaDestination(item.entry, openIntent: item.openIntent)
                    }
                }
                if displayedHome?.featured == nil,
                   displayedHome?.shelves.isEmpty != false,
                   viewModel.continueReading.isEmpty {
                    SourceHomeEmptyView(
                        canBrowse: canBrowse,
                        browse: { viewModel.browseAll() },
                        search: { showsSearch = true }
                    )
                }
                shelves(width: viewport.width)
            }
            .padding(.top, viewModel.homePresentation?.featured == nil ? 20 : 0)
            .padding(.bottom, 32)
        }
        .refreshable { await viewModel.refresh() }
    }

    private func heroView(
        _ section: FeaturedSection,
        layoutMode: HomeLayoutMode,
        width: CGFloat,
        height: CGFloat,
        viewport: CGSize
    ) -> some View {
        HomeHeroView(
            section: section,
            layoutMode: layoutMode,
            width: width,
            height: height,
            viewport: viewport,
            isOnScreen: isHeroVisible,
            seeAll: seeAllLink(for: section)
        ) { entry, intent in
            mediaDestination(entry, openIntent: intent)
        }
    }

    private func seeAllLink(for section: FeaturedSection) -> AnyView? {
        guard let listing = section.listing else { return nil }
        return listingLink(listing, title: listing.name)
    }

    private func listingLink(_ listing: Listing, title: String) -> AnyView {
        AnyView(
            Button {
                openListing(listing, title: title)
            } label: {
                HStack(spacing: 4) {
                    Text("See All", comment: "Opens the full source catalog listing for a home shelf.")
                    Image(systemName: "chevron.right")
                }
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
        )
    }

    private func openListing(_ listing: Listing, title: String? = nil) {
        let operationID = UUID()
        guard let destination = viewModel.listingDestination(
            listing: listing,
            title: title ?? listing.name,
            operationID: operationID
        ) else {
            showsListingUnavailable = true
            return
        }
        listingRoute = destination
    }

    private var listingNavigation: some View {
        NavigationLink(
            destination: listingRouteDestination,
            isActive: Binding(
                get: { listingRoute != nil },
                set: { if !$0 { listingRoute = nil } }
            )
        ) {
            EmptyView()
        }
        .hidden()
    }

    private func refreshPlatformOffers() {
        platformOffers = viewFactory.platformViews?.offers(pluginID: viewModel.plugin.id) ?? .none
    }

    private var managementNavigation: some View {
        NavigationLink(isActive: $showsManagement) {
            if let platformViews = viewFactory.platformViews {
                platformViews.managementScreen(pluginID: viewModel.plugin.id, isPresented: $showsManagement)
            }
        } label: {
            EmptyView()
        }
        .hidden()
    }

    @ViewBuilder
    private var listingRouteDestination: some View {
        if let listingRoute {
            viewFactory.makeListingView(destination: listingRoute)
                .id(listingRoute.operationID)
        }
    }

    @ViewBuilder
    private func shelves(width: CGFloat) -> some View {
        if viewModel.plugin.info.isArchived {
            archivedPluginBanner
        }
        if let presentation = displayedHome {
            if HomeLayoutMetrics.sectionColumns(
                forWidth: width,
                isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
            ) == 2 {
                ForEach(presentation.wideRows) { row in
                    let columnWidth = (width - CGFloat(row.shelves.count - 1) * 24) / CGFloat(row.shelves.count)
                    HStack(alignment: .top, spacing: 24) {
                        ForEach(row.shelves) { shelf in
                            shelfView(shelf, width: columnWidth)
                                .frame(width: columnWidth, alignment: .topLeading)
                        }
                    }
                }
            } else {
                ForEach(presentation.shelves) { shelf in
                    shelfView(shelf, width: width)
                }
            }
        }
    }

    private func shelfView(_ shelf: HomeShelf, width: CGFloat) -> some View {
        let link = shelf.component.value.listing.map {
            listingLink($0, title: shelf.component.title ?? $0.name)
        }
        let applyFilter: ((FilterItem) -> Void)? =
            canBrowse
            ? { item in
                if !viewModel.applyHomeFilter(item) { showsFilterUnavailable = true }
            } : nil
        return HomeShelfView(
            shelf: shelf,
            width: width,
            listingLink: link,
            openListing: { openListing($0) },
            makeDestination: { AnyView(mediaDestination($0)) },
            makeLinkDestination: linkDestination,
            openURL: { webPage = SourceHomeWebPage($0) },
            applyFilter: applyFilter
        )
    }

    private func linkDestination(_ value: LinkValue) -> AnyView? {
        switch value {
        case .manga(let entry): return AnyView(mediaDestination(.manga(entry)))
        case .anime(let entry): return AnyView(mediaDestination(.anime(entry)))
        case .novel(let entry): return AnyView(mediaDestination(.novel(entry)))
        case .listing, .url: return nil
        }
    }

    private var archivedPluginBanner: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label {
                    Text("Archived Plugin")
                        .font(.headline)
                        .foregroundColor(.primary)
                } icon: {
                    Image(systemName: "archivebox.fill")
                        .foregroundStyle(.orange)
                }
                Spacer()
                if let date = viewModel.plugin.info.archivedDate {
                    Text(date)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Text(.init(viewModel.plugin.info.archiveNotice))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .tint(.accentColor)
                .fixedSize(horizontal: false, vertical: true)

            Button(role: .destructive) {
                viewModel.requestArchivedPluginDeletion()
            } label: {
                if viewModel.isDeletingArchivedPlugin {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Label("Remove Plugin", systemImage: "trash")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(viewModel.isDeletingArchivedPlugin)

            if let error = viewModel.archivedPluginDeleteError {
                Text(error)
                    .font(.caption)
                    .foregroundColor(.red)
            }
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal)
    }

    @ViewBuilder
    private var searchControls: some View {
        if let capabilities = viewModel.searchCapabilities {
            if let sort = capabilities.sort, case .select(let body) = sort.kind,
               case .inline(let options) = body.options {
                Menu {
                    ForEach(options, id: \.identity) { option in
                        Button {
                            viewModel.selectSort(.select(option.value))
                        } label: {
                            if (viewModel.filterValues[sort.id] ?? sort.kind.defaultValue) == .select(option.value) {
                                Label(option.label, systemImage: "checkmark")
                            } else {
                                Text(option.label)
                            }
                        }
                    }
                } label: {
                    Label("Sort", systemImage: "arrow.up.arrow.down")
                }
                .disabled(!viewModel.sortEnabled)
                .accessibilityLabel("Sort")
                .accessibilityHint(viewModel.sortEnabled ? "" : String(localized: "Sorting is only available without search text.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
            }
            if !capabilities.sections.isEmpty {
                Button { viewModel.showSearchFilters = true } label: {
                    Label("Filters", systemImage: "line.3.horizontal.decrease.circle")
                }
                .disabled(!viewModel.filtersEnabled)
                .accessibilityLabel("Filters")
                .accessibilityHint(viewModel.filtersEnabled ? "" : String(localized: "Filters are only available without search text.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
            }
        }
    }

    @ViewBuilder
    private var searchContent: some View {
        VStack(spacing: 0) {
            // Keep source navigation visible while the search editor is open.
            HStack {
                SourceHomeButton {
                    isSearchFocused = false
                    showsSearch = false
                    viewModel.returnToHome()
                }
                if viewModel.isMultiKind { scopePicker }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 4)
            if let capabilities = viewModel.searchCapabilities, viewModel.hasActiveSearchQuery {
                if capabilities.sort != nil && !viewModel.sortEnabled {
                    Text("Sorting is only available without search text.")
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                }
                if !capabilities.sections.isEmpty && !viewModel.filtersEnabled {
                    Text("Filters are only available without search text.")
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                }
            }
            ForEach(viewModel.searchSuggestions.indices, id: \.self) { index in
                let suggestion = viewModel.searchSuggestions[index]
                Button {
                    viewModel.searchQuery = suggestion.query
                } label: {
                    VStack(alignment: .leading) {
                        Text(suggestion.query)
                        if let subtitle = suggestion.subtitle {
                            Text(subtitle).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                }
            }
            searchBody
        }
    }

    private var scopePicker: some View {
        Picker("Scope", selection: $viewModel.selectedKind) {
            Text("All").tag(MediaKind?.none)
            ForEach(viewModel.plugin.info.distinctKinds, id: \.self) { kind in
                Text(kindTitle(kind)).tag(MediaKind?.some(kind))
            }
        }
        .pickerStyle(.segmented)
    }

    private func kindTitle(_ kind: MediaKind) -> String {
        switch kind {
        case .manga: return String(localized: "Manga", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .anime: return String(localized: "Anime", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .novel: return String(localized: "Novel", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
    }

    @ViewBuilder
    private var searchBody: some View {
        switch viewModel.searchPhase {
        case .idle, .loading:
            ProgressView("Searching source...")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failure(let error):
            failureView(
                message: String(localized: "Search error: \(error)", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                opensSettings: viewModel.searchFailureOffersSettings,
                offersSignIn: viewModel.searchFailureNeedsLogin && signInTarget != nil,
                pendingTrust: viewModel.searchFailurePendingTrust
            ) {
                viewModel.performSearch(query: viewModel.searchQuery)
            }
        case .cancelled:
            failureView(message: String(localized: "Search was cancelled.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)) {
                viewModel.performSearch(query: viewModel.searchQuery)
            }
        case .empty:
            Text("No results found.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .content:
            renderSearchList()
        }
    }

    private func renderSearchList() -> some View {
        List(viewModel.searchEntries, id: \.catalogIdentity) { entry in
            mediaRow(entry)
        }
        .listStyle(.plain)
    }

    @ViewBuilder
    private func mediaRow(_ entry: MediaEntry) -> some View {
        switch entry {
        case .manga(let manga):
            MediaRowView(media: manga) { mediaDestination(entry) }
        case .anime(let anime):
            MediaRowView(media: anime) { mediaDestination(entry) }
        case .novel(let novel):
            MediaRowView(media: novel) { mediaDestination(entry) }
        }
    }

    @ViewBuilder
    private func mediaDestination(_ entry: MediaEntry, openIntent: MediaDetailOpenIntent? = nil) -> some View {
        if let destination = viewModel.destination(for: entry) {
            viewFactory.searchRouteFactory.destination(for: destination, openIntent: openIntent)
        } else {
            VStack(spacing: 16) {
                if viewModel.isRefreshing {
                    ProgressView {
                        Text("Preparing source...", comment: "A title was opened while its source runner was being replaced.")
                    }
                } else {
                    Text("This source is not ready. Refresh its home and try again.", comment: "A title cannot open because the source runner is unavailable.")
                        .multilineTextAlignment(.center)
                    Button("Try Again") {
                        Task { await viewModel.refresh() }
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(24)
        }
    }

    /// The source's website for signing in, when it has one and sign-in is available.
    private var signInTarget: PluginSignInTarget? {
        viewFactory.signInTarget(pluginID: viewModel.plugin.id)
    }

    /// A failure with Retry, plus Open Settings, Sign In, or Trust Certificate when the source needs one to recover.
    private func failureView(
        message: String,
        opensSettings: Bool = false,
        offersSignIn: Bool = false,
        pendingTrust: PendingTrust? = nil,
        retry: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 12) {
            Text(message).foregroundColor(.red)
            HStack(spacing: 12) {
                if opensSettings {
                    Button("Open Settings") { viewModel.showSettings = true }
                        .buttonStyle(.borderedProminent)
                }
                if offersSignIn {
                    Button("Sign In") { viewModel.showSignIn = true }
                        .buttonStyle(.borderedProminent)
                }
                if let pendingTrust {
                    Button("Trust Certificate…") {
                        trustAction = viewFactory.trustAction(for: pendingTrust, retry: retry)
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button("Retry", action: retry)
                    .buttonStyle(.bordered)
            }
        }
    }
}

private struct SourceHomeButton: View {
    let action: () -> Void

    var body: some View {
        Button {
            action()
        } label: {
            Image(systemName: "house")
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel("Source home")
        .accessibilityHint("Return to this source's home layout.")
    }
}

/// Shown in place of a source's settings when the source couldn't describe them.
private struct SourceSettingsUnavailableView: View {
    let pluginName: String
    let reason: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Form {
                Section {
                    Label("These settings can't be shown.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("\(pluginName) Settings")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarItems(trailing: Button("Done") { dismiss() })
        }
    }
}

extension HomeComponentValue {
    var listing: Listing? {
        switch self {
        case .scroller(_, let listing): return listing
        case .mangaList(_, _, _, let listing): return listing
        case .mangaChapterList(_, _, let listing): return listing
        case .animeScroller(_, let listing): return listing
        case .animeList(_, _, _, let listing): return listing
        case .animeEpisodeList(_, _, let listing): return listing
        case .novelScroller(_, let listing): return listing
        case .novelList(_, _, _, let listing): return listing
        case .novelChapterList(_, _, let listing): return listing
        case .mediaScroller(_, let listing): return listing
        case .mediaList(_, _, _, let listing): return listing
        case .featured(let featured): return featured.listing
        case .shelf(let shelf): return shelf.listing
        default: return nil
        }
    }
}
