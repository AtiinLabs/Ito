import AVFoundation
import Combine
import Foundation
import ito_runner

@MainActor
protocol VideoStreamLoading: AnyObject {
    func videos(for anime: Anime, episode: Anime.Episode, operation: PluginNetworkOperation) async throws -> [Anime.Video]
}

@MainActor
final class ItoRunnerVideoStreamLoader: VideoStreamLoading {
    let runner: ItoRunner
    private let pluginID: String
    private let contexts: PluginNetworkContexts

    init(runner: ItoRunner, pluginID: String, contexts: PluginNetworkContexts) {
        self.runner = runner
        self.pluginID = pluginID
        self.contexts = contexts
    }

    func videos(for anime: Anime, episode: Anime.Episode, operation: PluginNetworkOperation) async throws -> [Anime.Video] {
        let context = contexts.context(pluginID: pluginID, operation)
        return try await pluginCall {
            try await runner.getEpisodeVideos(anime: anime, episode: episode, context: context)
        }
    }
}

@MainActor
protocol VideoSubtitleTextLoading: AnyObject {
    func text(from urlString: String, authority: NetworkRequestAuthority?) async throws -> String
}

extension VideoSubtitleTextLoading {
    func text(from urlString: String) async throws -> String {
        try await text(from: urlString, authority: nil)
    }
}

enum VideoSubtitleLoaderError: Error {
    case invalidURL
    case nonUTF8Data
}

@MainActor
final class URLSessionVideoSubtitleLoader: VideoSubtitleTextLoading {
    private let session: URLSession
    /// Where the subtitle download gets its authority. A subtitle is part of what the viewer asked to watch, so it
    /// is foreground reading; without a provider (tests) the request is not gated.
    private let authorities: AppNetworkAuthorityProvider?

    init(session: URLSession = URLSession(configuration: .default), authorities: AppNetworkAuthorityProvider? = nil) {
        self.session = session
        self.authorities = authorities
    }

    func text(from urlString: String, authority: NetworkRequestAuthority?) async throws -> String {
        guard let url = URL(string: urlString) else {
            throw VideoSubtitleLoaderError.invalidURL
        }
        let transport = PolicyHTTPTransport(session: session, authority: authority ?? authorities?.authority(purpose: .foregroundReading))
        let (data, _) = try await transport.data(for: URLRequest(url: url))
        guard let text = String(data: data, encoding: .utf8) else {
            throw VideoSubtitleLoaderError.nonUTF8Data
        }
        return text
    }
}

@MainActor
protocol VideoPlaybackSurface: AnyObject {}

@MainActor
protocol VideoPlaybackPreparation: AnyObject {}

nonisolated enum VideoPlaybackStatus: Equatable, Sendable {
    case paused
    case waiting
    case playing
    case ended
    case failed
}

nonisolated struct VideoTransportState: Equatable, Sendable {
    let status: VideoPlaybackStatus
    let wantsPlayback: Bool
    let position: Double
    let duration: Double?
    let itemGeneration: UInt64
    let seekableRange: ClosedRange<Double>?

    init(status: VideoPlaybackStatus, wantsPlayback: Bool, position: Double, duration: Double?, itemGeneration: UInt64, seekableRange: ClosedRange<Double>? = nil) {
        self.status = status
        self.wantsPlayback = wantsPlayback
        self.position = position
        self.duration = duration
        self.itemGeneration = itemGeneration
        self.seekableRange = seekableRange
    }

    static let idle = Self(
        status: .paused,
        wantsPlayback: false,
        position: 0,
        duration: nil,
        itemGeneration: 0
    )
}

enum VideoAudioPreference: Equatable {
    case japanese
    case english(sharedStream: Bool)

    /// These sources use SUB and DUB as standalone, English-language stream labels.
    static func forStream(_ video: Anime.Video, among videos: [Anime.Video], pluginID: String) -> Self? {
        guard pluginID == "com.kunihir0.anikoto" || pluginID == "com.kunihir0.hianime" else { return nil }
        let labels = video.quality.split(whereSeparator: \.isWhitespace)
        if labels.contains("DUB") {
            let shared = videos.contains {
                $0.url == video.url && ($0.headers ?? [:]) == (video.headers ?? [:])
                    && $0.quality.split(whereSeparator: \.isWhitespace).contains("SUB")
            }
            return .english(sharedStream: shared)
        }
        return labels.contains("SUB") ? .japanese : nil
    }

    func matches(_ tag: String?) -> Bool {
        let base = tag?.split(separator: "-", maxSplits: 1).first?.lowercased()
        switch self {
        case .japanese: return base == "ja" || base == "jpn"
        case .english: return base == "en" || base == "eng"
        }
    }

