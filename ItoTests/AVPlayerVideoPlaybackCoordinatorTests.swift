import AVFoundation
import ito_runner
import XCTest
@testable import Ito

@MainActor
final class AVPlayerVideoPlaybackCoordinatorTests: XCTestCase {
    private final class AudioSessionSpy: VideoAudioSessionManaging {
        private(set) var activateCount = 0
        private(set) var deactivateCount = 0
        private let completesImmediately: Bool
        private var pendingActivations: [@MainActor @Sendable () -> Void] = []

        init(completesImmediately: Bool = true) {
            self.completesImmediately = completesImmediately
        }

        func activateForPlayback(completion: @escaping @MainActor @Sendable () -> Void) {
            activateCount += 1
            if completesImmediately {
                completion()
            } else {
                pendingActivations.append(completion)
            }
        }

        func completeNextActivation() {
            pendingActivations.removeFirst()()
        }

        func deactivateAfterPlayback() {
            deactivateCount += 1
        }
    }

    func testSharedDubWithNoEnglishRenditionDoesNotPrepare() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "video-controls", withExtension: "mp4"))
        let video = Anime.Video(url: url.absoluteString, quality: "Auto DUB")
        let coordinator = AVPlayerVideoPlaybackCoordinator(audioSession: AudioSessionSpy())

        do {
            _ = try await coordinator.prepare(video: video, authority: nil, audioPreference: .english(sharedStream: true))
            XCTFail("A shared dub must have an English rendition.")
        } catch VideoAudioSelectionError.englishUnavailable {
            XCTAssertNil(coordinator.surface)
        }

        let dedicated = try await coordinator.prepare(video: video, authority: nil, audioPreference: .english(sharedStream: false))
        XCTAssertNotNil(dedicated, "A dedicated dub does not need alternate-audio metadata.")
    }

    private func localPlayer(
        audioSession: AudioSessionSpy = AudioSessionSpy(),
        pauseAfterReady: Bool = true
    ) async throws -> AVPlayerVideoPlaybackCoordinator {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "video-controls", withExtension: "mp4"))
        let coordinator = AVPlayerVideoPlaybackCoordinator(audioSession: audioSession)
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
        if pauseAfterReady {
            coordinator.pause()
        }
        return coordinator
    }

    func testPlaybackWaitsForAudioActivationCompletion() async throws {
        let audioSession = AudioSessionSpy(completesImmediately: false)
        let coordinator = try await localPlayer(audioSession: audioSession, pauseAfterReady: false)
        defer { coordinator.shutdown() }
        let player = try XCTUnwrap((coordinator.surface as? AVPlayerVideoPlaybackSurface)?.player)

        XCTAssertEqual(player.rate, 0)

        audioSession.completeNextActivation()

        XCTAssertGreaterThan(player.rate, 0)
    }

    func testPauseBeforeAudioActivationCompletionStaysPausedUntilPlayedAgain() async throws {
        let audioSession = AudioSessionSpy(completesImmediately: false)
        let coordinator = try await localPlayer(audioSession: audioSession, pauseAfterReady: false)
        defer { coordinator.shutdown() }
        let player = try XCTUnwrap((coordinator.surface as? AVPlayerVideoPlaybackSurface)?.player)

        coordinator.pause()
        audioSession.completeNextActivation()
        XCTAssertEqual(player.rate, 0)

        coordinator.play()
        XCTAssertEqual(player.rate, 0)
        audioSession.completeNextActivation()

        XCTAssertGreaterThan(player.rate, 0)
    }

    func testOldAudioActivationCannotStartPlayerAfterShutdownAndReopen() async throws {
        let audioSession = AudioSessionSpy(completesImmediately: false)
        let coordinator = try await localPlayer(audioSession: audioSession, pauseAfterReady: false)
        let oldPlayer = try XCTUnwrap((coordinator.surface as? AVPlayerVideoPlaybackSurface)?.player)

        coordinator.shutdown()

        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "video-controls", withExtension: "mp4"))
        let replacement = try await coordinator.prepare(video: Anime.Video(url: url.absoluteString, quality: "replacement"))
        let ready = expectation(description: "Reopened clip exposes a seekable range")
        var fulfilled = false
        coordinator.transportUpdateHandler = { state in
            if state.seekableRange != nil, !fulfilled {
                fulfilled = true
                ready.fulfill()
            }
        }
        XCTAssertTrue(coordinator.activate(try XCTUnwrap(replacement), startTime: nil) { _, _ in })
        await fulfillment(of: [ready], timeout: 5)
        let newPlayer = try XCTUnwrap((coordinator.surface as? AVPlayerVideoPlaybackSurface)?.player)
        XCTAssertFalse(oldPlayer === newPlayer)
        XCTAssertEqual(newPlayer.rate, 0)

        audioSession.completeNextActivation()
        XCTAssertEqual(newPlayer.rate, 0)

        audioSession.completeNextActivation()
        XCTAssertGreaterThan(newPlayer.rate, 0)
        coordinator.shutdown()
    }

    func testTemporaryBoostRestoresRateAndCannotStartPausedPlayback() async throws {
        let coordinator = try await localPlayer()
        defer { coordinator.shutdown() }
        let surface = try XCTUnwrap(coordinator.surface as? AVPlayerVideoPlaybackSurface)
        XCTAssertFalse(coordinator.setPlaybackBoost(true))
        XCTAssertEqual(surface.player.rate, 0)
        coordinator.play()
        XCTAssertTrue(coordinator.setPlaybackBoost(true))
        XCTAssertEqual(surface.player.rate, 2)
        XCTAssertFalse(coordinator.setPlaybackBoost(false))
        XCTAssertEqual(surface.player.rate, 1)
        _ = coordinator.setPlaybackBoost(true)
        coordinator.pause()
        coordinator.play()
        XCTAssertEqual(surface.player.rate, 1)
    }

    func testRelativeSeeksAccumulatePendingTargetsAndClampAtBothEnds() async throws {
        let coordinator = try await localPlayer()
        defer { coordinator.shutdown() }
        let settled = expectation(description: "Latest relative seek wins")
        var fulfilled = false
        coordinator.transportUpdateHandler = { state in
            if abs(state.position - 3) < 0.05, !fulfilled {
                fulfilled = true
                XCTAssertFalse(state.wantsPlayback)
                settled.fulfill()
            }
        }
        XCTAssertTrue(coordinator.seek(to: 12))
        XCTAssertEqual(coordinator.seek(by: 10), 13)
        XCTAssertEqual(coordinator.seek(by: -10), 3)
        XCTAssertNil(coordinator.seek(by: .infinity))
        await fulfillment(of: [settled], timeout: 5)
        XCTAssertEqual(coordinator.seek(by: -10), 0)
    }

    func testScrubPreviewUsesBoundedFramesFromTheAdmittedAsset() async throws {
        let coordinator = try await localPlayer()
        defer { coordinator.shutdown() }
        let preview = expectation(description: "Local scrub preview")
        coordinator.requestThumbnail(at: 1) { image in
            XCTAssertNotNil(image)
            if let image {
                XCTAssertLessThanOrEqual(image.width, 240)
                XCTAssertLessThanOrEqual(image.height, 135)
                XCTAssertGreaterThan(image.width, image.height)
            }
            preview.fulfill()
        }
        await fulfillment(of: [preview], timeout: 5)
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
