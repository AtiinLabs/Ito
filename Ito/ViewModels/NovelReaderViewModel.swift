import Combine
import Foundation
import ito_runner

@MainActor
final class NovelReaderViewModel: ObservableObject {
    let pluginID: String
    /// The series being read: a novel, or a manga whose chapter is text.
    let entry: MediaEntry
    let imageSession: ReaderPageImageSession
    /// Loads a chapter with the form it is actually stored or served in.
    let chapterPreparer: any ReaderChapterPreparing
    /// What every renderer visit of this route shares: History, completion and position writes.
    let routeSession: ReaderRouteSession
    /// Identifies this renderer visit among the route's.
    let routeVisitID: UUID
    /// Stored copies and the route's source: where reading stops, and the downloaded copy to offer.
    let offline: ReaderOfflineContext

    /// Live, or built behind the visible reader for one handoff request.
    @Published private(set) var presentationMode: ReaderPresentationMode
    weak var handoffRouter: (any ReaderHandoffRouting)?
    /// The handoff request this reader was built for, kept after it goes live.
    var arrivalRequestID: UUID?
    /// The request of the first image the destination shows, for handing the route's lease over.
    var preparedImageKey: ReaderPageImageKey?
    /// Where a destination was asked to open, as a text offset, until its own layout reports a place.
    var arrivalOffset = 0
    /// Some block of the loaded chapter scrolled off the screen, so the reader was moved by the user and not by layout.
    var userScrolledSinceInstall = false

    @Published private(set) var currentChapter: Novel.Chapter
    @Published private(set) var loadedChapters: [NovelLoadedChapter] = [] {
        didSet {
            let ids = Set(loadedChapters.map(\.id))
            visibleBlocks = visibleBlocks.filter { ids.contains($0.chapterID) }
            visibleChapterEnds.formIntersection(ids)
        }
    }
    @Published private(set) var loadPhase: NovelReaderLoadPhase = .idle
    @Published private(set) var isLoadingNext = false
    /// The last next-chapter load failed; it waits for `retryNextChapter` instead of being
    /// started again by scrolling or page turns.
    @Published private(set) var appendFailed = false
    /// Whether the failed next-chapter load was refused because the source needs a sign-in on its website.
    @Published private(set) var appendNeedsSignIn = false
    /// Where the reader should open the loaded chapter; the view applies it once and consumes it.
    @Published private(set) var restoreAnchor: NovelReadingAnchor?

    @Published private(set) var fontSize: Double
    @Published private(set) var lineSpacing: Double
    @Published private(set) var fontFamily: NovelFont
    @Published private(set) var theme: NovelTheme
    @Published private(set) var isPaging: Bool
    @Published private(set) var prefetchChapters: Bool {
        // Without Seamless Reading nothing appends by itself, so a held-back append is dropped.
        didSet { if !prefetchChapters { appendWaitsForBoundary = false } }
    }

    let dependencies: PreparedNovelReaderDependencies
    let mediaIdentity: MediaIdentity
    /// Captured once per route; every chapter and both readers share it.
    var completionContext: PluginCompletionContext { routeSession.completionContext }

    private(set) var isActive = true
    var hasPresentedPresence = false
    private(set) var sessionID = UUID()
    private(set) var contentGeneration: UInt64 = 0
    /// Set when the route replaced this reader with the other one, not when it was closed.
    var handoffRetired = false
    /// The reader's view is mounted; a destination uses it to present itself once it goes live.
    var viewAppeared = false
    var effectGate = ReaderEffectGate()
    var handoffLatch: ReaderHandoffLatch?
    var transition: NovelTransitionSnapshot?
    /// What each loaded chapter's source choice pins, for as long as the chapter is in this window.
    var chapterResolvers: [ExactChapterKey: OfflineChapterSourceResolver] = [:]
    /// Neighbors found to be made for the other reader, with what was already loaded for them.
    var heldPayloads: [ExactChapterKey: ReaderPreparedChapter] = [:]

    private var mainLoadTask: Task<Void, Never>?
    private var mainLoadOperationID: UUID?
    // The group-switch consent extension in its own file ends an append, so these setters stay internal.
    var appendTask: Task<Void, Never>?
    var appendOperationID: UUID?
    private var appendPrefetchEpoch: NetworkPrefetchEpoch?
    private var networkSubscription: AnyCancellable?
    /// The last append was refused only because the next chapter is not downloaded and cannot be fetched.
    private var appendWaitsForBoundary = false
    var effectTasks: [UUID: Task<Void, Never>] = [:]
    /// Continuous-mode blocks on screen; the topmost one is where the reader is.
    private var visibleBlocks: Set<NovelBlockReference> = []
    /// The last place reported in either mode, reopened after switching between them.
    private(set) var lastPosition: NovelReadingAnchor?
    /// Chapters whose end marker is on screen: the reader is at their end.
    private var visibleChapterEnds: Set<UUID> = []
    var lastSavedOffset: (chapterKey: String, offset: Int)?
    private var settingsWriteTasks: [UUID: Task<Void, Never>] = [:]
    private var settingsWriteTailTasks: [NovelReaderSettingKind: Task<Void, Never>] = [:]
    private var settingsWriteOperationIDs: [NovelReaderSettingKind: UUID] = [:]
    private var settingsWriteGenerations: [NovelReaderSettingKind: UInt64] = [:]
    private var settingsCancellable: AnyCancellable?
    private var finalizedLogOperations: Set<UUID> = []
#if DEBUG
    private var testingOperationTasks: [UUID: Task<Void, Never>] = [:]
#endif

