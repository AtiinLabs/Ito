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
    let playerLayer = AVPlayerLayer()
    let pictureInPicture: VideoPictureInPictureController

    /// Called on the main actor after the pipeline switches to the player-layer fallback.
    var onFallback: (@MainActor () -> Void)?

    private(set) var mode: Mode = .sampleBuffer
    private let player: AVPlayer
    private let renderer = VideoFrameRenderer()
    private var output: AVPlayerItemVideoOutput?
    private weak var attachedItem: AVPlayerItem?
    private var watchdogBaselinePosition: Double?
    private var layerDecodeFailures = 0
    private var framesDeliveredAtLastLayerFailure = 0
    private var notificationObservers: [NSObjectProtocol] = []

    init(player: AVPlayer) {
        self.player = player
        pictureInPicture = VideoPictureInPictureController(layer: sampleBufferLayer)
        observeLayerNotifications()
    }

    isolated deinit {
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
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
        CMTimebaseSetRate(controlTimebase, rate: 1)
        CMTimebaseSetTime(controlTimebase, time: CMTimebaseGetTime(sourceTimebase))

        renderer.flush()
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
        layerDecodeFailures = 0
        framesDeliveredAtLastLayerFailure = 0
        watchdogBaselinePosition = nil
        return true
    }

    /// Stops frame delivery and releases the item output. Safe to call repeatedly.
    func detach() {
        renderer.detach()
        detachOutput()
    }

    /// Drops frames queued for the position being left. Call before seeking the item.
    func flushForSeek() {
        renderer.flush()
    }

    /// Resumes frame delivery after a seek completes.
    func wakeAfterSeek() {
        renderer.wake()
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
    private static let decodeFailuresBeforeFallback = 3

    private func switchToPlayerLayer() {
        guard mode == .sampleBuffer else { return }
        mode = .playerLayer
        detach()
        playerLayer.player = player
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

    /// Observes layer decode failures. Each notification is checked against this pipeline's layer before it counts.
    private func observeLayerNotifications() {
        let center = NotificationCenter.default
        let decodeFailure = NSNotification.Name.AVSampleBufferDisplayLayerFailedToDecode
        var names: [NSNotification.Name] = [
            decodeFailure,
            .AVSampleBufferDisplayLayerRequiresFlushToResumeDecodingDidChange
        ]
        if #available(iOS 17.0, *) {
            names.append(AVSampleBufferVideoRenderer.requiresFlushToResumeDecodingDidChangeNotification)
        }
        notificationObservers = names.map { name in
            let isDecodeFailure = name == decodeFailure
            return center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let source = (note.object as AnyObject?).map(ObjectIdentifier.init)
                Task { @MainActor in
                    self?.handleLayerNotification(from: source, isDecodeFailure: isDecodeFailure)
                }
            }
        }
    }

    private func handleLayerNotification(from source: ObjectIdentifier?, isDecodeFailure: Bool) {
        guard isOwnLayer(source), mode == .sampleBuffer, output != nil else { return }
        if isDecodeFailure || isLayerFailed {
            recordLayerDecodeFailure()
        } else if isLayerRequiringFlush {
            recoverLayer()
        }
    }

    /// Counts a decode failure toward fallback only if no frame was delivered since the previous one.
    private func recordLayerDecodeFailure() {
        let delivered = renderer.framesDeliveredSnapshot()
        if delivered != framesDeliveredAtLastLayerFailure {
            layerDecodeFailures = 0
        }
        framesDeliveredAtLastLayerFailure = delivered
        layerDecodeFailures += 1
        if layerDecodeFailures >= Self.decodeFailuresBeforeFallback {
            switchToPlayerLayer()
        } else {
            recoverLayer()
        }
    }

    /// Flushes the layer and resumes pumping so a paused layer is refilled.
    private func recoverLayer() {
        renderer.flush()
        renderer.wake()
    }

    /// A notification without a sender is treated as ours; a sender must be this layer or its renderer.
    private func isOwnLayer(_ source: ObjectIdentifier?) -> Bool {
        guard let source else { return true }
        if source == ObjectIdentifier(sampleBufferLayer) { return true }
        if #available(iOS 17.0, *) {
            return source == ObjectIdentifier(sampleBufferLayer.sampleBufferRenderer)
        }
        return false
    }

    private var isLayerFailed: Bool {
        if #available(iOS 17.0, *) {
            return sampleBufferLayer.sampleBufferRenderer.status == .failed
        }
        return sampleBufferLayer.status == .failed
    }

    /// The layer discarded its decoder state. A flush resumes decoding; this is not a failure.
    private var isLayerRequiringFlush: Bool {
        if #available(iOS 17.0, *) {
            return sampleBufferLayer.sampleBufferRenderer.requiresFlushToResumeDecoding
        }
        return sampleBufferLayer.requiresFlushToResumeDecoding
    }

    private func makeSink() -> VideoFrameSink {
        let layer = sampleBufferLayer
        if #available(iOS 17.0, *) {
            let box = VideoSampleRendererBox(renderer: layer.sampleBufferRenderer)
            return VideoFrameSink(
                enqueue: { sample, _ in box.renderer.enqueue(sample) },
                flush: { box.renderer.flush(removingDisplayedImage: false, completionHandler: nil) }
            )
        }
        let layerBox = VideoSampleLayerBox(layer: layer)
        return VideoFrameSink(
            enqueue: { sample, token in
                let sampleBox = VideoSampleBufferBox(buffer: sample)
                DispatchQueue.main.async {
                    guard token.isCurrent else { return }
                    layerBox.layer.enqueue(sampleBox.buffer)
                }
            },
            flush: { DispatchQueue.main.async { layerBox.layer.flush() } }
        )
    }
}
