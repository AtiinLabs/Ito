import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import QuartzCore

/// Identifies the output generation a frame was produced for. Advancing the generation invalidates older tokens.
nonisolated final class VideoFrameGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0

    /// Starts a new generation and returns its token.
    @discardableResult
    func advance() -> VideoFrameToken {
        lock.lock()
        current += 1
        let value = current
        lock.unlock()
        return VideoFrameToken(generation: self, value: value)
    }

    func isCurrent(_ value: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value == current
    }
}

/// A frame's generation. Its check turns false once a seek, detach, or output replacement starts a newer generation.
nonisolated struct VideoFrameToken: Sendable {
    let generation: VideoFrameGeneration
    let value: Int

    var isCurrent: Bool { generation.isCurrent(value) }
}

/// Enqueue and flush actions for the display layer. Both are called on the render queue.
/// Enqueue receives the frame's token so a main-queue hop can drop frames that became stale while queued.
nonisolated struct VideoFrameSink: @unchecked Sendable {
    let enqueue: @Sendable (CMSampleBuffer, VideoFrameToken) -> Void
    let flush: @Sendable () -> Void
}

/// Carries a non-Sendable sample buffer across the main-queue hop for layers that require main-thread enqueue.
nonisolated struct VideoSampleBufferBox: @unchecked Sendable {
    let buffer: CMSampleBuffer
}

