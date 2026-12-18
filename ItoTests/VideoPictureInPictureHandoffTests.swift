import XCTest
import ito_runner
@testable import Ito

@MainActor
final class VideoPictureInPictureHandoffTests: XCTestCase {
    func testPresentationEndDuringPictureInPictureAdoptsModelWithoutShuttingPlaybackDown() {
        let host = RecordingPictureInPictureHost()
        let subject = makeHandoffSubject(host: host)
        subject.viewModel.appear()
        subject.playback.simulatePictureInPicture(activePictureInPicture)

        subject.viewModel.presentationDidEnd()

        XCTAssertEqual(host.adopted.count, 1)
        XCTAssertTrue(host.adopted.first === subject.viewModel)
        XCTAssertEqual(subject.playback.shutdownCount, 0)
    }

    func testPictureInPictureStopAfterDetachEndsModelExactlyOnce() {
        let host = RecordingPictureInPictureHost()
        let subject = makeHandoffSubject(host: host)
        subject.viewModel.appear()
        subject.playback.simulatePictureInPicture(activePictureInPicture)
        subject.viewModel.presentationDidEnd()

        subject.playback.simulatePictureInPicture(stoppedPictureInPicture)

        XCTAssertEqual(host.endCount, 1)
        XCTAssertEqual(subject.playback.shutdownCount, 1)
    }

    func testPictureInPictureStopWhileAttachedPausesWithoutEndingModel() {
        let host = RecordingPictureInPictureHost()
        let subject = makeHandoffSubject(host: host)
        subject.viewModel.appear()
        subject.playback.simulatePictureInPicture(activePictureInPicture)

        subject.playback.simulatePictureInPicture(stoppedPictureInPicture)

        XCTAssertEqual(subject.playback.pauseCount, 1)
        XCTAssertEqual(host.endCount, 0)
    }

    func testFailedPictureInPictureStartWhileAttachedDoesNotPauseOrShutDown() {
        let host = RecordingPictureInPictureHost()
        let subject = makeHandoffSubject(host: host)
        subject.viewModel.appear()

        subject.playback.simulatePictureInPictureFailedStart()

        XCTAssertEqual(subject.playback.pauseCount, 0)
        XCTAssertEqual(subject.playback.shutdownCount, 0)
        XCTAssertEqual(host.endCount, 0)
    }

    func testPictureInPictureStopWhileAttachedPausesExactlyOnce() {
        let host = RecordingPictureInPictureHost()
        let subject = makeHandoffSubject(host: host)
        subject.viewModel.appear()
        subject.playback.simulatePictureInPicture(activePictureInPicture)

        subject.playback.simulatePictureInPicture(stoppedPictureInPicture)
        subject.playback.simulatePictureInPicture(stoppedPictureInPicture)

        XCTAssertEqual(subject.playback.pauseCount, 1)
        XCTAssertEqual(host.endCount, 0)
    }

    func testRestoreWhileDetachedCompletesOnlyWhenHostReportsPresentation() {
        let host = RecordingPictureInPictureHost()
        let subject = makeHandoffSubject(host: host)
        subject.viewModel.appear()
        subject.playback.simulatePictureInPicture(activePictureInPicture)
        subject.viewModel.presentationDidEnd()
        var results: [Bool] = []

        subject.playback.simulateRestore { results.append($0) }

        XCTAssertEqual(host.restoreRequests.count, 1)
        XCTAssertTrue(results.isEmpty)
        host.restoreRequests[0].completion(true)
        XCTAssertEqual(results, [true])
    }

    func testStopFollowingSuccessfulRestoreDoesNotEndModel() {
        let host = RecordingPictureInPictureHost()
        let subject = makeHandoffSubject(host: host)
        subject.viewModel.appear()
        subject.playback.simulatePictureInPicture(activePictureInPicture)
        subject.viewModel.presentationDidEnd()
        subject.playback.simulateRestore { _ in }
        host.restoreRequests[0].completion(true)

        subject.playback.simulatePictureInPicture(stoppedPictureInPicture)

        XCTAssertEqual(host.endCount, 0)
        XCTAssertEqual(subject.playback.pauseCount, 0)
    }

    func testFailedRestoreLeavesStopToEndDetachedModel() {
        let host = RecordingPictureInPictureHost()
        let subject = makeHandoffSubject(host: host)
        subject.viewModel.appear()
        subject.playback.simulatePictureInPicture(activePictureInPicture)
        subject.viewModel.presentationDidEnd()
        var results: [Bool] = []
        subject.playback.simulateRestore { results.append($0) }

        host.restoreRequests[0].completion(false)
        subject.playback.simulatePictureInPicture(stoppedPictureInPicture)

        XCTAssertEqual(results, [false])
        XCTAssertEqual(host.endCount, 1)
    }

