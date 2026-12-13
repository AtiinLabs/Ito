import Combine
import Foundation
import ito_runner

enum VideoPlayerLoadPhase: Equatable {
    case idle
    case loading
    case content
    case failure(String)
}

@MainActor
final class VideoPlayerViewModel: ObservableObject {
    private final class VisitCompletion {
        var markedWatched = false
    }

    @Published private(set) var loadPhase: VideoPlayerLoadPhase = .idle
    @Published private(set) var videos: [Anime.Video] = []
    @Published private(set) var selectedVideo: Anime.Video?
    @Published private(set) var selectedAudioTrack: Anime.AudioTrack?
    @Published private(set) var selectedSubtitle: Anime.Subtitle?
    @Published private(set) var parsedSubtitles: [VTTCue] = []
    @Published private(set) var currentSubtitleText: String?
    @Published private(set) var playbackSurface: (any VideoPlaybackSurface)?
    @Published private(set) var transport: VideoTransportState = .idle
    @Published private(set) var skipSegments: [AniSkipSegment] = []
    @Published private(set) var hasTrackedProgress = false
    /// A saved time in seconds to offer when the episode opens; the view asks whether to
    /// continue from it or start over, and nothing plays until it is answered.
    @Published private(set) var resumeOffer: Double?
    @Published private(set) var episode: Anime.Episode
    @Published private(set) var subtitleAppearanceRaw = ""
    @Published var subtitleAppearanceSaveFailed = false
    @Published var englishAudioUnavailable = false

    var resumeOfferVisit: UUID? { deferredActivation?.session }
    let episodeCatalog: VideoEpisodeCatalog
    private(set) var selectedEpisodeIndex: Int?
    private(set) var nextEpisodeIndex: Int?

    let streamLoader: any VideoStreamLoading
    let pluginID: String
    let anime: Anime
    let playbackCoordinator: any VideoPlaybackCoordinating

    private let dependencies: PreparedVideoPlayerDependencies
    private let mediaIdentity: MediaIdentity
    /// Captured once per player session; every episode in the session shares it.
    private let completionContext: PluginCompletionContext
    private let aniSkip: (any AniSkipLoading)?
    private let resolveAniSkipMALID: (@Sendable (String) async throws -> Int?)?
    private var aniSkipMALID: Int?

    private var isActive = true
    private var streamAuthority: NetworkRequestAuthority?
    private var hasPresentedPresence = false
    private var openingID = UUID()
    private var sessionID = UUID()
    private var preparationGeneration: UInt64 = 0
    private var activePlaybackGeneration: UInt64 = 0

    private var streamLoadTask: Task<Void, Never>?
    private var preparationTask: Task<Void, Never>?
    private var subtitleTask: Task<Void, Never>?
    private var remoteProgressTask: Task<Void, Never>?
    private var skipLookupTask: Task<Void, Never>?
    private var skipLookupGeneration: UInt64?

    private var streamLoadOperationID: UUID?
    private var preparationOperationID: UUID?
    private var subtitleOperationID: UUID?
    private var activeSubtitleToken: VideoSubtitleToken?
    private var finalizedLogOperations = Set<UUID>()
    private var deferredActivation: (
        preparation: any VideoPlaybackPreparation,
        session: UUID,
        generation: UInt64
    )?
    private var episodeCheckpoints: [String: Double] = [:]
    private var visitCompletion: VisitCompletion?
    private var lastKnownTime: Double?
    private var lastSavedTime: Double?
    // Position writes and watched mutations share one local queue, independent of tracker delivery.
    private var localPositionTask: Task<Void, Never>?
    private var localPositionTasksByEpisode: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private var subtitlePreferencesSubscription: AnyCancellable?
    private var subtitlePreferencesSaveTask: Task<Void, Never>?

    /// Saved times shorter than this start from the beginning without asking.
    static let minimumResumeTime: Double = 5
    /// How much playback passes between saves of the current time.
    static let timeSaveInterval: Double = 5

#if DEBUG
    private var testingOperationTasks: [UUID: Task<Void, Never>] = [:]
#endif