    func requiresMatch(hasTaggedAudio: Bool) -> Bool {
        guard case .english(let sharedStream) = self else { return false }
        return sharedStream || hasTaggedAudio
    }
}

enum VideoAudioSelectionError: LocalizedError {
    case englishUnavailable

    var errorDescription: String? {
        String(localized: "English audio isn’t available for this stream.", comment: "Video player: selecting a dub stream with no English audio option")
    }
}

@MainActor
protocol VideoPlaybackCoordinating: AnyObject {
    var surface: (any VideoPlaybackSurface)? { get }
    var transportUpdateHandler: (@MainActor (VideoTransportState) -> Void)? { get set }

    /// Called when a live policy change stops admitting the playing stream, after playback was stopped.
    var networkRefusalHandler: (@MainActor (HostNetworkPolicyOutcome) -> Void)? { get set }

    /// Admits and prepares `video`. A refusal by the network policy is thrown as its typed outcome before any
    /// remote asset exists; a nil result is a video that cannot be played for another reason.
    func prepare(
        video: Anime.Video,
        authority: NetworkRequestAuthority?,
        audioPreference: VideoAudioPreference?
    ) async throws -> (any VideoPlaybackPreparation)?
    /// Starts playing `preparation`, from `startTime` seconds when given.
    func activate(
        _ preparation: any VideoPlaybackPreparation,
        startTime: Double?,
        onTimeUpdate: @escaping @MainActor (Double, Double) -> Void
    ) -> Bool
    func play()
    func pause()
    @discardableResult func seek(to seconds: Double) -> Bool
    @discardableResult func seek(by offset: Double) -> Double?
    @discardableResult func setPlaybackBoost(_ active: Bool) -> Bool
    func requestThumbnail(at seconds: Double, completion: @escaping @MainActor (CGImage?) -> Void)
    func cancelThumbnail()
    func setThumbnailActive(_ active: Bool)
    func shutdown()
}

@MainActor
final class AVPlayerVideoPlaybackSurface: VideoPlaybackSurface {
    let player: AVPlayer

    /// Per-player gain; this never changes the device's system volume.
    var volume: Float {
        get { player.volume }
        set { player.volume = min(max(newValue, 0), 1) }
    }

    init(player: AVPlayer) {
        self.player = player
    }
}

@MainActor
final class AVPlayerVideoPlaybackPreparation: VideoPlaybackPreparation {
    let item: AVPlayerItem
    let authority: NetworkRequestAuthority?

    init(item: AVPlayerItem, authority: NetworkRequestAuthority?) {
        self.item = item
        self.authority = authority
    }
}

extension VideoPlaybackCoordinating {
    func prepare(video: Anime.Video, authority: NetworkRequestAuthority? = nil) async throws -> (any VideoPlaybackPreparation)? {
        try await prepare(video: video, authority: authority, audioPreference: nil)
    }
}

@MainActor
protocol VideoAudioSessionManaging: AnyObject {
    func activateForPlayback(completion: @escaping @MainActor @Sendable () -> Void)
    func deactivateAfterPlayback()
}

@MainActor
final class AVAudioSessionVideoPlaybackManager: VideoAudioSessionManaging {
#if os(iOS)
    private static let worker = DispatchQueue(label: "moe.itoapp.ito.video-audio-session")
    private static var owners = Set<ObjectIdentifier>()
#endif

    func activateForPlayback(completion: @escaping @MainActor @Sendable () -> Void) {
#if os(iOS)
        Self.owners.insert(ObjectIdentifier(self))
        // Category changes and activation can both block. Serialize the process-wide session
        // off the main thread, including on systems without asynchronous activation APIs.
        Self.worker.async {
            let session = AVAudioSession.sharedInstance()
            if session.category != .playback || session.mode != .moviePlayback || !session.categoryOptions.isEmpty {
                try? session.setCategory(.playback, mode: .moviePlayback, options: [])
            }
            try? session.setActive(true)
            Task { @MainActor in completion() }
        }
#else
        completion()
#endif
    }

    func deactivateAfterPlayback() {
#if os(iOS)
        guard Self.owners.remove(ObjectIdentifier(self)) != nil, Self.owners.isEmpty else { return }
        Self.worker.async {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
#endif
    }
}

/// Plays through `AVPlayer`.
///
/// What the network policy can enforce here is limited by AVFoundation. It is decided before the asset is
/// constructed and again when playback is activated; the system's expensive and constrained network flags are
/// set on the asset from the same decision; and a later policy change that stops admitting the stream stops it
/// at once. AVFoundation fetches HLS playlists, segments, keys and their adaptive retries internally, without a
/// per-request or redirect hook, so none of those individual requests is checked. The two flags are the only
/// per-request control, and they are the system's rule, not the host's policy. Video playback is therefore
/// outside any strict offline guarantee.
@MainActor
final class AVPlayerVideoPlaybackCoordinator: VideoPlaybackCoordinating {
    private(set) var surface: (any VideoPlaybackSurface)?
    var transportUpdateHandler: (@MainActor (VideoTransportState) -> Void)?
    var networkRefusalHandler: (@MainActor (HostNetworkPolicyOutcome) -> Void)?