    func testRestoreAfterModelEndedReportsFailureWithoutHostRequest() {
        let host = RecordingPictureInPictureHost()
        let subject = makeHandoffSubject(host: host)
        subject.viewModel.appear()
        subject.playback.simulatePictureInPicture(activePictureInPicture)
        subject.viewModel.presentationDidEnd()
        subject.playback.simulatePictureInPicture(stoppedPictureInPicture)
        var results: [Bool] = []

        subject.playback.simulateRestore { results.append($0) }

        XCTAssertEqual(results, [false])
        XCTAssertTrue(host.restoreRequests.isEmpty)
    }

    func testRestoreWhileAttachedCompletesImmediately() {
        let host = RecordingPictureInPictureHost()
        let subject = makeHandoffSubject(host: host)
        subject.viewModel.appear()
        subject.playback.simulatePictureInPicture(activePictureInPicture)
        var results: [Bool] = []

        subject.playback.simulateRestore { results.append($0) }

        XCTAssertEqual(results, [true])
        XCTAssertTrue(host.restoreRequests.isEmpty)
    }

    func testAppearingAnotherModelSupersedesDetachedModelOnly() {
        let handoff = VideoPictureInPictureHandoff()
        let detached = makeHandoffSubject(host: handoff)
        let replacement = makeHandoffSubject(host: handoff)
        detached.viewModel.appear()
        detached.playback.simulatePictureInPicture(activePictureInPicture)
        detached.viewModel.presentationDidEnd()

        replacement.viewModel.appear()

        XCTAssertEqual(detached.playback.shutdownCount, 1)
        XCTAssertEqual(replacement.playback.shutdownCount, 0)
    }

    func testRealHandoffRestoreWithoutPlaybackSurfaceReportsFailure() {
        let handoff = VideoPictureInPictureHandoff()
        let subject = makeHandoffSubject(host: handoff)
        subject.viewModel.appear()
        subject.playback.simulatePictureInPicture(activePictureInPicture)
        subject.viewModel.presentationDidEnd()
        var results: [Bool] = []

        subject.playback.simulateRestore { results.append($0) }

        XCTAssertEqual(results, [false])
    }

    private var activePictureInPicture: VideoPictureInPictureState {
        VideoPictureInPictureState(isSupported: true, isPossible: true, isActive: true)
    }

    private var stoppedPictureInPicture: VideoPictureInPictureState {
        VideoPictureInPictureState(isSupported: true, isPossible: true, isActive: false)
    }
}

@MainActor
private final class RecordingPictureInPictureHost: VideoPlayerPictureInPictureHosting {
    private(set) var adopted: [VideoPlayerViewModel] = []
    private(set) var restoreRequests: [(viewModel: VideoPlayerViewModel, completion: (Bool) -> Void)] = []
    private(set) var endCount = 0
    private var adoptedModel: VideoPlayerViewModel?

    func adopt(_ viewModel: VideoPlayerViewModel) {
        adopted.append(viewModel)
        adoptedModel = viewModel
    }

    func presentRestored(_ viewModel: VideoPlayerViewModel, completion: @escaping (Bool) -> Void) {
        restoreRequests.append((viewModel, completion))
    }

    func end() {
        endCount += 1
        let ended = adoptedModel
        adoptedModel = nil
        ended?.disappear()
    }

    func supersede(by viewModel: VideoPlayerViewModel) {
        guard let adoptedModel, adoptedModel !== viewModel else { return }
        end()
    }
}

@MainActor
private struct HandoffSubject {
    let viewModel: VideoPlayerViewModel
    let playback: VideoPlaybackCoordinatorFake
}

@MainActor
private func makeHandoffSubject(host: any VideoPlayerPictureInPictureHosting) -> HandoffSubject {
    let events = VideoPlayerEventRecorder()
    let playback = VideoPlaybackCoordinatorFake()
    let dependencies = PreparedVideoPlayerDependencies(
        progress: VideoPlayerProgressFake(events: events),
        history: VideoPlayerHistoryFake(events: events),
        tracker: VideoPlayerTrackerFake(events: events),
        presence: VideoPlayerPresenceFake(),
        pluginMetadata: VideoPlayerPluginMetadataFake(),
        subtitleLoader: VideoSubtitleLoaderFake(),
        makePlaybackCoordinator: { playback },
        presentationLogger: PresentationEventCaptureSpy(),
        pictureInPictureHost: host
    )
    let viewModel = VideoPlayerViewModel(
        streamLoader: VideoStreamLoaderFake(events: events),
        pluginID: "plugin.test",
        anime: Anime(key: "anime", title: "Anime"),
        episode: Anime.Episode(key: "episode", title: "Episode 1", episode: 1),
        dependencies: dependencies,
        aniSkip: nil,
        malID: nil,
        resolveAniSkipMALID: nil
    )
    return HandoffSubject(viewModel: viewModel, playback: playback)
}
