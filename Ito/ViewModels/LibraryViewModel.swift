import Combine
import Foundation
import UIKit
import ito_runner

struct LibraryPresentationGroup: Identifiable, Equatable {
    let id: String
    let name: String
    let isSystem: Bool
    let items: [LibraryItem]
}

struct LibraryCategoryPresentation: Identifiable, Equatable {
    let id: String
    let name: String
}

/// A removal waiting for the user's confirmation. Whether the series holds downloads is fixed when it is
/// requested, so the dialog and the removal agree on what was shown.
struct LibraryRemovalRequest: Equatable {
    let item: LibraryItem
    /// The series holds a copy of any state, or a queue entry.
    let hasDownloads: Bool
    /// Its verified saved chapters.
    let savedChapterCount: Int

    /// Reading history and progress are kept either way. The dialog shows this one message above all its
    /// buttons, so it says which button keeps the downloads; Remove Library and Downloads deletes them.
    var message: String {
        switch (hasDownloads, savedChapterCount > 0) {
        case (false, _):
            return String(
                localized: "\(item.title) is also removed from your lists. Reading history and progress are kept.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Confirm removing a series from the Library. The placeholder is the series title."
            )
        case (true, true):
            return String(
                localized: "\(item.title) is also removed from your lists. Reading history and progress are kept. Remove from Library keeps its \(savedChapterCount) downloaded chapters.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Confirm removing a series that has saved chapters. The dialog also has a Remove Library and Downloads button that deletes them, so the keeping is tied to the Remove from Library button. The first placeholder is the series title, the second the number of saved chapters."
            )
        case (true, false):
            return String(
                localized: "\(item.title) is also removed from your lists. Reading history and progress are kept. Remove from Library keeps its downloads.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Confirm removing a series whose downloads are damaged or still queued. The dialog also has a Remove Library and Downloads button that deletes them, so the keeping is tied to the Remove from Library button. The placeholder is the series title."
            )
        }
    }
}

struct LibraryExportPresentation: Identifiable {
    let id: UUID
    let document: BackupDocument
    let defaultFilename: String
}

enum LibraryAlert: Equatable {
    case exportGenerationFailed
    case exporterFailed
    case exportOmittedRows(Int)

