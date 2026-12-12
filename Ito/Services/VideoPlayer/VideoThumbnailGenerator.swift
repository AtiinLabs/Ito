import AVFoundation
import CoreGraphics

@MainActor
protocol VideoFrameGenerating: AnyObject {
    func request(at seconds: Double, completion: @escaping @MainActor (CGImage?) -> Void)
    func cancel()
}

/// Generates previews for one admitted asset; the owner controls its lifetime and network authority.
@MainActor
final class VideoThumbnailGenerator: VideoFrameGenerating {
    private let generator: AVAssetImageGenerator
    private var pendingRequestID: UUID?
    private var cachedFrames: [(seconds: Double, image: CGImage)] = []
    private let cacheLimit = 12

    init(asset: AVAsset) {
        generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 240, height: 135)
        generator.appliesPreferredTrackTransform = true
        let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        cachedFrames.reserveCapacity(cacheLimit)
    }

    /// Supersedes any pending completion. Supply the already-bucketed preview timestamp.
    /// Cache hits and invalid timestamps complete synchronously; generation completes on the main actor.
    func request(at seconds: Double, completion: @escaping @MainActor (CGImage?) -> Void) {
        cancel()

        guard seconds.isFinite, seconds >= 0 else {
            completion(nil)
            return
        }
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        guard time.isNumeric else {
            completion(nil)
            return
        }
        if let cachedFrame = cachedFrames.first(where: { $0.seconds == seconds }) {
            completion(cachedFrame.image)
            return
        }

        let requestID = UUID()
        pendingRequestID = requestID
        generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { [weak self] _, image, _, result, _ in
            let frame = result == .succeeded ? image : nil
            Task { @MainActor [weak self] in
                guard let self, self.pendingRequestID == requestID else { return }
                self.pendingRequestID = nil
                if let frame {
                    if self.cachedFrames.count == self.cacheLimit {
                        self.cachedFrames.removeFirst()
                    }
                    self.cachedFrames.append((seconds: seconds, image: frame))
                }
                completion(frame)
            }
        }
    }

    /// Drops the pending completion before asking AVFoundation to cancel; cached frames remain usable.
    func cancel() {
        pendingRequestID = nil
        generator.cancelAllCGImageGeneration()
    }
}
