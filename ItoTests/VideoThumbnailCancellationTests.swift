import AVFoundation
import XCTest
import ito_runner
@testable import Ito

@MainActor
final class VideoThumbnailCancellationTests: XCTestCase {
    private final class AudioSessionSpy: VideoAudioSessionManaging {
        func activateForPlayback(completion: @escaping @MainActor @Sendable () -> Void) {
            completion()
        }

        func deactivateAfterPlayback() {}
    }

    private final class ThumbnailGeneratorSpy: VideoFrameGenerating {
        private(set) var requestedTimes: [Double] = []
        private(set) var cancelCount = 0
        private var completions: [@MainActor (CGImage?) -> Void] = []

        func request(at seconds: Double, completion: @escaping @MainActor (CGImage?) -> Void) {
            requestedTimes.append(seconds)
            completions.append(completion)
        }

        func cancel() {
            cancelCount += 1
        }

        func completeRequest(at index: Int, with image: CGImage? = nil) {
            completions[index](image)
        }
    }

    private func localPlayer(
        generator: ThumbnailGeneratorSpy
    ) async throws -> AVPlayerVideoPlaybackCoordinator {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "video-controls", withExtension: "mp4"))
        let coordinator = AVPlayerVideoPlaybackCoordinator(
            audioSession: AudioSessionSpy(),
            makeThumbnailGenerator: { _ in generator }
        )
        let ready = expectation(description: "Local clip exposes a seekable range")
        var fulfilled = false
        coordinator.transportUpdateHandler = { state in
            if state.seekableRange != nil, !fulfilled {
                fulfilled = true
                ready.fulfill()
            }
        }
        let prepared = try await coordinator.prepare(video: Anime.Video(url: url.absoluteString, quality: "test"))
        XCTAssertTrue(coordinator.activate(try XCTUnwrap(prepared), startTime: nil) { _, _ in })
        await fulfillment(of: [ready], timeout: 5)
        coordinator.pause()
        return coordinator
    }

    func testBackgroundingCancelsPendingRequestAndIgnoresLateFrame() async throws {
        let generator = ThumbnailGeneratorSpy()
        let coordinator = try await localPlayer(generator: generator)
        defer { coordinator.shutdown() }
        coordinator.setThumbnailActive(true)

        var completionCount = 0
        coordinator.requestThumbnail(at: 1) { _ in completionCount += 1 }
        XCTAssertEqual(generator.requestedTimes, [1])

        coordinator.setThumbnailActive(false)
        XCTAssertEqual(generator.cancelCount, 1)
        generator.completeRequest(at: 0)

        XCTAssertEqual(completionCount, 0)
    }

    func testBackgroundRejectsNewThumbnailRequestBeforeGeneration() async throws {
        let generator = ThumbnailGeneratorSpy()
        let coordinator = try await localPlayer(generator: generator)
        defer { coordinator.shutdown() }
        coordinator.setThumbnailActive(false)

        var resultWasDelivered = false
        coordinator.requestThumbnail(at: 1) { image in
            XCTAssertNil(image)
            resultWasDelivered = true
        }

        XCTAssertTrue(resultWasDelivered)
        XCTAssertTrue(generator.requestedTimes.isEmpty)
    }

    func testNewerRequestSupersedesEarlierCompletion() async throws {
        let generator = ThumbnailGeneratorSpy()
        let coordinator = try await localPlayer(generator: generator)
        defer { coordinator.shutdown() }
        coordinator.setThumbnailActive(true)

        var firstCompletionCount = 0
        var secondCompletionCount = 0
        coordinator.requestThumbnail(at: 1) { _ in firstCompletionCount += 1 }
        coordinator.requestThumbnail(at: 2) { _ in secondCompletionCount += 1 }

        XCTAssertEqual(generator.requestedTimes, [1, 2])
        generator.completeRequest(at: 0)
        XCTAssertEqual(firstCompletionCount, 0)
        XCTAssertEqual(secondCompletionCount, 0)

        generator.completeRequest(at: 1)
        XCTAssertEqual(firstCompletionCount, 0)
        XCTAssertEqual(secondCompletionCount, 1)
    }

    func testReplacementAndShutdownIgnoreLateThumbnailCompletions() async throws {
        let generator = ThumbnailGeneratorSpy()
        let coordinator = try await localPlayer(generator: generator)
        coordinator.setThumbnailActive(true)

        var completionCount = 0
        coordinator.requestThumbnail(at: 1) { _ in completionCount += 1 }
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "video-controls", withExtension: "mp4"))
        let replacement = try await coordinator.prepare(video: Anime.Video(url: url.absoluteString, quality: "replacement"))
        let ready = expectation(description: "Replacement clip exposes a seekable range")
        var fulfilled = false
        coordinator.transportUpdateHandler = { state in
            if state.seekableRange != nil, !fulfilled {
                fulfilled = true
                ready.fulfill()
            }
        }
        XCTAssertTrue(coordinator.activate(try XCTUnwrap(replacement), startTime: nil) { _, _ in })
        await fulfillment(of: [ready], timeout: 5)
        coordinator.pause()
        generator.completeRequest(at: 0)
        XCTAssertEqual(completionCount, 0)

        coordinator.requestThumbnail(at: 2) { _ in completionCount += 1 }
        XCTAssertEqual(generator.requestedTimes, [1, 2])
        coordinator.shutdown()
        if generator.requestedTimes.count == 2 { generator.completeRequest(at: 1) }
        XCTAssertEqual(completionCount, 0)
    }
}
