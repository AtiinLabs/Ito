import AVFoundation
import AVKit
import CoreMedia
import UIKit

nonisolated struct VideoPictureInPictureState: Equatable, Sendable {
    var isSupported = false
    var isPossible = false
    var isActive = false
    var isTransitioning = false
    var subtitlesUnavailable = false
}

nonisolated enum VideoPictureInPictureTimeline {
    static func timeRange(for state: VideoTransportState) -> CMTimeRange {
        if let range = state.seekableRange, range.upperBound > range.lowerBound {
            return CMTimeRange(
                start: CMTime(seconds: range.lowerBound, preferredTimescale: 600),
                end: CMTime(seconds: range.upperBound, preferredTimescale: 600)
            )
        }
        if let duration = state.duration, duration > 0 {
            return CMTimeRange(start: .zero, end: CMTime(seconds: duration, preferredTimescale: 600))
        }
        return CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    static func isPaused(_ state: VideoTransportState) -> Bool {
        !state.wantsPlayback
    }
}

/// Main-actor events from the PiP controller. The coordinator implements this; the controller holds it weakly.
@MainActor
protocol VideoPictureInPictureEventSink: AnyObject {
    func pictureInPictureTransportState() -> VideoTransportState
    func pictureInPictureSetPlaying(_ playing: Bool)
    func pictureInPictureSkip(by interval: Double, completion: @escaping () -> Void)
    func pictureInPictureRenderSizeChanged(_ size: CGSize)
    func pictureInPictureWillStart()
    func pictureInPictureDidStart()
    func pictureInPictureFailedToStart()
    func pictureInPictureDidStop()
    func pictureInPictureRestore(completion: @escaping (Bool) -> Void)
    func pictureInPictureAvailabilityChanged(isPossible: Bool, isActive: Bool)
}

/// Owns the `AVPictureInPictureController` that renders from an `AVSampleBufferDisplayLayer`.
@MainActor
final class VideoPictureInPictureController: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    static var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    weak var eventSink: (any VideoPictureInPictureEventSink)?
    private(set) var controller: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var activeObservation: NSKeyValueObservation?

    init(layer: AVSampleBufferDisplayLayer) {
        super.init()
        guard Self.isSupported else { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.requiresLinearPlayback = false
        controller.delegate = self
        self.controller = controller
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.publishAvailability() }
        }
        activeObservation = controller.observe(\.isPictureInPictureActive, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.publishAvailability() }
        }
    }

    var isPossible: Bool { controller?.isPictureInPicturePossible ?? false }
    var isActive: Bool { controller?.isPictureInPictureActive ?? false }

    func setAutomaticStartFromInline(_ enabled: Bool) {
        controller?.canStartPictureInPictureAutomaticallyFromInline = enabled
    }

    func start() {
        guard let controller, controller.isPictureInPicturePossible else { return }
        controller.startPictureInPicture()
    }

    func stop() {
        controller?.stopPictureInPicture()
    }

    /// Asks AVKit to re-read the playback range and paused state after a transport change.
    func invalidatePlaybackState() {
        controller?.invalidatePlaybackState()
    }

    /// Replaces the sample-buffer content source with the player layer after the frame pipeline fails.
    func useFallbackPlayerLayer(_ layer: AVPlayerLayer) {
        controller?.contentSource = AVPictureInPictureController.ContentSource(playerLayer: layer)
    }

    func invalidate() {
        possibleObservation = nil
        activeObservation = nil
        controller?.delegate = nil
        controller = nil
    }

    private func publishAvailability() {
        eventSink?.pictureInPictureAvailabilityChanged(isPossible: isPossible, isActive: isActive)
    }

    // MARK: - AVPictureInPictureControllerDelegate

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        eventSink?.pictureInPictureWillStart()
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        eventSink?.pictureInPictureDidStart()
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        eventSink?.pictureInPictureFailedToStart()
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        eventSink?.pictureInPictureDidStop()
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        guard let eventSink else {
            completionHandler(false)
            return
        }
        eventSink.pictureInPictureRestore(completion: completionHandler)
    }

    // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        eventSink?.pictureInPictureSetPlaying(playing)
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        guard let state = eventSink?.pictureInPictureTransportState() else {
            return CMTimeRange(start: .zero, duration: .positiveInfinity)
        }
        return VideoPictureInPictureTimeline.timeRange(for: state)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        guard let state = eventSink?.pictureInPictureTransportState() else { return true }
        return VideoPictureInPictureTimeline.isPaused(state)
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        eventSink?.pictureInPictureRenderSizeChanged(CGSize(width: Int(newRenderSize.width), height: Int(newRenderSize.height)))
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        guard let eventSink else {
            completionHandler()
            return
        }
        eventSink.pictureInPictureSkip(by: skipInterval.seconds, completion: completionHandler)
    }

    func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(_ controller: AVPictureInPictureController) -> Bool {
        false
    }
}

/// Handoff host for a detached player while PiP stays active. Implemented in the view layer.
@MainActor
protocol VideoPlayerPictureInPictureHosting: AnyObject {
    /// Keeps a detached view model alive while PiP is active. Playback continues.
    func adopt(_ viewModel: VideoPlayerViewModel)
    /// Presents the adopted view model again. The completion reports whether its layer reached a window.
    func presentRestored(_ viewModel: VideoPlayerViewModel, completion: @escaping (Bool) -> Void)
    /// Ends the adopted view model after PiP closed without restoring.
    func end()
    /// Ends the adopted view model because another player opened.
    func supersede(by viewModel: VideoPlayerViewModel)
}