    init(
        streamLoader: any VideoStreamLoading,
        pluginID: String,
        anime: Anime,
        episode: Anime.Episode,
        dependencies: PreparedVideoPlayerDependencies,
        aniSkip: (any AniSkipLoading)? = nil,
        malID: Int? = nil,
        resolveAniSkipMALID: (@Sendable (String) async throws -> Int?)? = nil
    ) {
        self.streamLoader = streamLoader
        self.pluginID = pluginID
        self.anime = anime
        self.episode = episode
        self.dependencies = dependencies
        self.aniSkip = aniSkip
        aniSkipMALID = malID
        self.resolveAniSkipMALID = resolveAniSkipMALID
        let catalog = VideoEpisodeCatalog(episodes: anime.episodes ?? [])
        episodeCatalog = catalog
        let selectedIndex = catalog.index(of: episode)
        selectedEpisodeIndex = selectedIndex
        nextEpisodeIndex = catalog.next(after: selectedIndex)
        mediaIdentity = MediaIdentity(pluginId: pluginID, canonicalMediaId: anime.key, mediaKind: .anime)
        completionContext = dependencies.progress.captureCompletionContext(
            media: mediaIdentity,
            mediaKey: anime.key
        )
        playbackCoordinator = dependencies.makePlaybackCoordinator()
        bindPlaybackHandlers()
        subtitlePreferencesSubscription = dependencies.subtitleAppearanceUpdates.removeDuplicates().sink { [weak self] value in
            self?.subtitleAppearanceRaw = value
        }
    }

    // MARK: - Presentation lifecycle

    func start() {
        guard isActive else { return }
        switch loadPhase {
        case .content, .failure:
            return
        case .loading:
            if streamLoadOperationID != nil || preparationOperationID != nil { return }
        case .idle:
            break
        }
        beginStreamLoad()
    }

    func appear() {
        let shouldRestartLoad = !isActive && loadPhase == .loading
        if !isActive {
            isActive = true
            sessionID = UUID()
            resetVisitProgress()
            bindPlaybackHandlers()
        }
        hasPresentedPresence = true
        presentPresence(resetTimer: true)
        if shouldRestartLoad {
            beginStreamLoad()
        }
    }

    func selectEpisode(at index: Int) {
        guard isActive, index != selectedEpisodeIndex, episodeCatalog.episodes.indices.contains(index) else { return }
        let next = episodeCatalog.episodes[index]
        guard !next.isPaywalled else { return }

        if lastKnownTime == nil, localPositionTasksByEpisode[episode.key] == nil {
            _ = checkpoint(for: episode.key)
        }
        saveUnwatchedPosition()
        sessionID = UUID()
        stopEpisodePlayback()
        streamAuthority = nil
        activePlaybackGeneration = 0
        videos = []
        englishAudioUnavailable = false
        selectedVideo = nil
        selectedAudioTrack = nil
        selectedSubtitle = nil
        parsedSubtitles = []
        currentSubtitleText = nil
        playbackSurface = nil
        transport = .idle
        resetVisitProgress()
        selectedEpisodeIndex = index
        nextEpisodeIndex = episodeCatalog.next(after: index)
        episode = next
        bindPlaybackHandlers()
        if hasPresentedPresence { presentPresence(resetTimer: false) }
        beginStreamLoad()
    }

    func close() {
        disappear()
    }

    func disappear() {
        guard isActive else { return }
        saveUnwatchedPosition()
        isActive = false
        hasPresentedPresence = false
        openingID = UUID()
        episodeCheckpoints.removeAll()
        sessionID = UUID()
        stopEpisodePlayback()
        dependencies.presence.clearVideoPlayerPresence()
    }

    private func saveUnwatchedPosition() {
        guard visitCompletion?.markedWatched != true, let lastKnownTime else { return }
        saveTime(lastKnownTime)
    }

    private func resetVisitProgress() {
        hasTrackedProgress = false
        visitCompletion = nil
        lastKnownTime = nil
        lastSavedTime = nil
    }

    private func stopEpisodePlayback() {
        resumeOffer = nil
        deferredActivation = nil
        cancelStreamLoad(outcome: .cancelled)
        cancelPreparation(outcome: .cancelled)
        cancelSubtitleLoad(outcome: .cancelled)
        clearSkipLookup()
        playbackCoordinator.networkRefusalHandler = nil
        playbackCoordinator.transportUpdateHandler = nil
        playbackCoordinator.shutdown()
    }

    private func bindPlaybackHandlers() {
        let visit = sessionID
        playbackCoordinator.networkRefusalHandler = { [weak self] outcome in
            guard let self, self.sessionID == visit else { return }
            self.playbackWasRefused(outcome)
        }
        playbackCoordinator.transportUpdateHandler = { [weak self] state in
            guard let self, self.sessionID == visit else { return }
            self.transportDidChange(state)
        }
    }

