import XCTest
import ito_runner
@testable import Ito

@MainActor
final class VideoPlayerUpNextTests: XCTestCase {
    func testNoOfferBeforeTheRevealWindowWithoutAnOutro() async {
        let subject = makeSubject(episodes: Self.twoEpisodes)
        await startPlayback(subject)

        subject.playback.emitTransport(Self.transport(position: 969))
        await subject.viewModel.waitForAllOperationsForTesting()

        XCTAssertNil(subject.viewModel.upNextOffer)
    }

    func testOfferAppearsAtThirtySecondsRemaining() async {
        let subject = makeSubject(episodes: Self.twoEpisodes)
        await startPlayback(subject)

        subject.playback.emitTransport(Self.transport(position: 970))
        await subject.viewModel.waitForAllOperationsForTesting()

        XCTAssertEqual(subject.viewModel.upNextOffer?.episodeIndex, 1)
        XCTAssertEqual(subject.viewModel.upNextOffer?.episodeNumber, "2")
        XCTAssertEqual(subject.viewModel.upNextOffer?.duringCredits, false)
        XCTAssertNil(subject.viewModel.upNextOffer?.secondsRemaining)
    }

    func testShortClipsOnlyShowTheOfferInTheirLastFivePercent() async {
        let subject = makeSubject(episodes: Self.twoEpisodes)
        await startPlayback(subject)

        subject.playback.emitTransport(Self.transport(position: 94, duration: 100))
        await subject.viewModel.waitForAllOperationsForTesting()
        XCTAssertNil(subject.viewModel.upNextOffer)

        subject.playback.emitTransport(Self.transport(position: 95.5, duration: 100))
        await subject.viewModel.waitForAllOperationsForTesting()
        XCTAssertNotNil(subject.viewModel.upNextOffer)
    }

    func testOfferAppearsDuringTheOutroSegmentEvenFarFromTheEnd() async {
        let subject = makeSubject(episodes: Self.twoEpisodes, aniSkip: OutroSegmentsProbe())
        await startPlayback(subject)

        subject.playback.emitTransport(Self.transport(position: 60))
        await subject.viewModel.waitForAllOperationsForTesting()

        XCTAssertEqual(subject.viewModel.upNextOffer?.duringCredits, true)
        XCTAssertEqual(subject.viewModel.upNextOffer?.episodeIndex, 1)
    }

    func testCountdownIsNilWhenAutoplayIsOff() async {
        let subject = makeSubject(episodes: Self.twoEpisodes)
        await startPlayback(subject)

        subject.playback.emitTransport(Self.transport(position: 992.5))
        await subject.viewModel.waitForAllOperationsForTesting()

        XCTAssertNotNil(subject.viewModel.upNextOffer)
        XCTAssertNil(subject.viewModel.upNextOffer?.secondsRemaining)
    }

    func testCountdownRoundsUpWithinTheLastTenSecondsWhenAutoplayIsOn() async {
        let subject = makeSubject(episodes: Self.twoEpisodes, autoplay: true)
        await startPlayback(subject)

        subject.playback.emitTransport(Self.transport(position: 980))
        await subject.viewModel.waitForAllOperationsForTesting()
        XCTAssertNil(subject.viewModel.upNextOffer?.secondsRemaining)

        subject.playback.emitTransport(Self.transport(position: 990))
        await subject.viewModel.waitForAllOperationsForTesting()
        XCTAssertEqual(subject.viewModel.upNextOffer?.secondsRemaining, 10)

        subject.playback.emitTransport(Self.transport(position: 992.5))
        await subject.viewModel.waitForAllOperationsForTesting()
        XCTAssertEqual(subject.viewModel.upNextOffer?.secondsRemaining, 8)

        subject.playback.emitTransport(Self.transport(position: 999.5))
        await subject.viewModel.waitForAllOperationsForTesting()
        XCTAssertEqual(subject.viewModel.upNextOffer?.secondsRemaining, 1)
    }

    func testNoOfferOnTheLastEpisode() async {
        let subject = makeSubject(episodes: Self.twoEpisodes, selectedIndex: 1)
        await startPlayback(subject)

        subject.playback.emitTransport(Self.transport(position: 970))
        await subject.viewModel.waitForAllOperationsForTesting()

        XCTAssertNil(subject.viewModel.upNextOffer)
    }

    func testNoOfferWhenTheNextEpisodeIsPaywalled() async {
        let locked = Anime.Episode(key: "second", episode: 2, paywalled: true)
        let subject = makeSubject(episodes: [Self.first, locked])
        await startPlayback(subject)

        subject.playback.emitTransport(Self.transport(position: 970))
        await subject.viewModel.waitForAllOperationsForTesting()

        XCTAssertNil(subject.viewModel.upNextOffer)
    }

    func testPlayUpNextSwitchesToTheNextEpisode() async {
        let subject = makeSubject(episodes: Self.twoEpisodes)
        await startPlayback(subject)
        subject.playback.emitTransport(Self.transport(position: 970))
        await subject.viewModel.waitForAllOperationsForTesting()

        subject.viewModel.playUpNext()
        await subject.viewModel.waitForAllOperationsForTesting()

        XCTAssertEqual(subject.viewModel.episode.key, Self.second.key)
        XCTAssertEqual(subject.viewModel.selectedEpisodeIndex, 1)
    }