    nonisolated deinit {}

    @Published private(set) var groupSwitchConsent: ReaderGroupSwitchConsent<Novel.Chapter>?
    var askBeforeSwitchingGroups: Bool { dependencies.settings.askBeforeSwitchingGroups }

    init(
        chapterPreparer: any ReaderChapterPreparing,
        routeSession: ReaderRouteSession,
        routeVisitID: UUID,
        presentationMode: ReaderPresentationMode,
        pluginID: String,
        entry: MediaEntry,
        initialChapter: Novel.Chapter,
        dependencies: PreparedNovelReaderDependencies,
        offline: ReaderOfflineContext
    ) {
        self.chapterPreparer = chapterPreparer
        self.routeSession = routeSession
        self.routeVisitID = routeVisitID
        self.presentationMode = presentationMode
        if case .staged(let requestID, _) = presentationMode { arrivalRequestID = requestID }
        imageSession = dependencies.makeImageSession(pluginID)
        self.pluginID = pluginID
        self.entry = entry
        self.offline = offline
        currentChapter = entry.chapters?.first { $0.key == initialChapter.key } ?? initialChapter
        self.dependencies = dependencies
        mediaIdentity = MediaIdentity(pluginId: pluginID, canonicalMediaId: entry.key, mediaKind: entry.kind)

        let settings = dependencies.settings.novelReaderSettings
        fontSize = settings.fontSize
        lineSpacing = settings.lineSpacing
        fontFamily = NovelFont(rawValue: settings.fontFamily.rawValue) ?? .system
        theme = NovelTheme(rawValue: settings.theme.rawValue) ?? .system
        isPaging = settings.isPaging
        prefetchChapters = settings.prefetchChapters

        settingsCancellable = dependencies.settings.novelReaderSettingsUpdates
            .sink { [weak self] settings in
                guard let self, self.isActive else { return }
                self.applySettings(settings)
            }
        networkSubscription = dependencies.settings.novelReaderNetworkChanges.sink { @Sendable [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.objectWillChange.send()
                guard self.appendPrefetchEpoch != nil, !self.speculativeAppendAdmitted,
                      let operationID = self.appendOperationID else { return }
                let task = self.appendTask
                self.finishAppend(operationID: operationID, outcome: .ignoredStale)
                task?.cancel()
            }
        }
        // A download finishing or the network changing moves a boundary: the prompts follow.
        offline.observe { [weak self] in self?.offlineAvailabilityChanged() }
        offline.bind(downloadedCopy: self)
    }

    /// An effective restriction must still leave an explicit interactive continuation available.
    var showsManualNextChapter: Bool {
        !prefetchChapters || !dependencies.settings.novelReaderAllowsSpeculativePrefetch
    }

    private var speculativeAppendAdmitted: Bool {
        guard let appendPrefetchEpoch else { return true }
        return prefetchChapters && dependencies.settings.novelReaderAllowsSpeculativePrefetch
            && appendPrefetchEpoch == dependencies.settings.novelReaderPrefetchEpoch
    }

    var nextChapter: Novel.Chapter? {
        boundaryAfter(currentChapter).chapter
    }

    var previousChapter: Novel.Chapter? {
        boundaryBefore(currentChapter).chapter
    }

    // MARK: - Presentation lifecycle

    func start() {
        guard isActive, presentationMode.isLive else { return }
        switch loadPhase {
        case .content, .failure:
            return
        case .loading:
            if mainLoadOperationID != nil { return }
        case .idle:
            break
        }
        beginMainLoad(for: currentChapter)
    }

    func appear() {
        viewAppeared = true
        // A destination built behind the visible reader only records that it is mounted.
        guard presentationMode.isLive, !handoffRetired else { return }
        let shouldRestartLoad = !isActive && loadPhase == .loading
        if !isActive {
            isActive = true
            sessionID = UUID()
            effectGate = ReaderEffectGate()
            applySettings(dependencies.settings.novelReaderSettings)
        }
        hasPresentedPresence = true
        presentPresence(for: currentChapter, resetTimer: true)
        if shouldRestartLoad {
            beginMainLoad(for: currentChapter)
        }
        resumeHeldAppend()
    }

    func disappear() {
        guard presentationMode.isLive else {
            discardPreparedPresentation()
            return
        }
        guard isActive else { return }
        isActive = false
        viewAppeared = false
        imageSession.deactivate()
        hasPresentedPresence = false
        sessionID = UUID()
        groupSwitchConsent = nil
        contentGeneration &+= 1
        cancelContentOperations(finishingAs: .cancelled)

        // The local read mark is durable progress and must finish even if the reader closes
        // right after the end, so effect tasks are not cancelled; their tracker step needs the gate open,
        // which a reader that is closed (not one handing off to the other) shuts.
        if !handoffRetired { effectGate.isOpen = false }
        for operationID in effectTasks.keys {
            logFinishedOnce(
                kind: .chapterEffects,
                operationID: operationID,
                outcome: .cancelled
            )
        }
        effectTasks.removeAll()
        for (operationID, task) in settingsWriteTasks {
            task.cancel()
            logFinishedOnce(
                kind: .preferenceWrite,
                operationID: operationID,
                outcome: .cancelled
            )
        }
        settingsWriteTasks.removeAll()
        settingsWriteTailTasks.removeAll()
        settingsWriteOperationIDs.removeAll()
        dependencies.presence.clearNovelReaderPresence()
    }

