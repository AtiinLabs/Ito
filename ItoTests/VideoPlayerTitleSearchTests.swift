import Foundation
import XCTest
import ito_runner
@testable import Ito

/// Covers the title-only subtitle search path of the video player: an unresolved series still searches,
/// and an automatic pick is accepted only when the provider's feature title matches the show.
@MainActor
final class VideoPlayerTitleSearchTests: XCTestCase {
    private let anime = Anime(key: "frieren", title: "Frieren")
    private let episode = Anime.Episode(key: "ep-1", title: "Episode 1", episode: 1)
    private let titleOnlyPreferences = SubtitleFinderPreferences(
        autoFindMode: .always,
        languages: [.english],
        allowTitleMatching: true
    )

    func test_unresolvedSeriesStillSearchesByTitle() async throws {
        let finder = FixedSubtitleFinder(outcomes: [
            .candidates(.opensubtitles, [candidate("frieren-title", featureTitle: "Frieren")])
        ])
        let viewModel = makeViewModel(finder: finder)

        viewModel.start()
        await settle(viewModel)

        let request = try XCTUnwrap(finder.requests.first)
        XCTAssertNil(request.series)
        XCTAssertEqual(request.title, "Frieren")
        XCTAssertTrue(isResults(viewModel.subtitleSearchState))
    }

    func test_titleMatchedExactEpisodeIsAutoPicked() async throws {
        let finder = FixedSubtitleFinder(outcomes: [
            .candidates(.opensubtitles, [candidate("frieren-match", featureTitle: "Frieren")])
        ])
        let viewModel = makeViewModel(finder: finder)

        viewModel.start()
        await settle(viewModel)

        XCTAssertEqual(finder.downloads.count, 1)
        XCTAssertTrue(isUsingAuto(viewModel.subtitleFinderState))
    }

    func test_mismatchedFeatureTitleIsNotAutoPicked() async throws {
        let finder = FixedSubtitleFinder(outcomes: [
            .candidates(.opensubtitles, [candidate("other-show", featureTitle: "Unrelated Show")])
        ])
        let viewModel = makeViewModel(finder: finder)

        viewModel.start()
        await settle(viewModel)

        XCTAssertTrue(finder.downloads.isEmpty)
        XCTAssertEqual(viewModel.subtitleFinderState, .chooseAvailable)
    }

    // MARK: - Helpers

    private func makeViewModel(finder: FixedSubtitleFinder) -> VideoPlayerViewModel {
        let events = VideoPlayerEventRecorder()
        let streamLoader = VideoStreamLoaderFake(events: events)
        streamLoader.responses = [.success([video("first")])]
        let preferences = titleOnlyPreferences
        let dependencies = PreparedVideoPlayerDependencies(
            progress: VideoPlayerProgressFake(events: events),
            history: VideoPlayerHistoryFake(events: events),
            tracker: VideoPlayerTrackerFake(events: events),
            presence: VideoPlayerPresenceFake(),
            pluginMetadata: VideoPlayerPluginMetadataFake(),
            subtitleLoader: VideoSubtitleLoaderFake(),
            makePlaybackCoordinator: { VideoPlaybackCoordinatorFake() },
            presentationLogger: PresentationEventCaptureSpy(),
            subtitleFinder: finder,
            subtitleSeriesResolver: unresolvedResolver(),
            subtitleFinderPreferences: { preferences },
            subtitleProviderConfigured: { true }
        )
        return VideoPlayerViewModel(
            streamLoader: streamLoader,
            pluginID: "plugin.test",
            anime: anime,
            episode: episode,
            dependencies: dependencies,
            aniSkip: nil,
            malID: nil,
            resolveAniSkipMALID: nil
        )
    }

    /// Every lookup yields nothing, so the series resolves to `.unresolved`.
    private func unresolvedResolver() -> SubtitleSeriesResolver {
        SubtitleSeriesResolver(
            savedChoice: { _ in nil },
            trackerAniList: { _ in nil },
            trackerMAL: { _ in nil },
            malToAniList: { _ in nil },
            bangumiMAL: { _ in SubtitleSeriesLookupOutcome<Int>.none },
            titleMatch: { _ in SubtitleSeriesLookupOutcome<Int>.none }
        )
    }

    /// Waits for the start operations, then the search task itself, then any download the pick started.
    private func settle(_ viewModel: VideoPlayerViewModel) async {
        await viewModel.waitForAllOperationsForTesting()
        await viewModel.subtitleSearchTask?.value
        await viewModel.subtitleDownloadTask?.value
        await viewModel.waitForAllOperationsForTesting()
    }

    private func isResults(_ state: SubtitleSearchState) -> Bool {
        if case .results = state { return true }
        return false
    }

    private func isUsingAuto(_ state: SubtitleFinderBannerState) -> Bool {
        if case .usingAuto = state { return true }
        return false
    }

    private func candidate(_ value: String, featureTitle: String?) -> SubtitleCandidate {
        var candidate = SubtitleCandidate(
            id: SubtitleCandidateID(provider: .opensubtitles, value: value),
            provider: .opensubtitles,
            displayName: value,
            language: .english,
            languageEvidence: .provider,
            format: .srt,
            episode: .exact,
            flags: [],
            downloadCount: nil,
            fetch: .url(URL(fileURLWithPath: "/tmp/\(value).srt")),
            providerScore: nil
        )
        candidate.featureTitle = featureTitle
        return candidate
    }
}

/// Returns fixed search outcomes and a valid SRT payload, recording every request and download.
private final class FixedSubtitleFinder: SubtitleFinding, @unchecked Sendable {
    private let outcomes: [SubtitleProviderOutcome]
    private let lock = NSLock()
    private var recordedRequests: [SubtitleSearchRequest] = []
    private var recordedDownloads: [SubtitleCandidate] = []

    init(outcomes: [SubtitleProviderOutcome]) {
        self.outcomes = outcomes
    }

    var requests: [SubtitleSearchRequest] {
        locked { recordedRequests }
    }

    var downloads: [SubtitleCandidate] {
        locked { recordedDownloads }
    }

    func search(_ request: SubtitleSearchRequest) async -> [SubtitleProviderOutcome] {
        locked { recordedRequests.append(request) }
        return outcomes
    }

    func download(_ candidate: SubtitleCandidate) async throws -> SubtitlePayload {
        locked { recordedDownloads.append(candidate) }
        return SubtitlePayload(
            candidate: candidate,
            bytes: Data("1\n00:00:01,000 --> 00:00:02,000\nHello\n".utf8)
        )
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
