import AVFoundation
import CoreMedia
import CoreVideo

/// Carries a non-Sendable display layer into the iOS 15/16 main-queue enqueue hop.
nonisolated struct VideoSampleLayerBox: @unchecked Sendable {
    let layer: AVSampleBufferDisplayLayer
}

/// Carries the iOS 17+ sample buffer renderer into the render queue.
@available(iOS 17.0, *)
nonisolated struct VideoSampleRendererBox: @unchecked Sendable {
    let renderer: AVSampleBufferVideoRenderer
}

/// Owns the presentation layers, the frame output, the frame renderer, and the PiP controller for one coordinator.
/// All state is main-actor confined; frame work runs on the renderer's queue.
@MainActor
final class VideoPresentationPipeline {
    enum Mode: Equatable {
        /// Inline video and PiP share the sample-buffer layer. Subtitles can be burned in.
        case sampleBuffer
        /// Fallback after a frame pipeline failure. PiP uses the player layer and soft subtitles.
        case playerLayer
    }

    let sampleBufferLayer = AVSampleBufferDisplayLayer()
    let playerLayer: AVPlayerLayer
    let pictureInPicture: VideoPictureInPictureController

    /// Called on the main actor after the pipeline switches to the player-layer fallback.
    var onFallback: (@MainActor () -> Void)?

    private(set) var mode: Mode = .sampleBuffer
    private let renderer = VideoFrameRenderer()
    private var output: AVPlayerItemVideoOutput?
    private weak var attachedItem: AVPlayerItem?
    private var watchdogBaselinePosition: Double?

    init(player: AVPlayer) {
        playerLayer = AVPlayerLayer(player: player)
        pictureInPicture = VideoPictureInPictureController(layer: sampleBufferLayer)
    }

    var presentation: AVPlayerVideoPlaybackSurface.Presentation {
        switch mode {
        case .sampleBuffer: .sampleBuffer(sampleBufferLayer)
        case .playerLayer: .playerLayer(playerLayer)
        }
    }

    /// Connects frame output and the control timebase to a ready item. Returns false while the item has no timebase.
    @discardableResult
    func attach(to item: AVPlayerItem) -> Bool {
        guard mode == .sampleBuffer else { return false }
        if attachedItem === item, output != nil { return true }
        let sourceTimebase: CMTimebase? = item.timebase
        guard let sourceTimebase else { return false }

        var controlTimebase: CMTimebase?
        guard CMTimebaseCreateWithSourceTimebase(
            allocator: kCFAllocatorDefault,
            sourceTimebase: sourceTimebase,
            timebaseOut: &controlTimebase
        ) == noErr, let controlTimebase else { return false }

        detachOutput()
        let outputSettings: [String: any Sendable] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()
        ]
        let newOutput = AVPlayerItemVideoOutput(outputSettings: outputSettings)
        item.add(newOutput)
        output = newOutput
        attachedItem = item
        sampleBufferLayer.controlTimebase = controlTimebase
        renderer.attach(
            output: newOutput,
            sink: makeSink(),
            onDecodeFailure: { [weak self] in
                Task { @MainActor in self?.switchToPlayerLayer() }
            }
        )
        renderer.setTimebase(controlTimebase)
        watchdogBaselinePosition = nil
        return true
    }

    /// Stops frame delivery and releases the item output. Safe to call repeatedly.
    func detach() {
        renderer.detach()
        detachOutput()
        sampleBufferLayer.flush()
    }

    func setSubtitleBurnIn(cues: [VTTCue], style: VideoSubtitleStyle, screenScale: CGFloat, screenWidthPoints: CGFloat) {
        renderer.setBurnIn(
            cues: cues,
            style: VideoSubtitleBurnInStyle(style),
            screenScale: screenScale,
            screenWidthPoints: screenWidthPoints
        )
    }

    func setBurnInEnabled(_ enabled: Bool) {
        renderer.setBurnInEnabled(enabled)
    }

    func setPictureInPictureRenderSize(_ size: CGSize) {
        renderer.setPictureInPictureRenderSize(size)
    }

    /// Switches to the player-layer fallback when the sample-buffer pipeline produces no frames while playing.
    /// Called from the coordinator's periodic observer.
    func checkFrameWatchdog(position: Double, isPlaying: Bool, isExternalPlayback: Bool) {
        guard mode == .sampleBuffer, output != nil, isPlaying, !isExternalPlayback else {
            watchdogBaselinePosition = nil
            return
        }
        guard renderer.framesDeliveredSnapshot() == 0 else {
            watchdogBaselinePosition = nil
            return
        }
        guard let baseline = watchdogBaselinePosition else {
            watchdogBaselinePosition = position
            return
        }
        if position - baseline >= Self.watchdogWindowSeconds {
            switchToPlayerLayer()
        }
    }

    private static let watchdogWindowSeconds: Double = 2

    private func switchToPlayerLayer() {
        guard mode == .sampleBuffer else { return }
        mode = .playerLayer
        detach()
        pictureInPicture.useFallbackPlayerLayer(playerLayer)
        onFallback?()
    }

    private func detachOutput() {
        if let output, let attachedItem {
            attachedItem.remove(output)
        }
        output = nil
        attachedItem = nil
    }

    private func makeSink() -> VideoFrameSink {
        let layer = sampleBufferLayer
        if #available(iOS 17.0, *) {
            let box = VideoSampleRendererBox(renderer: layer.sampleBufferRenderer)
            return VideoFrameSink(
                enqueue: { sample in box.renderer.enqueue(sample) },
                flush: { box.renderer.flush(removingDisplayedImage: false, completionHandler: nil) }
            )
        }
        let layerBox = VideoSampleLayerBox(layer: layer)
        return VideoFrameSink(
            enqueue: { sample in
                let sampleBox = VideoSampleBufferBox(buffer: sample)
                DispatchQueue.main.async { layerBox.layer.enqueue(sampleBox.buffer) }
            },
            flush: { DispatchQueue.main.async { layerBox.layer.flush() } }
        )
    }
}