    // MARK: - Chapter navigation

    /// Stop at the immediate neighbor when it uses the other reader.
    func chapterAfter(_ chapter: Novel.Chapter) -> Novel.Chapter? {
        ReaderChapterOrdering.boundary(after: chapter, in: entry.chapters)
            .requiringGroupConsent(from: chapter, enabled: askBeforeSwitchingGroups).chapter.flatMap(textChapter)
    }

    func chapterBefore(_ chapter: Novel.Chapter) -> Novel.Chapter? {
        ReaderChapterOrdering.boundary(before: chapter, in: entry.chapters)
            .requiringGroupConsent(from: chapter, enabled: askBeforeSwitchingGroups).chapter.flatMap(textChapter)
    }

    /// What follows `chapter` for this reader: a chapter it can open, or why it stops. With the
    /// continuation setting on, another group's upload is a consent boundary, not an open chapter.
    func boundaryAfter(_ chapter: Novel.Chapter) -> ReaderChapterBoundary<Novel.Chapter> {
        offline.resolving(ReaderChapterOrdering.boundary(after: chapter, in: entry.chapters), opensHere: { opensHere($0) })
            .requiringGroupConsent(from: chapter, enabled: askBeforeSwitchingGroups)
    }

    func boundaryBefore(_ chapter: Novel.Chapter) -> ReaderChapterBoundary<Novel.Chapter> {
        offline.resolving(ReaderChapterOrdering.boundary(before: chapter, in: entry.chapters), opensHere: { opensHere($0) })
            .requiringGroupConsent(from: chapter, enabled: askBeforeSwitchingGroups)
    }

    /// Whether the chapter reads in this reader: declared as text, and not found to be saved as pages.
    func opensHere(_ chapter: Novel.Chapter) -> Bool {
        textChapter(chapter) != nil && heldPayloads[ExactChapterKey(chapter.key)] == nil
    }

    private func textChapter(_ chapter: Novel.Chapter) -> Novel.Chapter? {
        entry.contentKind(of: chapter) == .text ? chapter : nil
    }

    func goToNextChapter() {
        if boundaryAfter(currentChapter).isHandoff {
            requestHandoff(direction: .next, position: .resume, trigger: .chapterControl, atLoadedEdge: false)
            return
        }
        if boundaryAfter(currentChapter).needsGroupConsent {
            requestGroupSwitch(.next)
            return
        }
        guard let nextChapter else { return }
        goToChapter(nextChapter, direction: .next)
    }

    var continuationSettingsTask: Task<Void, Never>?

    func setGroupSwitchConsent(_ consent: ReaderGroupSwitchConsent<Novel.Chapter>?) { groupSwitchConsent = consent }

    /// Drops what is loaded past the first change of group after the current chapter.
    func dropLoadedChaptersAcrossGroupBoundary() {
        guard let index = loadedChapters.firstIndex(where: { $0.chapter.key == currentChapter.key }),
              let boundary = loadedChapters.indices.dropFirst(index + 1).first(where: {
                  !ReaderContinuationGroup(loadedChapters[$0 - 1].chapter).matches(ReaderContinuationGroup(loadedChapters[$0].chapter))
              }) else { return }
        loadedChapters.removeSubrange(boundary...)
    }

    func goToPreviousChapter() {
        if boundaryBefore(currentChapter).isHandoff {
            requestHandoff(direction: .previous, position: .resume, trigger: .chapterControl, atLoadedEdge: false)
            return
        }
        if boundaryBefore(currentChapter).needsGroupConsent {
            requestGroupSwitch(.previous)
            return
        }
        guard let previousChapter else { return }
        goToChapter(previousChapter, direction: .previous)
    }

    func goToChapter(
        _ chapter: Novel.Chapter,
        direction: ReaderHandoffDirection = .next,
        trigger: ReaderHandoffTrigger = .chapterControl,
        approved: Bool = false,
        target: ReaderHandoffTarget = .adjacent
    ) {
        appendWaitsForBoundary = false
        let chapter = entry.chapters?.first { $0.key.utf8.elementsEqual(chapter.key.utf8) } ?? chapter
        guard isActive, presentationMode.isLive, !chapter.isPaywalled else { return }
        // What the reader holds now, until the chapter proves to be made for this reader.
        beginTransitionSnapshot(direction: direction, trigger: trigger, approved: approved, target: target)
        endHandoffCrossing()
        changeCurrentChapter(to: chapter)
        loadedChapters = []
        restoreAnchor = nil
        loadPhase = .loading
        invalidateContentOperations()
        beginMainLoad(for: chapter)
    }

    /// Where the reader is: a place its view has yet to apply, else the last place the view reported.
    var currentReadingAnchor: NovelReadingAnchor? {
        let ids = Set(loadedChapters.map(\.id))
        if let restoreAnchor, ids.contains(restoreAnchor.chapterID) { return restoreAnchor }
        return lastPosition.flatMap { ids.contains($0.chapterID) ? $0 : nil }
    }

    /// Puts the chapter a transition was leaving back on screen, at the place the reader really was. The
    /// place is applied as an anchor, so the view lands there and does not report the top of the chapter.
    func restoreTransition(_ snapshot: NovelTransitionSnapshot) {
        currentChapter = snapshot.chapter
        loadedChapters = snapshot.loadedChapters
        restoreAnchor = snapshot.restoreAnchor
        userScrolledSinceInstall = false
        loadPhase = snapshot.loadPhase
    }