    /// Answers `resumeOffer`: continue from the saved time, or start from the beginning.
    func resolveResumeOffer(continueWatching: Bool, visit: UUID? = nil) {
        guard isActive, visit == nil || visit == sessionID,
              let offer = resumeOffer,
              let deferred = deferredActivation,
              deferred.session == sessionID,
              deferred.generation == preparationGeneration else { return }
        resumeOffer = nil
        deferredActivation = nil
        if !continueWatching {
            // Saved now, so closing before the next periodic save does not ask again.
            lastKnownTime = 0
            saveTime(0)
        }
        _ = activate(
            deferred.preparation,
            startTime: continueWatching ? offer : nil,
            session: deferred.session,
            generation: deferred.generation
        )
    }

    // MARK: - Transport

    func togglePlayback() {
        guard isActive, playbackSurface != nil else { return }
        if transport.wantsPlayback {
            playbackCoordinator.pause()
        } else {
            playbackCoordinator.play()
        }
    }

    func seek(to position: Double) {
        guard isActive, playbackSurface != nil else { return }
        playbackCoordinator.seek(to: position)
    }

    func seek(by offset: Double) -> Double? {
        guard isActive, playbackSurface != nil else { return nil }
        return playbackCoordinator.seek(by: offset)
    }

    @discardableResult
    func setPlaybackBoost(_ active: Bool) -> Bool {
        guard isActive, playbackSurface != nil else { return false }
        return playbackCoordinator.setPlaybackBoost(active)
    }