    var title: String {
        switch self {
        case .exportGenerationFailed, .exporterFailed:
            return String(localized: "Backup Error", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .exportOmittedRows:
            return String(
                localized: "Backup Saved Without Some Items",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Alert title after a backup was saved but some chapter bookmarks or category mappings could not be included."
            )
        }
    }

    var message: String {
        switch self {
        case .exportGenerationFailed:
            return String(localized: "The library backup could not be generated. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .exporterFailed:
            return String(localized: "The library backup could not be exported. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .exportOmittedRows(let count):
            return String(
                localized: "The backup was saved, but some chapter bookmarks or category mappings have keys too long to include and were left out (\(count)).",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Backup export note. The placeholder is the number of chapter bookmarks and category mappings left out of the saved backup."
            )
        }
    }
}

@MainActor
final class LibraryViewModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        case empty
        case content
    }

    @Published private(set) var snapshot: LibraryRootSnapshot {
        didSet { categoryMembers = Self.members(of: snapshot) }
    }
    /// Series IDs per list ID, rebuilt with each snapshot.
    private var categoryMembers: [String: Set<String>]
    @Published var searchText = ""
    @Published private(set) var layoutStyle: LibraryLayoutStyle
    @Published private(set) var selectedCategoryID: String?
    @Published private(set) var isEditing = false
    @Published private(set) var categoryAssignmentItemID: String?
    @Published private(set) var pendingRemoval: LibraryRemovalRequest?
    @Published private(set) var removingItemIDs: Set<String> = []
    @Published private(set) var updateSnapshot: LibraryUpdateSnapshot
    @Published private(set) var installedPluginIDs: Set<String>
    @Published private(set) var isGeneratingExport = false
    @Published private(set) var exportPresentation: LibraryExportPresentation?
    /// Rows the prepared export left out, reported once the save sheet completes.
    private var preparedExportOmittedRows = 0
    @Published private(set) var alert: LibraryAlert?
    /// Whether the device reports no network. The Library says so and keeps showing what is saved.
    @Published private(set) var isOffline: Bool
    /// Saved chapters per series and which series hold downloads, from one observation of the whole Library.
    @Published private(set) var downloadSummary: LibraryDownloadSummary
    /// The entire-series proof of each series that has one, with the time it lapses. Only proven series are present.
    @Published private(set) var entireSeriesProofs: [MediaIdentity: Date] = [:]
    @Published private(set) var offlineFacet: LibraryOfflineFacet = .all
    /// True while saved payloads are being decoded for the entire-series filter.
    @Published private(set) var isPreparingOfflineFacet = false
    /// Read progress of each series with some reading and a known total, keyed by Library item ID.
    @Published private(set) var seriesProgress: [String: LibrarySeriesProgress] = [:]
    /// The series the Continue card resumes: History's latest read, when that series is in the Library.
    @Published private(set) var continueEntry: LibraryContinueEntry?
    /// The Library's order, saved across launches. Changed through `selectSortOption` and `setSortAscending`.
    @Published var sort: LibrarySort
    /// Filters beyond search, the list and saved chapters. They reset on relaunch.
    @Published var filters = LibraryFilters()
    /// When each series was last read or watched, from History.
    @Published var lastReadByMedia: [MediaIdentity: Date] = [:]
    /// Series linked to any tracker.
    @Published private(set) var trackedMedia: Set<MediaIdentity> = []
    /// Installed sources' display names, by plugin ID.
    @Published private(set) var sourceNames: [String: String] = [:]
    /// Identifies the newest sort write, so an older one that finishes later is not reported.
    var sortWriteID: UUID?
    var sortPreference: any LibrarySortPersisting { dependencies.sortPreference }
    var libraryMessages: any LibraryMessagePresenting { messagePresenter }

    private let dependencies: PreparedLibraryDependencies
    private let tabRouter: any LibraryTabRouting
    private let messagePresenter: any LibraryMessagePresenting
    private let presentationLogger: any PresentationEventLogging

    private var authoritativeLayoutStyle: LibraryLayoutStyle
    private var intendedLayoutStyle: LibraryLayoutStyle?
    private var layoutOperationID: UUID?
    private var layoutTask: Task<Void, Never>?
    private var removalOperationIDs: [String: UUID] = [:]
    private var removalTasks: [String: Task<Void, Never>] = [:]
    private var badgeOperationIDs: [MediaIdentity: UUID] = [:]
    private var badgeTasks: [MediaIdentity: Task<Void, Never>] = [:]
    private var updateOperationID: UUID?
    private var updateTask: Task<Void, Never>?
    private var exportOperationID: UUID?
    private var exportTask: Task<Void, Never>?
    private var isVisible = false
    private var lastPresentedDiscordCategoryName: String?
    private var hasPresentedDiscord = false
    private var cancellables: Set<AnyCancellable> = []
    private var recentHistoryEntries: [HistoryEntry] = []
    private var seriesReferenceCache: [String: CachedSeriesReferences] = [:]
    private var seriesProgressTask: Task<Void, Never>?

    /// A series' decoded chapter references, reused while its stored payload is unchanged. Nil when the payload
    /// cannot be decoded, so that failure is not retried until the payload changes.
    private struct CachedSeriesReferences {
        let payload: Data
        let references: [LibraryChapterReference]?
    }

    /// Everything a proof is judged from, apart from the clock. Equal inputs always give the same proof.
    private struct ProofInputs: Equatable {
        let proof: LibrarySnapshotStateRecord
        let preference: Data?
        let payloadSHA256: String
        let states: [String: ChapterDownloadState]
    }

    private struct ProofMemo {
        let inputs: ProofInputs
        let proof: LibraryEntireSeriesProof
    }

    private var proofSnapshot: LibraryOfflineProofSnapshot
    private var catalogCache: [MediaIdentity: LibraryPreparedCatalog] = [:]
    private var proofMemo: [MediaIdentity: ProofMemo] = [:]
    private var prepareTask: Task<Void, Never>?
    private var prepareGeneration: UInt64 = 0
    /// Unlike the start sequence, cancellation clears ownership without consuming an operation identity.
    private var activePreparation: UInt64?
    private var preparingRequests: [LibraryCatalogPreparation] = []
    private var expiryTask: Task<Void, Never>?
    private let currentDate: @MainActor () -> Date
    private let prepareCatalogs: LibraryCatalogPreparer
    private let preparationConsumed: @MainActor @Sendable (UInt64) async -> Void

    init(
        dependencies: PreparedLibraryDependencies,
        tabRouter: any LibraryTabRouting,
        messagePresenter: any LibraryMessagePresenting,
        presentationLogger: any PresentationEventLogging,
        now: @escaping @MainActor () -> Date = { Date() },
        prepare: @escaping LibraryCatalogPreparer = LibraryOfflineFacetEvaluator.prepareInBackground,
        preparationConsumed: @escaping @MainActor @Sendable (UInt64) async -> Void = { _ in }
    ) {
        self.dependencies = dependencies
        self.tabRouter = tabRouter
        self.messagePresenter = messagePresenter
        self.presentationLogger = presentationLogger
        currentDate = now
        self.preparationConsumed = preparationConsumed
        prepareCatalogs = prepare
        proofSnapshot = dependencies.offlineProofs.offlineProofSnapshot
        snapshot = dependencies.library.rootSnapshot
        categoryMembers = Self.members(of: dependencies.library.rootSnapshot)
        let initialLayout = Self.layoutStyle(from: dependencies.layout.storedLibraryLayoutStyle)
        authoritativeLayoutStyle = initialLayout
        layoutStyle = initialLayout
        updateSnapshot = dependencies.updates.libraryUpdateSnapshot
        installedPluginIDs = Set(dependencies.plugins.libraryPluginSnapshot.plugins.keys)
        sourceNames = dependencies.plugins.libraryPluginSnapshot.plugins.mapValues(\.name)
        sort = LibrarySort(rawValue: dependencies.sortPreference.storedLibrarySort) ?? .default
        isOffline = dependencies.connectivity.isOffline
        downloadSummary = dependencies.downloads.downloadSummary

        dependencies.library.rootSnapshotPublisher
            .sink { [weak self] snapshot in
                self?.applyLibrarySnapshot(snapshot)
            }
            .store(in: &cancellables)
        dependencies.layout.storedLibraryLayoutStylePublisher
            .sink { [weak self] rawValue in
                self?.applyAuthoritativeLayout(rawValue)
            }
            .store(in: &cancellables)
        dependencies.updates.libraryUpdateSnapshotPublisher
            .sink { [weak self] snapshot in
                self?.updateSnapshot = snapshot
            }
            .store(in: &cancellables)
        dependencies.plugins.libraryPluginSnapshotPublisher
            .sink { [weak self] snapshot in
                self?.installedPluginIDs = Set(snapshot.plugins.keys)
                self?.sourceNames = snapshot.plugins.mapValues(\.name)
            }
            .store(in: &cancellables)
        dependencies.sortPreference.storedLibrarySortPublisher
            .removeDuplicates()
            .sink { [weak self] rawValue in
                self?.applyStoredSort(rawValue)
            }
            .store(in: &cancellables)
        dependencies.trackerLinks.trackerLinksPublisher
            .sink { [weak self] links in
                let tracked = Set(links.filter { !$0.value.isEmpty }.keys)
                if self?.trackedMedia != tracked { self?.trackedMedia = tracked }
            }
            .store(in: &cancellables)
        dependencies.connectivity.isOfflinePublisher
            .sink { [weak self] isOffline in
                self?.isOffline = isOffline
            }
            .store(in: &cancellables)
        dependencies.downloads.downloadSummaryPublisher
            .sink { [weak self] summary in
                self?.downloadSummary = summary
                self?.recomputeOfflineProofs()
            }
            .store(in: &cancellables)
        dependencies.offlineProofs.offlineProofSnapshotPublisher
            .sink { [weak self] snapshot in
                self?.proofSnapshot = snapshot
                self?.recomputeOfflineProofs()
            }
            .store(in: &cancellables)
        dependencies.readProgress.progressPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.scheduleSeriesProgressRefresh()
            }
            .store(in: &cancellables)
        dependencies.recentHistory.historySnapshotPublisher
            .sink { [weak self] entries in
                self?.recentHistoryEntries = entries
                self?.recomputeContinueEntry()
                self?.recomputeLastRead(entries)
            }
            .store(in: &cancellables)
        scheduleSeriesProgressRefresh()
    }