/// Pulls decoded frames from an `AVPlayerItemVideoOutput` on a dedicated queue, optionally burns cues into them,
/// and enqueues them on a display sink. Only the frames shown while PiP is active are copied.
nonisolated final class VideoFrameRenderer: NSObject, AVPlayerItemOutputPullDelegate, @unchecked Sendable {
    private static let maxSubtitledBuffers = 12
    private static let idleTicksBeforeSuspend = 15
    private static let consecutiveFailuresBeforeFallback = 3

    private let queue = DispatchQueue(label: "moe.itoapp.ito.video-render", qos: .userInteractive)
    private let lookahead: Double = {
        if #available(iOS 17.0, *) { return 0.034 }
        return 0.1
    }()

    private var output: AVPlayerItemVideoOutput?
    private var sink: VideoFrameSink?
    private var frameToken: VideoFrameToken?
    private let generation = VideoFrameGeneration()
    private var timebase: CMTimebase?
    private var timer: DispatchSourceTimer?
    private var timerSuspended = true
    private var idleTicks = 0
    private var consecutiveFailures = 0
    private var onDecodeFailure: (@Sendable () -> Void)?
    private var formatDescription: CMVideoFormatDescription?
    private var pool: VideoFramePool?
    private var poolSize: (width: Int, height: Int) = (0, 0)

    private let deliveredLock = NSLock()
    private var framesDelivered = 0

    private var burnInEnabled = false
    private var cues: [VTTCue] = []
    private var style: VideoSubtitleBurnInStyle?
    private var screenScale: CGFloat = 1
    private var screenWidthPoints: CGFloat = 390
    private var renderSize: CGSize?
    private struct CachedCue {
        let runs: [VTTRun]
        let fontPixels: CGFloat
        let image: CGImage
    }

    private var cachedCues: [VideoSubtitlePlacement: CachedCue] = [:]

    private struct CachedDrawings {
        let drawings: [SubtitleDrawing]
        let width: Int
        let height: Int
        let image: CGImage
    }

    private var cachedDrawings: CachedDrawings?

    // MARK: - Main-actor API

    /// Attaches a new item output. Replaces any previous output without displaying stale frames.
    func attach(
        output: AVPlayerItemVideoOutput,
        sink: VideoFrameSink,
        onDecodeFailure: @escaping @Sendable () -> Void
    ) {
        queue.async { [self] in
            self.output?.setDelegate(nil, queue: nil)
            output.setDelegate(self, queue: queue)
            self.output = output
            self.sink = sink
            self.frameToken = generation.advance()
            self.onDecodeFailure = onDecodeFailure
            self.consecutiveFailures = 0
            self.idleTicks = 0
            self.cachedCues.removeAll()
            self.cachedDrawings = nil
            self.formatDescription = nil
            resetFramesDelivered()
            startTimerIfNeeded()
        }
    }

    /// Invalidates frames already queued, flushes the layer from the render queue, and stops delivery.
    func detach() {
        queue.async { [self] in
            generation.advance()
            sink?.flush()
            output?.setDelegate(nil, queue: nil)
            output = nil
            sink = nil
            frameToken = nil
            timebase = nil
            onDecodeFailure = nil
            cachedCues.removeAll()
            cachedDrawings = nil
            formatDescription = nil
            pool = nil
            resumeTimerIfNeededThenCancel()
        }
    }

    /// Sets the timebase whose rate decides whether idle pumping may suspend.
    func setTimebase(_ timebase: CMTimebase?) {
        queue.async { [self] in self.timebase = timebase }
    }

    /// Drops frames queued for the current position and clears the layer. Call before a seek.
    func flush() {
        queue.async { [self] in
            frameToken = generation.advance()
            sink?.flush()
        }
    }

    /// Resumes pumping after play, seek, or item change.
    func wake() {
        queue.async { [self] in
            idleTicks = 0
            startTimerIfNeeded()
        }
    }

    func setBurnIn(cues: [VTTCue], style: VideoSubtitleBurnInStyle, screenScale: CGFloat, screenWidthPoints: CGFloat) {
        queue.async { [self] in
            self.cues = cues
            self.style = style
            self.screenScale = screenScale
            self.screenWidthPoints = screenWidthPoints
            self.cachedCues.removeAll()
            self.cachedDrawings = nil
        }
    }

    func setBurnInEnabled(_ enabled: Bool) {
        queue.async { [self] in
            burnInEnabled = enabled
            if !enabled {
                cachedCues.removeAll()
                cachedDrawings = nil
            }
        }
    }

    func setPictureInPictureRenderSize(_ size: CGSize) {
        queue.async { [self] in
            renderSize = size.width > 0 && size.height > 0 ? size : nil
            cachedCues.removeAll()
            cachedDrawings = nil
        }
    }

    /// Number of frames enqueued since attach. Read by the main-actor watchdog without waiting on the render queue.
    func framesDeliveredSnapshot() -> Int {
        deliveredLock.lock()
        defer { deliveredLock.unlock() }
        return framesDelivered
    }

    // MARK: - Pull delegate

    func outputMediaDataWillChange(_ sender: AVPlayerItemOutput) {
        queue.async { [self] in
            idleTicks = 0
            startTimerIfNeeded()
        }
    }

    /// AVFoundation flushed the item output (seek). Start a new generation so frames pulled before the flush are dropped.
    func outputSequenceWasFlushed(_ sender: AVPlayerItemOutput) {
        queue.async { [self] in
            frameToken = generation.advance()
            sink?.flush()
            idleTicks = 0
            startTimerIfNeeded()
        }
    }

    // MARK: - Pacing

    private func startTimerIfNeeded() {
        guard output != nil else { return }
        if timer == nil {
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now(), repeating: 1.0 / 60.0, leeway: .milliseconds(2))
            source.setEventHandler { [weak self] in self?.tick() }
            timer = source
            timerSuspended = true
        }
        if timerSuspended {
            timerSuspended = false
            timer?.resume()
        }
    }

    private func suspendTimer() {
        guard let timer, !timerSuspended else { return }
        timerSuspended = true
        timer.suspend()
        output?.requestNotificationOfMediaDataChange(withAdvanceInterval: 0.03)
    }

    private func resumeTimerIfNeededThenCancel() {
        guard let timer else { return }
        if timerSuspended { timer.resume() }
        timer.cancel()
        self.timer = nil
        timerSuspended = true
    }

    private func tick() {
        guard let output, let sink, let frameToken else { return }
        let itemTime = output.itemTime(forHostTime: CACurrentMediaTime() + lookahead)
        guard output.hasNewPixelBuffer(forItemTime: itemTime) else {
            idleTicks += 1
            let rate = timebase.map { CMTimebaseGetRate($0) } ?? 0
            if idleTicks >= Self.idleTicksBeforeSuspend, rate == 0 {
                suspendTimer()
            }
            return
        }
        idleTicks = 0
        var displayTime = CMTime.invalid
        guard let pixelBuffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: &displayTime) else {
            recordFailure(sink: sink)
            return
        }
        let presentation = displayTime.isValid ? displayTime : itemTime
        deliver(pixelBuffer, at: presentation, token: frameToken, sink: sink)
    }

    // MARK: - Delivery

    private func deliver(_ pixelBuffer: CVPixelBuffer, at presentation: CMTime, token: VideoFrameToken, sink: VideoFrameSink) {
        var frame = pixelBuffer
        if burnInEnabled, let style {
            let activeCues = cues.activeCues(at: presentation.seconds)
            let drawings = activeCues.compactMap(\.drawing)
            let bottomRuns = edgeRuns(activeCues, edge: .bottom, style: style.source)
            let topRuns = edgeRuns(activeCues, edge: .top, style: style.source)
            if !drawings.isEmpty || !bottomRuns.isEmpty || !topRuns.isEmpty {
                frame = subtitled(pixelBuffer, drawings: drawings, bottom: bottomRuns, top: topRuns, style: style) ?? pixelBuffer
            }
        }
        guard let sample = makeSampleBuffer(frame, at: presentation) else {
            recordFailure(sink: sink)
            return
        }
        consecutiveFailures = 0
        addDeliveredFrame()
        sink.enqueue(sample, token)
    }

    private func addDeliveredFrame() {
        deliveredLock.lock()
        framesDelivered += 1
        deliveredLock.unlock()
    }

    private func resetFramesDelivered() {
        deliveredLock.lock()
        framesDelivered = 0
        deliveredLock.unlock()
    }

    private func subtitled(
        _ source: CVPixelBuffer,
        drawings: [SubtitleDrawing],
        bottom: [VTTRun],
        top: [VTTRun],
        style: VideoSubtitleBurnInStyle
    ) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let renderHeight = renderSize?.height ?? 0.5 * screenWidthPoints * screenScale * 9 / 16
        let fontPixels = VideoSubtitleBurnInLayout.pixelFontSize(
            style: style,
            screenScale: screenScale,
            videoHeight: CGFloat(height),
            renderHeight: renderHeight
        )
        if pool == nil || poolSize != (width, height) {
            pool = VideoFrameCompositor.makePool(width: width, height: height, maxBuffers: Self.maxSubtitledBuffers)
            poolSize = (width, height)
        }
        guard let pool else { return nil }
        let margin = VideoSubtitleBurnInLayout.bottomMargin(style: style, videoHeight: CGFloat(height), renderHeight: renderHeight)
        let frameSize = CGSize(width: width, height: height)
        var output = source
        // Drawings sit beneath the edge text, so they are composited first.
        if !drawings.isEmpty, let image = drawingImage(drawings, width: width, height: height) {
            guard let composited = VideoFrameCompositor.composite(
                source: output,
                pool: pool,
                cue: image,
                rect: CGRect(origin: .zero, size: frameSize)
            ) else { return nil }
            output = composited
        }
        for (placement, runs) in [(VideoSubtitlePlacement.bottom, bottom), (.top, top)] where !runs.isEmpty {
            guard let cue = cueImage(
                runs,
                placement: placement,
                style: style,
                fontPixels: fontPixels,
                maxWidth: CGFloat(width) * 0.9
            ) else { continue }
            let imageSize = CGSize(width: cue.width, height: cue.height)
            let rect = placement == .top
                ? VideoSubtitleBurnInLayout.topRect(imageSize: imageSize, frameSize: frameSize, margin: margin)
                : VideoSubtitleBurnInLayout.rect(imageSize: imageSize, frameSize: frameSize, bottomMargin: margin)
            // Each pass reads the previous pass's output; the earlier pooled buffer returns to the pool once replaced.
            guard let composited = VideoFrameCompositor.composite(source: output, pool: pool, cue: cue, rect: rect) else {
                return nil
            }
            output = composited
        }
        return output
    }

    /// Runs of every active cue drawn on one screen edge, with a line break between cues.
    private func edgeRuns(_ active: [VTTCue], edge: VideoSubtitlePlacement, style: VideoSubtitleStyle) -> [VTTRun] {
        var runs: [VTTRun] = []
        for cue in active where cue.drawing == nil && VideoSubtitleCueSlot(cue: cue, style: style).edge == edge {
            if !runs.isEmpty {
                runs.append(VTTRun(text: "\n", isItalic: false, isBold: false, isUnderlined: false, color: nil, backgroundColor: nil))
            }
            runs += cue.runs
        }
        return runs
    }

    private func cueImage(
        _ runs: [VTTRun],
        placement: VideoSubtitlePlacement,
        style: VideoSubtitleBurnInStyle,
        fontPixels: CGFloat,
        maxWidth: CGFloat
    ) -> CGImage? {
        if let cached = cachedCues[placement], cached.runs == runs, cached.fontPixels == fontPixels {
            return cached.image
        }
        guard let image = VideoSubtitleCueRasterizer.image(
            runs: runs,
            style: style,
            pixelFontSize: fontPixels,
            maxWidth: maxWidth
        ) else { return nil }
        cachedCues[placement] = CachedCue(runs: runs, fontPixels: fontPixels, image: image)
        return image
    }

    private func drawingImage(_ drawings: [SubtitleDrawing], width: Int, height: Int) -> CGImage? {
        if let cached = cachedDrawings, cached.drawings == drawings, cached.width == width, cached.height == height {
            return cached.image
        }
        guard let image = VideoSubtitleDrawingRasterizer.image(drawings: drawings, width: width, height: height) else {
            return nil
        }
        cachedDrawings = CachedDrawings(drawings: drawings, width: width, height: height, image: image)
        return image
    }

    private func makeSampleBuffer(_ pixelBuffer: CVPixelBuffer, at presentation: CMTime) -> CMSampleBuffer? {
        let needsDescription = formatDescription.map { !CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: pixelBuffer) } ?? true
        if needsDescription {
            var description: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescriptionOut: &description) == noErr else {
                return nil
            }
            formatDescription = description
        }
        guard let formatDescription else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: presentation, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        ) == noErr else { return nil }
        return sample
    }

    private func recordFailure(sink: VideoFrameSink) {
        consecutiveFailures += 1
        sink.flush()
        if consecutiveFailures >= Self.consecutiveFailuresBeforeFallback {
            consecutiveFailures = 0
            onDecodeFailure?()
        }
    }
}
