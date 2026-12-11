import AVFoundation
import ito_runner
import XCTest
@testable import Ito

@MainActor
final class AVPlayerVideoPlaybackCoordinatorTests: XCTestCase {
    private final class AudioSessionSpy: VideoAudioSessionManaging {
        private(set) var activateCount = 0
        private(set) var deactivateCount = 0

        func activateForPlayback() {
            activateCount += 1
        }

        func deactivateAfterPlayback() {
            deactivateCount += 1
        }
    }

    func testActivateAndPlayConfigureAudioSessionAndShutdownDeactivatesOnce() async throws {
        let spy = AudioSessionSpy()
        let coordinator = AVPlayerVideoPlaybackCoordinator(audioSession: spy)
        let video = Anime.Video(url: "https://example.com/stream.m3u8", quality: "1080p")
        let prepared = try await coordinator.prepare(video: video)
        let preparation = try XCTUnwrap(prepared)

        XCTAssertEqual(spy.activateCount, 0)
        XCTAssertEqual(spy.deactivateCount, 0)

        let activated = coordinator.activate(preparation, startTime: nil) { _, _ in }
        XCTAssertTrue(activated)
        XCTAssertEqual(spy.activateCount, 1)

        coordinator.play()
        XCTAssertEqual(spy.activateCount, 2)

        coordinator.shutdown()
        coordinator.shutdown()
        XCTAssertEqual(spy.deactivateCount, 1)
    }

    func testShutdownWithoutActivationDoesNotDeactivateAudioSession() {
        let spy = AudioSessionSpy()
        let coordinator = AVPlayerVideoPlaybackCoordinator(audioSession: spy)

        coordinator.play()
        coordinator.shutdown()

        XCTAssertEqual(spy.activateCount, 0)
        XCTAssertEqual(spy.deactivateCount, 0)
    }
}