    private let audioSession: any VideoAudioSessionManaging
    private var ownsAudioSession = false
    private var audioActivationID: UUID?
    private var player: AVPlayer?
    private var periodicObserverToken: Any?
    private var observerGeneration: UInt64 = 0
    private var timeUpdate: (@MainActor (Double, Double) -> Void)?
    private var readyObservation: NSKeyValueObservation?
    private var itemStatusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var policyObservation: AnyCancellable?
    private var networkObservationID: UUID?
    private var itemGeneration: UInt64 = 0
    private var seekGeneration: UInt64 = 0
    private var pendingSeekTarget: Double?
    private var isPlaybackBoosted = false
    private var isSeeking = false
    private var initialSeekTarget: Double?
    private var hasActivatedItem = false
    private var transportState = VideoTransportState.idle
    private var thumbnailGenerator: (any VideoFrameGenerating)?
    private var thumbnailRequestID: UUID?
    private var isThumbnailActive = true
    private let makeThumbnailGenerator: @MainActor (AVAsset) -> any VideoFrameGenerating
    private var activeAuthority: NetworkRequestAuthority?
#if DEBUG
    var onPolicyEvaluation: (() -> Void)?
#endif

    init(
        audioSession: any VideoAudioSessionManaging = AVAudioSessionVideoPlaybackManager(),
        makeThumbnailGenerator: @escaping @MainActor (AVAsset) -> any VideoFrameGenerating = { VideoThumbnailGenerator(asset: $0) }
    ) {
        self.audioSession = audioSession
        self.makeThumbnailGenerator = makeThumbnailGenerator
    }

    func prepare(
        video: Anime.Video,
        authority: NetworkRequestAuthority?,
        audioPreference: VideoAudioPreference?
    ) async throws -> (any VideoPlaybackPreparation)? {
        guard let url = URL(string: video.url) else { return nil }
        var options = Self.assetOptions(for: video)
        let scheme = url.scheme?.lowercased()
        let remoteAuthority = scheme == "http" || scheme == "https" ? authority : nil
        if let authority = remoteAuthority {
            try authority.check()
            options[AVURLAssetAllowsExpensiveNetworkAccessKey] = authority.admitsExpensivePath
            options[AVURLAssetAllowsConstrainedNetworkAccessKey] = authority.admitsConstrainedPath
        }
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        if let audioPreference {
            let group = try await withTaskCancellationHandler {
                try await asset.loadMediaSelectionGroup(for: .audible)
            } onCancel: {
                asset.cancelLoading()
            }
            try Task.checkCancellation()
            if let remoteAuthority { try remoteAuthority.check() }
            if let group, let option = group.options.first(where: { audioPreference.matches($0.extendedLanguageTag) }) {
                item.select(option, in: group)
            } else if audioPreference.requiresMatch(hasTaggedAudio: group?.options.contains(where: {
                if let tag = $0.extendedLanguageTag { return !tag.isEmpty && tag != "und" }
                return false
            }) ?? false) {
                throw VideoAudioSelectionError.englishUnavailable
            }
        }
        return AVPlayerVideoPlaybackPreparation(item: item, authority: remoteAuthority)
    }

    static func assetOptions(for video: Anime.Video) -> [String: Any] {
        guard let headers = video.headers, !headers.isEmpty else { return [:] }
        return ["AVURLAssetHTTPHeaderFieldsKey": headers]
    }

    func activate(
        _ preparation: any VideoPlaybackPreparation,
        startTime: Double?,
        onTimeUpdate: @escaping @MainActor (Double, Double) -> Void
    ) -> Bool {
        guard let preparation = preparation as? AVPlayerVideoPlaybackPreparation else { return false }
        if let authority = preparation.authority {
            do {
                try authority.check()
            } catch let outcome as HostNetworkPolicyOutcome {
                networkRefusalHandler?(outcome)
                return false
            } catch {
                return false
            }
            observePolicy(authority)
        } else {
            policyObservation = nil
            networkObservationID = nil
        }

        let preserveIntent = hasActivatedItem
        itemGeneration &+= 1
        invalidateItemObservations()
        activeAuthority = preparation.authority
        timeUpdate = onTimeUpdate
        if let player {
            player.pause()
            player.replaceCurrentItem(with: preparation.item)
        } else {
            let player = AVPlayer(playerItem: preparation.item)
            self.player = player
            surface = AVPlayerVideoPlaybackSurface(player: player)
            observeTimeControl(of: player)
        }
        hasActivatedItem = true
        let wantsPlayback = preserveIntent ? transportState.wantsPlayback : true
        publish(
            status: .waiting,
            wantsPlayback: wantsPlayback,
            position: 0,
            duration: nil
        )
        observeItem(preparation.item, generation: itemGeneration)
        observeEnd(of: preparation.item, generation: itemGeneration)
        installPeriodicObserverIfNeeded()
        if let startTime, startTime > 0, startTime.isFinite {
            beginInitialSeek(preparation.item, to: startTime, generation: itemGeneration)
        } else {
            applyPlaybackIntent()
        }
        return true
    }