    deinit {
        layoutTask?.cancel()
        removalTasks.values.forEach { $0.cancel() }
        badgeTasks.values.forEach { $0.cancel() }
        updateTask?.cancel()
        exportTask?.cancel()
        prepareTask?.cancel()
        expiryTask?.cancel()
        seriesProgressTask?.cancel()
    }

    var phase: Phase {
        if snapshot.isLoading { return .loading }
        return snapshot.items.isEmpty ? .empty : .content
    }

    var filteredItems: [LibraryItem] {
        let searched = searchText.isEmpty
            ? snapshot.items
            : snapshot.items.filter { $0.title.localizedCaseInsensitiveContains(searchText) }
        let narrowed = offlineFacet == .all ? searched : searched.filter { matchesOfflineFacet($0) }
        // Title order is the snapshot's own order, so without other filters nothing needs to be looked up per series.
        guard filters.isActive || sort.option != .title else { return sort.ascending ? narrowed : narrowed.reversed() }
        let facts = sortFilterFacts
        let filtered = filters.isActive
            ? narrowed.filter { LibrarySortFilterEngine.matches($0, filters: filters, facts: facts) }
            : narrowed
        return LibrarySortFilterEngine.sorted(filtered, by: sort, facts: facts)
    }

    var categories: [LibraryCategoryPresentation] {
        snapshot.categories.map {
            LibraryCategoryPresentation(id: $0.id, name: $0.displayName)
        }
    }

    var groups: [LibraryPresentationGroup] {
        let items = filteredItems
        return snapshot.categories.compactMap { category in
            if layoutStyle == .tabbed,
               let selectedCategoryID,
               selectedCategoryID != category.id {
                return nil
            }
            let memberIDs = categoryMembers[category.id] ?? []
            let categoryItems = items.filter { memberIDs.contains($0.id) }
            // A filtered Library never shows an empty list: the "add to this list" state is for a list that is empty.
            if categoryItems.isEmpty,
               isFiltering || (layoutStyle == .sectioned && snapshot.categories.count > 1) {
                return nil
            }
            return LibraryPresentationGroup(
                id: category.id,
                name: category.displayName,
                isSystem: category.isSystemCategory,
                items: categoryItems
            )
        }
    }

    private static func members(of snapshot: LibraryRootSnapshot) -> [String: Set<String>] {
        snapshot.links.reduce(into: [:]) { members, link in
            members[link.categoryId, default: []].insert(link.itemId)
        }
    }

    /// Whether the search or a filter matches nothing on screen. "All" in the tabbed layout lists every series,
    /// while the other views list the series of each list.
    var showsNoResults: Bool {
        guard !searchText.isEmpty || isFiltering else { return false }
        if layoutStyle == .tabbed && selectedCategoryID == nil {
            return filteredItems.isEmpty
        }
        return groups.allSatisfy(\.items.isEmpty)
    }

