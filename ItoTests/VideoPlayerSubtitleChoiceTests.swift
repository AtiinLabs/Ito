import Foundation
import XCTest
import ito_runner
@testable import Ito

/// Covers how the video player responds to a subtitle the user chooses, and to automatic picks
/// that the source's own tracks or the provider list should suppress.
@MainActor
final class VideoPlayerSubtitleChoiceTests: XCTestCase {
    private let episode = Anime.Episode(key: "ep-1", title: "Episode 1", episode: 1)
    private let automaticPreferences = SubtitleFinderPreferences(
        autoFindMode: .always,
        languages: [.english],
        allowTitleMatching: true
    )
    private let manualPreferences = SubtitleFinderPreferences(
        autoFindMode: .off,
        languages: [.english],
        allowTitleMatching: true
    )

    func test_manualSelectionAppliesChosenSubtitle() async throws {
        let pick = candidate("manual-pick", featureTitle: "Frieren")
        let finder = ChoiceSubtitleFinder(outcomes: [], downloadError: nil)
        let viewModel = makeViewModel(
            finder: finder,
            preferences: manualPreferences,
            anime: Anime(key: "frieren", title: "Frieren"),
            episode: episode,
            streamResponses: [.success([video("first")])]
        )

        viewModel.start()
        await settle(viewModel)
        viewModel.selectFoundSubtitle(pick)
        await settle(viewModel)

        XCTAssertEqual(finder.downloads.map(\.id), [pick.id])
        guard case .applied(let appliedID) = viewModel.subtitleDownloadPhase else {
            return XCTFail("Expected applied phase, got \(viewModel.subtitleDownloadPhase)")
        }
        XCTAssertEqual(appliedID, pick.id)
    }

    func test_manualDownloadQuotaErrorFailsWithQuotaExceeded() async throws {
        let pick = candidate("quota-pick", featureTitle: "Frieren")
        let finder = ChoiceSubtitleFinder(
            outcomes: [],
            downloadError: SubtitleProviderError.quotaExceeded
        )
        let viewModel = makeViewModel(
            finder: finder,
            preferences: manualPreferences,
            anime: Anime(key: "frieren", title: "Frieren"),
            episode: episode,
            streamResponses: [.success([video("first")])]
        )

        viewModel.start()
        await settle(viewModel)
        viewModel.selectFoundSubtitle(pick)
        await settle(viewModel)

        guard case .failed(let failedID, let failure) = viewModel.subtitleDownloadPhase else {
            return XCTFail("Expected failed phase, got \(viewModel.subtitleDownloadPhase)")
        }
        XCTAssertEqual(failedID, pick.id)
        XCTAssertEqual(failure, SubtitleDownloadFailure.quotaExceeded)
    }

    func test_manualDownloadUnauthorizedErrorFailsWithNotSignedIn() async throws {
        let pick = candidate("auth-pick", featureTitle: "Frieren")
        let finder = ChoiceSubtitleFinder(
            outcomes: [],
            downloadError: SubtitleProviderError.unauthorized
        )
        let viewModel = makeViewModel(
            finder: finder,
            preferences: manualPreferences,
            anime: Anime(key: "frieren", title: "Frieren"),
            episode: episode,
            streamResponses: [.success([video("first")])]
        )

        viewModel.start()
        await settle(viewModel)
        viewModel.selectFoundSubtitle(pick)
        await settle(viewModel)

        guard case .failed(let failedID, let failure) = viewModel.subtitleDownloadPhase else {
            return XCTFail("Expected failed phase, got \(viewModel.subtitleDownloadPhase)")
        }
        XCTAssertEqual(failedID, pick.id)
        XCTAssertEqual(failure, SubtitleDownloadFailure.notSignedIn)
    }

    func test_hardsubSourceSuppressesAutomaticPick() async throws {
        let finder = ChoiceSubtitleFinder(
            outcomes: [.candidates(.opensubtitles, [candidate("frieren-match", featureTitle: "Frieren")])],
            downloadError: nil
        )
        let hardsub = subtitle("https://example.com/hardsub.vtt", language: "en", isHardsub: true)
        let viewModel = makeViewModel(
            finder: finder,
            preferences: automaticPreferences,
            anime: Anime(key: "frieren", title: "Frieren"),
            episode: episode,
            streamResponses: [.success([video("first", subtitles: [hardsub])])]
        )

        viewModel.start()
        await settle(viewModel)

        XCTAssertTrue(finder.downloads.isEmpty)
        XCTAssertEqual(viewModel.subtitleFinderState, SubtitleFinderBannerState.chooseAvailable)
    }