    private func observeItem(_ item: AVPlayerItem, generation: UInt64) {
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(item, generation: generation) else { return }
                self.refreshTransportStatus()
                self.startInitialSeekIfReady(item, generation: generation, seekID: self.seekGeneration)
            }
        }
    }

    private func observeTimeControl(of player: AVPlayer) {
        timeControlObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            Task { @MainActor [weak self, weak player] in
                guard let self, let player, self.player === player else { return }
                self.refreshTransportStatus()
            }
        }
    }

    private func observeEnd(of item: AVPlayerItem, generation: UInt64) {
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(item, generation: generation) else { return }
                self.isSeeking = false
                self.pendingSeekTarget = nil
                self.isPlaybackBoosted = false
                self.publish(status: .ended, wantsPlayback: false, position: self.currentPosition, duration: self.currentDuration)
            }
        }
    }

    private func refreshTransportStatus() {
        guard let player, let item = player.currentItem else { return }
        let status: VideoPlaybackStatus
        switch item.status {
        case .failed:
            status = .failed
        case .unknown:
            status = .waiting
        case .readyToPlay:
            switch player.timeControlStatus {
            case .playing:
                status = .playing
            case .waitingToPlayAtSpecifiedRate:
                status = .waiting
            case .paused:
                status = .paused
            @unknown default:
                status = .waiting
            }
        @unknown default:
            status = .failed
        }
        let resolved = transportState.status == .ended && !transportState.wantsPlayback ? .ended : status
        publish(status: resolved, wantsPlayback: status == .failed ? false : transportState.wantsPlayback, position: transportState.position, duration: currentDuration)
    }

    private func beginInitialSeek(_ item: AVPlayerItem, to seconds: Double, generation: UInt64) {
        isSeeking = true
        seekGeneration &+= 1
        let seekID = seekGeneration
        initialSeekTarget = seconds
        readyObservation = item.observe(\.seekableTimeRanges, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                self?.startInitialSeekIfReady(item, generation: generation, seekID: seekID)
            }
        }
    }

    private func startInitialSeekIfReady(_ item: AVPlayerItem, generation: UInt64, seekID: UInt64) {
        guard isCurrent(item, generation: generation), seekGeneration == seekID,
              item.status == .readyToPlay, let seconds = initialSeekTarget,
              let range = currentSeekableRange else { return }
        initialSeekTarget = nil
        readyObservation = nil
        let target = min(max(seconds, range.lowerBound), range.upperBound)
        performSeek(item, target: CMTime(seconds: target, preferredTimescale: 600), generation: generation, seekID: seekID)
    }

    private func performSeek(
        _ item: AVPlayerItem,
        target: CMTime,
        generation: UInt64,
        seekID: UInt64
    ) {
        pendingSeekTarget = target.seconds
        item.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(item, generation: generation), self.seekGeneration == seekID else { return }
                self.isSeeking = false
                self.pendingSeekTarget = nil
                if finished {
                    self.publish(
                        status: self.transportState.wantsPlayback ? .waiting : .paused,
                        wantsPlayback: self.transportState.wantsPlayback,
                        position: self.currentPosition,
                        duration: self.currentDuration
                    )
                    self.applyPlaybackIntent()
                }
            }
        }
    }

    func play() {
        guard let player, player.currentItem != nil else { return }
        if transportState.status == .ended {
            publish(status: .waiting, wantsPlayback: true, position: transportState.position, duration: transportState.duration)
            _ = seek(to: 0)
            applyPlaybackIntent()
            return
        }
        publish(status: transportState.status, wantsPlayback: true, position: transportState.position, duration: transportState.duration)
        applyPlaybackIntent(reactivateAudio: true)
    }

    func pause() {
        guard let player else { return }
        isPlaybackBoosted = false
        publish(status: transportState.status, wantsPlayback: false, position: transportState.position, duration: transportState.duration)
        player.pause()
    }

    @discardableResult
    func seek(to seconds: Double) -> Bool {
        guard seconds.isFinite, seconds >= 0, let player, let item = player.currentItem,
              item.status == .readyToPlay, let range = currentSeekableRange, range.contains(seconds) else { return false }
        seekGeneration &+= 1
        let seekID = seekGeneration
        isSeeking = true
        performSeek(
            item,
            target: CMTime(seconds: seconds, preferredTimescale: 600),
            generation: itemGeneration,
            seekID: seekID
        )
        return true
    }

    func seek(by offset: Double) -> Double? {
        guard offset.isFinite, let range = currentSeekableRange else { return nil }
        let position = pendingSeekTarget ?? currentPosition
        let target = min(max(position + offset, range.lowerBound), range.upperBound)
        guard target != position, seek(to: target) else { return nil }
        return target
    }

    func setPlaybackBoost(_ active: Bool) -> Bool {
        guard let player, player.currentItem != nil else { return false }
        if active, !transportState.wantsPlayback { return false }
        if isPlaybackBoosted != active {
            isPlaybackBoosted = active
            if transportState.wantsPlayback {
                applyPlaybackIntent()
            }
        }
        return isPlaybackBoosted
    }

    private var currentStatus: VideoPlaybackStatus {
        guard let player, let item = player.currentItem else { return .paused }
        if item.status == .failed { return .failed }
        guard item.status == .readyToPlay else { return .waiting }
        if transportState.status == .ended, !transportState.wantsPlayback { return .ended }
        switch player.timeControlStatus {
        case .playing: return .playing
        case .waitingToPlayAtSpecifiedRate: return .waiting
        case .paused: return .paused
        @unknown default: return .waiting
        }
    }

    private var currentPosition: Double {
        let seconds = player?.currentTime().seconds ?? 0
        return seconds.isFinite ? max(0, seconds) : 0
    }

    private var currentDuration: Double? {
        guard let seconds = player?.currentItem?.duration.seconds, seconds.isFinite, seconds >= 0 else { return nil }
        return seconds
    }

    private var currentSeekableRange: ClosedRange<Double>? {
        guard let item = player?.currentItem else { return nil }
        for value in item.seekableTimeRanges {
            let range = value.timeRangeValue
            let start = range.start.seconds
            let end = CMTimeRangeGetEnd(range).seconds
            if start.isFinite, end.isFinite, start >= 0, end > start {
                return start...end
            }
        }
        return nil
    }

    private func applyPlaybackIntent(reactivateAudio: Bool = false) {
        guard let player, let item = player.currentItem, !isSeeking else { return }
        guard transportState.wantsPlayback else {
            player.pause()
            return
        }
        guard item.status != .failed, transportState.status != .ended else { return }
        guard audioActivationID == nil else { return }
        if !ownsAudioSession || reactivateAudio {
            let activationID = UUID()
            audioActivationID = activationID
            ownsAudioSession = true
            audioSession.activateForPlayback { [weak self] in
                guard let self, self.audioActivationID == activationID else { return }
                self.audioActivationID = nil
                self.applyPlaybackIntent()
            }
            return
        }
        if let activeAuthority {
            do {
                try activeAuthority.checkLiveSurface()
            } catch let outcome as HostNetworkPolicyOutcome {
                stopForRefusal(outcome)
                return
            } catch {
                return
            }
        }
        if isPlaybackBoosted {
            player.rate = 2
        } else {
            player.play()
        }
    }

    private func releaseAudioSession() {
        audioActivationID = nil
        guard ownsAudioSession else { return }
        ownsAudioSession = false
        audioSession.deactivateAfterPlayback()
    }

    private func publish(status: VideoPlaybackStatus, wantsPlayback: Bool, position: Double, duration: Double?) {
        publish(VideoTransportState(
            status: status,
            wantsPlayback: wantsPlayback,
            position: position,
            duration: duration,
            itemGeneration: itemGeneration,
            seekableRange: currentSeekableRange
        ))
    }

    private func publish(_ state: VideoTransportState) {
        guard state != transportState else { return }
        transportState = state
        transportUpdateHandler?(state)
    }

    func requestThumbnail(at seconds: Double, completion: @escaping @MainActor (CGImage?) -> Void) {
        cancelThumbnail()
        guard isThumbnailActive, seconds.isFinite, let item = player?.currentItem,
              let range = currentSeekableRange, range.contains(seconds),
              let asset = item.asset as? AVURLAsset else {
            completion(nil)
            return
        }
        guard asset.url.isFileURL || activeAuthority != nil else {
            completion(nil)
            return
        }
        do { try activeAuthority?.checkInteractive() } catch {
            completion(nil)
            return
        }
        if thumbnailGenerator == nil { thumbnailGenerator = makeThumbnailGenerator(asset) }
        let requestID = UUID()
        thumbnailRequestID = requestID
        let generation = itemGeneration
        thumbnailGenerator?.request(at: seconds) { [weak self, weak item] image in
            guard let self, let item, self.isThumbnailActive, self.thumbnailRequestID == requestID,
                  self.isCurrent(item, generation: generation) else { return }
            self.thumbnailRequestID = nil
            do { try self.activeAuthority?.checkInteractive() } catch {
                completion(nil)
                return
            }
            completion(image)
        }
    }

    func cancelThumbnail() {
        thumbnailRequestID = nil
        thumbnailGenerator?.cancel()
    }

    func setThumbnailActive(_ active: Bool) {
        isThumbnailActive = active
        if !active { cancelThumbnail() }
    }

    private func isCurrent(_ item: AVPlayerItem, generation: UInt64) -> Bool {
        generation == itemGeneration && player?.currentItem === item
    }

    private func invalidateItemObservations() {
        cancelThumbnail()
        thumbnailGenerator = nil
        activeAuthority = nil
        readyObservation = nil
        initialSeekTarget = nil
        pendingSeekTarget = nil
        isPlaybackBoosted = false
        observerGeneration &+= 1
        if let periodicObserverToken, let player {
            player.removeTimeObserver(periodicObserverToken)
            self.periodicObserverToken = nil
        }
        itemStatusObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        seekGeneration &+= 1
        isSeeking = false
    }

    /// Best-effort stop of this stream on a source, revision or path refusal. Internal AVFoundation requests
    /// already in flight are outside the delegate boundary.
    private func observePolicy(_ authority: NetworkRequestAuthority) {
        let id = UUID()
        networkObservationID = id
        policyObservation = authority.changes.sink { @Sendable [weak self] _ in
            Task { @MainActor in
                guard let self, self.networkObservationID == id else { return }
#if DEBUG
                defer { self.onPolicyEvaluation?() }
#endif
                do { try authority.checkInteractive() } catch { self.cancelThumbnail() }
                do {
                    try authority.checkLiveSurface()
                } catch let outcome as HostNetworkPolicyOutcome {
                    self.stopForRefusal(outcome)
                } catch {}
            }
        }
    }

    private func stopForRefusal(_ outcome: HostNetworkPolicyOutcome) {
        policyObservation = nil
        networkObservationID = nil
        invalidateItemObservations()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        timeUpdate = nil
        itemGeneration &+= 1
        hasActivatedItem = false
        releaseAudioSession()
        publish(status: .failed, wantsPlayback: false, position: transportState.position, duration: transportState.duration)
        networkRefusalHandler?(outcome)
    }

    func shutdown() {
        policyObservation = nil
        networkObservationID = nil
        invalidateItemObservations()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        timeUpdate = nil
        itemGeneration &+= 1
        hasActivatedItem = false
        publish(status: .paused, wantsPlayback: false, position: transportState.position, duration: nil)
        player = nil
        surface = nil
        timeControlObservation = nil
        releaseAudioSession()
    }

    private func installPeriodicObserverIfNeeded() {
        guard periodicObserverToken == nil, let player, let item = player.currentItem, let timeUpdate else { return }
        observerGeneration &+= 1
        let generation = observerGeneration
        let activeItemGeneration = itemGeneration
        periodicObserverToken = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.periodicObserverToken != nil,
                      self.observerGeneration == generation, !self.isSeeking,
                      self.isCurrent(item, generation: activeItemGeneration),
                      time.seconds.isFinite else { return }
                let duration = self.currentDuration ?? .nan
                let position = self.currentPosition
                self.publish(
                    status: self.currentStatus,
                    wantsPlayback: self.transportState.wantsPlayback,
                    position: position,
                    duration: self.currentDuration
                )
                if player.timeControlStatus == .playing {
                    timeUpdate(position, duration)
                }
            }
        }
    }

    deinit {
        MainActor.assumeIsolated {
            shutdown()
        }
    }
}

