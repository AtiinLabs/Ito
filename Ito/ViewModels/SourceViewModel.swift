import Combine
import Foundation
import ito_runner

struct SourceListingDestination {
    let plugin: InstalledPlugin
    let context: any SourceRunnerContext
    let listing: Listing
    let title: String
    /// One operation per opened listing: every page of the listing is one export of it.
    let operationID: UUID

    /// The same listing, page identity and operation, on a runner context acquired after a crash.
    func replacingContext(_ context: any SourceRunnerContext) -> SourceListingDestination {
        SourceListingDestination(
            plugin: plugin,
            context: context,
            listing: listing,
            title: title,
            operationID: operationID
        )
    }
}

struct SourceSettingsDestination {
    let plugin: InstalledPlugin
    let surface: SettingsSurface
}

/// Publisher callbacks can arrive before their MainActor deliveries run. Revisions make delivery
/// order explicit and prevent an older history snapshot from overwriting a clear.
nonisolated private final class SourceContinueReadingPublicationRevision: @unchecked Sendable {
    private let lock = NSLock()
    private var library = 0
    private var history = 0
    private var privacy = 0

    func nextLibrary() -> Int {
        lock.lock()
        defer { lock.unlock() }
        library &+= 1
        return library
    }

    func nextHistory() -> Int {
        lock.lock()
        defer { lock.unlock() }
        history &+= 1
        return history
    }
    func nextPrivacy() -> Int {
        lock.lock()
        defer { lock.unlock() }
        privacy &+= 1
        return privacy
    }

    func isCurrentLibrary(_ revision: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return library == revision
    }

    func isCurrentHistory(_ revision: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return history == revision
    }
    func isCurrentPrivacy(_ revision: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return privacy == revision
    }

}

