import Foundation
import XCTest
@testable import Ito

final class SubtitleCandidateRankerTests: XCTestCase {
    private let english = SubtitleLanguage.english
    private let japanese = SubtitleLanguage.japanese
    private let french = SubtitleLanguage(code: "fr")

    func testExactEpisodeOutranksPackAndUnknownEpisodeInSameLanguage() {
        let pack = candidate("pack", episode: .range(lower: 1, upper: 24))
        let unknown = candidate("unknown", episode: .unknown)
        let exact = candidate("exact", episode: .exact)

        let ranked = SubtitleCandidateRanker.rank([unknown, pack, exact], languages: [english])

        XCTAssertEqual(ranked.map(\.id.value), ["exact", "pack", "unknown"])
    }

    func testListedLanguageOrderBeatsEpisodeMatch() {
        let preferredUnknownEpisode = candidate("ja-unknown", language: japanese, episode: .unknown)
        let secondaryExact = candidate("en-exact", language: english, episode: .exact)

        let ranked = SubtitleCandidateRanker.rank(
            [secondaryExact, preferredUnknownEpisode],
            languages: [japanese, english]
        )

        XCTAssertEqual(ranked.map(\.id.value), ["ja-unknown", "en-exact"])
    }

    func testUnlistedLanguageSortsAfterListedLanguages() {
        let unlisted = candidate("fr-exact", language: french, episode: .exact)
        let listed = candidate("en-unknown", language: english, episode: .unknown)

        let ranked = SubtitleCandidateRanker.rank([unlisted, listed], languages: [english])

        XCTAssertEqual(ranked.map(\.id.value), ["en-unknown", "fr-exact"])
    }

    func testAssumedLanguageRanksBelowExplicitMatchInSameLanguage() {
        let assumed = candidate("assumed", provider: .jimaku, evidence: .assumed)
        let explicit = candidate("explicit", provider: .subdl, evidence: .provider)

        let ranked = SubtitleCandidateRanker.rank([assumed, explicit], languages: [english])

        XCTAssertEqual(ranked.map(\.id.value), ["explicit", "assumed"])
    }

    func testAssumedLanguageStillRanksAboveExplicitMatchOfSecondLanguage() {
        let assumedPrimary = candidate("en-assumed", language: english, evidence: .assumed)
        let explicitSecondary = candidate("ja-explicit", language: japanese, evidence: .provider)

        let ranked = SubtitleCandidateRanker.rank(
            [explicitSecondary, assumedPrimary],
            languages: [english, japanese]
        )

        XCTAssertEqual(ranked.map(\.id.value), ["en-assumed", "ja-explicit"])
    }

    func testRawTextOutranksArchiveRegardlessOfProviderOrder() {
        let archive = candidate("zip", provider: .jimaku, format: .zip)
        let raw = candidate("srt", provider: .subdl, format: .srt)

        let ranked = SubtitleCandidateRanker.rank([archive, raw], languages: [english])

        XCTAssertEqual(ranked.map(\.id.value), ["srt", "zip"])
    }

    func testSRTOutranksASSByDefault() {
        let ass = candidate("ass", provider: .jimaku, format: .ass)
        let srt = candidate("srt", provider: .subdl, format: .srt)

        let ranked = SubtitleCandidateRanker.rank([ass, srt], languages: [english])

        XCTAssertEqual(ranked.map(\.id.value), ["srt", "ass"])
    }

    func testUnsupportedFormatSortsLast() {
        let unsupported = candidate("rar", language: english, format: .unsupported(extension: "rar"))
        let supported = candidate("fr", language: french)

        let ranked = SubtitleCandidateRanker.rank([unsupported, supported], languages: [english])

        XCTAssertEqual(ranked.map(\.id.value), ["fr", "rar"])
    }

    func testMismatchedEpisodeSortsBelowUsableCandidateInPreferredLanguage() {
        let mismatch = candidate("en-mismatch", language: english, episode: .mismatch)
        let usable = candidate("ja-exact", language: japanese, episode: .exact)

        let ranked = SubtitleCandidateRanker.rank([mismatch, usable], languages: [english, japanese])

        XCTAssertEqual(ranked.map(\.id.value), ["ja-exact", "en-mismatch"])
    }

