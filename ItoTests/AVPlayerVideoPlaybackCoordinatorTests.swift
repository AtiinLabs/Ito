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

    func testPausedQualityReplacementPreservesPauseIntent() async throws {
        let coordinator = AVPlayerVideoPlaybackCoordinator(audioSession: AudioSessionSpy())
        var latest = VideoTransportState.idle
        coordinator.transportUpdateHandler = { latest = $0 }
        let first = try await coordinator.prepare(video: Anime.Video(url: "file:///missing-first.mp4", quality: "1"))
        XCTAssertTrue(coordinator.activate(try XCTUnwrap(first), startTime: nil) { _, _ in })
        coordinator.pause()
        let firstGeneration = latest.itemGeneration
        let second = try await coordinator.prepare(video: Anime.Video(url: "file:///missing-second.mp4", quality: "2"))
        XCTAssertTrue(coordinator.activate(try XCTUnwrap(second), startTime: 12) { _, _ in })
        XCTAssertFalse(latest.wantsPlayback)
        XCTAssertGreaterThan(latest.itemGeneration, firstGeneration)
        coordinator.shutdown()
    }

    func testSeekingRequiresKnownPlayableDurationAndFiniteTarget() async throws {
        let coordinator = AVPlayerVideoPlaybackCoordinator(audioSession: AudioSessionSpy())
        let prepared = try await coordinator.prepare(video: Anime.Video(url: "file:///missing.mp4", quality: "1"))
        XCTAssertTrue(coordinator.activate(try XCTUnwrap(prepared), startTime: nil) { _, _ in })
        XCTAssertFalse(coordinator.seek(to: 5))
        XCTAssertFalse(coordinator.seek(to: .nan))
        XCTAssertFalse(coordinator.seek(to: .infinity))
        XCTAssertFalse(coordinator.seek(to: -1))
        coordinator.shutdown()
    }
}
