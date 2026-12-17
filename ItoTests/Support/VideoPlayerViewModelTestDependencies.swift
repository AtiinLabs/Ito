import CoreGraphics
import Foundation
import ito_runner
@testable import Ito

enum VideoPlayerTestError: LocalizedError {
    case expected
    case secret(String)

    var errorDescription: String? {
        switch self {
        case .expected:
            return "expected video player failure"
        case .secret(let value):
            return value
        }
    }
}

@MainActor
final class VideoPlayerEventRecorder {
    private(set) var events: [String] = []

    func record(_ event: String) {
        events.append(event)
    }
}

@MainActor
final class VideoStreamLoaderFake: VideoStreamLoading {
    enum Response {
        case success([Anime.Video])
        case failure(any Error)
        case suspended
    }

    struct Request {
        let anime: Anime
        let episode: Anime.Episode
    }

    private struct Pending {
        let continuation: CheckedContinuation<[Anime.Video], any Error>
    }

    private struct PendingWaiter {
        let count: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    let events: VideoPlayerEventRecorder
    var responses: [Response] = []
    private(set) var requests: [Request] = []
    private var pending: [Pending] = []
    private var pendingWaiters: [PendingWaiter] = []

    init(events: VideoPlayerEventRecorder) {
        self.events = events
    }

    /// The operation of each stream request, in order.
    private(set) var operations: [PluginNetworkOperation] = []
    func videos(for anime: Anime, episode: Anime.Episode, operation: PluginNetworkOperation) async throws -> [Anime.Video] {
        operations.append(operation)
        events.record("stream")
        requests.append(Request(anime: anime, episode: episode))
        let response = responses.isEmpty ? .success([]) : responses.removeFirst()
        switch response {
        case .success(let videos):
            return videos
        case .failure(let error):
            throw error
        case .suspended:
            return try await withCheckedThrowingContinuation { continuation in
                pending.append(Pending(continuation: continuation))
                resumeSatisfiedWaiters()
            }
        }
    }

    func waitForPendingCount(_ count: Int) async {
        guard pending.count < count else { return }
        await withCheckedContinuation { continuation in
            pendingWaiters.append(PendingWaiter(count: count, continuation: continuation))
        }
    }

    func resolveFirst(with result: Result<[Anime.Video], any Error>) {
        guard !pending.isEmpty else { return }
        pending.removeFirst().continuation.resume(with: result)
    }