    func test_alwaysModeKeepsSoftSourceSubtitleInPrimaryLanguage() async throws {
        let finder = ChoiceSubtitleFinder(
            outcomes: [.candidates(.opensubtitles, [candidate("frieren-match", featureTitle: "Frieren")])],
            downloadError: nil
        )
        let english = subtitle("https://example.com/en.vtt", language: "en")
        let viewModel = makeViewModel(
            finder: finder,
            preferences: automaticPreferences,
            anime: Anime(key: "frieren", title: "Frieren"),
            episode: episode,
            streamResponses: [.success([video("first", subtitles: [english])])]
        )

        viewModel.start()
        await settle(viewModel)

        XCTAssertTrue(finder.downloads.isEmpty)
    }

    func test_alwaysModeAutoPicksWhenSourceSubtitleIsOtherLanguage() async throws {
        let finder = ChoiceSubtitleFinder(
            outcomes: [.candidates(.opensubtitles, [candidate("frieren-match", featureTitle: "Frieren")])],
            downloadError: nil
        )
        let spanishTrack = subtitle("https://example.com/es.vtt", language: "es")
        let viewModel = makeViewModel(
            finder: finder,
            preferences: automaticPreferences,
            anime: Anime(key: "frieren", title: "Frieren"),
            episode: episode,
            streamResponses: [.success([video("first", subtitles: [spanishTrack])])]
        )

        viewModel.start()
        await settle(viewModel)

        XCTAssertEqual(finder.downloads.count, 1)
        XCTAssertTrue(isUsingAuto(viewModel.subtitleFinderState))
    }

    func test_hidingTheAutomaticPickNoticeKeepsTheFoundSubtitles() async throws {
        let finder = ChoiceSubtitleFinder(
            outcomes: [.candidates(.opensubtitles, [candidate("frieren-match", featureTitle: "Frieren")])],
            downloadError: nil
        )
        let viewModel = makeViewModel(
            finder: finder,
            preferences: automaticPreferences,
            anime: Anime(key: "frieren", title: "Frieren"),
            episode: episode,
            streamResponses: [.success([video("first", subtitles: [subtitle("https://example.com/es.vtt", language: "es")])])]
        )
        viewModel.start()
        await settle(viewModel)
        XCTAssertTrue(isUsingAuto(viewModel.subtitleFinderState))

        // The notice's timer and a swipe both call this.
        viewModel.acceptAutomaticSubtitle()

        XCTAssertEqual(viewModel.subtitleFinderState, .hidden)
        guard case .found? = viewModel.selectedSubtitleTrack else {
            return XCTFail("Hiding the notice must keep the automatically found subtitles")
        }
    }

    func test_undoingTheAutomaticPickReturnsToTheSourceSubtitles() async throws {
        let finder = ChoiceSubtitleFinder(
            outcomes: [.candidates(.opensubtitles, [candidate("frieren-match", featureTitle: "Frieren")])],
            downloadError: nil
        )
        let spanishTrack = subtitle("https://example.com/es.vtt", language: "es")
        let viewModel = makeViewModel(
            finder: finder,
            preferences: automaticPreferences,
            anime: Anime(key: "frieren", title: "Frieren"),
            episode: episode,
            streamResponses: [.success([video("first", subtitles: [spanishTrack])])]
        )
        viewModel.start()
        await settle(viewModel)

        viewModel.dismissAutomaticSubtitle()

        XCTAssertEqual(viewModel.subtitleFinderState, .hidden)
        XCTAssertEqual(selectedSource(viewModel)?.language, "es")
    }

    func test_disabledProviderIsExcludedFromSearchRequest() async throws {
        let finder = ChoiceSubtitleFinder(outcomes: [], downloadError: nil)
        let preferences = SubtitleFinderPreferences(
            autoFindMode: .always,
            languages: [.english],
            allowTitleMatching: true,
            disabledProviders: [.openSubtitlesStremio]
        )
        let viewModel = makeViewModel(
            finder: finder,
            preferences: preferences,
            anime: Anime(key: "frieren", title: "Frieren"),
            episode: episode,
            streamResponses: [.success([video("first")])]
        )

        viewModel.start()
        await settle(viewModel)

        let request = try XCTUnwrap(finder.requests.first)
        XCTAssertFalse(request.providers.isEmpty)
        XCTAssertFalse(request.providers.contains(.openSubtitlesStremio))
    }