    func saveSubtitleAppearance(_ rawValue: String) {
        let preceding = subtitlePreferencesSaveTask
        let save = dependencies.saveSubtitleAppearance
        let operationID = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.finishTestingOperation(operationID) }
            await preceding?.value
            do {
                try await save(rawValue)
            } catch {
                if let self, self.isActive { self.subtitleAppearanceSaveFailed = true }
            }
        }
        subtitlePreferencesSaveTask = task
        retainTestingOperation(task, operationID: operationID)
    }

    var activeSkipSegment: AniSkipSegment? {
        guard let range = transport.seekableRange else { return nil }
        return skipSegments.first { transport.position >= $0.start && transport.position < $0.end && range.contains($0.end) }
    }

    func skip(_ segment: AniSkipSegment) {
        guard activeSkipSegment == segment else { return }
        seek(to: segment.end)
    }

    private func transportDidChange(_ state: VideoTransportState) {
        guard isActive else { return }
        let previous = transport
        guard previous != state else { return }
        transport = state
        updateSubtitle(at: state.position)
        // A completed seek may move the paused player without a playback tick. Save that
        // position on close or use it for quality changes, but don't count it as watching.
        if previous.itemGeneration == state.itemGeneration, previous.position != state.position {
            lastKnownTime = state.position
        } else if previous.itemGeneration != state.itemGeneration {
            clearSkipLookup()
        }
        if state.status == .failed {
            clearSkipLookup()
            return
        }
        guard let aniSkip, aniSkipMALID != nil || resolveAniSkipMALID != nil,
              let number = episode.episode, number.isFinite, number >= 0,
              let duration = state.duration, duration.isFinite, duration > 0, state.itemGeneration != 0,
              skipLookupGeneration != state.itemGeneration else { return }
        let visit = sessionID
        let generation = state.itemGeneration
        let title = anime.title
        let operationID = UUID()
        skipLookupGeneration = generation
        let task = Task { @MainActor [weak self, aniSkipMALID, resolveAniSkipMALID] in
            defer { self?.finishTestingOperation(operationID) }
            do {
                let malID: Int?
                if let aniSkipMALID {
                    malID = aniSkipMALID
                } else {
                    malID = try await resolveAniSkipMALID?(title)
                }
                guard let malID, malID > 0, self?.isCurrentSkipLookup(visit: visit, generation: generation) == true else { return }
                self?.aniSkipMALID = malID
                let episode = AniSkipEpisode(malID: malID, number: Double(number))
                let segments = try await aniSkip.segments(for: episode, duration: duration)
                guard self?.isCurrentSkipLookup(visit: visit, generation: generation) == true else { return }
                self?.skipSegments = segments
            } catch {
                // Optional metadata must not interrupt playback.
            }
        }
        skipLookupTask = task
        retainTestingOperation(task, operationID: operationID)
    }

    private func isCurrentSkipLookup(visit: UUID, generation: UInt64) -> Bool {
        !Task.isCancelled && isActive && sessionID == visit
            && skipLookupGeneration == generation && transport.itemGeneration == generation
    }

    private func clearSkipLookup() {
        skipLookupTask?.cancel()
        skipLookupTask = nil
        skipLookupGeneration = nil
        if !skipSegments.isEmpty {
            skipSegments = []
        }
    }

    // MARK: - Selection intents

    func selectVideo(_ video: Anime.Video) {
        guard isActive else { return }
        englishAudioUnavailable = false
        let needsInitialPlayback = playbackSurface == nil
        if needsInitialPlayback {
            loadPhase = .loading
        }
        beginPreparation(for: video, completesInitialLoad: needsInitialPlayback)
    }

    func selectAudioTrack(_ track: Anime.AudioTrack) {
        guard isActive else { return }
        selectedAudioTrack = track
    }

    func selectSubtitle(_ subtitle: Anime.Subtitle?) {
        guard isActive else { return }
        selectedSubtitle = subtitle
        guard let subtitle else {
            cancelSubtitleLoad(outcome: .cancelled)
            parsedSubtitles = []
            currentSubtitleText = nil
            return
        }
        beginSubtitleLoad(subtitle)
    }

    // MARK: - Stream loading and preparation

    private func beginStreamLoad() {
        guard isActive, streamLoadOperationID == nil else { return }

        dependencies.history.recordEpisode(
            of: anime,
            episode: HistoryChapter(episode),
            pluginID: pluginID
        )

        let operationID = UUID()
        let session = sessionID
        let loader = streamLoader
        let anime = anime
        let episode = episode
        streamLoadOperationID = operationID
        loadPhase = .loading
        logStarted(kind: .streamLoad, operationID: operationID)
        let operation = PluginNetworkOperation(purpose: .foregroundReading, operationID: operationID)
        streamAuthority = dependencies.playbackAuthority(pluginID, operation)

        let task = Task { @MainActor [weak self, loader, anime, episode] in
            defer { self?.finishTestingOperation(operationID) }
            do {
                let videos = try await loader.videos(for: anime, episode: episode, operation: operation)
                self?.completeStreamLoad(
                    videos,
                    operationID: operationID,
                    session: session
                )
            } catch {
                self?.failStreamLoad(
                    error,
                    operationID: operationID,
                    session: session
                )
            }
        }
        streamLoadTask = task
        retainTestingOperation(task, operationID: operationID)
    }

    private func completeStreamLoad(
        _ fetchedVideos: [Anime.Video],
        operationID: UUID,
        session: UUID
    ) {
        guard isCurrentStreamLoad(operationID: operationID, session: session) else {
            logFinishedOnce(
                kind: .streamLoad,
                operationID: operationID,
                outcome: .ignoredStale
            )
            return
        }

        streamLoadTask = nil
        streamLoadOperationID = nil
        videos = fetchedVideos
        logFinishedOnce(kind: .streamLoad, operationID: operationID, outcome: .succeeded)

        guard let first = fetchedVideos.first else {
            loadPhase = .content
            return
        }

        selectedVideo = first
        selectedAudioTrack = first.audioTracks?.first
        selectedSubtitle = first.subtitles?.first(where: { !$0.isHardsub })
            ?? first.subtitles?.first
        beginPreparation(for: first, completesInitialLoad: true)
    }

    private func failStreamLoad(
        _ error: any Error,
        operationID: UUID,
        session: UUID
    ) {
        guard isCurrentStreamLoad(operationID: operationID, session: session) else {
            logFinishedOnce(
                kind: .streamLoad,
                operationID: operationID,
                outcome: .ignoredStale
            )
            return
        }

        streamLoadTask = nil
        streamLoadOperationID = nil
        loadPhase = .failure(error.localizedDescription)
        let outcome: PresentationEventOutcome = error is CancellationError
            ? .cancelled
            : .failed(.pluginExecution)
        logFinishedOnce(kind: .streamLoad, operationID: operationID, outcome: outcome)
    }

    private func isCurrentStreamLoad(operationID: UUID, session: UUID) -> Bool {
        isActive
            && sessionID == session
            && streamLoadOperationID == operationID
            && !Task.isCancelled
    }

    private func beginPreparation(
        for video: Anime.Video,
        completesInitialLoad: Bool
    ) {
        guard isActive else { return }
        cancelPreparation(outcome: .cancelled)
        resumeOffer = nil
        deferredActivation = nil
        preparationGeneration &+= 1
        let generation = preparationGeneration
        let operationID = UUID()
        let session = sessionID
        let coordinator = playbackCoordinator
        let authority = streamAuthority
        let audioPreference = VideoAudioPreference.forStream(video, among: videos, pluginID: pluginID)
        let precedingPositionWrite = completesInitialLoad ? localPositionTasksByEpisode[episode.key]?.task : nil
        preparationOperationID = operationID
        logStarted(kind: .playerPreparation, operationID: operationID)

        let task = Task { @MainActor [weak self, coordinator] in
            defer { self?.finishTestingOperation(operationID) }
            do {
                let preparation = try await coordinator.prepare(video: video, authority: authority, audioPreference: audioPreference)
                await precedingPositionWrite?.value
                self?.completePreparation(
                    preparation,
                    video: video,
                    operationID: operationID,
                    session: session,
                    generation: generation,
                    completesInitialLoad: completesInitialLoad
                )
            } catch {
                self?.failPreparation(
                    error,
                    operationID: operationID,
                    session: session,
                    generation: generation,
                    completesInitialLoad: completesInitialLoad
                )
            }
        }
        preparationTask = task
        retainTestingOperation(task, operationID: operationID)
    }

    private func completePreparation(
        _ preparation: (any VideoPlaybackPreparation)?,
        video: Anime.Video,
        operationID: UUID,
        session: UUID,
        generation: UInt64,
        completesInitialLoad: Bool
    ) {
        guard isCurrentPreparation(
            operationID: operationID,
            session: session,
            generation: generation
        ) else {
            logFinishedOnce(
                kind: .playerPreparation,
                operationID: operationID,
                outcome: .ignoredStale
            )
            return
        }

        preparationTask = nil
        preparationOperationID = nil
        let activated: Bool
        if let preparation {
            if completesInitialLoad, let saved = savedResumeTime() {
                // Ask first; `resolveResumeOffer` activates with the answer.
                deferredActivation = (preparation, session, generation)
                resumeOffer = saved
                activated = true
            } else {
                // A new quality or source carries on from the current time.
                activated = activate(
                    preparation,
                    startTime: completesInitialLoad ? nil : lastKnownTime,
                    session: session,
                    generation: generation
                )
            }
        } else {
            activated = false
        }
        if activated {
            selectedVideo = video
            if case .failure = loadPhase { loadPhase = .content }
        }

        // A refusal at activation already showed itself as the failure; only a load still in progress completes.
        if completesInitialLoad, loadPhase == .loading {
            loadPhase = .content
        }
        logFinishedOnce(
            kind: .playerPreparation,
            operationID: operationID,
            outcome: activated ? .succeeded : .failed(.unknown)
        )
    }

    /// A preparation the network policy or the system refused. The refusal is shown as what it is, not as a
    /// generic playback failure, and no player is created for it.
    private func failPreparation(
        _ error: any Error,
        operationID: UUID,
        session: UUID,
        generation: UInt64,
        completesInitialLoad: Bool
    ) {
        guard isCurrentPreparation(
            operationID: operationID,
            session: session,
            generation: generation
        ) else {
            logFinishedOnce(kind: .playerPreparation, operationID: operationID, outcome: .ignoredStale)
            return
        }
        preparationTask = nil
        preparationOperationID = nil
        if completesInitialLoad || error is HostNetworkPolicyOutcome {
            loadPhase = .failure(Self.message(for: error))
        } else if error is VideoAudioSelectionError {
            englishAudioUnavailable = true
        }
        logFinishedOnce(
            kind: .playerPreparation,
            operationID: operationID,
            outcome: error is CancellationError ? .cancelled : .failed(.network)
        )
    }

    /// The playing stream was stopped because the network policy no longer admits it.
    private func playbackWasRefused(_ outcome: HostNetworkPolicyOutcome) {
        guard isActive else { return }
        clearSkipLookup()
        playbackSurface = nil
        loadPhase = .failure(Self.message(for: outcome))
    }

    static func message(for error: any Error) -> String {
        guard let outcome = error as? HostNetworkPolicyOutcome else { return error.localizedDescription }
        switch outcome {
        case .deferred(.offline), .deferred(.unknownPath):
            return String(
                localized: "You're offline. Connect to the internet to play this episode.",
                comment: "Video player error when playback needs a network connection that is not available."
            )
        case .deferred(.policyChanged), .sourceAuthorizationFailure:
            return String(
                localized: "Playback stopped because the source or network settings changed. Try again.",
                comment: "Video player error when settings changed while an episode was loading or playing."
            )
        case .deferred(.expensivePath), .deferred(.constrainedPath), .foregroundPermissionRequired, .hardUserBlocked:
            return String(
                localized: "Your network settings don't allow this episode to play right now.",
                comment: "Video player error when the network policy refuses to start or continue playback."
            )
        }
    }

    private func activate(
        _ preparation: any VideoPlaybackPreparation,
        startTime: Double?,
        session: UUID,
        generation: UInt64
    ) -> Bool {
        let activated = playbackCoordinator.activate(
            preparation,
            startTime: startTime
        ) { [weak self] time, duration in
            self?.playbackTimeDidChange(
                currentTime: time,
                duration: duration,
                session: session,
                preparationGeneration: generation
            )
        }
        if activated {
            activePlaybackGeneration = generation
            playbackSurface = playbackCoordinator.surface
            if let selectedSubtitle {
                beginSubtitleLoad(selectedSubtitle)
            }
        }
        return activated
    }

    private func savedResumeTime() -> Double? {
        guard let saved = checkpoint(for: episode.key), saved >= Self.minimumResumeTime else { return nil }
        return saved
    }

    private func checkpoint(for episodeID: String) -> Double? {
        if let checkpoint = episodeCheckpoints[episodeID] { return checkpoint }
        guard let saved = dependencies.progress.savedPlaybackTime(media: mediaIdentity, episodeID: episodeID),
              saved.isFinite, saved >= 0 else { return nil }
        // The durable store remembers only one position per series, not one per episode.
        episodeCheckpoints[episodeID] = saved
        return saved
    }

    private func saveTime(_ seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        let episodeID = episode.key
        episodeCheckpoints[episodeID] = seconds
        guard seconds != lastSavedTime else { return }
        lastSavedTime = seconds
        let operationID = UUID()
        let progress = dependencies.progress
        let identity = mediaIdentity
        let completion = visitCompletion
        let task = enqueueLocalPositionWork(episodeID: episodeID, operationID: operationID) { [weak self] in
            defer { self?.finishTestingOperation(operationID) }
            // If we left while the mark was pending, save where we stopped only if it failed.
            guard completion?.markedWatched != true else { return }
            try? await progress.savePlaybackTime(seconds, media: identity, episodeID: episodeID)
        }
        retainTestingOperation(task, operationID: operationID)
    }

    private func enqueueLocalPositionWork(
        episodeID: String,
        operationID: UUID,
        _ work: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        let preceding = localPositionTask
        let task = Task { @MainActor [weak self] in
            await preceding?.value
            await work()
            if let self, self.localPositionTasksByEpisode[episodeID]?.id == operationID {
                self.localPositionTasksByEpisode[episodeID] = nil
            }
        }
        localPositionTask = task
        localPositionTasksByEpisode[episodeID] = (operationID, task)
        return task
    }

    private func isCurrentPreparation(
        operationID: UUID,
        session: UUID,
        generation: UInt64
    ) -> Bool {
        isActive
            && sessionID == session
            && preparationGeneration == generation
            && preparationOperationID == operationID
            && !Task.isCancelled
    }

    // MARK: - Subtitle loading and playback-time effects

    private func beginSubtitleLoad(_ subtitle: Anime.Subtitle) {
        guard isActive else { return }
        let token = VideoSubtitleToken(subtitle)
        if subtitleOperationID != nil, activeSubtitleToken == token { return }

        cancelSubtitleLoad(outcome: .cancelled)
        let operationID = UUID()
        let session = sessionID
        let authority = streamAuthority
        let loader = dependencies.subtitleLoader
        activeSubtitleToken = token
        subtitleOperationID = operationID
        logStarted(kind: .subtitleLoad, operationID: operationID)

        let task = Task { @MainActor [weak self, loader] in
            defer { self?.finishTestingOperation(operationID) }
            do {
                let text = try await loader.text(from: subtitle.url, authority: authority)
                self?.completeSubtitleLoad(
                    VTTParser.parse(text),
                    token: token,
                    operationID: operationID,
                    session: session
                )
            } catch {
                self?.failSubtitleLoad(
                    error,
                    token: token,
                    operationID: operationID,
                    session: session
                )
            }
        }
        subtitleTask = task
        retainTestingOperation(task, operationID: operationID)
    }

    private func completeSubtitleLoad(
        _ cues: [VTTCue],
        token: VideoSubtitleToken,
        operationID: UUID,
        session: UUID
    ) {
        guard isCurrentSubtitleLoad(
            token: token,
            operationID: operationID,
            session: session
        ) else {
            logFinishedOnce(
                kind: .subtitleLoad,
                operationID: operationID,
                outcome: .ignoredStale
            )
            return
        }
        subtitleTask = nil
        subtitleOperationID = nil
        activeSubtitleToken = nil
        parsedSubtitles = cues
        updateSubtitle(at: transport.position)
        logFinishedOnce(kind: .subtitleLoad, operationID: operationID, outcome: .succeeded)
    }

    private func failSubtitleLoad(
        _ error: any Error,
        token: VideoSubtitleToken,
        operationID: UUID,
        session: UUID
    ) {
        guard isCurrentSubtitleLoad(
            token: token,
            operationID: operationID,
            session: session
        ) else {
            logFinishedOnce(
                kind: .subtitleLoad,
                operationID: operationID,
                outcome: .ignoredStale
            )
            return
        }
        subtitleTask = nil
        subtitleOperationID = nil
        activeSubtitleToken = nil
        let outcome: PresentationEventOutcome = error is CancellationError
            ? .cancelled
            : .failed(.network)
        logFinishedOnce(kind: .subtitleLoad, operationID: operationID, outcome: outcome)
    }

    private func isCurrentSubtitleLoad(
        token: VideoSubtitleToken,
        operationID: UUID,
        session: UUID
    ) -> Bool {
        isActive
            && sessionID == session
            && subtitleOperationID == operationID
            && activeSubtitleToken == token
            && selectedSubtitle.map(VideoSubtitleToken.init) == token
            && !Task.isCancelled
    }

    func playbackTimeDidChange(currentTime: Double, duration: Double) {
        playbackTimeDidChange(
            currentTime: currentTime,
            duration: duration,
            session: sessionID,
            preparationGeneration: activePlaybackGeneration
        )
    }

    private func playbackTimeDidChange(
        currentTime: Double,
        duration: Double,
        session: UUID,
        preparationGeneration: UInt64
    ) {
        guard isActive,
              sessionID == session,
              activePlaybackGeneration == preparationGeneration else { return }

        if currentTime.isFinite, currentTime >= 0 {
            lastKnownTime = currentTime
        }
        if !hasTrackedProgress,
           currentTime.isFinite,
           duration.isFinite,
           duration > 0,
           currentTime / duration >= 0.8 {
            hasTrackedProgress = true
            beginProgressEffects()
        } else if !hasTrackedProgress, currentTime.isFinite, currentTime >= 0,
                  abs(currentTime - (lastSavedTime ?? 0)) >= Self.timeSaveInterval {
            saveTime(currentTime)
        }

        updateSubtitle(at: currentTime)
    }

    private func updateSubtitle(at currentTime: Double) {
        let activeCue = parsedSubtitles.first {
            currentTime >= $0.start && currentTime <= $0.end
        }
        let nextText = activeCue?.text
        if currentSubtitleText != nextText {
            currentSubtitleText = nextText
        }
    }

    // MARK: - Watched progress

    private func beginProgressEffects() {
        let operationID = UUID()
        let opening = openingID
        let progress = dependencies.progress
        let tracker = dependencies.tracker
        let mediaIdentity = mediaIdentity
        let context = completionContext
        let episodeID = episode.key
        let episodeNumber = episode.episode
        let trackerProgress = Self.trackerProgress(for: episode)
        let completion = VisitCompletion()
        visitCompletion = completion
        logStarted(kind: .playbackProgress, operationID: operationID)

        // Accepted local work owns its episode and context even after a switch or Close.
        let local = enqueueLocalPositionWork(episodeID: episodeID, operationID: operationID) { [weak self] in
            do {
                try await progress.markEpisodeWatched(context: context, episodeID: episodeID, episodeNumber: episodeNumber)
            } catch {
                self?.logFinishedOnce(kind: .playbackProgress, operationID: operationID, outcome: .failed(.persistence))
                return
            }

            completion.markedWatched = true
            if let self, self.openingID == opening {
                self.episodeCheckpoints[episodeID] = 0
            }
            try? await progress.savePlaybackTime(0, media: mediaIdentity, episodeID: episodeID)
        }

        let shouldContinue: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.isActive && self.openingID == opening
        }
        let precedingRemote = remoteProgressTask
        let remote = Task { @MainActor [weak self] in
            defer { self?.finishTestingOperation(operationID) }
            await local.value
            await precedingRemote?.value
            guard completion.markedWatched else { return }
            guard !Task.isCancelled, shouldContinue() else {
                self?.logFinishedOnce(kind: .playbackProgress, operationID: operationID, outcome: .cancelled)
                return
            }
            if let trackerProgress {
                await tracker.updateVideoProgress(media: mediaIdentity, progress: trackerProgress, shouldContinue: shouldContinue)
            }
            self?.logFinishedOnce(kind: .playbackProgress, operationID: operationID, outcome: .succeeded)
        }
        remoteProgressTask = remote
        retainTestingOperation(remote, operationID: operationID)
    }

    static func trackerProgress(for episode: Anime.Episode) -> Int? {
        if let episodeNumber = episode.episode, episodeNumber.isFinite,
           let number = Int(exactly: episodeNumber.rounded(.towardZero)) {
            return number
        }
        return TrackerProgressParser.number(inTitle: episode.title ?? episode.key)
    }

    // MARK: - Presence

    private func presentPresence(resetTimer: Bool) {
        guard isActive else { return }
        let anilistID = dependencies.tracker.videoPlayerAnilistID(for: mediaIdentity)
        let detailsURL = anilistID.map { "https://anilist.co/anime/\($0)" }
        let pluginName = dependencies.pluginMetadata
            .videoPlayerPluginDisplayName(for: pluginID) ?? String(localized: "Unknown Plugin")
        let subgroup = episode.lang?.uppercased() ?? String(localized: "Original", comment: "Discord status: video in its original language")
        let episodeTitle = episode.title
            ?? String(localized: "Episode \(String(episode.chapterNumber ?? 0))", comment: "Discord status: episode number")
        dependencies.presence.presentVideoPlayerPresence(
            VideoPlayerPresence(
                details: anime.title,
                state: String(localized: "Watching \(episodeTitle)", comment: "Discord status: the episode being watched"),
                activityType: 3,
                detailsURL: detailsURL,
                largeImageText: String(localized: "Watching from \(subgroup) at \(pluginName)", comment: "Discord status: language group, then source name"),
                imageURL: anime.cover,
                resetTimer: resetTimer
            )
        )
    }

    // MARK: - Cancellation and typed logging

    private func cancelStreamLoad(outcome: PresentationEventOutcome) {
        if let operationID = streamLoadOperationID {
            logFinishedOnce(kind: .streamLoad, operationID: operationID, outcome: outcome)
        }
        streamLoadTask?.cancel()
        streamLoadTask = nil
        streamLoadOperationID = nil
    }

    private func cancelPreparation(outcome: PresentationEventOutcome) {
        if let operationID = preparationOperationID {
            logFinishedOnce(
                kind: .playerPreparation,
                operationID: operationID,
                outcome: outcome
            )
        }
        preparationTask?.cancel()
        preparationTask = nil
        preparationOperationID = nil
    }

    private func cancelSubtitleLoad(outcome: PresentationEventOutcome) {
        if let operationID = subtitleOperationID {
            logFinishedOnce(kind: .subtitleLoad, operationID: operationID, outcome: outcome)
        }
        subtitleTask?.cancel()
        subtitleTask = nil
        subtitleOperationID = nil
        activeSubtitleToken = nil
    }

    private func logStarted(kind: PresentationEventKind, operationID: UUID) {
        dependencies.presentationLogger.log(
            .started(feature: .videoPlayer, kind: kind, operationID: operationID)
        )
    }

    private func logFinishedOnce(
        kind: PresentationEventKind,
        operationID: UUID,
        outcome: PresentationEventOutcome
    ) {
        guard finalizedLogOperations.insert(operationID).inserted else { return }
        dependencies.presentationLogger.log(
            .finished(
                feature: .videoPlayer,
                kind: kind,
                operationID: operationID,
                outcome: outcome
            )
        )
    }

    // Exact task joins keep async tests deterministic without timing heuristics.