@MainActor
protocol VideoPlayerProgressTracking: PluginCompletionScopeCapturing, AnyObject {
    func markEpisodeWatched(
        context: PluginCompletionContext,
        episodeID: String,
        episodeNumber: Float?
    ) async throws
    /// Seconds into `episodeID` where watching stopped, if it is the last episode watched.
    func savedPlaybackTime(media: MediaIdentity, episodeID: String) -> Double?
    func savePlaybackTime(_ seconds: Double, media: MediaIdentity, episodeID: String) async throws
}

extension ReadProgressManager: VideoPlayerProgressTracking {
    func markEpisodeWatched(
        context: PluginCompletionContext,
        episodeID: String,
        episodeNumber: Float?
    ) async throws {
        try await markAsWatched(
            context: context,
            episodeId: episodeID,
            episodeNum: episodeNumber
        )
    }

    func savedPlaybackTime(media: MediaIdentity, episodeID: String) -> Double? {
        savedPosition(media: media, chapterKey: episodeID)
    }

    func savePlaybackTime(_ seconds: Double, media: MediaIdentity, episodeID: String) async throws {
        try await savePosition(media: media, chapterKey: episodeID, position: seconds)
    }
}

@MainActor
protocol VideoPlayerHistoryRecording: AnyObject {
    func recordEpisode(of anime: Anime, episode: HistoryChapter, pluginID: String)
}