    func test_turningSubtitlesOffDoesNotResearchOnEpisodeChange() async throws {
        let first = Anime.Episode(key: "first", title: "Episode 1", episode: 1)
        let second = Anime.Episode(key: "second", title: "Episode 2", episode: 2)
        let finder = ChoiceSubtitleFinder(outcomes: [], downloadError: nil)
        let viewModel = makeViewModel(
            finder: finder,
            preferences: automaticPreferences,
            anime: Anime(key: "frieren", title: "Frieren", episodes: [first, second]),
            episode: first,
            streamResponses: [.success([video("first")]), .success([video("second")])]
        )

        viewModel.start()
        await settle(viewModel)
        XCTAssertEqual(finder.requests.count, 1)

        viewModel.selectSubtitle(nil)
        viewModel.selectEpisode(at: 1)
        await settle(viewModel)

        XCTAssertEqual(viewModel.selectedEpisodeIndex, 1)
        XCTAssertEqual(finder.requests.count, 1)
    }

    func test_chosenSourceTrackIsReselectedOnNextEpisodeWithoutAutomaticSearch() async throws {
        let first = Anime.Episode(key: "first", title: "Episode 1", episode: 1)
        let second = Anime.Episode(key: "second", title: "Episode 2", episode: 2)
        let finder = ChoiceSubtitleFinder(
            outcomes: [.candidates(.opensubtitles, [candidate("frieren-match", featureTitle: "Frieren")])],
            downloadError: nil
        )
        let english = subtitle("https://example.com/en.vtt", language: "en")
        let spanish = subtitle("https://example.com/es.vtt", language: "es")
        let viewModel = makeViewModel(
            finder: finder,
            preferences: automaticPreferences,
            anime: Anime(key: "frieren", title: "Frieren", episodes: [first, second]),
            episode: first,
            streamResponses: [
                .success([video("first", subtitles: [english, spanish])]),
                .success([video("second", subtitles: [english, spanish])])
            ]
        )

        viewModel.start()
        await settle(viewModel)
        viewModel.selectSourceSubtitle(spanish)
        await settle(viewModel)
        viewModel.selectEpisode(at: 1)
        await settle(viewModel)

        XCTAssertEqual(viewModel.selectedEpisodeIndex, 1)
        XCTAssertEqual(selectedSource(viewModel)?.url, spanish.url)
        XCTAssertEqual(finder.requests.count, 1)
        XCTAssertTrue(finder.downloads.isEmpty)
    }

    func test_chosenHardsubTrackIsReselectedInsteadOfSoftVariant() async throws {
        let first = Anime.Episode(key: "first", title: "Episode 1", episode: 1)
        let second = Anime.Episode(key: "second", title: "Episode 2", episode: 2)
        let finder = ChoiceSubtitleFinder(outcomes: [], downloadError: nil)
        let softSpanish = subtitle("https://example.com/es.vtt", language: "es")
        let hardsubSpanish = subtitle("https://example.com/es-hard.vtt", language: "es", isHardsub: true)
        let viewModel = makeViewModel(
            finder: finder,
            preferences: automaticPreferences,
            anime: Anime(key: "frieren", title: "Frieren", episodes: [first, second]),
            episode: first,
            streamResponses: [
                .success([video("first", subtitles: [softSpanish, hardsubSpanish])]),
                .success([video("second", subtitles: [softSpanish, hardsubSpanish])])
            ]
        )

        viewModel.start()
        await settle(viewModel)
        viewModel.selectSourceSubtitle(hardsubSpanish)
        await settle(viewModel)
        viewModel.selectEpisode(at: 1)
        await settle(viewModel)

        XCTAssertEqual(viewModel.selectedEpisodeIndex, 1)
        XCTAssertEqual(selectedSource(viewModel)?.url, hardsubSpanish.url)
        XCTAssertEqual(finder.requests.count, 1)
    }

    func test_chosenSourceTrackFallsBackToDefaultWhenNextEpisodeLacksIt() async throws {
        let first = Anime.Episode(key: "first", title: "Episode 1", episode: 1)
        let second = Anime.Episode(key: "second", title: "Episode 2", episode: 2)
        let finder = ChoiceSubtitleFinder(outcomes: [], downloadError: nil)
        let english = subtitle("https://example.com/en.vtt", language: "en")
        let spanish = subtitle("https://example.com/es.vtt", language: "es")
        let viewModel = makeViewModel(
            finder: finder,
            preferences: automaticPreferences,
            anime: Anime(key: "frieren", title: "Frieren", episodes: [first, second]),
            episode: first,
            streamResponses: [
                .success([video("first", subtitles: [english, spanish])]),
                .success([video("second", subtitles: [english])])
            ]
        )

        viewModel.start()
        await settle(viewModel)
        viewModel.selectSourceSubtitle(spanish)
        await settle(viewModel)
        viewModel.selectEpisode(at: 1)
        await settle(viewModel)

        XCTAssertEqual(viewModel.selectedEpisodeIndex, 1)
        XCTAssertEqual(selectedSource(viewModel)?.url, english.url)
        XCTAssertEqual(finder.requests.count, 1)
    }