    /// The route made this reader live, or built it behind the visible one; only the route decides.
    func setPresentationMode(_ mode: ReaderPresentationMode) { presentationMode = mode }

    /// The chapter is made for the other reader and no route can take it.
    func failDivertedLoad() {
        loadPhase = .failure(ReaderRouteError.otherReader.localizedDescription, needsSignIn: false)
    }

    /// Drops a destination that was never shown: its own work and images end, and nothing of the visible
    /// reader (presence included) is touched.
    func discardPreparedPresentation() {
        guard !presentationMode.isLive else { return }
        isActive = false
        invalidateContentOperations()
        imageSession.deactivate()
    }

    func retry() {
        appendWaitsForBoundary = false
        guard isActive, case .failure = loadPhase else { return }
        loadedChapters = []
        restoreAnchor = nil
        loadPhase = .loading
        invalidateContentOperations()
        beginMainLoad(for: currentChapter)
    }

    /// Whether the chapter that failed was opened to read online this time and has a downloaded copy to
    /// read instead.
    var canReadDownloadedCopy: Bool {
        guard case .failure = loadPhase else { return false }
        return offline.canReadDownloadedCopy(chapterKey: currentChapter.key)
    }

    /// Opens the failed chapter local-first, as if it had been opened without the online choice.
    func readDownloadedCopy() {
        guard isActive, canReadDownloadedCopy else { return }
        offline.readDownloadedCopy(chapterKey: currentChapter.key)
        retry()
    }

    /// A download finishing or the network changing moves a boundary: the prompts follow, and an append
    /// that was held back at the end now goes ahead.
    private func offlineAvailabilityChanged() {
        objectWillChange.send()
        resumeHeldAppend()
    }

    /// Appends the chapter a held-back append was waiting for, once it can be opened. An inactive reader
    /// keeps the flag for `appear()`; `loadNextChapter` clears it itself when it goes ahead.
    private func resumeHeldAppend() {
        guard appendWaitsForBoundary,
              prefetchChapters,
              let last = loadedChapters.last,
              boundaryAfter(last.chapter).chapter != nil else { return }
        loadNextChapter(trigger: .seamless)
    }

    func continuousChapterTitleAppeared(_ loadedChapter: NovelLoadedChapter) {
        guard isActive, !isPaging,
              loadedChapters.contains(where: {
                  $0.id == loadedChapter.id
                      && NovelChapterToken($0.chapter) == NovelChapterToken(loadedChapter.chapter)
              }) else { return }
        visibleBlocks.insert(
            NovelBlockReference(chapterID: loadedChapter.id, index: NovelBlockReference.titleIndex)
        )
        updateContinuousPosition()
    }

    func continuousChapterTitleDisappeared(_ loadedChapter: NovelLoadedChapter) {
        guard isActive, !isPaging,
              visibleBlocks.remove(
                  NovelBlockReference(chapterID: loadedChapter.id, index: NovelBlockReference.titleIndex)
              ) != nil
        else { return }
        updateContinuousPosition()
    }

    /// Makes the chapter of the topmost visible block current and saves that place. Scrolling
    /// up into an earlier chapter moves back to it, not only reaching a chapter's title.
    private func updateContinuousPosition() {
        let ranked = visibleBlocks.compactMap { block -> (rank: Int, block: NovelBlockReference)? in
            guard let position = loadedChapters.firstIndex(where: { $0.id == block.chapterID }) else {
                return nil
            }
            return (position, block)
        }
        guard let top = ranked.min(by: {
            ($0.rank, $0.block.index) < ($1.rank, $1.block.index)
        }) else { return }
        let loaded = loadedChapters[top.rank]
        if loaded.chapter.key != currentChapter.key {
            changeCurrentChapter(to: loaded.chapter)
            chapterOpened(loaded.chapter)
        }
        // While the chapter's end is still on screen the reader is at its end, even once the
        // paragraph above has scrolled off the top; saving that paragraph would undo "finished".
        let reachedEnd = visibleChapterEnds.contains(loaded.id)
        let offset = top.block.index == NovelBlockReference.titleIndex
            ? 0
            : NovelTextOffsets.blockStarts(loaded.pages)[top.block.index]
        readingPositionChanged(chapterID: loaded.id, offset: offset, reachedEnd: reachedEnd)
    }

    func pagedChapterChanged(_ chapter: Novel.Chapter) {
        guard isActive,
              loadedChapters.contains(where: {
                  NovelChapterToken($0.chapter) == NovelChapterToken(chapter)
              }),
              currentChapter.key != chapter.key else { return }
        changeCurrentChapter(to: chapter)
        chapterOpened(chapter)
    }

    /// The reader moved to `offset` in a loaded chapter. Saves it, and marks the chapter read
    /// when the end was reached.
    func readingPositionChanged(chapterID: UUID, offset: Int, reachedEnd: Bool) {
        guard isActive,
              let loaded = loadedChapters.first(where: { $0.id == chapterID }) else { return }
        let bodyLength = NovelTextOffsets.bodyLength(loaded.pages)
        let position = reachedEnd ? bodyLength : min(max(0, offset), bodyLength)
        lastPosition = NovelReadingAnchor(chapterID: chapterID, offset: position)
        saveOffset(position, in: loaded.chapter)
        if reachedEnd {
            markChapterFinished(loaded.chapter)
        }
    }

    func consumeRestoreAnchor(_ anchor: NovelReadingAnchor) {
        guard restoreAnchor == anchor else { return }
        restoreAnchor = nil
    }