extension HistoryManager: VideoPlayerHistoryRecording {
    func recordEpisode(of anime: Anime, episode: HistoryChapter, pluginID: String) {
        recordAnime(anime, episode: episode, pluginId: pluginID)
    }
}

@MainActor
protocol VideoPlayerTrackerUpdating: AnyObject {
    func videoPlayerAnilistID(for media: MediaIdentity) -> String?
    func videoPlayerMyAnimeListID(for media: MediaIdentity) -> Int?
    func updateVideoProgress(
        media: MediaIdentity,
        progress: Int,
        shouldContinue: @escaping @MainActor () -> Bool
    ) async
}

extension VideoPlayerTrackerUpdating {
    func videoPlayerMyAnimeListID(for media: MediaIdentity) -> Int? { nil }
}

extension TrackerManager: VideoPlayerTrackerUpdating {
    func videoPlayerAnilistID(for media: MediaIdentity) -> String? {
        trackerId(for: media, providerId: "anilist")
    }

    func videoPlayerMyAnimeListID(for media: MediaIdentity) -> Int? {
        guard let value = trackerId(for: media, providerId: "myanimelist"),
              let id = MALMediaID(rawValue: value), id.kind == .anime else { return nil }
        return id.id
    }

    func updateVideoProgress(
        media: MediaIdentity,
        progress: Int,
        shouldContinue: @escaping @MainActor () -> Bool
    ) async {
        await updateProgress(media: media, progress: progress, shouldContinue: shouldContinue)
    }
}

