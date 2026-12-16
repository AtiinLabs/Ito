import Foundation
import XCTest
@testable import Ito

final class SubtitleAutoPickPolicyTests: XCTestCase {
    private let english = SubtitleLanguage.english
    private let japanese = SubtitleLanguage.japanese

    func testOffModeNeverPicksEvenForExactEnglishMatch() {
        let picked = pick(mode: .off, sourceHasSubtitles: false, candidates: [exactEnglish()], languages: [english])

        XCTAssertNil(picked)
    }

    func testWhenSourceHasNonePicksExactMatchWhenSourceHasNoTracks() throws {
        let exact = exactEnglish()

        let picked = try XCTUnwrap(
            pick(mode: .whenSourceHasNone, sourceHasSubtitles: false, candidates: [exact], languages: [english])
        )

        XCTAssertEqual(picked.id, exact.id)
    }

    func testWhenSourceHasNoneDoesNotPickWhenSourceAlreadyHasTracks() {
        let picked = pick(mode: .whenSourceHasNone, sourceHasSubtitles: true, candidates: [exactEnglish()], languages: [english])

        XCTAssertNil(picked)
    }

    func testAlwaysModePicksEvenWhenSourceAlreadyHasTracks() throws {
        let exact = exactEnglish()

        let picked = try XCTUnwrap(
            pick(mode: .always, sourceHasSubtitles: true, candidates: [exact], languages: [english])
        )

        XCTAssertEqual(picked.id, exact.id)
    }

    func testPictureInPictureBlocksEveryEnabledMode() {
        for mode in [SubtitleAutoFindModePreference.whenSourceHasNone, .always] {
            let picked = pick(
                mode: mode,
                sourceHasSubtitles: false,
                candidates: [exactEnglish()],
                languages: [english],
                isPictureInPicture: true
            )

            XCTAssertNil(picked, "mode \(mode) must not auto-pick while PiP is active")
        }
    }

    func testUntrustedSeriesNeverPicks() {
        let picked = pick(
            mode: .always,
            sourceHasSubtitles: false,
            seriesIsTrusted: false,
            candidates: [exactEnglish()],
            languages: [english]
        )

        XCTAssertNil(picked)
    }

    func testOnlyExactEpisodeMatchesAreEligible() {
        let nonExact: [EpisodeMatch] = [
            .range(lower: 1, upper: 24),
            .unknown,
            .none,
            .mismatch
        ]

        for episode in nonExact {
            let candidate = self.candidate("ep-\(episode)", episode: episode)
            let picked = pick(mode: .always, sourceHasSubtitles: false, candidates: [candidate], languages: [english])

            XCTAssertNil(picked, "episode \(episode) must never be auto-picked")
        }
    }

    func testArchiveAndUnsupportedFormatsAreNotAutoPicked() {
        let archive = candidate("zip", format: .zip)
        let unsupported = candidate("rar", format: .unsupported(extension: "rar"))

        let picked = pick(mode: .always, sourceHasSubtitles: false, candidates: [archive, unsupported], languages: [english])

        XCTAssertNil(picked)
    }

    func testSecondaryLanguageIsNeverAutoPicked() {
        let secondaryOnly = candidate("en-second", language: english)

        let picked = pick(
            mode: .always,
            sourceHasSubtitles: false,
            candidates: [secondaryOnly],
            languages: [japanese, english]
        )

        XCTAssertNil(picked)
    }

    func testAssumedJapaneseIsPickedOnlyWhenJapaneseIsFirst() throws {
        let assumedJapanese = candidate("ja-assumed", language: japanese, evidence: .assumed)

        let picked = try XCTUnwrap(
            pick(mode: .always, sourceHasSubtitles: false, candidates: [assumedJapanese], languages: [japanese, english])
        )
        XCTAssertEqual(picked.id, assumedJapanese.id)

        let notFirst = pick(
            mode: .always,
            sourceHasSubtitles: false,
            candidates: [assumedJapanese],
            languages: [english, japanese]
        )
        XCTAssertNil(notFirst)
    }

    func testAssumedNonJapaneseLanguageIsNeverAutoPicked() {
        let assumedEnglish = candidate("en-assumed", language: english, evidence: .assumed)

        let picked = pick(mode: .always, sourceHasSubtitles: false, candidates: [assumedEnglish], languages: [english])

        XCTAssertNil(picked)
    }

    func testTopRankedCandidateMustBeExactEpisodeNotLowerExactFallback() {
        // Spec §3.4: language ranks before episode, and `.assumed` ranks just below an explicit match.
        // So an explicit Japanese pack is the top candidate; the exact assumed Japanese episode below it
        // must not be auto-picked as a fallback.
        let explicitPack = candidate("ja-pack", provider: .jimaku, language: japanese, episode: .range(lower: 1, upper: 12))
        let assumedExact = candidate("ja-assumed-exact", provider: .subdl, language: japanese, evidence: .assumed)

        let picked = pick(
            mode: .always,
            sourceHasSubtitles: false,
            candidates: [assumedExact, explicitPack],
            languages: [japanese]
        )

        XCTAssertNil(picked)
    }

    private func exactEnglish() -> SubtitleCandidate {
        candidate("en-exact")
    }

    private func pick(
        mode: SubtitleAutoFindModePreference,
        sourceHasSubtitles: Bool,
        seriesIsTrusted: Bool = true,
        candidates: [SubtitleCandidate],
        languages: [SubtitleLanguage],
        isPictureInPicture: Bool = false
    ) -> SubtitleCandidate? {
        SubtitleAutoPickPolicy.pick(
            mode: mode,
            sourceHasSubtitles: sourceHasSubtitles,
            seriesIsTrusted: seriesIsTrusted,
            candidates: candidates,
            languages: languages,
            isPictureInPicture: isPictureInPicture
        )
    }

    private func candidate(
        _ value: String,
        provider: SubtitleProviderID = .jimaku,
        language: SubtitleLanguage? = SubtitleLanguage.english,
        evidence: LanguageEvidence = .provider,
        format: SubtitleFormat = .srt,
        episode: EpisodeMatch = .exact
    ) -> SubtitleCandidate {
        SubtitleCandidate(
            id: SubtitleCandidateID(provider: provider, value: value),
            provider: provider,
            displayName: value,
            language: language,
            languageEvidence: evidence,
            format: format,
            episode: episode,
            flags: [],
            downloadCount: nil,
            fetch: .url(URL(fileURLWithPath: "/tmp/\(value).srt")),
            providerScore: nil
        )
    }
}