    private func changeCurrentChapter(to chapter: Novel.Chapter) {
        let changedKey = currentChapter.key != chapter.key
        groupSwitchConsent = nil
        currentChapter = chapter
        if changedKey, isActive, hasPresentedPresence {
            presentPresence(for: chapter, resetTimer: false)
        }
    }

    // MARK: - Main chapter load

    private func beginMainLoad(for chapter: Novel.Chapter) {
        guard isActive, presentationMode.isLive, !chapter.isPaywalled else { return }
        let token = NovelChapterToken(chapter)
        if mainLoadOperationID != nil,
           token == NovelChapterToken(currentChapter) {
            return
        }

        let operationID = UUID()
        let session = sessionID
        let generation = contentGeneration
        let preparer = chapterPreparer
        let entry = entry
        mainLoadOperationID = operationID
        loadPhase = .loading
        logStarted(kind: .remoteLoad, operationID: operationID)
        let operation = PluginNetworkOperation(purpose: .foregroundReading, operationID: operationID)

        let task = Task { @MainActor [weak self, preparer, entry] in
            defer { self?.finishTestingOperation(operationID) }
            do {
                let prepared = try await preparer.prepareChapter(entry: entry, chapter: chapter, operation: operation)
                self?.completeMainLoad(
                    prepared,
                    chapter: chapter,
                    token: token,
                    operationID: operationID,
                    session: session,
                    generation: generation
                )
            } catch {
                self?.failMainLoad(
                    error,
                    token: token,
                    operationID: operationID,
                    session: session,
                    generation: generation
                )
            }
        }
        mainLoadTask = task
        retainTestingOperation(task, operationID: operationID)
    }

    private func completeMainLoad(
        _ prepared: ReaderPreparedChapter,
        chapter: Novel.Chapter,
        token: NovelChapterToken,
        operationID: UUID,
        session: UUID,
        generation: UInt64
    ) {
        guard isCurrentMainLoad(
            token: token,
            operationID: operationID,
            session: session,
            generation: generation
        ) else {
            logFinishedOnce(
                kind: .remoteLoad,
                operationID: operationID,
                outcome: .ignoredStale
            )
            return
        }

        mainLoadTask = nil
        mainLoadOperationID = nil
        guard prepared.format == .text else {
            // Made for the other reader: this one is put back as it was and the route takes over.
            logFinishedOnce(kind: .remoteLoad, operationID: operationID, outcome: .succeeded)
            if transition != nil {
                divertTransition(prepared)
            } else {
                divertOpening(prepared)
            }
            return
        }
        transition = nil
        retain(prepared)
        installMainChapter(prepared.pages, chapter: chapter, position: .resume)
        logFinishedOnce(kind: .remoteLoad, operationID: operationID, outcome: .succeeded)
        chapterOpened(chapter)
    }

    /// Publishes a loaded chapter at the native position `position` names.
    func installMainChapter(_ pages: [Page], chapter: Novel.Chapter, position: ReaderEntryPosition) {
        let loaded = NovelLoadedChapter(chapter: chapter, pages: pages)
        loadedChapters = [loaded]
        userScrolledSinceInstall = false
        switch position {
        case .start: restoreAnchor = nil
        case .end: restoreAnchor = NovelReadingAnchor(chapterID: loaded.id, offset: NovelTextOffsets.bodyLength(pages))
        case .resume: restoreAnchor = savedAnchor(for: loaded)
        }
        loadPhase = .content
    }

    /// Where the reader stopped in `loaded` last time, unless it was finished.
    private func savedAnchor(for loaded: NovelLoadedChapter) -> NovelReadingAnchor? {
        guard let saved = dependencies.progress.savedNovelOffset(
            media: mediaIdentity,
            chapterID: loaded.chapter.key
        ), saved > 0, saved < NovelTextOffsets.bodyLength(loaded.pages) else { return nil }
        return NovelReadingAnchor(chapterID: loaded.id, offset: saved)
    }

    private func failMainLoad(
        _ error: any Error,
        token: NovelChapterToken,
        operationID: UUID,
        session: UUID,
        generation: UInt64
    ) {
        guard isCurrentMainLoad(
            token: token,
            operationID: operationID,
            session: session,
            generation: generation
        ) else {
            logFinishedOnce(
                kind: .remoteLoad,
                operationID: operationID,
                outcome: .ignoredStale
            )
            return
        }
        mainLoadTask = nil
        mainLoadOperationID = nil
        transition = nil
        loadPhase = .failure(error.localizedDescription, needsSignIn: (error as? PluginCallError)?.kind == .needsLogin)
        let outcome: PresentationEventOutcome = error is CancellationError
            ? .cancelled
            : .failed(.pluginExecution)
        logFinishedOnce(kind: .remoteLoad, operationID: operationID, outcome: outcome)
    }

    private func isCurrentMainLoad(
        token: NovelChapterToken,
        operationID: UUID,
        session: UUID,
        generation: UInt64
    ) -> Bool {
        isActive
            && sessionID == session
            && contentGeneration == generation
            && mainLoadOperationID == operationID
            && NovelChapterToken(currentChapter) == token
            && !Task.isCancelled
    }

    // MARK: - Next-chapter append and automatic prefetch