#if DEBUG
    func waitForCurrentStreamLoadForTesting() async {
        await streamLoadTask?.value
    }

    func waitForCurrentPreparationForTesting() async {
        await preparationTask?.value
    }

    func waitForCurrentSubtitleLoadForTesting() async {
        await subtitleTask?.value
    }

    func waitForCurrentProgressForTesting() async {
        await remoteProgressTask?.value
    }

    func waitForAllOperationsForTesting() async {
        while !testingOperationTasks.isEmpty {
            let tasks = Array(testingOperationTasks.values)
            for task in tasks {
                await task.value
            }
        }
    }

    private func retainTestingOperation(
        _ task: Task<Void, Never>,
        operationID: UUID
    ) {
        testingOperationTasks[operationID] = task
    }

    private func finishTestingOperation(_ operationID: UUID) {
        testingOperationTasks[operationID] = nil
    }
#else
    private func retainTestingOperation(
        _: Task<Void, Never>,
        operationID _: UUID
    ) {}

    private func finishTestingOperation(_: UUID) {}
#endif
}

private struct VideoSubtitleToken: Equatable {
    let url: String
    let language: String
    let format: String
    let isHardsub: Bool

    init(_ subtitle: Anime.Subtitle) {
        url = subtitle.url
        language = subtitle.language
        format = subtitle.format
        isHardsub = subtitle.isHardsub
    }
}
