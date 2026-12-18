import XCTest
import ito_runner
@testable import Ito

@MainActor
final class VideoPlayerFoundSubtitlesTests: XCTestCase {
    func testSwitchingBetweenSourceTracksShowsEachTracksCues() async {
        let english = subtitle("source-en", language: "English")
        let french = subtitle("source-fr", language: "French")
        let subject = makeVideoPlayerSubject()
        subject.streamLoader.responses = [.success([video("first")])]
        subject.subtitleLoader.enqueue(.success(Self.vtt("English cue")), for: english.url)
        subject.subtitleLoader.enqueue(.success(Self.vtt("French cue")), for: french.url)
        subject.viewModel.start()
        await subject.viewModel.waitForAllOperationsForTesting()

        subject.viewModel.selectSubtitle(english)
        await subject.viewModel.waitForAllOperationsForTesting()
        subject.viewModel.playbackTimeDidChange(currentTime: 2, duration: 10)
        XCTAssertEqual(Self.shownCueText(subject.viewModel), "English cue")

        subject.viewModel.selectSubtitle(french)
        await subject.viewModel.waitForAllOperationsForTesting()
        subject.viewModel.playbackTimeDidChange(currentTime: 2, duration: 10)
        XCTAssertEqual(Self.shownCueText(subject.viewModel), "French cue")
    }

    func testReturningToAnEarlierSourceTrackRestoresItsCues() async {
        let english = subtitle("source-en", language: "English")
        let french = subtitle("source-fr", language: "French")
        let subject = makeVideoPlayerSubject()
        subject.streamLoader.responses = [.success([video("first")])]
        subject.subtitleLoader.enqueue(.success(Self.vtt("English cue")), for: english.url)
        subject.subtitleLoader.enqueue(.success(Self.vtt("English cue")), for: english.url)
        subject.subtitleLoader.enqueue(.success(Self.vtt("French cue")), for: french.url)
        subject.viewModel.start()
        await subject.viewModel.waitForAllOperationsForTesting()

        subject.viewModel.selectSubtitle(english)
        await subject.viewModel.waitForAllOperationsForTesting()
        subject.viewModel.selectSubtitle(french)
        await subject.viewModel.waitForAllOperationsForTesting()
        subject.viewModel.selectSubtitle(english)
        await subject.viewModel.waitForAllOperationsForTesting()
        subject.viewModel.playbackTimeDidChange(currentTime: 2, duration: 10)

        XCTAssertEqual(subject.viewModel.selectedSubtitleTrack, .source(english))
        XCTAssertEqual(Self.shownCueText(subject.viewModel), "English cue")
    }

    private static func vtt(_ text: String) -> String {
        "WEBVTT\n\n00:00:01.000 --> 00:00:03.000\n\(text)\n"
    }

    private static func shownCueText(_ viewModel: VideoPlayerViewModel) -> String? {
        let cues = viewModel.currentSubtitleCues
        return cues.isEmpty ? nil : cues.map(\.text).joined(separator: "\n")
    }
}