    func continuousPageAppeared(chapterID: UUID, pageIndex: Int) {
        guard isActive, !isPaging,
              let loaded = loadedChapters.first(where: { $0.id == chapterID }),
              loaded.pages.indices.contains(pageIndex) else { return }
        visibleBlocks.insert(NovelBlockReference(chapterID: chapterID, index: pageIndex))
        updateContinuousPosition()
        guard prefetchChapters,
              let last = loadedChapters.last,
              last.id == chapterID,
              pageIndex >= last.pages.count - 5 else { return }
        loadNextChapter(trigger: .seamless)
    }

    func continuousPageDisappeared(chapterID: UUID, pageIndex: Int) {
        guard isActive, !isPaging,
              visibleBlocks.remove(NovelBlockReference(chapterID: chapterID, index: pageIndex)) != nil
        else { return }
        if restoreAnchor == nil, presentationMode.isLive { userScrolledSinceInstall = true }
        updateContinuousPosition()
    }

    /// The marker after a chapter's last block scrolled into view: the chapter was read to the end.
    func continuousChapterEndAppeared(chapterID: UUID) {
        guard !isPaging else { return }
        visibleChapterEnds.insert(chapterID)
        readingPositionChanged(chapterID: chapterID, offset: .max, reachedEnd: true)
    }

    func continuousChapterEndDisappeared(chapterID: UUID) {
        visibleChapterEnds.remove(chapterID)
    }

    /// Loads the next chapter again after `appendFailed`.
    func retryNextChapter() {
        guard appendFailed else { return }
        appendFailed = false
        appendNeedsSignIn = false
        loadNextChapter(trigger: .reader)
    }

    /// Why the next chapter loads: the reader asked for it, or seamless reading prefetches it.
    enum NextChapterTrigger: Equatable {
        case reader
        case seamless
    }

    func loadNextChapter(trigger: NextChapterTrigger) {
        guard trigger != .seamless || !showsManualNextChapter else { return }
        guard isActive,
              presentationMode.isLive,
              appendOperationID == nil,
              !isLoadingNext,
              !appendFailed,
              let last = loadedChapters.last else { return }
        let boundary = boundaryAfter(last.chapter)
        if boundary.needsGroupConsent, trigger == .reader {
            requestGroupSwitch(.next, atLoadedEdge: true)
        }
        if case .notAvailableOffline = boundary {
            // Shown instead of an append that would fail; it goes ahead if the chapter becomes available.
            appendWaitsForBoundary = true
        }
        guard let next = boundary.chapter,
              !next.isPaywalled,
              // Never append a chapter twice; ordering must not loop back to a loaded one.
              !loadedChapters.contains(where: { $0.chapter.key == next.key }) else { return }
        appendWaitsForBoundary = false

        let operationID = UUID()
        let session = sessionID
        let generation = contentGeneration
        let boundaryID = last.id
        let boundaryToken = NovelChapterToken(last.chapter)
        let preparer = chapterPreparer
        let entry = entry
        appendOperationID = operationID
        appendPrefetchEpoch = trigger == .seamless ? dependencies.settings.novelReaderPrefetchEpoch : nil
        isLoadingNext = true
        logStarted(kind: .chapterAppend, operationID: operationID)
        let operation = PluginNetworkOperation(
            purpose: trigger == .seamless ? .prefetch : .foregroundReading,
            operationID: operationID
        )

        let task = Task { @MainActor [weak self, preparer, entry] in
            defer { self?.finishTestingOperation(operationID) }
            guard self?.isCurrentAppend(
                boundaryID: boundaryID, boundaryToken: boundaryToken, operationID: operationID,
                session: session, generation: generation
            ) == true else {
                self?.finishAppend(operationID: operationID, outcome: .ignoredStale)
                return
            }
            do {
                let prepared = try await preparer.prepareChapter(entry: entry, chapter: next, operation: operation)
                self?.completeAppend(
                    prepared,
                    boundaryID: boundaryID,
                    boundaryToken: boundaryToken,
                    operationID: operationID,
                    session: session,
                    generation: generation
                )
            } catch {
                self?.failAppend(
                    operationID: operationID,
                    needsSignIn: (error as? PluginCallError)?.kind == .needsLogin,
                    session: session,
                    generation: generation
                )
            }
        }
        appendTask = task
        retainTestingOperation(task, operationID: operationID)
    }

    private func completeAppend(
        _ prepared: ReaderPreparedChapter,
        boundaryID: UUID,
        boundaryToken: NovelChapterToken,
        operationID: UUID,
        session: UUID,
        generation: UInt64
    ) {
        guard isCurrentAppend(
            boundaryID: boundaryID,
            boundaryToken: boundaryToken,
            operationID: operationID,
            session: session,
            generation: generation
        ) else {
            logFinishedOnce(
                kind: .chapterAppend,
                operationID: operationID,
                outcome: .ignoredStale
            )
            finishAppend(operationID: operationID, outcome: .ignoredStale)
            return
        }
        guard prepared.format == .text else {
            // Made for the other reader: stop here and keep the payload for the crossing.
            holdForHandoff(prepared)
            finishAppend(operationID: operationID, outcome: .succeeded)
            return
        }
        retainAfterAppend(prepared)
        finishAppend(operationID: operationID, outcome: .succeeded)
    }

    private func retainAfterAppend(_ prepared: ReaderPreparedChapter) {
        loadedChapters.append(NovelLoadedChapter(chapter: prepared.chapter, pages: prepared.pages))
        retain(prepared)
    }