    func testHearingImpairedSortsAfterPlainDialogueInSameLanguage() {
        let hearingImpaired = candidate("sdh", provider: .jimaku, flags: [.hearingImpaired])
        let plain = candidate("plain", provider: .subdl)

        let ranked = SubtitleCandidateRanker.rank([hearingImpaired, plain], languages: [english])

        XCTAssertEqual(ranked.map(\.id.value), ["plain", "sdh"])
    }

    func testOCRAndSignsOnlyCandidatesSortLast() {
        let ocr = candidate("ocr", provider: .jimaku, flags: [.ocr])
        let signs = candidate("signs", provider: .jimaku, flags: [.signsOnly])
        let plain = candidate("plain", provider: .subdl)

        let ranked = SubtitleCandidateRanker.rank([ocr, signs, plain], languages: [english])

        XCTAssertEqual(ranked.first?.id.value, "plain")
        XCTAssertEqual(Set(ranked.dropFirst().map(\.id.value)), ["ocr", "signs"])
    }

    func testWebSourceBeatsBluRayRetimedRip() {
        let bluRay = candidate("bd", provider: .jimaku, name: "Show S01E02 BD 1080p")
        let web = candidate("web", provider: .subdl, name: "Show S01E02 WEB-DL 1080p")

        let ranked = SubtitleCandidateRanker.rank([bluRay, web], languages: [english])

        XCTAssertEqual(ranked.map(\.id.value), ["web", "bd"])
    }

    func testProviderOrderThenDisplayNameBreaksTies() {
        let subdl = candidate("subdl", provider: .subdl, name: "A")
        let jimakuLate = candidate("jimaku-b", provider: .jimaku, name: "B")
        let jimakuEarly = candidate("jimaku-a", provider: .jimaku, name: "A")

        let ranked = SubtitleCandidateRanker.rank([subdl, jimakuLate, jimakuEarly], languages: [english])

        XCTAssertEqual(ranked.map(\.id.value), ["jimaku-a", "jimaku-b", "subdl"])
    }

    func testOrderingIsStableAcrossInputPermutations() {
        let candidates = [
            candidate("a", provider: .opensubtitles, name: "Gamma"),
            candidate("b", provider: .jimaku, format: .ass, name: "Beta"),
            candidate("c", provider: .subdl, flags: [.hearingImpaired], name: "Alpha"),
            candidate("d", provider: .jimaku, episode: .range(lower: 1, upper: 12), name: "Delta")
        ]

        let forward = SubtitleCandidateRanker.rank(candidates, languages: [english])
        let reversed = SubtitleCandidateRanker.rank(Array(candidates.reversed()), languages: [english])
        let rotated = SubtitleCandidateRanker.rank(Array(candidates.dropFirst()) + [candidates[0]], languages: [english])

        XCTAssertEqual(reversed.map(\.id), forward.map(\.id))
        XCTAssertEqual(rotated.map(\.id), forward.map(\.id))
    }

    func testLimitCapsProviderRowsButKeepsReservedSecondaryLanguageRows() {
        let primary = (0..<52).map { candidate("en-\($0)", provider: .jimaku, language: english) }
        let secondary = (0..<5).map { candidate("ja-\($0)", provider: .jimaku, language: japanese) }

        let limited = SubtitleCandidateRanker.limit(primary + secondary, languages: [english, japanese])

        let primaryKept = limited.filter { $0.language == english }.count
        let secondaryKept = limited.filter { $0.language == japanese }.count
        XCTAssertEqual(primaryKept, SubtitleCandidateRanker.rowsPerProvider)
        XCTAssertEqual(secondaryKept, SubtitleCandidateRanker.reservedSlotsPerSecondaryLanguage)
    }

    private func candidate(
        _ value: String,
        provider: SubtitleProviderID = .jimaku,
        language: SubtitleLanguage? = SubtitleLanguage.english,
        evidence: LanguageEvidence = .provider,
        format: SubtitleFormat = .srt,
        episode: EpisodeMatch = .exact,
        flags: SubtitleFlags = [],
        name: String? = nil
    ) -> SubtitleCandidate {
        SubtitleCandidate(
            id: SubtitleCandidateID(provider: provider, value: value),
            provider: provider,
            displayName: name ?? value,
            language: language,
            languageEvidence: evidence,
            format: format,
            episode: episode,
            flags: flags,
            downloadCount: nil,
            fetch: .url(URL(fileURLWithPath: "/tmp/\(value).srt")),
            providerScore: nil
        )
    }
}
