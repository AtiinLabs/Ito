import AVFoundation
import Foundation
import ito_runner

@MainActor
final class AVPlayerVideoPlaybackSurface: VideoPlaybackSurface {
    /// Where frames are presented. The coordinator creates both layers; views only host them.
    enum Presentation {
        case sampleBuffer(AVSampleBufferDisplayLayer)
        case playerLayer(AVPlayerLayer)
    }

    let player: AVPlayer
    var presentation: Presentation {
        didSet { onPresentationChange?() }
    }
    var onPresentationChange: (@MainActor () -> Void)?
    /// Fired when the presented layer joins a window. Restore waits on it.
    var onLayerEnteredWindow: (@MainActor () -> Void)?

    /// Per-player gain; this never changes the device's system volume.
    var volume: Float {
        get { player.volume }
        set { player.volume = min(max(newValue, 0), 1) }
    }

    init(player: AVPlayer, presentation: Presentation) {
        self.player = player
        self.presentation = presentation
    }

    /// Called by the render view when its layer joins a window.
    func layerDidEnterWindow() {
        onLayerEnteredWindow?()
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