    private func failAppend(
        operationID: UUID,
        needsSignIn: Bool,
        session: UUID,
        generation: UInt64
    ) {
        guard isActive,
              speculativeAppendAdmitted,
              sessionID == session,
              contentGeneration == generation,
              appendOperationID == operationID,
              !Task.isCancelled else {
            logFinishedOnce(
                kind: .chapterAppend,
                operationID: operationID,
                outcome: .ignoredStale
            )
            finishAppend(operationID: operationID, outcome: .ignoredStale)
            return
        }
        appendFailed = true
        appendNeedsSignIn = needsSignIn
        finishAppend(operationID: operationID, outcome: .failed(.pluginExecution))
    }

    func finishAppend(
        operationID: UUID,
        outcome: PresentationEventOutcome
    ) {
        guard appendOperationID == operationID else { return }
        appendTask = nil
        appendOperationID = nil
        appendPrefetchEpoch = nil
        isLoadingNext = false
        logFinishedOnce(kind: .chapterAppend, operationID: operationID, outcome: outcome)
    }

    private func isCurrentAppend(
        boundaryID: UUID,
        boundaryToken: NovelChapterToken,
        operationID: UUID,
        session: UUID,
        generation: UInt64
    ) -> Bool {
        isActive
            && speculativeAppendAdmitted
            && sessionID == session
            && contentGeneration == generation
            && appendOperationID == operationID
            && loadedChapters.last?.id == boundaryID
            && loadedChapters.last.map { NovelChapterToken($0.chapter) } == boundaryToken
            && !Task.isCancelled
    }

    // MARK: - Settings

    /// Font sizes the reader offers.
    static let fontSizeRange: ClosedRange<Double> = 10...40
    /// Line spacings the reader offers; the stored preference accepts the same range.
    static let lineSpacingRange: ClosedRange<Double> = 0...40

    // Each setter shows the choice at once, then saves it; a failed save puts back the saved
    // value. Showing it at once also means quick repeated taps build on each other.