    func test_foundSubtitleLanguageLeadsNextEpisodeSearchAndAutoPicksOnlyThatLanguage() async throws {
        let first = Anime.Episode(key: "first", title: "Episode 1", episode: 1)
        let second = Anime.Episode(key: "second", title: "Episode 2", episode: 2)
        let french = candidate("fr-match", featureTitle: "Frieren", language: SubtitleLanguage(code: "fr"))
        let english = candidate("en-match", featureTitle: "Frieren")
        let finder = ChoiceSubtitleFinder(
            outcomes: [.candidates(.opensubtitles, [english, french])],
            downloadError: nil
        )
        // A hardsub source keeps episode one from auto-picking, so the found pick is the only manual choice.
        let hardsubEnglish = subtitle("https://example.com/en-hard.vtt", language: "en", isHardsub: true)
        let viewModel = makeViewModel(
            finder: finder,
            preferences: automaticPreferences,
            anime: Anime(key: "frieren", title: "Frieren", episodes: [first, second]),
            episode: first,
            streamResponses: [
                .success([video("first", subtitles: [hardsubEnglish])]),
                .success([video("second")])
            ]
        )

        viewModel.start()
        await settle(viewModel)
        viewModel.selectFoundSubtitle(french)
        await settle(viewModel)
        viewModel.selectEpisode(at: 1)
        await settle(viewModel)

        XCTAssertEqual(viewModel.selectedEpisodeIndex, 1)
        XCTAssertEqual(finder.requests.count, 2)
        XCTAssertEqual(finder.requests.last?.languages.first, SubtitleLanguage(code: "fr"))
        XCTAssertEqual(finder.downloads.map(\.id), [french.id, french.id])
    }

    func test_foundSubtitleWithUnknownLanguageSkipsNextEpisodeSearch() async throws {
        let first = Anime.Episode(key: "first", title: "Episode 1", episode: 1)
        let second = Anime.Episode(key: "second", title: "Episode 2", episode: 2)
        let finder = ChoiceSubtitleFinder(outcomes: [], downloadError: nil)
        let hardsubEnglish = subtitle("https://example.com/en-hard.vtt", language: "en", isHardsub: true)
        let unknownLanguage = candidate("unknown-language", featureTitle: "Frieren", language: nil)
        let viewModel = makeViewModel(
            finder: finder,
            preferences: automaticPreferences,
            anime: Anime(key: "frieren", title: "Frieren", episodes: [first, second]),
            episode: first,
            streamResponses: [
                .success([video("first", subtitles: [hardsubEnglish])]),
                .success([video("second")])
            ]
        )

        viewModel.start()
        await settle(viewModel)
        viewModel.selectFoundSubtitle(unknownLanguage)
        await settle(viewModel)
        viewModel.selectEpisode(at: 1)
        await settle(viewModel)

        XCTAssertEqual(viewModel.selectedEpisodeIndex, 1)
        XCTAssertEqual(finder.requests.count, 1)
    }

    // MARK: - Helpers

    private func makeViewModel(
        finder: ChoiceSubtitleFinder,
        preferences: SubtitleFinderPreferences,
        anime: Anime,
        episode: Anime.Episode,
        streamResponses: [VideoStreamLoaderFake.Response]
    ) -> VideoPlayerViewModel {
        let events = VideoPlayerEventRecorder()
        let streamLoader = VideoStreamLoaderFake(events: events)
        streamLoader.responses = streamResponses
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

    private func isUsingAuto(_ state: SubtitleFinderBannerState) -> Bool {
        if case .usingAuto = state { return true }
        return false
    }

    private func selectedSource(_ viewModel: VideoPlayerViewModel) -> Anime.Subtitle? {
        guard case let .source(track)? = viewModel.selectedSubtitleTrack else { return nil }
        return track
    }

    private func candidate(
        _ value: String,
        featureTitle: String?,
        language: SubtitleLanguage? = SubtitleLanguage.english
    ) -> SubtitleCandidate {
        var candidate = SubtitleCandidate(
            id: SubtitleCandidateID(provider: .opensubtitles, value: value),
            provider: .opensubtitles,
            displayName: value,
            language: language,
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
/// A configured `downloadError` makes every download throw instead.
private final class ChoiceSubtitleFinder: SubtitleFinding, @unchecked Sendable {
    private let outcomes: [SubtitleProviderOutcome]
    private let downloadError: (any Error)?
    private let lock = NSLock()
    private var recordedRequests: [SubtitleSearchRequest] = []
    private var recordedDownloads: [SubtitleCandidate] = []

    init(outcomes: [SubtitleProviderOutcome], downloadError: (any Error)?) {
        self.outcomes = outcomes
        self.downloadError = downloadError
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
        if let downloadError { throw downloadError }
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
