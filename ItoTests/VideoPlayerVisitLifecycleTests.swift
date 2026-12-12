import XCTest
import ito_runner
@testable import Ito

@MainActor
final class VideoPlayerVisitLifecycleTests: XCTestCase {
    func testEpisodeBLocalCompletionAndResumeResetPersistWhileEpisodeARemoteWriteIsBlocked() async {
        let first = Anime.Episode(key: "episode-a", episode: 1)
        let second = Anime.Episode(key: "episode-b", episode: 2)
        let anime = Anime(key: "anime", title: "Anime", episodes: [first, second])
        let subject = makeVideoPlayerSubject(anime: anime, episode: first)
        subject.streamLoader.responses = [.success([video("a")]), .success([video("b")])]
        subject.tracker.suspendedRequestIndices = [0]

        subject.viewModel.start()
        await subject.viewModel.waitForAllOperationsForTesting()
        subject.viewModel.playbackTimeDidChange(currentTime: 80, duration: 100)
        await subject.tracker.waitUntilRequestCount(1)
        XCTAssertEqual(subject.tracker.requests.map(\.progress), [1])

        subject.viewModel.selectEpisode(at: 1)
        await subject.viewModel.waitForCurrentStreamLoadForTesting()
        await subject.viewModel.waitForCurrentPreparationForTesting()
        subject.viewModel.playbackTimeDidChange(currentTime: 80, duration: 100)
        await subject.progress.waitUntilRequestCount(2)
        await subject.progress.waitUntilSavedTimeWriteCount(2)

        XCTAssertEqual(subject.progress.requests.map(\.episodeID), ["episode-a", "episode-b"])
        XCTAssertEqual(subject.progress.savedTimeWrites, [0, 0])
        XCTAssertEqual(subject.tracker.requests.count, 1, "episode A's admitted remote request remains blocked")

        subject.tracker.releaseRequest(at: 0)
        await subject.viewModel.waitForAllOperationsForTesting()
        XCTAssertEqual(subject.tracker.requests.map(\.progress), [1, 2])
    }

    func testFailedLocalCompletionPreservesSavedResumePositionAndDoesNotStartTrackerWrite() async {
        let subject = makeVideoPlayerSubject()
        subject.progress.savedTimes["episode"] = 24
        subject.progress.responses = [.failure(VideoPlayerTestError.expected)]

        subject.viewModel.playbackTimeDidChange(currentTime: 80, duration: 100)
        await subject.progress.waitUntilRequestCount(1)
        await subject.viewModel.waitForAllOperationsForTesting()

        XCTAssertEqual(subject.progress.savedTimes["episode"], 24)
        XCTAssertTrue(subject.tracker.requests.isEmpty)
    }

    func testAcceptedLocalCompletionSurvivesCloseWithoutStartingNewRemoteWork() async {
        let subject = makeVideoPlayerSubject()
        subject.progress.responses = [.suspended]

        subject.viewModel.playbackTimeDidChange(currentTime: 80, duration: 100)
        await subject.progress.waitUntilPending()
        subject.viewModel.close()
        subject.progress.resolveFirst(with: .success(()))
        await subject.viewModel.waitForAllOperationsForTesting()

        XCTAssertEqual(subject.progress.requests.map(\.episodeID), ["episode"])
        XCTAssertTrue(subject.tracker.requests.isEmpty)
    }

    func testEpisodeResumeCacheSurvivesSinglePositionStoreBeingReplacedByAnotherEpisode() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let progress = ReadProgressManager(dbPool: database.dbPool)
        let media = MediaIdentity(pluginId: "plugin.test", itemId: "anime", mediaKind: .anime)
        let first = Anime.Episode(key: "episode-a", episode: 1)
        let second = Anime.Episode(key: "episode-b", episode: 2)
        let anime = Anime(key: "anime", title: "Anime", episodes: [first, second])
        try await progress.savePosition(media: media, chapterKey: first.key, position: 20)

        let subject = makeVideoPlayerSubject(
            anime: anime,
            episode: first,
            progressOverride: progress
        )
        subject.streamLoader.responses = [
            .success([video("a-first-visit")]),
            .success([video("b")]),
            .success([video("a-return")])
        ]

        subject.viewModel.start()
        await subject.viewModel.waitForAllOperationsForTesting()
        XCTAssertEqual(subject.viewModel.resumeOffer, 20)
        subject.viewModel.resolveResumeOffer(continueWatching: true)
        subject.viewModel.playbackTimeDidChange(currentTime: 20, duration: 100)
        await subject.viewModel.waitForAllOperationsForTesting()

        subject.viewModel.selectEpisode(at: 1)
        await subject.viewModel.waitForCurrentStreamLoadForTesting()
        await subject.viewModel.waitForCurrentPreparationForTesting()
        subject.viewModel.playbackTimeDidChange(currentTime: 35, duration: 100)
        await subject.viewModel.waitForAllOperationsForTesting()
        let reloadedProgress = ReadProgressManager(dbPool: database.dbPool)
        try await reloadedProgress.reload()
        XCTAssertEqual(reloadedProgress.savedPosition(media: media, chapterKey: second.key), 35)
        XCTAssertEqual(progress.savedPosition(media: media, chapterKey: second.key), 35)

        subject.viewModel.selectEpisode(at: 0)
        await subject.viewModel.waitForCurrentStreamLoadForTesting()
        await subject.viewModel.waitForCurrentPreparationForTesting()

        XCTAssertEqual(subject.viewModel.resumeOffer, 20)
        try await reloadedProgress.reload()
        XCTAssertEqual(reloadedProgress.savedPosition(media: media, chapterKey: second.key), 35)
        XCTAssertEqual(progress.savedPosition(media: media, chapterKey: second.key), 35)
        XCTAssertNil(progress.savedPosition(media: media, chapterKey: first.key))
    }
}