    /// The saved-chapter filter needs the Library's inventory. Without it the filter is not offered at all.
    var supportsOfflineFacets: Bool { dependencies.downloads.isInventoryAvailable }

    /// Whether the entire-series filter is still waiting for what it judges from: the proof observation, or a payload.
    var isAwaitingOfflineProofs: Bool {
        offlineFacet == .entireKnownSeries && (proofSnapshot.availability == .loading || isPreparingOfflineFacet)
    }

    func selectOfflineFacet(_ facet: LibraryOfflineFacet) {
        let requested = supportsOfflineFacets ? facet : .all
        guard requested != offlineFacet else { return }
        offlineFacet = requested
        recomputeOfflineProofs()
    }

    private func matchesOfflineFacet(_ item: LibraryItem) -> Bool {
        let media = item.mediaIdentity
        switch offlineFacet {
        case .all:
            return true
        case .anyVerified:
            return downloadSummary.savedCount(for: media) > 0
        case .noneVerified:
            return downloadSummary.savedCount(for: media) == 0
        case .entireKnownSeries:
            guard let until = entireSeriesProofs[media] else { return false }
            return currentDate() <= until
        }
    }

    /// Re-judges the entire-series proofs from the snapshot, the proof observation, the edition policies and the
    /// downloads. The result is published synchronously, so a removed copy drops its series at once. A payload that
    /// has not been decoded for its current bytes is decoded off the main actor, then judged again.
    private func recomputeOfflineProofs() {
        let now = currentDate()
        guard offlineFacet == .entireKnownSeries, proofSnapshot.availability == .available else {
            cancelPreparation()
            scheduleExpiry(earliest: nil, now: now)
            publishEntireSeriesProofs([:])
            return
        }
        let liveMedia = Set(snapshot.items.map(\.mediaIdentity))
        catalogCache = catalogCache.filter { liveMedia.contains($0.key) }
        proofMemo = proofMemo.filter { liveMedia.contains($0.key) }
        // An identity that more than one item holds has no single saved state to judge: it makes no claim and asks for no decode.
        let identityCounts = Dictionary(snapshot.items.map { ($0.mediaIdentity, 1) }, uniquingKeysWith: +)

        var proven: [MediaIdentity: Date] = [:]
        var pending: [LibraryCatalogPreparation] = []
        for item in snapshot.items {
            let media = item.mediaIdentity
            guard identityCounts[media] == 1,
                  media.mediaKind != .anime,
                  downloadSummary.savedCount(for: media) > 0,
                  let proof = proofSnapshot.states[media],
                  proof.coversEntireSeries,
                  proof.refreshedAt.addingTimeInterval(SeriesOfflineCoverage.freshnessWindow) >= now
            else { continue }
            let preference = proofSnapshot.preferences[media]
            let states = downloadSummary.chapterStates(for: media)
            // Facts left nil by a decode against another digest are a miss once the proof names these same bytes.
            guard let catalog = catalogCache[media], catalog.payload == item.rawPayload,
                  !(catalog.facts == nil && catalog.payloadSHA256 == proof.payloadSHA256) else {
                pending.append(LibraryCatalogPreparation(
                    media: media,
                    kind: media.mediaKind,
                    payload: item.rawPayload,
                    expectedSHA256: proof.payloadSHA256
                ))
                continue
            }
            let inputs = ProofInputs(
                proof: proof,
                preference: preference,
                payloadSHA256: catalog.payloadSHA256,
                states: states
            )
            let result: LibraryEntireSeriesProof
            if let memo = proofMemo[media], memo.inputs == inputs {
                result = memo.proof
            } else {
                result = LibraryOfflineFacetEvaluator.entireSeriesProof(
                    kind: media.mediaKind,
                    proof: proof,
                    preference: preference,
                    catalog: catalog,
                    states: states,
                    now: now
                )
                proofMemo[media] = ProofMemo(inputs: inputs, proof: result)
            }
            if case .proven(let until) = result, now <= until {
                proven[media] = until
            }
        }
        publishEntireSeriesProofs(proven)
        scheduleExpiry(earliest: proven.values.min(), now: now)

        if pending.isEmpty {
            cancelPreparation()
        } else if prepareTask == nil || pending != preparingRequests {
            startPreparing(pending)
        }
    }

    private func publishEntireSeriesProofs(_ proofs: [MediaIdentity: Date]) {
        if entireSeriesProofs != proofs { entireSeriesProofs = proofs }
    }

    /// Decodes the payloads the entire-series filter cannot judge yet, off the main actor. A newer request supersedes
    /// this one, and only the current request may apply its result.
    private func startPreparing(_ requests: [LibraryCatalogPreparation]) {
        prepareTask?.cancel()
        prepareGeneration &+= 1
        let generation = prepareGeneration
        activePreparation = generation
        preparingRequests = requests
        isPreparingOfflineFacet = true
        let prepare = prepareCatalogs
        let preparationConsumed = preparationConsumed
        prepareTask = Task { @MainActor [weak self] in
            let prepared = await prepare(requests)
            guard let self, generation == self.activePreparation else {
                await preparationConsumed(generation)
                return
            }
            self.prepareTask = nil
            self.activePreparation = nil
            self.preparingRequests = []
            self.isPreparingOfflineFacet = false
            guard !Task.isCancelled, self.offlineFacet == .entireKnownSeries else {
                await preparationConsumed(generation)
                return
            }
            self.catalogCache.merge(prepared) { _, decoded in decoded }
            self.recomputeOfflineProofs()
            await preparationConsumed(generation)
        }
    }