@MainActor
final class SourceViewModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case loading
        case content
        case empty
        case failure(String)
        case cancelled
    }

    enum SearchPhase: Equatable {
        case idle
        case loading
        case content
        case empty
        case failure(String)
        case cancelled
    }

    let plugin: InstalledPlugin

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var searchPhase: SearchPhase = .idle
    @Published private(set) var homeLayout: HomeLayout?
    /// The layout as the screen lays it out, computed once when the layout is published.
    @Published private(set) var homePresentation: HomePresentation?
    @Published private(set) var continueReading: [SourceContinueReading] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var refreshError: String?
    @Published private(set) var settingsSurface: SettingsSurface?
    /// Why the plugin's settings can't be shown, when it has settings but they couldn't be read.
    @Published private(set) var settingsUnavailableReason: String?
    /// Whether the last load failed because the plugin needs settings (missing, or rejected
    /// credentials), so the failure offers to open them.
    @Published private(set) var failureNeedsSettings = false
    /// The same for the last search.
    @Published private(set) var searchFailureNeedsSettings = false
    /// Whether the last load failed because the source needs a sign-in on its website.
    @Published private(set) var failureNeedsLogin = false
    /// Whether the last load failed and has an untrusted certificate waiting for user decision.
    @Published private(set) var failurePendingTrust: PendingTrust?
    /// The same for the last search.
    @Published private(set) var searchFailureNeedsLogin = false
    /// The pending trust for the last search failure, if any.
    @Published private(set) var searchFailurePendingTrust: PendingTrust?
    @Published var showSignIn = false
    @Published var selectedKind: MediaKind? {
        didSet {
            guard selectedKind != oldValue else { return }
            scopeDidChange()
        }
    }
    @Published private(set) var searchEntries: [MediaEntry] = []
    @Published var searchQuery = ""
    @Published var showSettings = false
    @Published private(set) var searchCapabilities: SearchCapabilities?
    @Published private(set) var searchSuggestions: [SearchSuggestion] = []
    @Published var showSearchFilters = false
    @Published var showArchivedPluginDeleteConfirmation = false
    @Published private(set) var isDeletingArchivedPlugin = false
    @Published private(set) var archivedPluginDeleteError: String?
    @Published private(set) var shouldDismiss = false

    private let runnerProvider: any SourceRunnerProviding
    private let pluginStatePublisher: any SourcePluginStatePublishing
    private let fileDeletion: any SourcePluginFileDeleting
    private let messagePresenter: any SourceMessagePresenting
    private let searchDebounceNanoseconds: UInt64?
    private let continueReadingDependencies: PreparedSourceContinueReadingDependencies?
    private var continueReadingCancellables = Set<AnyCancellable>()
    private var continueReadingLibraryItems: [LibraryItem]?
    private var continueReadingHistory: [HistoryEntry]?
    private let continueReadingPublicationRevision = SourceContinueReadingPublicationRevision()
    private var continueReadingLibraryRevision: Int?
    private var continueReadingHistoryRevision: Int?
    private var continueReadingPrivacyRevision: Int?
    private var continueReadingIsIncognito = false
    private var continueReadingBuildTask: Task<Void, Never>?
    private var continueReadingBuildID: UUID?
    private let continueReadingEntries = SourceContinueReadingBuilder.EntryCache()
    private var context: (any SourceRunnerContext)?
    private var loadTask: Task<Void, Never>?
    private var loadOperationID: UUID?
    private var searchTask: Task<Void, Never>?
    private let searchFilters = SourceSearchFilters()
    private var capabilitiesTask: Task<Void, Never>?
    private var capabilitiesOperationID: UUID?
    private var suggestionTask: Task<Void, Never>?
    private var suggestionGeneration = UUID()
    // Browse intent survives kind changes even when that kind has no filter overrides yet.
    @Published private var isBrowsing = false
    private var searchOperationID: UUID?
    private var deleteOperationID: UUID?
    private var archivedPluginFileSnapshot: SourcePluginFileSnapshot?
    /// Whether the screen is off screen: its operations were cancelled and it hasn't asked to load since.
    private var isHidden = false
    private static let maxLoadAttempts = 3

    init(
        plugin: InstalledPlugin,
        runnerProvider: any SourceRunnerProviding,
        pluginStatePublisher: any SourcePluginStatePublishing,
        fileDeletion: any SourcePluginFileDeleting,
        messagePresenter: any SourceMessagePresenting,
        searchDebounceNanoseconds: UInt64? = 500_000_000,
        continueReadingDependencies: PreparedSourceContinueReadingDependencies? = nil
    ) {
        self.plugin = plugin
        self.runnerProvider = runnerProvider
        self.pluginStatePublisher = pluginStatePublisher
        self.fileDeletion = fileDeletion
        self.messagePresenter = messagePresenter
        self.searchDebounceNanoseconds = searchDebounceNanoseconds
        self.continueReadingDependencies = continueReadingDependencies
        observeContinueReading()
    }
    deinit {
        loadTask?.cancel()
        searchTask?.cancel()
        capabilitiesTask?.cancel()
        suggestionTask?.cancel()
        continueReadingBuildTask?.cancel()
    }

    private func observeContinueReading() {
        guard let dependencies = continueReadingDependencies else { return }
        let revisions = continueReadingPublicationRevision
        dependencies.libraryItems
            .sink { [weak self, revisions] items in
                let revision = revisions.nextLibrary()
                Task { @MainActor [weak self, revisions] in
                    guard let self, revisions.isCurrentLibrary(revision) else { return }
                    self.continueReadingLibraryItems = items
                    self.continueReadingLibraryRevision = revision
                    self.rebuildContinueReading()
                }
            }
            .store(in: &continueReadingCancellables)
        dependencies.history.historySnapshotPublisher
            .sink { [weak self, revisions] history in
                let revision = revisions.nextHistory()
                Task { @MainActor [weak self, revisions] in
                    guard let self, revisions.isCurrentHistory(revision) else { return }
                    self.continueReadingHistory = history
                    self.continueReadingHistoryRevision = revision
                    self.rebuildContinueReading()
                }
            }
            .store(in: &continueReadingCancellables)
        dependencies.incognitoMode
            .sink { [weak self, revisions] isIncognito in
                let revision = revisions.nextPrivacy()
                Task { @MainActor [weak self, revisions] in
                    guard let self, revisions.isCurrentPrivacy(revision) else { return }
                    self.continueReadingIsIncognito = isIncognito
                    self.continueReadingPrivacyRevision = revision
                    self.rebuildContinueReading()
                }
            }
            .store(in: &continueReadingCancellables)
        dependencies.progress.progressWillChange
            .sink { [weak self] in
                Task { @MainActor [weak self] in self?.rebuildContinueReading() }
            }
            .store(in: &continueReadingCancellables)
    }

    private func rebuildContinueReading() {
        guard let dependencies = continueReadingDependencies,
              let libraryItems = continueReadingLibraryItems,
              let history = continueReadingHistory,
              let libraryRevision = continueReadingLibraryRevision,
              let historyRevision = continueReadingHistoryRevision,
              let privacyRevision = continueReadingPrivacyRevision,
              continueReadingPublicationRevision.isCurrentLibrary(libraryRevision),
              continueReadingPublicationRevision.isCurrentHistory(historyRevision),
              continueReadingPublicationRevision.isCurrentPrivacy(privacyRevision) else { return }
        continueReadingBuildTask?.cancel()
        let buildID = UUID()
        continueReadingBuildID = buildID
        guard !continueReadingIsIncognito else {
            continueReading = []
            continueReadingBuildTask = nil
            return
        }
        let pluginID = plugin.id
        let revisionClock = continueReadingPublicationRevision
        let entries = continueReadingEntries
        continueReadingBuildTask = Task { @MainActor [weak self] in
            let result = await SourceContinueReadingBuilder.make(
                pluginID: pluginID,
                libraryItems: libraryItems,
                history: history,
                progress: dependencies.progress,
                entries: entries,
                snapshotBasis: dependencies.snapshotBasis
            )
            guard let self,
                  !Task.isCancelled,
                  self.continueReadingBuildID == buildID,
                  revisionClock.isCurrentLibrary(libraryRevision),
                  revisionClock.isCurrentHistory(historyRevision),
                  revisionClock.isCurrentPrivacy(privacyRevision),
                  !self.continueReadingIsIncognito else { return }
            self.continueReading = result
            self.continueReadingBuildTask = nil
        }
    }

    func loadIfNeeded() async {
        isHidden = false
        guard !isRefreshing else { return }
        if phase == .content || phase == .empty {
            if context == nil {
                await refresh()
            } else if searchCapabilities == nil {
                await refreshSearchCapabilities()
            }
            return
        }
        guard phase == .idle || phase == .cancelled else { return }
        await load(invalidateCachedRunner: false)
    }

    func refresh() async {
        isHidden = false
        await load(invalidateCachedRunner: false)
    }

    func retry() async {
        isHidden = false
        await load(invalidateCachedRunner: false)
    }

    /// Reloads the source after its settings sheet closes. When the settings couldn't be shown
    /// nothing could have changed, so the search and home are kept.
    func reloadAfterSettingsChange() async {
        isHidden = false
        guard settingsUnavailableReason == nil else { return }
        cancelSearch(publishCancelledState: false)
        clearSearchResults()
        isBrowsing = false
        searchQuery = ""
        await load(invalidateCachedRunner: true)
    }

    var isMultiKind: Bool {
        plugin.info.distinctKinds.count > 1
    }

    func performSearch(query: String) {
        startSearch(query: query, debounce: true)
    }

    func submitSearch() {
        startSearch(query: searchQuery, debounce: false)
    }

    /// Returns to the cached source home without discarding per-kind catalog choices.
    func returnToHome() {
        cancelSearch(publishCancelledState: false)
        cancelSuggestions()
        showSearchFilters = false
        isBrowsing = false
        searchQuery = ""
        clearSearchResults()
        searchPhase = .idle
    }

    private func startSearch(query: String, debounce: Bool) {
        cancelSuggestions()
        cancelSearch(publishCancelledState: false)
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = effectiveSearchKind(for: selectedKind)
        let filters = searchFilters.values(for: kind)
        guard !trimmedQuery.isEmpty || (searchCapabilities?.flags.contains(.browse) == true && isBrowsing) else {
            clearSearchResults()
            searchPhase = .idle
            refreshSuggestions(for: query)
            return
        }
        let operationID = UUID()
        searchOperationID = operationID
        searchPhase = .loading
        searchFailureNeedsSettings = false
        searchFailureNeedsLogin = false
        searchFailurePendingTrust = nil
        let requestedSuggestionGeneration = suggestionGeneration
        searchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if debounce, let searchDebounceNanoseconds {
                do {
                    try await Task.sleep(nanoseconds: searchDebounceNanoseconds)
                } catch {
                    finishCancelledSearch(operationID)
                    return
                }
            }
            await executeSearch(query: trimmedQuery, kind: kind, filterValues: filters, operationID: operationID)
            guard suggestionGeneration == requestedSuggestionGeneration,
                  isCurrentQuery(query, kind: kind), !Task.isCancelled else { return }
            if debounce { refreshSuggestions(for: query) }
        }
    }

    private func scopeDidChange() {
        cancelSearch(publishCancelledState: false)
        cancelSuggestions()
        showSearchFilters = false
        searchCapabilities = nil
        capabilitiesTask?.cancel()
        capabilitiesTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await refreshSearchCapabilities()
            guard !Task.isCancelled else { return }
            startSearch(query: searchQuery, debounce: false)
        }
    }

    var filterValues: [String: ControlValue] {
        searchFilters.values(for: effectiveSearchKind(for: selectedKind))
    }

    var sortEnabled: Bool {
        !hasActiveSearchQuery || searchCapabilities?.flags.contains(.sortWithQuery) == true
    }

    var filtersEnabled: Bool {
        !hasActiveSearchQuery || searchCapabilities?.flags.contains(.filtersWithQuery) == true
    }

    func selectSort(_ value: ControlValue) {
        guard sortEnabled, let sort = searchCapabilities?.sort else { return }
        searchFilters.setValue(value, for: sort, kind: effectiveSearchKind(for: selectedKind))
        isBrowsing = searchCapabilities?.flags.contains(.browse) == true
        submitSearch()
    }

    func applyFilters(_ values: [String: ControlValue]) {
        guard filtersEnabled else { return }
        searchFilters.apply(values, kind: effectiveSearchKind(for: selectedKind))
        isBrowsing = searchCapabilities?.flags.contains(.browse) == true && !filterValues.isEmpty
        showSearchFilters = false
        submitSearch()
    }

    func browseAll() {
        guard searchCapabilities?.flags.contains(.browse) == true else { return }
        searchFilters.apply([:], kind: effectiveSearchKind(for: selectedKind))
        searchQuery = ""
        isBrowsing = true
        showSearchFilters = false
        submitSearch()
    }

    @discardableResult
    func applyHomeFilter(_ item: FilterItem) -> Bool {
        guard searchCapabilities?.flags.contains(.browse) == true,
              let control = searchCapabilities?.controls.first(where: { $0.id == item.name }),
              control.kind.wireName == item.type,
              let value = homeFilterValue(item.value, for: control),
              control.kind.accepts(value) else { return false }
        var values = filterValues
        values[control.id] = value
        searchFilters.apply(values, kind: effectiveSearchKind(for: selectedKind))
        guard filterValues[control.id] == value else { return false }
        searchQuery = ""
        isBrowsing = true
        showSearchFilters = false
        submitSearch()
        return true
    }

    private func homeFilterValue(_ value: FilterValue, for control: Control) -> ControlValue? {
        switch value {
        case .boolean(let value):
            let candidate = ControlValue.toggle(value)
            return control.kind.accepts(candidate) ? candidate : nil
        case .int(let value):
            let candidate = ControlValue.integer(value)
            return control.kind.accepts(candidate) ? candidate : nil
        case .float(let value):
            guard value.isFinite, value.rounded(.towardZero) == value,
                  value >= Double(Int64.min), value < Double(Int64.max) else { return nil }
            let candidate = ControlValue.integer(Int64(value))
            return control.kind.accepts(candidate) ? candidate : nil
        case .string(let value):
            guard let candidate = ControlValueCodec.decode(value, for: control.kind),
                  control.kind.accepts(candidate) else { return nil }
            return candidate
        }
    }

    func makeOptionCatalogModel(_ catalog: OptionCatalog) -> OptionCatalogModel {
        OptionCatalogModel(
            catalog: catalog,
            runnerProvider: runnerProvider,
            pluginID: plugin.id,
            debounceNanoseconds: searchDebounceNanoseconds ?? 0
        )
    }

    /// Reads the search capabilities from `context`. They are optional, so a failure leaves none; a crash is the
    /// exception and is thrown, so the caller doesn't go on using the instance that crashed.
    private func refreshSearchCapabilities(on context: any SourceRunnerContext) async throws {
        let kind = effectiveSearchKind(for: selectedKind)
        let operationID = UUID()
        capabilitiesOperationID = operationID
        let result: SearchCapabilities?
        do {
            result = try await context.loadSearchCapabilities(kind: kind, operationID: operationID)
        } catch {
            guard !(error is CancellationError) else { return }
            if (error as? PluginCallError)?.kind == .crashed { throw error }
            result = nil
        }
        guard capabilitiesOperationID == operationID, !Task.isCancelled,
              effectiveSearchKind(for: selectedKind) == kind else { return }
        searchFilters.updateCapabilities(result, kind: kind)
        // Only a resolved current response can end browsing, not transient nil capabilities.
        if isBrowsing, result?.flags.contains(.browse) != true { isBrowsing = false }
        searchCapabilities = result
    }

    /// The same outside a load, where a crash is handled here: the instance is retired and the context dropped.
    private func refreshSearchCapabilities() async {
        guard let context else { return }
        do {
            try await refreshSearchCapabilities(on: context)
        } catch {
            handleCrash(error, on: context)
        }
    }

    private func isCurrentQuery(_ query: String, kind: MediaKind?) -> Bool {
        searchQuery == query && effectiveSearchKind(for: selectedKind) == kind
    }

    private func cancelSuggestions() {
        suggestionGeneration = UUID()
        suggestionTask?.cancel()
        suggestionTask = nil
        searchSuggestions = []
    }

    private func refreshSuggestions(for query: String) {
        cancelSuggestions()
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              searchCapabilities?.flags.contains(.suggestions) == true, let context else { return }
        let generation = suggestionGeneration
        let kind = effectiveSearchKind(for: selectedKind)
        suggestionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if let searchDebounceNanoseconds { try await Task.sleep(nanoseconds: searchDebounceNanoseconds) }
                let suggestions = try await context.loadSearchSuggestions(query: query, kind: kind, operationID: generation)
                guard !Task.isCancelled, suggestionGeneration == generation,
                      isCurrentQuery(query, kind: kind) else { return }
                searchSuggestions = suggestions ?? []
            } catch {
                // Suggestions are optional and must never replace search errors or results; a crash still
                // retires the instance that trapped and drops the context that held it.
                handleCrash(error, on: context)
            }
        }
    }
    private func effectiveSearchKind(for kind: MediaKind?) -> MediaKind? {
        isMultiKind ? kind : kind ?? plugin.info.distinctKinds.first
    }

    var hasActiveSearchQuery: Bool {
        !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var hasActiveSearch: Bool {
        hasActiveSearchQuery || isBrowsing
    }

    func cancelActiveOperations() {
        isHidden = true
        cancelLoad(publishCancelledState: true)
        cancelSearch(publishCancelledState: true)
        capabilitiesOperationID = nil
        capabilitiesTask?.cancel()
        cancelSuggestions()
    }

    func listingDestination(
        listing: Listing,
        title: String,
        operationID: UUID
    ) -> SourceListingDestination? {
        // Only the context behind the published home: a settings reload has no home until its new runner loads one.
        guard let context, homeLayout != nil else { return nil }
        return SourceListingDestination(
            plugin: plugin,
            context: context,
            listing: listing,
            title: title,
            operationID: operationID
        )
    }

    var settingsDestination: SourceSettingsDestination? {
        guard let settingsSurface else { return nil }
        return SourceSettingsDestination(plugin: plugin, surface: settingsSurface)
    }
    /// Whether the source offers settings, even ones that can't be shown right now.
    var hasSettings: Bool {
        settingsSurface != nil || settingsUnavailableReason != nil
    }

    /// Whether the load failure should offer the settings: it needs them and they can be edited.
    var failureOffersSettings: Bool {
        failureNeedsSettings && settingsDestination != nil
    }

    /// Whether the search failure should offer the settings, as for a load failure.
    var searchFailureOffersSettings: Bool {
        searchFailureNeedsSettings && settingsDestination != nil
    }

    func destination(for entry: MediaEntry) -> SearchDestination? {
        guard let context else { return nil }
        switch entry {
        case .manga(let manga):
            return .manga(pluginID: plugin.id, context: context, media: manga)
        case .anime(let anime):
            return .anime(pluginID: plugin.id, context: context, media: anime)
        case .novel(let novel):
            return .novel(pluginID: plugin.id, context: context, media: novel)
        }
    }

    func destination(for manga: Manga) -> SearchDestination? {
        destination(for: .manga(manga))
    }

    func destination(for anime: Anime) -> SearchDestination? {
        destination(for: .anime(anime))
    }

    func destination(for novel: Novel) -> SearchDestination? {
        destination(for: .novel(novel))
    }

    func requestArchivedPluginDeletion() {
        guard plugin.info.isArchived, !isDeletingArchivedPlugin else { return }
        archivedPluginDeleteError = nil
        do {
            archivedPluginFileSnapshot = try fileDeletion.snapshotPluginFile(for: plugin)
            showArchivedPluginDeleteConfirmation = true
        } catch {
            archivedPluginFileSnapshot = nil
            showArchivedPluginDeleteConfirmation = false
            publishArchivedPluginDeletionFailure(error)
        }
    }

    func cancelArchivedPluginDeletion() {
        guard !isDeletingArchivedPlugin else { return }
        showArchivedPluginDeleteConfirmation = false
        archivedPluginFileSnapshot = nil
    }

    func confirmArchivedPluginDeletion() async {
        guard plugin.info.isArchived,
              !isDeletingArchivedPlugin,
              let archivedPluginFileSnapshot else { return }
        showArchivedPluginDeleteConfirmation = false
        archivedPluginDeleteError = nil
        isDeletingArchivedPlugin = true
        let operationID = UUID()
        deleteOperationID = operationID

        var transaction: (any PluginFileDeletionTransaction)?
        do {
            // The gate covers staging through commit or rollback. A scan queued before this point runs first and
            // can't publish the source after its trust is revoked; a scan queued after it sees the file gone.
            try await pluginStatePublisher.withPluginDirectoryLease { lease in
                do {
                    let currentIdentity = pluginStatePublisher.currentSourcePlugin(for: plugin.id).map {
                        SourcePluginDeletionIdentity(plugin: $0)
                    }
                    guard currentIdentity == archivedPluginFileSnapshot.identity else {
                        throw SourcePluginFileError.stalePluginIdentity
                    }
                    try await pluginStatePublisher.holdCompletionDelivery(for: plugin.id)
                    try pluginStatePublisher.revokeTrust(for: plugin.id)
                    transaction = try fileDeletion.stagePluginFileDeletion(
                        from: archivedPluginFileSnapshot,
                        lease
                    )
                    let publication = try await pluginStatePublisher.prepareSourcePluginStatePublicationLocked(lease)
                    try publication.validateCurrentState()
                    try transaction?.commit()
                    publication.publish(lease)
                } catch {
                    throw restoreAfterFailedDeletion(transaction: transaction, primaryError: error)
                }
            }
            pluginStatePublisher.removeSecrets(for: plugin.id)
            shouldDismiss = true
            finishDeletion(operationID)
            await pluginStatePublisher.purgeCompletionDelivery(for: plugin.id)
        } catch {
            guard deleteOperationID == operationID else { return }
            // Cancellation stops the deletion and is not a failure to report. Any file change made before it was
            // rolled back inside the gate.
            if !(error is CancellationError) {
                publishArchivedPluginDeletionFailure(error)
            }
            finishDeletion(operationID)
        }
    }

    private func load(invalidateCachedRunner: Bool) async {
        let task = startLoad(invalidateCachedRunner: invalidateCachedRunner)
        let operationID = loadOperationID
        await withTaskCancellationHandler {
            await task.value
        } onCancel: { [weak self] in
            task.cancel()
            guard let operationID else { return }
            Task { @MainActor [weak self] in self?.cancelLoad(operationID: operationID) }
        }
    }

    /// Begins synchronously; initial loads show loading while refreshes retain the published home. A reload that
    /// replaces the runner (after a settings change) starts over: its home and failures belong to the new settings.
    private func startLoad(invalidateCachedRunner: Bool, cancelsCapabilities: Bool = true) -> Task<Void, Never> {
        cancelLoad(publishCancelledState: false)
        capabilitiesOperationID = nil
        if cancelsCapabilities { capabilitiesTask?.cancel() }
        cancelSuggestions()
        let retainsHome = !invalidateCachedRunner && homeLayout != nil && (phase == .content || phase == .empty)
        let operationID = UUID()
        loadOperationID = operationID
        isRefreshing = retainsHome
        refreshError = nil
        if !retainsHome {
            phase = .loading
            homeLayout = nil
            homePresentation = nil
            failureNeedsSettings = false
            failureNeedsLogin = false
            failurePendingTrust = nil
        }

        if invalidateCachedRunner {
            runnerProvider.evictSourceRunner(for: plugin.id)
            context = nil
            settingsSurface = nil
            settingsUnavailableReason = nil
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await executeLoad(operationID: operationID)
        }
        loadTask = task
        return task
    }

    private func executeLoad(operationID: UUID) async {
        runnerProvider.clearPendingTrust(for: plugin.id)
        var loadContext: (any SourceRunnerContext)?
        do {
            // Another operation can see this load's runner crash and retire it while the home loads. Its context
            // is gone then, so the load goes on inside this same operation with a fresh runner instead of
            // publishing the retired one: searches waiting on this load and a kind switch's capabilities
            // request keep their place. Each pass needs a new, independent crash, so the passes are bounded.
            for _ in 0..<Self.maxLoadAttempts {
                let nextContext = try await runnerProvider.sourceRunnerContext(for: plugin.id)
                loadContext = nextContext
                try Task.checkCancellation()
                let settings = try await loadSettings(from: nextContext, operationID: operationID)
                try Task.checkCancellation()
                guard isCurrentLoad(operationID) else { return }
                // Published before the home loads: a home that fails for want of settings needs the
                // settings button to recover.
                switch settings {
                case .surface(let surface):
                    settingsSurface = surface
                    settingsUnavailableReason = nil
                case .unavailable(let reason):
                    settingsSurface = nil
                    settingsUnavailableReason = reason
                }
                context = nextContext
                try await refreshSearchCapabilities(on: nextContext)
                try Task.checkCancellation()
                guard isCurrentLoad(operationID) else { return }
                let layout = try await nextContext.loadHome(operationID: operationID)
                try Task.checkCancellation()
                guard isCurrentLoad(operationID) else { return }
                guard context?.runnerIdentity == nextContext.runnerIdentity else { continue }
                failureNeedsSettings = false
                failureNeedsLogin = false
                failurePendingTrust = nil
                homeLayout = layout
                homePresentation = HomePresentation.make(layout)
                phase = layout.components.isEmpty ? .empty : .content
                finishLoad(operationID)
                return
            }
            throw SourceDependencyUnavailableErrorForPresentation.runnerUnavailable
        } catch {
            // A crashed runner is retired even when the load was cancelled or superseded, so the next load starts a
            // new one; only a current load publishes.
            let crashed = handleCrash(error, on: loadContext)
            guard isCurrentLoad(operationID) else { return }
            if crashed { context = nil }
            // A load its caller cancelled can end in a host error rather than CancellationError, such as
            // URLError(.cancelled). That is still a cancellation: it is never shown as a failure.
            if error is CancellationError || Task.isCancelled {
                if homeLayout == nil { phase = .cancelled }
                finishLoad(operationID)
                return
            }
            let reason = error.localizedDescription
            // A crashed runner's home is not served any more: the failure replaces it, with retry, as on a first load.
            if crashed {
                homeLayout = nil
                homePresentation = nil
            }
            if homeLayout != nil {
                failureNeedsSettings = (error as? PluginCallError)?.kind == .needsSettings
                failureNeedsLogin = (error as? PluginCallError)?.kind == .needsLogin
                failurePendingTrust = runnerProvider.pendingTrust(for: plugin.id)
                refreshError = reason
                finishLoad(operationID)
                return
            }
            failureNeedsSettings = (error as? PluginCallError)?.kind == .needsSettings
            failureNeedsLogin = (error as? PluginCallError)?.kind == .needsLogin
            failurePendingTrust = runnerProvider.pendingTrust(for: plugin.id)
            phase = .failure(reason)
            messagePresenter.present(.loadFailed(pluginName: plugin.info.name, reason: reason))
            finishLoad(operationID)
        }
    }

    private func executeSearch(query: String, kind: MediaKind?, filterValues: [String: ControlValue], operationID: UUID) async {
        guard let context = await loadedContext() else {
            guard isCurrentSearch(operationID), !Task.isCancelled else {
                finishCancelledSearch(operationID)
                return
            }
            let failure: any Error = if case .failure(let reason) = phase {
                SourceDependencyUnavailableErrorForPresentation.loadFailed(reason)
            } else {
                SourceDependencyUnavailableErrorForPresentation.runnerUnavailable
            }
            publishSearchFailure(failure, operationID: operationID)
            return
        }
        guard isCurrentSearch(operationID), !Task.isCancelled else {
            finishCancelledSearch(operationID)
            return
        }
        runnerProvider.clearPendingTrust(for: plugin.id)
        do {
            let page = try await context.search(
                kind: kind,
                query: query,
                page: 1,
                filterValues: filterValues,
                operationID: operationID
            )
            try Task.checkCancellation()
            guard isCurrentSearch(operationID) else { return }
            // A source may answer a scoped search with other kinds; only the chosen kind is shown.
            publishSearchPage(kind.map { kind in page.entries.filter { $0.kind == kind } } ?? page.entries)
            finishSearch(operationID)
        } catch is CancellationError {
            finishCancelledSearch(operationID)
        } catch {
            handleCrash(error, on: context)
            publishSearchFailure(error, operationID: operationID)
        }
    }

    /// The runner context, once the home load that creates it has finished. A search typed
    /// while the source is still loading waits for that load instead of failing.
    private func loadedContext() async -> (any SourceRunnerContext)? {
        // Each load task is awaited once, so a load that is replaced meanwhile is followed, not spun on.
        var awaited: Task<Void, Never>?
        while isRefreshing || phase == .loading, let task = loadTask, task != awaited {
            awaited = task
            await task.value
        }
        guard phase == .content || phase == .empty else { return nil }
        return context
    }

    private func publishSearchPage(_ entries: [MediaEntry]) {
        clearSearchResults()
        searchEntries = entries
        searchPhase = entries.isEmpty ? .empty : .content
    }

    private func publishSearchFailure(_ error: any Error, operationID: UUID) {
        guard isCurrentSearch(operationID), !Task.isCancelled else { return }
        let reason = error.localizedDescription
        searchFailureNeedsSettings = (error as? PluginCallError)?.kind == .needsSettings
        searchFailureNeedsLogin = (error as? PluginCallError)?.kind == .needsLogin
        searchFailurePendingTrust = runnerProvider.pendingTrust(for: plugin.id)
        searchPhase = .failure(reason)
        messagePresenter.present(.searchFailed(pluginName: plugin.info.name, reason: reason))
        finishSearch(operationID)
    }

    private enum SettingsLoad {
        case surface(SettingsSurface?)
        case unavailable(reason: String)
    }

    /// The plugin's settings schema (nil when it has none), or why it couldn't be read. A crash
    /// is not kept as a reason: the home would otherwise load on the crashed runner.
    private func loadSettings(from context: any SourceRunnerContext, operationID: UUID) async throws -> SettingsLoad {
        do {
            return .surface(try await context.loadSettingsSurface(operationID: operationID))
        } catch let error as PluginCallError where error.kind == .crashed {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .unavailable(reason: error.localizedDescription)
        }
    }

    /// The one place a crash of `failed` is handled, whether or not the operation that saw it is still current
    /// (the caller publishes nothing from a stale one). The instance is retired by identity, so a late crash from
    /// an old instance never evicts the runner that replaced it. If the screen still holds that instance it is
    /// dropped. A visible screen that was showing content then loads again, so its next call runs on a new runner;
    /// a hidden one (its operations were cancelled when it disappeared) is only marked cancelled, so appearing
    /// again loads it and no load or message happens behind another screen. Returns whether `error` was a crash.
    @discardableResult
    private func handleCrash(_ error: any Error, on failed: (any SourceRunnerContext)?) -> Bool {
        guard (error as? PluginCallError)?.kind == .crashed else { return false }
        guard let failed else { return true }
        runnerProvider.retireSourceRunner(for: plugin.id, matching: failed)
        guard context?.runnerIdentity == failed.runnerIdentity else { return true }
        context = nil
        if loadOperationID == nil, phase == .content || phase == .empty {
            if isHidden {
                phase = .cancelled
            } else {
                // The reload must not cancel a capabilities request this crash came from: a kind switch that is
                // waiting on it still starts its search, which waits for the reload.
                _ = startLoad(invalidateCachedRunner: false, cancelsCapabilities: false)
            }
        }
        return true
    }

    private func restoreAfterFailedDeletion(
        transaction: (any PluginFileDeletionTransaction)?,
        primaryError: any Error
    ) -> any Error {
        guard let transaction else { return primaryError }
        do {
            try transaction.rollback()
        } catch {
            return error
        }
        return primaryError
    }

    private func publishArchivedPluginDeletionFailure(_ error: any Error) {
        let reason = error.localizedDescription
        archivedPluginDeleteError = reason
        messagePresenter.present(
            .archivedPluginDeleteFailed(pluginName: plugin.info.name, reason: reason)
        )
    }

    private func clearSearchResults() {
        searchEntries = []
    }

    private func cancelLoad(publishCancelledState: Bool) {
        if publishCancelledState {
            isRefreshing = false
            refreshError = nil
            if homeLayout == nil { phase = .cancelled }
        }
        guard loadOperationID != nil else {
            loadTask?.cancel()
            loadTask = nil
            return
        }
        loadTask?.cancel()
        loadTask = nil
        loadOperationID = nil
    }
    private func cancelLoad(operationID: UUID) {
        guard isCurrentLoad(operationID) else { return }
        loadTask?.cancel()
        loadTask = nil
        loadOperationID = nil
        isRefreshing = false
        refreshError = nil
        if homeLayout == nil { phase = .cancelled }
    }

    private func cancelSearch(publishCancelledState: Bool) {
        guard searchOperationID != nil else {
            searchTask?.cancel()
            searchTask = nil
            return
        }
        searchTask?.cancel()
        searchTask = nil
        searchOperationID = nil
        if publishCancelledState {
            searchPhase = .cancelled
        }
    }

    private func finishCancelledSearch(_ operationID: UUID) {
        guard isCurrentSearch(operationID) else { return }
        searchPhase = .cancelled
        finishSearch(operationID)
    }

    private func finishLoad(_ operationID: UUID) {
        guard isCurrentLoad(operationID) else { return }
        loadOperationID = nil
        loadTask = nil
        isRefreshing = false
    }

    private func finishSearch(_ operationID: UUID) {
        guard isCurrentSearch(operationID) else { return }
        searchOperationID = nil
        searchTask = nil
    }

    private func finishDeletion(_ operationID: UUID) {
        guard deleteOperationID == operationID else { return }
        deleteOperationID = nil
        archivedPluginFileSnapshot = nil
        isDeletingArchivedPlugin = false
    }

    private func isCurrentLoad(_ operationID: UUID) -> Bool {
        loadOperationID == operationID
    }

    private func isCurrentSearch(_ operationID: UUID) -> Bool {
        searchOperationID == operationID
    }
}

private enum SourceDependencyUnavailableErrorForPresentation: LocalizedError {
    case runnerUnavailable
    case loadFailed(String)

    var errorDescription: String? {
        switch self {
        case .runnerUnavailable:
            String(localized: "The source is not ready.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .loadFailed(let reason):
            reason
        }
    }
}