    func testWatchCreditsHidesTheOfferAndPreventsAutoAdvance() async {
        let subject = makeSubject(episodes: Self.twoEpisodes, autoplay: true)
        await startPlayback(subject)
        subject.playback.emitTransport(Self.transport(position: 995))
        await subject.viewModel.waitForAllOperationsForTesting()
        XCTAssertNotNil(subject.viewModel.upNextOffer)

        subject.viewModel.watchCredits()
        XCTAssertNil(subject.viewModel.upNextOffer)

        subject.playback.emitTransport(Self.transport(position: 1000, ended: true))
        await drainDeferredAdvance(subject, untilEpisodeKey: Self.second.key)

        XCTAssertEqual(subject.viewModel.episode.key, Self.first.key)
        XCTAssertNil(subject.viewModel.upNextOffer)
    }

    func testEndingWithAutoplayOnAdvancesToTheNextEpisode() async {
        let subject = makeSubject(episodes: Self.twoEpisodes, autoplay: true)
        await startPlayback(subject)
        subject.playback.emitTransport(Self.transport(position: 995))
        await subject.viewModel.waitForAllOperationsForTesting()

        subject.playback.emitTransport(Self.transport(position: 1000, ended: true))
        XCTAssertEqual(subject.viewModel.upNextOffer?.secondsRemaining, 0)
        await drainDeferredAdvance(subject, untilEpisodeKey: Self.second.key)

        XCTAssertEqual(subject.viewModel.episode.key, Self.second.key)
        XCTAssertEqual(subject.viewModel.selectedEpisodeIndex, 1)
    }

    func testEndingWithAutoplayOffDoesNotAdvance() async {
        let subject = makeSubject(episodes: Self.twoEpisodes)
        await startPlayback(subject)
        subject.playback.emitTransport(Self.transport(position: 995))
        await subject.viewModel.waitForAllOperationsForTesting()

        subject.playback.emitTransport(Self.transport(position: 1000, ended: true))
        await drainDeferredAdvance(subject, untilEpisodeKey: Self.second.key)

        XCTAssertEqual(subject.viewModel.episode.key, Self.first.key)
        XCTAssertNotNil(subject.viewModel.upNextOffer)
        XCTAssertNil(subject.viewModel.upNextOffer?.secondsRemaining)
    }

    func testEpisodeNumberTitleIsOmittedButRealTitleIsKept() async {
        let numberOnly = Anime.Episode(key: "second", title: "Episode 2", episode: 2)
        let numberOnlySubject = makeSubject(episodes: [Self.first, numberOnly])
        await startPlayback(numberOnlySubject)
        numberOnlySubject.playback.emitTransport(Self.transport(position: 970))
        await numberOnlySubject.viewModel.waitForAllOperationsForTesting()
        XCTAssertNil(numberOnlySubject.viewModel.upNextOffer?.title)

        let titled = Anime.Episode(key: "second", title: "The Return", episode: 2)
        let titledSubject = makeSubject(episodes: [Self.first, titled])
        await startPlayback(titledSubject)
        titledSubject.playback.emitTransport(Self.transport(position: 970))
        await titledSubject.viewModel.waitForAllOperationsForTesting()
        XCTAssertEqual(titledSubject.viewModel.upNextOffer?.title, "The Return")
    }

    // MARK: - Helpers

    private static let first = Anime.Episode(key: "first", episode: 1)
    private static let second = Anime.Episode(key: "second", episode: 2)
    private static let twoEpisodes = [first, second]

    private func makeSubject(
        episodes: [Anime.Episode],
        selectedIndex: Int = 0,
        autoplay: Bool = false,
        aniSkip: (any AniSkipLoading)? = nil
    ) -> VideoPlayerTestSubject {
        let anime = Anime(key: "test-anime", title: "Example Anime", episodes: episodes)
        let subject = makeVideoPlayerSubject(
            anime: anime,
            episode: episodes[selectedIndex],
            aniSkip: aniSkip,
            malID: aniSkip == nil ? nil : 7,
            autoplayNextEpisode: { autoplay }
        )
        subject.streamLoader.responses = episodes.indices.map { .success([video("episode-\($0)")]) }
        return subject
    }

    /// Presents the player and loads its first episode, then reports a paused transport so the card can compute.
    private func startPlayback(_ subject: VideoPlayerTestSubject) async {
        subject.viewModel.appear()
        subject.viewModel.start()
        await subject.viewModel.waitForAllOperationsForTesting()
        subject.playback.emitTransport(Self.transport(position: 0))
        await subject.viewModel.waitForAllOperationsForTesting()
    }

    /// The auto-advance runs in an unregistered main-actor task, so yield (bounded) until the switch lands.
    private func drainDeferredAdvance(_ subject: VideoPlayerTestSubject, untilEpisodeKey key: String) async {
        for _ in 0..<100 where subject.viewModel.episode.key != key {
            await Task.yield()
        }
        await subject.viewModel.waitForAllOperationsForTesting()
    }

    private static func transport(
        position: Double,
        ended: Bool = false,
        duration: Double = 1000,
        seekableRange: ClosedRange<Double>? = nil
    ) -> VideoTransportState {
        VideoTransportState(
            status: ended ? .ended : .paused,
            wantsPlayback: false,
            position: position,
            duration: duration,
            itemGeneration: 1,
            seekableRange: seekableRange ?? 0...duration
        )
    }
}

private actor OutroSegmentsProbe: AniSkipLoading {
    func segments(for episode: AniSkipEpisode, duration: Double) async throws -> [AniSkipSegment] {
        [AniSkipSegment(kind: .outro, start: 40, end: 80)]
    }
}