    private func resumeSatisfiedWaiters() {
        var remaining: [PendingWaiter] = []
        for waiter in pendingWaiters {
            if pending.count >= waiter.count {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        pendingWaiters = remaining
    }
}

@MainActor
final class VideoSubtitleLoaderFake: VideoSubtitleTextLoading {
    enum Response {
        case success(String)
        case failure(any Error)
        case suspended
    }

    private struct Pending {
        let url: String
        let continuation: CheckedContinuation<String, any Error>
    }

    private struct PendingWaiter {
        let url: String
        let count: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    var responses: [String: [Response]] = [:]
    private(set) var requestedURLs: [String] = []
    private var pending: [Pending] = []
    private var pendingWaiters: [PendingWaiter] = []

    func enqueue(_ response: Response, for url: String) {
        responses[url, default: []].append(response)
    }

    func data(from urlString: String, authority: NetworkRequestAuthority?) async throws -> Data {
        Data(try await text(from: urlString, authority: authority).utf8)
    }

    func text(from urlString: String, authority: NetworkRequestAuthority?) async throws -> String {
        requestedURLs.append(urlString)
        let response = responses[urlString]?.isEmpty == false
            ? responses[urlString]?.removeFirst()
            : .success("WEBVTT\n")
        switch response ?? .success("WEBVTT\n") {
        case .success(let text):
            return text
        case .failure(let error):
            throw error
        case .suspended:
            return try await withCheckedThrowingContinuation { continuation in
                pending.append(Pending(url: urlString, continuation: continuation))
                resumeSatisfiedWaiters()
            }
        }
    }

    func waitForPendingCount(_ count: Int, for url: String) async {
        guard pendingCount(for: url) < count else { return }
        await withCheckedContinuation { continuation in
            pendingWaiters.append(
                PendingWaiter(url: url, count: count, continuation: continuation)
            )
        }
    }

    func resolveFirst(for url: String, with result: Result<String, any Error>) {
        guard let index = pending.firstIndex(where: { $0.url == url }) else { return }
        pending.remove(at: index).continuation.resume(with: result)
    }

    private func pendingCount(for url: String) -> Int {
        pending.filter { $0.url == url }.count
    }

    private func resumeSatisfiedWaiters() {
        var remaining: [PendingWaiter] = []
        for waiter in pendingWaiters {
            if pendingCount(for: waiter.url) >= waiter.count {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        pendingWaiters = remaining
    }
}

@MainActor
final class VideoPlaybackSurfaceFake: VideoPlaybackSurface {}

@MainActor
final class VideoPlaybackPreparationFake: VideoPlaybackPreparation {
    let id: String

    init(id: String) {
        self.id = id
    }
}

@MainActor
final class VideoPlaybackCoordinatorFake: VideoPlaybackCoordinating {
    enum Response {
        case preparation(String)
        case invalid
        case suspended
        case refused(HostNetworkPolicyOutcome)
        case unavailableAudio
    }

    struct Request {
        let video: Anime.Video
        let authority: NetworkRequestAuthority?
        let audioPreference: VideoAudioPreference?
    }

    private struct Pending {
        let videoURL: String
        let continuation: CheckedContinuation<(any VideoPlaybackPreparation)?, Never>
    }

    private struct CountWaiter {
        let count: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private(set) var surface: (any VideoPlaybackSurface)?
    var networkRefusalHandler: (@MainActor (HostNetworkPolicyOutcome) -> Void)?
    var transportUpdateHandler: (@MainActor (VideoTransportState) -> Void)?
    private(set) var seekPositions: [Double] = []
    private var transportState = VideoTransportState.idle
    var responses: [String: [Response]] = [:]
    private(set) var requests: [Request] = []
    private(set) var activatedPreparationIDs: [String] = []
    private(set) var activatedStartTimes: [Double?] = []
    private(set) var observerInstallCount = 0
    private(set) var observerRemovalCount = 0
    private(set) var replacementCount = 0
    private(set) var playCount = 0
    private(set) var pauseCount = 0
    private(set) var shutdownCount = 0
    private var pending: [Pending] = []
    private var pendingWaiters: [CountWaiter] = []
    private var activationWaiters: [CountWaiter] = []
    private var hasObserver = false
    private var timeUpdate: (@MainActor (Double, Double) -> Void)?

    func enqueue(_ response: Response, for videoURL: String) {
        responses[videoURL, default: []].append(response)
    }

    func prepare(
        video: Anime.Video,
        authority: NetworkRequestAuthority?,
        audioPreference: VideoAudioPreference?
    ) async throws -> (any VideoPlaybackPreparation)? {
        requests.append(Request(video: video, authority: authority, audioPreference: audioPreference))
        let response = responses[video.url]?.isEmpty == false
            ? responses[video.url]?.removeFirst()
            : .preparation(video.url)
        switch response ?? .preparation(video.url) {
        case .preparation(let id):
            return VideoPlaybackPreparationFake(id: id)
        case .invalid:
            return nil
        case .refused(let outcome):
            throw outcome
        case .unavailableAudio:
            throw VideoAudioSelectionError.englishUnavailable
        case .suspended:
            return await withCheckedContinuation { continuation in
                pending.append(Pending(videoURL: video.url, continuation: continuation))
                resumePendingWaiters()
            }
        }
    }

    func activate(
        _ preparation: any VideoPlaybackPreparation,
        startTime: Double?,
        onTimeUpdate: @escaping @MainActor (Double, Double) -> Void
    ) -> Bool {
        guard let preparation = preparation as? VideoPlaybackPreparationFake else {
            return false
        }
        if surface == nil {
            surface = VideoPlaybackSurfaceFake()
        } else {
            replacementCount += 1
        }
        if !hasObserver {
            hasObserver = true
            observerInstallCount += 1
        }
        timeUpdate = onTimeUpdate
        activatedPreparationIDs.append(preparation.id)
        activatedStartTimes.append(startTime)
        playCount += 1
        resumeActivationWaiters()
        emitTransport(VideoTransportState(status: .playing, wantsPlayback: true, position: startTime ?? 0, duration: nil, itemGeneration: UInt64(activatedPreparationIDs.count)))
        return true
    }

    func play() {
        playCount += 1
        emitTransport(VideoTransportState(status: .playing, wantsPlayback: true, position: transportState.position, duration: transportState.duration, itemGeneration: transportState.itemGeneration))
    }

    func pause() {
        pauseCount += 1
        emitTransport(VideoTransportState(status: .paused, wantsPlayback: false, position: transportState.position, duration: transportState.duration, itemGeneration: transportState.itemGeneration))
    }

    @discardableResult
    func seek(to seconds: Double) -> Bool {
        guard seconds.isFinite, seconds >= 0 else { return false }
        seekPositions.append(seconds)
        emitTransport(VideoTransportState(status: transportState.status, wantsPlayback: transportState.wantsPlayback, position: seconds, duration: transportState.duration, itemGeneration: transportState.itemGeneration))
        return true
    }

    func seek(by offset: Double) -> Double? {
        guard let range = transportState.seekableRange else { return nil }
        let target = min(max(transportState.position + offset, range.lowerBound), range.upperBound)
        return seek(to: target) ? target : nil
    }

    func setPlaybackBoost(_ active: Bool) -> Bool {
        active && transportState.wantsPlayback
    }

    func requestThumbnail(at seconds: Double, completion: @escaping @MainActor (CGImage?) -> Void) {
        completion(nil)
    }

    func cancelThumbnail() {}
    func setThumbnailActive(_ active: Bool) {}

    func emitTransport(_ state: VideoTransportState) {
        transportState = state
        transportUpdateHandler?(state)
    }

    func shutdown() {
        shutdownCount += 1
        pauseCount += 1
        timeUpdate = nil
        if hasObserver {
            hasObserver = false
            observerRemovalCount += 1
        }
    }

    private(set) var pictureInPictureState = VideoPictureInPictureState()
    var pictureInPictureUpdateHandler: (@MainActor (VideoPictureInPictureState) -> Void)?
    var pictureInPictureRestoreHandler: (@MainActor (@escaping @MainActor (Bool) -> Void) -> Void)?
    private(set) var startPictureInPictureCount = 0
    private(set) var stopPictureInPictureCount = 0
    private(set) var subtitleBurnInCalls: [(cues: [VTTCue], style: VideoSubtitleStyle)] = []

    func startPictureInPicture() {
        startPictureInPictureCount += 1
    }

    func stopPictureInPicture() {
        stopPictureInPictureCount += 1
    }

    func setSubtitleBurnIn(cues: [VTTCue], style: VideoSubtitleStyle) {
        subtitleBurnInCalls.append((cues: cues, style: style))
    }

    /// Publishes a PiP state change as the coordinator would.
    func simulatePictureInPicture(_ state: VideoPictureInPictureState) {
        pictureInPictureState = state
        pictureInPictureUpdateHandler?(state)
    }

    /// Simulates a PiP start that never becomes active: transitioning, then stopped without ever being active.
    func simulatePictureInPictureFailedStart() {
        simulatePictureInPicture(VideoPictureInPictureState(isSupported: true, isPossible: true, isActive: false, isTransitioning: true))
        simulatePictureInPicture(VideoPictureInPictureState(isSupported: true, isPossible: true, isActive: false, isTransitioning: false))
    }

    /// Simulates PiP asking to restore the user interface. Reports failure when no restore handler is set.
    func simulateRestore(completion: @escaping @MainActor (Bool) -> Void) {
        guard let pictureInPictureRestoreHandler else {
            completion(false)
            return
        }
        pictureInPictureRestoreHandler(completion)
    }

    func emit(currentTime: Double, duration: Double) {
        timeUpdate?(currentTime, duration)
    }

    /// Stops the stream the way the production coordinator does when a policy change refuses it.
    func emitNetworkRefusal(_ outcome: HostNetworkPolicyOutcome) {
        networkRefusalHandler?(outcome)
    }

    func waitForPendingCount(_ count: Int) async {
        guard pending.count < count else { return }
        await withCheckedContinuation { continuation in
            pendingWaiters.append(CountWaiter(count: count, continuation: continuation))
        }
    }

    func waitForActivationCount(_ count: Int) async {
        guard activatedPreparationIDs.count < count else { return }
        await withCheckedContinuation { continuation in
            activationWaiters.append(CountWaiter(count: count, continuation: continuation))
        }
    }

    func resolveFirst(
        for videoURL: String,
        preparationID: String?
    ) {
        guard let index = pending.firstIndex(where: { $0.videoURL == videoURL }) else { return }
        let result = preparationID.map { VideoPlaybackPreparationFake(id: $0) }
        pending.remove(at: index).continuation.resume(returning: result)
    }

    private func resumePendingWaiters() {
        var remaining: [CountWaiter] = []
        for waiter in pendingWaiters {
            if pending.count >= waiter.count {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        pendingWaiters = remaining
    }

    private func resumeActivationWaiters() {
        var remaining: [CountWaiter] = []
        for waiter in activationWaiters {
            if activatedPreparationIDs.count >= waiter.count {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        activationWaiters = remaining
    }
}

@MainActor
final class VideoPlayerHistoryFake: VideoPlayerHistoryRecording {
    struct Request {
        let anime: Anime
        let episodeKey: String
        let episodeTitle: String?
        let episodeNumber: Float?
        let language: String?
        let format: HistoryReaderFormat
        let pluginID: String
    }

    let events: VideoPlayerEventRecorder
    private(set) var requests: [Request] = []

    init(events: VideoPlayerEventRecorder) {
        self.events = events
    }

    func recordEpisode(of anime: Anime, episode: HistoryChapter, pluginID: String) {
        events.record("history")
        requests.append(
            Request(
                anime: anime,
                episodeKey: episode.key,
                episodeTitle: episode.title,
                episodeNumber: episode.number,
                language: episode.scanlator,
                format: episode.format,
                pluginID: pluginID
            )
        )
    }
}

@MainActor
final class VideoPlayerProgressFake: VideoPlayerProgressTracking {
    enum Response {
        case success
        case failure(any Error)
        case suspended
    }

    struct Request {
        let context: PluginCompletionContext
        let episodeID: String
        let episodeNumber: Float?
    }

    let events: VideoPlayerEventRecorder
    var responses: [Response] = []
    private(set) var requests: [Request] = []
    private(set) var capturedContexts: [PluginCompletionContext] = []
    var originatingEpoch: String? = "epoch"
    /// Seconds an episode starts at, keyed by episode.
    var savedTimes: [String: Double] = [:]
    private(set) var savedTimeWrites: [Double] = []
    private var pending: [CheckedContinuation<Void, any Error>] = []
    private var pendingWaiters: [CheckedContinuation<Void, Never>] = []
    private var requestWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var savedTimeWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    init(events: VideoPlayerEventRecorder) {
        self.events = events
    }

    func captureCompletionContext(
        media: MediaIdentity,
        mediaKey: String
    ) -> PluginCompletionContext {
        let context = PluginCompletionContext(
            media: media,
            mediaKey: mediaKey,
            originatingEpoch: originatingEpoch
        )
        capturedContexts.append(context)
        return context
    }

    func markEpisodeWatched(
        context: PluginCompletionContext,
        episodeID: String,
        episodeNumber: Float?
    ) async throws {
        events.record("progress")
        requests.append(
            Request(context: context, episodeID: episodeID, episodeNumber: episodeNumber)
        )
        let readyWaiters = requestWaiters.filter { requests.count >= $0.count }
        requestWaiters.removeAll { requests.count >= $0.count }
        readyWaiters.forEach { $0.continuation.resume() }
        let response = responses.isEmpty ? .success : responses.removeFirst()
        switch response {
        case .success:
            return
        case .failure(let error):
            throw error
        case .suspended:
            return try await withCheckedThrowingContinuation { continuation in
                pending.append(continuation)
                let waiters = pendingWaiters
                pendingWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
    }

    func waitUntilPending() async {
        guard pending.isEmpty else { return }
        await withCheckedContinuation { pendingWaiters.append($0) }
    }

    func waitUntilRequestCount(_ count: Int) async {
        guard requests.count < count else { return }
        await withCheckedContinuation { requestWaiters.append((count: count, continuation: $0)) }
    }

    func waitUntilSavedTimeWriteCount(_ count: Int) async {
        guard savedTimeWrites.count < count else { return }
        await withCheckedContinuation { savedTimeWaiters.append((count: count, continuation: $0)) }
    }

    func savedPlaybackTime(media: MediaIdentity, episodeID: String) -> Double? {
        _ = media
        return savedTimes[episodeID]
    }

    func savePlaybackTime(_ seconds: Double, media: MediaIdentity, episodeID: String) async throws {
        _ = media
        savedTimeWrites.append(seconds)
        savedTimes[episodeID] = seconds
        let readyWaiters = savedTimeWaiters.filter { savedTimeWrites.count >= $0.count }
        savedTimeWaiters.removeAll { savedTimeWrites.count >= $0.count }
        readyWaiters.forEach { $0.continuation.resume() }
    }

    func resolveFirst(with result: Result<Void, any Error>) {
        guard !pending.isEmpty else { return }
        pending.removeFirst().resume(with: result)
    }
}

@MainActor
final class VideoPlayerTrackerFake: VideoPlayerTrackerUpdating {
    let events: VideoPlayerEventRecorder
    var anilistID: String?
    private(set) var requests: [(media: MediaIdentity, progress: Int)] = []
    var suspendedRequestIndices: Set<Int> = []
    private var pending: [Int: CheckedContinuation<Void, Never>] = [:]
    private var requestWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    init(events: VideoPlayerEventRecorder) {
        self.events = events
    }

    func videoPlayerAnilistID(for media: MediaIdentity) -> String? {
        _ = media
        return anilistID
    }

    func updateVideoProgress(
        media: MediaIdentity,
        progress: Int,
        shouldContinue: @escaping @MainActor () -> Bool
    ) async {
        guard shouldContinue() else { return }
        events.record("tracker")
        requests.append((media: media, progress: progress))
        let requestIndex = requests.count - 1
        let readyWaiters = requestWaiters.filter { requests.count >= $0.count }
        requestWaiters.removeAll { requests.count >= $0.count }
        readyWaiters.forEach { $0.continuation.resume() }

        guard suspendedRequestIndices.contains(requestIndex) else { return }
        await withCheckedContinuation { pending[requestIndex] = $0 }
    }

    func waitUntilRequestCount(_ count: Int) async {
        guard requests.count < count else { return }
        await withCheckedContinuation { requestWaiters.append((count: count, continuation: $0)) }
    }

    func releaseRequest(at index: Int) {
        pending.removeValue(forKey: index)?.resume()
    }
}

@MainActor
final class VideoPlayerPresenceFake: VideoPlayerPresencePresenting {
    private(set) var presented: [VideoPlayerPresence] = []
    private(set) var clearCount = 0

    func presentVideoPlayerPresence(_ presence: VideoPlayerPresence) {
        presented.append(presence)
    }

    func clearVideoPlayerPresence() {
        clearCount += 1
    }
}

@MainActor
final class VideoPlayerPluginMetadataFake: VideoPlayerPluginMetadataProviding {
    var displayName: String?

    func videoPlayerPluginDisplayName(for pluginID: String) -> String? {
        _ = pluginID
        return displayName
    }
}

@MainActor
struct VideoPlayerTestSubject {
    let viewModel: VideoPlayerViewModel
    let events: VideoPlayerEventRecorder
    let streamLoader: VideoStreamLoaderFake
    let subtitleLoader: VideoSubtitleLoaderFake
    let playback: VideoPlaybackCoordinatorFake
    let history: VideoPlayerHistoryFake
    let progress: VideoPlayerProgressFake
    let tracker: VideoPlayerTrackerFake
    let presence: VideoPlayerPresenceFake
    let metadata: VideoPlayerPluginMetadataFake
    let logger: PresentationEventCaptureSpy
}

@MainActor
func makeVideoPlayerSubject(
    anime: Anime = Anime(key: "anime", title: "Anime"),
    episode: Anime.Episode = Anime.Episode(key: "episode", title: "Episode 1", episode: 1),
    pluginID: String = "plugin.test",
    progressOverride: (any VideoPlayerProgressTracking)? = nil,
    aniSkip: (any AniSkipLoading)? = nil,
    malID: Int? = nil,
    resolveAniSkipMALID: (@Sendable (String) async throws -> Int?)? = nil,
    autoplayNextEpisode: @escaping @MainActor () -> Bool = { false }
) -> VideoPlayerTestSubject {
    let events = VideoPlayerEventRecorder()
    let streamLoader = VideoStreamLoaderFake(events: events)
    let subtitleLoader = VideoSubtitleLoaderFake()
    let playback = VideoPlaybackCoordinatorFake()
    let history = VideoPlayerHistoryFake(events: events)
    let progress = VideoPlayerProgressFake(events: events)
    let tracker = VideoPlayerTrackerFake(events: events)
    let presence = VideoPlayerPresenceFake()
    let metadata = VideoPlayerPluginMetadataFake()
    let logger = PresentationEventCaptureSpy()
    var dependencies = PreparedVideoPlayerDependencies(
        progress: progressOverride ?? progress,
        history: history,
        tracker: tracker,
        presence: presence,
        pluginMetadata: metadata,
        subtitleLoader: subtitleLoader,
        makePlaybackCoordinator: { playback },
        presentationLogger: logger
    )
    dependencies.autoplayNextEpisode = autoplayNextEpisode
    let viewModel = VideoPlayerViewModel(
        streamLoader: streamLoader,
        pluginID: pluginID,
        anime: anime,
        episode: episode,
        dependencies: dependencies,
        aniSkip: aniSkip,
        malID: malID,
        resolveAniSkipMALID: resolveAniSkipMALID
    )
    return VideoPlayerTestSubject(
        viewModel: viewModel,
        events: events,
        streamLoader: streamLoader,
        subtitleLoader: subtitleLoader,
        playback: playback,
        history: history,
        progress: progress,
        tracker: tracker,
        presence: presence,
        metadata: metadata,
        logger: logger
    )
}

func video(
    _ url: String,
    quality: String = "1080p",
    headers: [String: String]? = nil,
    audioTracks: [Anime.AudioTrack]? = nil,
    subtitles: [Anime.Subtitle]? = nil
) -> Anime.Video {
    Anime.Video(
        url: url,
        quality: quality,
        headers: headers,
        audioTracks: audioTracks,
        subtitles: subtitles
    )
}

func subtitle(
    _ url: String,
    language: String,
    isHardsub: Bool = false
) -> Anime.Subtitle {
    Anime.Subtitle(
        url: url,
        language: language,
        format: "vtt",
        isHardsub: isHardsub
    )
}