nonisolated struct VideoPlayerPresence: Equatable, Sendable {
    let details: String
    let state: String
    let activityType: Int
    let detailsURL: String?
    let largeImageText: String
    let imageURL: String?
    let resetTimer: Bool
}

@MainActor
protocol VideoPlayerPresencePresenting: AnyObject {
    func presentVideoPlayerPresence(_ presence: VideoPlayerPresence)
    func clearVideoPlayerPresence()
}

extension DiscordRPCManager: VideoPlayerPresencePresenting {
    func presentVideoPlayerPresence(_ presence: VideoPlayerPresence) {
        setActivity(
            details: presence.details,
            state: presence.state,
            activityType: presence.activityType,
            detailsUrl: presence.detailsURL,
            largeImageText: presence.largeImageText,
            imageUrl: presence.imageURL,
            resetTimer: presence.resetTimer
        )
    }

    func clearVideoPlayerPresence() {
        clearActivity()
    }
}

@MainActor
protocol VideoPlayerPluginMetadataProviding: AnyObject {
    func videoPlayerPluginDisplayName(for pluginID: String) -> String?
}

extension PluginManager: VideoPlayerPluginMetadataProviding {
    func videoPlayerPluginDisplayName(for pluginID: String) -> String? {
        installedPlugins[pluginID]?.info.name
    }
}

@MainActor
struct PreparedVideoPlayerDependencies {
    let progress: any VideoPlayerProgressTracking
    let history: any VideoPlayerHistoryRecording
    let tracker: any VideoPlayerTrackerUpdating
    let presence: any VideoPlayerPresencePresenting
    let pluginMetadata: any VideoPlayerPluginMetadataProviding
    let subtitleLoader: any VideoSubtitleTextLoading
    let makePlaybackCoordinator: () -> any VideoPlaybackCoordinating
    let presentationLogger: any PresentationEventLogging
    /// The authority for one playback operation of a source, or nil where no network policy exists (tests, previews).
    var playbackAuthority: @MainActor (String, PluginNetworkOperation) -> NetworkRequestAuthority? = { _, _ in nil }
    var subtitleAppearanceUpdates: AnyPublisher<String, Never> = Just("").eraseToAnyPublisher()
    var saveSubtitleAppearance: @MainActor (String) async throws -> Void = { _ in
        throw CocoaError(.fileWriteUnknown)
    }

