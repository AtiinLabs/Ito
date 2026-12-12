import XCTest
import ito_runner
@testable import Ito

@MainActor
final class VideoPlayerAniSkipTests: XCTestCase {
    func testUnlinkedPlayerUsesResolvedIdentityAndReusesItForTheNextEpisode() async {
        let first = Anime.Episode(key: "first", episode: 1)
        let second = Anime.Episode(key: "second", episode: 2)
        let anime = Anime(key: "test-anime", title: "Example Anime", episodes: [first, second])
        let lookup = AniSkipLookupProbe()
        let subject = makeVideoPlayerSubject(anime: anime, episode: first, aniSkip: lookup) { title in
            await lookup.resolve(title)
        }
        subject.streamLoader.responses = [.success([video("first")]), .success([video("second")])]
        subject.viewModel.start()
        await subject.viewModel.waitForAllOperationsForTesting()
        subject.playback.emitTransport(Self.ready(generation: 1))
        await subject.viewModel.waitForAllOperationsForTesting()
        XCTAssertEqual(subject.viewModel.activeSkipSegment?.kind, .intro)

        subject.viewModel.selectEpisode(at: 1)
        await subject.viewModel.waitForAllOperationsForTesting()
        subject.playback.emitTransport(Self.ready(generation: 2))
        await subject.viewModel.waitForAllOperationsForTesting()

        let titles = await lookup.titles
        let episodes = await lookup.episodes
        XCTAssertEqual(titles, ["Example Anime"])
        XCTAssertEqual(episodes, [AniSkipEpisode(malID: 42, number: 1), AniSkipEpisode(malID: 42, number: 2)])
        XCTAssertEqual(subject.viewModel.activeSkipSegment?.kind, .intro)
    }

    func testExistingMALLinkTakesPrecedenceOverPublicSearch() async {
        let lookup = AniSkipLookupProbe()
        let subject = makeVideoPlayerSubject(aniSkip: lookup, malID: 7) { title in
            await lookup.resolve(title)
        }
        subject.playback.emitTransport(Self.ready(generation: 1))
        await subject.viewModel.waitForAllOperationsForTesting()

        let titles = await lookup.titles
        let episodes = await lookup.episodes
        XCTAssertTrue(titles.isEmpty)
        XCTAssertEqual(episodes, [AniSkipEpisode(malID: 7, number: 1)])
    }

    func testClosingDuringIdentityResolutionPreventsAnAniSkipRequest() async {
        let gate = AsyncTestGate()
        let lookup = AniSkipLookupProbe()
        let subject = makeVideoPlayerSubject(aniSkip: lookup) { title in
            await gate.enter()
            return await lookup.resolve(title)
        }
        subject.playback.emitTransport(Self.ready(generation: 1))
        await gate.waitForAdmissions()
        subject.viewModel.close()
        await gate.open()
        await subject.viewModel.waitForAllOperationsForTesting()

        let episodes = await lookup.episodes
        XCTAssertTrue(episodes.isEmpty)
        XCTAssertNil(subject.viewModel.activeSkipSegment)
    }

    private static func ready(generation: UInt64) -> VideoTransportState {
        VideoTransportState(status: .paused, wantsPlayback: false, position: 15, duration: 100,
                            itemGeneration: generation, seekableRange: 0...100)
    }
}

private actor AniSkipLookupProbe: AniSkipLoading {
    private(set) var titles: [String] = []
    private(set) var episodes: [AniSkipEpisode] = []

    func resolve(_ title: String) -> Int {
        titles.append(title)
        return 42
    }

    func segments(for episode: AniSkipEpisode, duration: Double) async throws -> [AniSkipSegment] {
        episodes.append(episode)
        return [AniSkipSegment(kind: .intro, start: 10, end: 20)]
    }
}