    func setFontSize(_ value: Double) {
        guard isActive else { return }
        let clamped = min(max(value, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
        fontSize = clamped
        enqueueSettingsWrite(kind: .fontSize) {
            try await $0.setNovelFontSize(clamped)
        }
    }

    func setLineSpacing(_ value: Double) {
        guard isActive else { return }
        let clamped = min(max(value, Self.lineSpacingRange.lowerBound), Self.lineSpacingRange.upperBound)
        lineSpacing = clamped
        enqueueSettingsWrite(kind: .lineSpacing) {
            try await $0.setNovelLineSpacing(clamped)
        }
    }

    func setFontFamily(_ value: NovelFont) {
        guard isActive, let preference = NovelFontPreference(rawValue: value.rawValue) else { return }
        fontFamily = value
        enqueueSettingsWrite(kind: .fontFamily) {
            try await $0.setNovelFontFamily(preference)
        }
    }

    func setTheme(_ value: NovelTheme) {
        guard isActive, let preference = NovelThemePreference(rawValue: value.rawValue) else { return }
        theme = value
        enqueueSettingsWrite(kind: .theme) {
            try await $0.setNovelTheme(preference)
        }
    }

    func setIsPaging(_ value: Bool) {
        guard isActive else { return }
        // The other mode opens where this one was; the continuous view leaving the screen
        // must not move that place, so its callbacks are ignored while paging.
        if value != isPaging, loadPhase == .content, let lastPosition {
            restoreAnchor = lastPosition
        }
        isPaging = value
        enqueueSettingsWrite(kind: .isPaging) {
            try await $0.setNovelIsPaging(value)
        }
    }

    func setPrefetchChapters(_ value: Bool) {
        guard isActive else { return }
        prefetchChapters = value
        enqueueSettingsWrite(kind: .prefetchChapters) {
            try await $0.setNovelPrefetchChapters(value)
        }
    }

    private func enqueueSettingsWrite(
        kind: NovelReaderSettingKind,
        operation: @escaping @MainActor (
            any NovelReaderSettingsAccessing
        ) async throws -> Void
    ) {
        guard isActive else { return }
        let preceding = settingsWriteTailTasks[kind]
        let generation = (settingsWriteGenerations[kind] ?? 0) &+ 1
        settingsWriteGenerations[kind] = generation
        let operationID = UUID()
        let session = sessionID
        let settings = dependencies.settings
        settingsWriteOperationIDs[kind] = operationID
        logStarted(kind: .preferenceWrite, operationID: operationID)

        let task = Task { @MainActor [weak self, settings] in
            defer { self?.finishTestingOperation(operationID) }
            await preceding?.value
            guard let self,
                  self.isActive,
                  self.sessionID == session,
                  !Task.isCancelled else {
                self?.finishSettingsWrite(
                    kind: kind,
                    generation: generation,
                    operationID: operationID,
                    outcome: .cancelled
                )
                return
            }
            do {
                try await operation(settings)
            } catch {
                // Put back the saved value, unless a newer choice is still being saved.
                if self.settingsWriteGenerations[kind] == generation {
                    self.applySetting(kind, from: settings.novelReaderSettings)
                }
                self.finishSettingsWrite(
                    kind: kind,
                    generation: generation,
                    operationID: operationID,
                    outcome: .failed(.persistence)
                )
                return
            }
            guard self.isActive,
                  self.sessionID == session,
                  !Task.isCancelled else {
                self.finishSettingsWrite(
                    kind: kind,
                    generation: generation,
                    operationID: operationID,
                    outcome: .cancelled
                )
                return
            }
            let outcome: PresentationEventOutcome
            if self.settingsWriteGenerations[kind] == generation {
                self.applySetting(kind, from: settings.novelReaderSettings)
                outcome = .succeeded
            } else {
                outcome = .ignoredStale
            }
            self.finishSettingsWrite(
                kind: kind,
                generation: generation,
                operationID: operationID,
                outcome: outcome
            )
        }
        settingsWriteTasks[operationID] = task
        settingsWriteTailTasks[kind] = task
        retainTestingOperation(task, operationID: operationID)
    }

    private func finishSettingsWrite(
        kind: NovelReaderSettingKind,
        generation: UInt64,
        operationID: UUID,
        outcome: PresentationEventOutcome
    ) {
        logFinishedOnce(kind: .preferenceWrite, operationID: operationID, outcome: outcome)
        settingsWriteTasks[operationID] = nil
        guard settingsWriteGenerations[kind] == generation,
              settingsWriteOperationIDs[kind] == operationID else { return }
        settingsWriteTailTasks[kind] = nil
        settingsWriteOperationIDs[kind] = nil
    }

    /// Takes saved settings, except those with a newer choice still being saved.
    private func applySettings(_ settings: NovelReaderSettingsSnapshot) {
        for kind in NovelReaderSettingKind.allCases where settingsWriteOperationIDs[kind] == nil {
            applySetting(kind, from: settings)
        }
    }

    private func applySetting(_ kind: NovelReaderSettingKind, from settings: NovelReaderSettingsSnapshot) {
        switch kind {
        case .fontSize: fontSize = settings.fontSize
        case .lineSpacing: lineSpacing = settings.lineSpacing
        case .fontFamily: fontFamily = NovelFont(rawValue: settings.fontFamily.rawValue) ?? .system
        case .theme: theme = NovelTheme(rawValue: settings.theme.rawValue) ?? .system
        case .isPaging: isPaging = settings.isPaging
        case .prefetchChapters: prefetchChapters = settings.prefetchChapters
        }
    }

    // MARK: - Discord presence

    func presentPresence(for chapter: Novel.Chapter, resetTimer: Bool) {
        guard isActive else { return }
        let anilistID = dependencies.tracker.novelReaderAnilistID(for: mediaIdentity)
        let detailsURL = anilistID.map { "https://anilist.co/manga/\($0)" }
        let pluginName = dependencies.pluginMetadata.novelReaderPluginDisplayName(for: pluginID)
            ?? String(localized: "Unknown Plugin", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        let scanlator = chapter.scanlator ?? String(localized: "Official", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Discord status: chapter from the official release")
        dependencies.presence.presentNovelReaderPresence(
            NovelReaderPresence(
                details: entry.title,
                state: String(localized: "Reading \(ReaderChapterTitle.text(title: chapter.title, number: chapter.chapterNumber))", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Discord status: the chapter being read"),
                activityType: 3,
                detailsURL: detailsURL,
                largeImageText: String(localized: "Reading from \(scanlator) at \(pluginName)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Discord status: scanlation group, then source name"),
                imageURL: entry.cover,
                resetTimer: resetTimer
            )
        )
    }

    // MARK: - Operation invalidation and logging

    func invalidateContentOperations() {
        contentGeneration &+= 1
        cancelContentOperations(finishingAs: nil)
    }

    func cancelContentOperations(finishingAs outcome: PresentationEventOutcome?) {
        if let outcome, let operationID = mainLoadOperationID {
            logFinishedOnce(kind: .remoteLoad, operationID: operationID, outcome: outcome)
        }
        mainLoadTask?.cancel()
        mainLoadTask = nil
        mainLoadOperationID = nil

        if let outcome, let operationID = appendOperationID {
            logFinishedOnce(kind: .chapterAppend, operationID: operationID, outcome: outcome)
        }
        appendTask?.cancel()
        appendTask = nil
        appendOperationID = nil
        appendPrefetchEpoch = nil
        isLoadingNext = false
        appendFailed = false
    }

    func logStarted(kind: PresentationEventKind, operationID: UUID) {
        dependencies.presentationLogger.log(
            .started(feature: .novelReader, kind: kind, operationID: operationID)
        )
    }

    func logFinishedOnce(
        kind: PresentationEventKind,
        operationID: UUID,
        outcome: PresentationEventOutcome
    ) {
        guard finalizedLogOperations.insert(operationID).inserted else { return }
        dependencies.presentationLogger.log(
            .finished(
                feature: .novelReader,
                kind: kind,
                operationID: operationID,
                outcome: outcome
            )
        )
    }

    // Exact task joins keep async tests deterministic without timing heuristics.
#if DEBUG
    func waitForCurrentMainLoadForTesting() async {
        await mainLoadTask?.value
    }

    func waitForAllOperationsForTesting() async {
        await continuationSettingsTask?.value
        while !testingOperationTasks.isEmpty {
            let tasks = Array(testingOperationTasks.values)
            for task in tasks {
                await task.value
            }
        }
    }

    func retainTestingOperation(
        _ task: Task<Void, Never>,
        operationID: UUID
    ) {
        testingOperationTasks[operationID] = task
    }

    func finishTestingOperation(_ operationID: UUID) {
        testingOperationTasks[operationID] = nil
    }
#else
    func retainTestingOperation(
        _: Task<Void, Never>,
        operationID _: UUID
    ) {}

    func finishTestingOperation(_: UUID) {}
#endif
}

private enum NovelReaderSettingKind: Hashable, CaseIterable {
    case fontSize
    case lineSpacing
    case fontFamily
    case theme
    case isPaging
    case prefetchChapters
}