    /// Stops a decode in flight. Its late result is dropped by generation, so nothing it held is published.
    private func cancelPreparation() {
        prepareTask?.cancel()
        prepareTask = nil
        preparingRequests = []
        activePreparation = nil
        if isPreparingOfflineFacet { isPreparingOfflineFacet = false }
    }

    /// Wakes the Library when the earliest proof lapses, so the series leaves the filter with no other change.
    /// Correctness does not depend on it: membership is checked against the clock on every read.
    private func scheduleExpiry(earliest: Date?, now: Date) {
        expiryTask?.cancel()
        expiryTask = nil
        guard let earliest else { return }
        // A millisecond past `until`: at exactly `until` the proof still holds, so waking then would wake again at once.
        // Capped at the freshness window, so one sleep never asks for more than the window it is waiting out.
        let delay = min(max(earliest.timeIntervalSince(now), 0) + 0.001, SeriesOfflineCoverage.freshnessWindow)
        expiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.expiryTask = nil
            self.recomputeOfflineProofs()
        }
    }

    var updateProgressCurrent: Int { updateSnapshot.current }
    var updateProgressTotal: Int { updateSnapshot.total }
    var isRefreshing: Bool { updateSnapshot.isRefreshing }
    var updateFailures: [LibraryUpdateFailure] {
        updateSnapshot.sourceFailures.sorted { $0.pluginID < $1.pluginID }
    }
    var hasItems: Bool { !snapshot.items.isEmpty }

    func isPluginInstalled(for item: LibraryItem) -> Bool {
        installedPluginIDs.contains(item.pluginId)
    }

    func badgeCount(for item: LibraryItem) -> Int {
        updateSnapshot.badgeCount(for: mediaIdentity(for: item))
    }

    /// Keeps the cover a card displayed, so the card can show it again without the network.
    func coverLoaded(for item: LibraryItem, image: UIImage) {
        guard let coverUrl = item.coverUrl else { return }
        dependencies.coverThumbnails.capture(itemID: item.id, coverUrl: coverUrl, image: image)
    }

    /// The durable cover of a card whose cover could not be loaded from the network cache. It is used only
    /// while it was captured for the card's current cover address.
    func durableCover(for item: LibraryItem) async -> UIImage? {
        guard let coverUrl = item.coverUrl else { return nil }
        return await dependencies.coverThumbnails.thumbnail(itemID: item.id, coverUrl: coverUrl)?.image
    }

    func selectCategory(_ categoryID: String?) {
        guard categoryID == nil || snapshot.categories.contains(where: { $0.id == categoryID }) else {
            return
        }
        guard selectedCategoryID != categoryID else { return }
        selectedCategoryID = categoryID
        presentDiscordIfNeeded()
    }

    func toggleEditing() {
        guard hasItems else {
            isEditing = false
            return
        }
        isEditing.toggle()
    }

    func presentCategoryAssignment(for itemID: String) {
        guard snapshot.items.contains(where: { $0.id == itemID }) else { return }
        categoryAssignmentItemID = itemID
    }

    func dismissCategoryAssignment() {
        categoryAssignmentItemID = nil
    }

    func browseDiscover() {
        tabRouter.showDiscover()
    }

    func toggleLayout() {
        let requested: LibraryLayoutStyle = layoutStyle == .sectioned ? .tabbed : .sectioned
        intendedLayoutStyle = requested
        layoutStyle = requested
        guard layoutTask == nil else { return }
        startLayoutPersistence(requested)
    }

    private func startLayoutPersistence(_ requested: LibraryLayoutStyle) {
        let operationID = UUID()
        layoutOperationID = operationID
        logStarted(kind: .preferenceWrite, operationID: operationID)
        let layout = dependencies.layout
        layoutTask = Task { @MainActor [weak self, layout] in
            do {
                try await layout.persistLibraryLayoutStyle(requested.rawValue)
                self?.publishLayoutCompletion(
                    operationID: operationID,
                    requested: requested,
                    succeeded: true
                )
            } catch {
                self?.publishLayoutCompletion(
                    operationID: operationID,
                    requested: requested,
                    succeeded: false
                )
            }
        }
    }

    /// Asks the user to confirm removing a series. Whether it holds downloads is read now, so the dialog and
    /// the removal agree on what the user was shown.
    func requestRemoval(_ item: LibraryItem) {
        guard removalOperationIDs[item.id] == nil, contains(item) else { return }
        let media = item.mediaIdentity
        pendingRemoval = LibraryRemovalRequest(
            item: item,
            hasDownloads: downloadSummary.mediaWithDownloads.contains(media),
            savedChapterCount: downloadSummary.savedCount(for: media)
        )
    }

    func cancelRemoval() {
        pendingRemoval = nil
    }

    /// Removes the series the confirmation dialog presented. The dialog may already have reset
    /// `pendingRemoval` while dismissing, so the request comes from the dialog, and `remove` re-checks that
    /// the series is still in the library. `includingDownloads` also deletes its downloads, when the dialog
    /// showed that it had any.
    func confirmRemoval(_ request: LibraryRemovalRequest, includingDownloads: Bool) {
        if pendingRemoval == request { pendingRemoval = nil }
        remove(request.item, includingDownloads: includingDownloads && request.hasDownloads)
    }

    /// Saved chapters on a card. Zero hides the count, including when there is no offline store.
    func savedCount(for item: LibraryItem) -> Int {
        downloadSummary.savedCount(for: item.mediaIdentity)
    }

    private func contains(_ item: LibraryItem) -> Bool {
        snapshot.items.contains { $0.id == item.id && $0.pluginId == item.pluginId }
    }

    private enum RemovalResult {
        case removed
        case removedButDownloadsRemain
        case libraryFailed
    }

    /// The Library removal commits first. Only when it has, are the downloads deleted, so a Library removal
    /// that fails deletes nothing. A download deletion that fails leaves the series removed from the Library,
    /// and says so.
    private func remove(_ item: LibraryItem, includingDownloads: Bool) {
        guard removalOperationIDs[item.id] == nil, contains(item) else { return }

        let operationID = UUID()
        removalOperationIDs[item.id] = operationID
        removingItemIDs.insert(item.id)
        logStarted(kind: .libraryMutation, operationID: operationID)
        let library = dependencies.library
        let downloads = dependencies.downloads
        removalTasks[item.id] = Task { @MainActor [weak self, library, downloads] in
            var result = RemovalResult.removed
            do {
                try await library.removeItem(itemID: item.id, pluginID: item.pluginId, mediaKind: item.effectiveType)
                if includingDownloads {
                    do {
                        try await downloads.deleteDownloads(of: item.mediaIdentity)
                    } catch {
                        result = .removedButDownloadsRemain
                    }
                }
            } catch {
                result = .libraryFailed
            }
            self?.publishRemovalCompletion(itemID: item.id, operationID: operationID, result: result)
        }
    }

    func itemSelected(_ item: LibraryItem) {
        guard !isEditing else { return }
        let media = mediaIdentity(for: item)
        guard updateSnapshot.badgeCount(for: media) > 0,
              badgeOperationIDs[media] == nil else { return }

        let operationID = UUID()
        badgeOperationIDs[media] = operationID
        logStarted(kind: .libraryMutation, operationID: operationID)
        let updates = dependencies.updates
        badgeTasks[media] = Task { @MainActor [weak self, updates] in
            do {
                try await updates.clearLibraryBadge(for: media)
                self?.publishBadgeCompletion(
                    media: media,
                    operationID: operationID,
                    succeeded: true
                )
            } catch {
                self?.publishBadgeCompletion(
                    media: media,
                    operationID: operationID,
                    succeeded: false
                )
            }
        }
    }

    func requestUpdate() async {
        if let updateTask {
            await updateTask.value
            return
        }

        let operationID = UUID()
        updateOperationID = operationID
        logStarted(kind: .remoteUpdate, operationID: operationID)
        let updates = dependencies.updates
        let task = Task { @MainActor [weak self, updates] in
            do {
                try await updates.checkLibraryForUpdates()
                self?.publishUpdateCompletion(operationID: operationID, failure: nil)
            } catch {
                self?.publishUpdateCompletion(operationID: operationID, failure: error)
            }
        }
        updateTask = task
        await task.value
    }

    func beginExport() {
        guard exportTask == nil, !isGeneratingExport else { return }
        let operationID = UUID()
        exportOperationID = operationID
        isGeneratingExport = true
        exportPresentation = nil
        alert = nil
        logStarted(kind: .backupExport, operationID: operationID)
        let exportService = dependencies.export
        exportTask = Task { @MainActor [weak self, exportService] in
            do {
                let artifact = try await exportService.generateLibraryExport()
                self?.publishExportCompletion(
                    artifact,
                    operationID: operationID
                )
            } catch {
                self?.publishExportFailure(operationID: operationID)
            }
        }
    }

    func cancelExportGeneration() {
        guard let operationID = exportOperationID else { return }
        exportOperationID = nil
        exportTask?.cancel()
        exportTask = nil
        isGeneratingExport = false
        logFinished(
            kind: .backupExport,
            operationID: operationID,
            outcome: .cancelled
        )
    }

    func dismissExportPresentation() {
        exportPresentation = nil
    }

    func exporterDidSucceed() {
        exportPresentation = nil
        // The file is saved and valid; the note says what the portable form could not carry.
        alert = preparedExportOmittedRows > 0 ? .exportOmittedRows(preparedExportOmittedRows) : nil
        preparedExportOmittedRows = 0
    }

    func exporterDidFail() {
        exportPresentation = nil
        preparedExportOmittedRows = 0
        alert = .exporterFailed
    }

    func dismissAlert() {
        alert = nil
    }

    func appear() {
        guard !isVisible else { return }
        isVisible = true
        hasPresentedDiscord = false
        presentDiscordIfNeeded()
        recomputeOfflineProofs()
    }

    func disappear() {
        // The existing Library screen does not clear Discord presence on disappear.
        isVisible = false
    }

    private func mediaIdentity(for item: LibraryItem) -> MediaIdentity {
        item.mediaIdentity
    }

    private static func layoutStyle(from rawValue: Int) -> LibraryLayoutStyle {
        LibraryLayoutStyle(rawValue: rawValue) ?? .sectioned
    }

    private func applyLibrarySnapshot(_ newSnapshot: LibraryRootSnapshot) {
        let oldCategoryName = selectedCategoryName
        let removedItemIDs = Set(snapshot.items.map(\.id)).subtracting(newSnapshot.items.map(\.id))
        if !removedItemIDs.isEmpty { dependencies.coverThumbnails.forget(itemIDs: removedItemIDs) }
        snapshot = newSnapshot
        if let selectedCategoryID,
           !newSnapshot.categories.contains(where: { $0.id == selectedCategoryID }) {
            self.selectedCategoryID = nil
        }
        if isEditing && newSnapshot.items.isEmpty {
            isEditing = false
        }
        if categoryAssignmentItemID.map({ itemID in
            !newSnapshot.items.contains(where: { $0.id == itemID })
        }) == true {
            categoryAssignmentItemID = nil
        }
        if let pendingRemoval, !contains(pendingRemoval.item) {
            self.pendingRemoval = nil
        }
        if oldCategoryName != selectedCategoryName || selectedCategoryID == nil {
            presentDiscordIfNeeded()
        }
        recomputeOfflineProofs()
        scheduleSeriesProgressRefresh()
        recomputeContinueEntry()
    }

    /// Recounts every series' read progress after the Library, its payloads or its reads change. A newer request
    /// cancels the one in flight, so a stale count never publishes. The count runs on copies of what it needs and
    /// reaches the model only to publish, so a slow decode never keeps a dismissed Library alive.
    private func scheduleSeriesProgressRefresh() {
        seriesProgressTask?.cancel()
        let items = snapshot.items
        let cache = seriesReferenceCache
        let decoder = dependencies.payloadDecoder
        let readProgress = dependencies.readProgress
        seriesProgressTask = Task { @MainActor [weak self] in
            guard let counted = await Self.countSeriesProgress(
                items: items,
                cache: cache,
                decoder: decoder,
                readProgress: readProgress
            ), let self else { return }
            seriesReferenceCache = counted.cache
            if seriesProgress != counted.progress { seriesProgress = counted.progress }
        }
    }

    /// Each series' progress, reusing cached references while a payload is unchanged. Nil when cancelled.
    private static func countSeriesProgress(
        items: [LibraryItem],
        cache: [String: CachedSeriesReferences],
        decoder: any DeferredPluginPayloadDecoding,
        readProgress: any LibraryReadProgressServing
    ) async -> (cache: [String: CachedSeriesReferences], progress: [String: LibrarySeriesProgress])? {
        var nextCache: [String: CachedSeriesReferences] = [:]
        var nextProgress: [String: LibrarySeriesProgress] = [:]
        for item in items {
            guard !Task.isCancelled else { return nil }
            let references: [LibraryChapterReference]?
            if let cached = cache[item.id], cached.payload == item.rawPayload {
                references = cached.references
            } else {
                references = await chapterReferences(for: item, decoder: decoder)
            }
            nextCache[item.id] = CachedSeriesReferences(payload: item.rawPayload, references: references)
            let identity = item.mediaIdentity
            let progress = LibrarySeriesProgressCalculator.progress(references: references ?? []) { reference in
                readProgress.isRead(media: identity, chapterID: reference.key, chapterNumber: reference.chapterNumber)
            }
            if progress.isVisible { nextProgress[item.id] = progress }
            await Task.yield()
        }
        guard !Task.isCancelled else { return nil }
        return (nextCache, nextProgress)
    }

    /// Decodes one series' chapter references from its stored payload. A payload that fails to decode has none.
    private static func chapterReferences(
        for item: LibraryItem,
        decoder: any DeferredPluginPayloadDecoding
    ) async -> [LibraryChapterReference]? {
        guard let media = try? await decoder.decode(item) else { return nil }
        return LibraryChapterReference.references(in: media)
    }

    /// The Continue card resumes the series of History's latest read, when that series is in the Library.
    private func recomputeContinueEntry() {
        guard let record = LibraryContinueSelection.latestRecord(in: recentHistoryEntries),
              let resolved = dependencies.historyLookup.libraryItem(for: record),
              let item = snapshot.items.first(where: { $0.id == resolved.id }) else {
            continueEntry = nil
            return
        }
        continueEntry = LibraryContinueEntry(item: item, record: record)
    }

    private func applyAuthoritativeLayout(_ rawValue: Int) {
        authoritativeLayoutStyle = Self.layoutStyle(from: rawValue)
        if let intendedLayoutStyle {
            layoutStyle = intendedLayoutStyle
        } else {
            layoutStyle = authoritativeLayoutStyle
        }
    }

    private func publishLayoutCompletion(
        operationID: UUID,
        requested: LibraryLayoutStyle,
        succeeded: Bool
    ) {
        guard layoutOperationID == operationID else {
            logFinished(
                kind: .preferenceWrite,
                operationID: operationID,
                outcome: .ignoredStale
            )
            return
        }
        layoutOperationID = nil
        layoutTask = nil
        authoritativeLayoutStyle = Self.layoutStyle(
            from: dependencies.layout.storedLibraryLayoutStyle
        )
        if let intendedLayoutStyle, intendedLayoutStyle != requested {
            layoutStyle = intendedLayoutStyle
            logFinished(
                kind: .preferenceWrite,
                operationID: operationID,
                outcome: succeeded ? .succeeded : .failed(.persistence)
            )
            startLayoutPersistence(intendedLayoutStyle)
            return
        }
        intendedLayoutStyle = nil
        layoutStyle = authoritativeLayoutStyle
        if succeeded {
            logFinished(
                kind: .preferenceWrite,
                operationID: operationID,
                outcome: .succeeded
            )
        } else {
            messagePresenter.present(.layoutPersistenceFailed)
            logFinished(
                kind: .preferenceWrite,
                operationID: operationID,
                outcome: .failed(.persistence)
            )
        }
    }

    private func publishRemovalCompletion(
        itemID: String,
        operationID: UUID,
        result: RemovalResult
    ) {
        guard removalOperationIDs[itemID] == operationID else {
            logFinished(
                kind: .libraryMutation,
                operationID: operationID,
                outcome: .ignoredStale
            )
            return
        }
        removalOperationIDs[itemID] = nil
        removalTasks[itemID] = nil
        removingItemIDs.remove(itemID)
        switch result {
        case .removed:
            logFinished(kind: .libraryMutation, operationID: operationID, outcome: .succeeded)
        case .removedButDownloadsRemain:
            messagePresenter.present(.downloadsNotDeleted)
            logFinished(kind: .libraryMutation, operationID: operationID, outcome: .partiallySucceeded(.persistence))
        case .libraryFailed:
            messagePresenter.present(.itemRemovalFailed)
            logFinished(kind: .libraryMutation, operationID: operationID, outcome: .failed(.persistence))
        }
    }

    private func publishBadgeCompletion(
        media: MediaIdentity,
        operationID: UUID,
        succeeded: Bool
    ) {
        guard badgeOperationIDs[media] == operationID else { return }
        badgeOperationIDs[media] = nil
        badgeTasks[media] = nil
        logFinished(
            kind: .libraryMutation,
            operationID: operationID,
            outcome: succeeded ? .succeeded : .failed(.persistence)
        )
    }

    private func publishUpdateCompletion(operationID: UUID, failure: Error?) {
        guard updateOperationID == operationID else {
            logFinished(
                kind: .remoteUpdate,
                operationID: operationID,
                outcome: .ignoredStale
            )
            return
        }
        updateOperationID = nil
        updateTask = nil
        let outcome: PresentationEventOutcome
        switch failure {
        case nil:
            outcome = .succeeded
        case UpdateRunError.alreadyRunning?:
            // The running check already shows its progress banner.
            outcome = .cancelled
        case UpdateRunError.noSources?:
            messagePresenter.present(.noUpdateSources)
            outcome = .failed(.pluginUnavailable)
        default:
            messagePresenter.present(.updateFailed)
            outcome = .failed(.unknown)
        }
        logFinished(kind: .remoteUpdate, operationID: operationID, outcome: outcome)
    }

    private func publishExportCompletion(
        _ artifact: LibraryExportArtifact,
        operationID: UUID
    ) {
        guard exportOperationID == operationID else {
            logFinished(
                kind: .backupExport,
                operationID: operationID,
                outcome: .ignoredStale
            )
            return
        }
        exportOperationID = nil
        exportTask = nil
        isGeneratingExport = false
        preparedExportOmittedRows = artifact.omittedPluginSyncRows
        exportPresentation = LibraryExportPresentation(
            id: operationID,
            document: artifact.document,
            defaultFilename: artifact.defaultFilename
        )
        logFinished(
            kind: .backupExport,
            operationID: operationID,
            outcome: .succeeded
        )
    }

    private func publishExportFailure(operationID: UUID) {
        guard exportOperationID == operationID else {
            logFinished(
                kind: .backupExport,
                operationID: operationID,
                outcome: .ignoredStale
            )
            return
        }
        exportOperationID = nil
        exportTask = nil
        isGeneratingExport = false
        exportPresentation = nil
        alert = .exportGenerationFailed
        logFinished(
            kind: .backupExport,
            operationID: operationID,
            outcome: .failed(.persistence)
        )
    }

    private var selectedCategoryName: String? {
        snapshot.categories.first(where: { $0.id == selectedCategoryID })?.displayName
    }

    private func presentDiscordIfNeeded() {
        guard isVisible else { return }
        let categoryName = selectedCategoryName
        guard !hasPresentedDiscord || lastPresentedDiscordCategoryName != categoryName else {
            return
        }
        dependencies.discord.presentLibrary(categoryName: categoryName)
        lastPresentedDiscordCategoryName = categoryName
        hasPresentedDiscord = true
    }

    private func logStarted(kind: PresentationEventKind, operationID: UUID) {
        presentationLogger.log(
            .started(feature: .library, kind: kind, operationID: operationID)
        )
    }

    private func logFinished(
        kind: PresentationEventKind,
        operationID: UUID,
        outcome: PresentationEventOutcome
    ) {
        presentationLogger.log(
            .finished(
                feature: .library,
                kind: kind,
                operationID: operationID,
                outcome: outcome
            )
        )
    }
}