    static func production(
        readProgressManager: ReadProgressManager,
        historyManager: HistoryManager,
        trackerManager: TrackerManager,
        settingsStore: AppSettingsStore,
        discordRPCManager: DiscordRPCManager,
        pluginManager: PluginManager,
        presentationLogger: any PresentationEventLogging
    ) -> Self {
        let contexts = pluginManager.pluginSettingsStore.networkContexts
        let authorities = AppNetworkAuthorityProvider()
        authorities.set(contexts)
        return Self(
            progress: readProgressManager,
            history: historyManager,
            tracker: trackerManager,
            presence: discordRPCManager,
            pluginMetadata: pluginManager,
            subtitleLoader: URLSessionVideoSubtitleLoader(authorities: authorities),
            makePlaybackCoordinator: { AVPlayerVideoPlaybackCoordinator() },
            presentationLogger: presentationLogger,
            playbackAuthority: { pluginID, operation in
                NetworkRequestAuthority(contexts: contexts, context: contexts.context(pluginID: pluginID, operation))
            },
            subtitleAppearanceUpdates: settingsStore.$videoSubtitleAppearance.eraseToAnyPublisher(),
            saveSubtitleAppearance: { try await settingsStore.set($0, for: AppPreferenceCatalog.videoSubtitleAppearance) }
        )
    }

    static func unavailable(
        makePlaybackCoordinator: @escaping () -> any VideoPlaybackCoordinating = { UnavailableVideoPlaybackCoordinator() }
    ) -> Self {
        let unavailable = UnavailableVideoPlayerDependencies()
        return Self(
            progress: unavailable,
            history: unavailable,
            tracker: unavailable,
            presence: unavailable,
            pluginMetadata: unavailable,
            subtitleLoader: unavailable,
            makePlaybackCoordinator: makePlaybackCoordinator,
            presentationLogger: OSLogPresentationEventLogger()
        )
    }
}

@MainActor
private final class UnavailableVideoPlayerDependencies:
    VideoPlayerProgressTracking,
    VideoPlayerHistoryRecording,
    VideoPlayerTrackerUpdating,
    VideoPlayerPresencePresenting,
    VideoPlayerPluginMetadataProviding,
    VideoSubtitleTextLoading {
    func captureCompletionContext(
        media: MediaIdentity,
        mediaKey: String
    ) -> PluginCompletionContext {
        PluginCompletionContext(media: media, mediaKey: mediaKey, originatingEpoch: nil)
    }

    func markEpisodeWatched(
        context: PluginCompletionContext,
        episodeID: String,
        episodeNumber: Float?
    ) async throws {
        _ = context
        _ = episodeID
        _ = episodeNumber
    }

    func savedPlaybackTime(media: MediaIdentity, episodeID: String) -> Double? {
        _ = media
        _ = episodeID
        return nil
    }

    func savePlaybackTime(_ seconds: Double, media: MediaIdentity, episodeID: String) async throws {
        _ = seconds
        _ = media
        _ = episodeID
    }

    func recordEpisode(of anime: Anime, episode: HistoryChapter, pluginID: String) {
        _ = anime
        _ = episode
        _ = pluginID
    }

    func videoPlayerAnilistID(for media: MediaIdentity) -> String? {
        _ = media
        return nil
    }

    func updateVideoProgress(
        media: MediaIdentity,
        progress: Int,
        shouldContinue: @escaping @MainActor () -> Bool
    ) async {
        _ = media
        _ = progress
        _ = shouldContinue
    }

    func presentVideoPlayerPresence(_ presence: VideoPlayerPresence) {
        _ = presence
    }

    func clearVideoPlayerPresence() {}

    func videoPlayerPluginDisplayName(for pluginID: String) -> String? {
        _ = pluginID
        return nil
    }

    func text(from urlString: String, authority: NetworkRequestAuthority?) async throws -> String {
        _ = urlString
        throw VideoSubtitleLoaderError.invalidURL
    }
}

@MainActor
private final class UnavailableVideoPlaybackCoordinator: VideoPlaybackCoordinating {
    var surface: (any VideoPlaybackSurface)? { nil }
    var networkRefusalHandler: (@MainActor (HostNetworkPolicyOutcome) -> Void)?
    var transportUpdateHandler: (@MainActor (VideoTransportState) -> Void)?

    func prepare(
        video: Anime.Video,
        authority: NetworkRequestAuthority?,
        audioPreference: VideoAudioPreference?
    ) async throws -> (any VideoPlaybackPreparation)? {
        return nil
    }

    func activate(
        _ preparation: any VideoPlaybackPreparation,
        startTime: Double?,
        onTimeUpdate: @escaping @MainActor (Double, Double) -> Void
    ) -> Bool {
        _ = preparation
        _ = startTime
        _ = onTimeUpdate
        return false
    }

    func play() {}
    func pause() {}
    func seek(to seconds: Double) -> Bool { false }
    func seek(by offset: Double) -> Double? { nil }
    func setPlaybackBoost(_ active: Bool) -> Bool { false }
    func requestThumbnail(at seconds: Double, completion: @escaping @MainActor (CGImage?) -> Void) {
        completion(nil)
    }
    func cancelThumbnail() {}
    func setThumbnailActive(_ active: Bool) {}
    func shutdown() {}
}
