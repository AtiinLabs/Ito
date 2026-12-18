import XCTest
@testable import Ito

final class EpisodeNumberParserTests: XCTestCase {
    func testRealisticReleaseNamesYieldTheirEpisodeAndSeason() {
        let cases: [(name: String, episodes: Set<Int>, season: Int?)] = [
            ("[Group] Overgeared - 01 [1080p].ass", [1], nil),
            ("Overgeared.S01E03.srt", [3], 1),
            ("Overgeared 1x05", [5], 1),
            ("Episode 12v2", [12], nil),
            ("Overgeared - 05v2 [1080p].ass", [5], nil),
            ("[Group] Overgeared 第5話 [1080p]", [5], nil),
            ("[Group] Overgeared 05話 [1080p]", [5], nil),
            ("[Group]_Overgeared_05_[1080p]", [5], nil),
            ("Overgeared Ep 05", [5], nil),
            ("Overgeared E05", [5], nil),
            ("Overgeared #05", [5], nil),
            ("Overgeared - 04 [1080p][x265][10bit][AAC2.0]", [4], nil),
            ("Overgeared (2023) - 05 [1080p]", [5], nil)
        ]
        for testCase in cases {
            let result = EpisodeNumberParser.parse(testCase.name)
            XCTAssertEqual(
                result,
                EpisodeNumberParser.Result(episodes: testCase.episodes, season: testCase.season),
                testCase.name
            )
        }
    }

    func testBatchRangesExpandToEveryEpisodeInTheRange() {
        XCTAssertEqual(
            EpisodeNumberParser.parse("Overgeared - 01-12 [1080p]").episodes,
            Set(1...12)
        )
        XCTAssertEqual(
            EpisodeNumberParser.parse("Overgeared - 01~03 [1080p]").episodes,
            [1, 2, 3]
        )
    }

    func testYearsResolutionsAndCodecTokensAreNotEpisodes() {
        let names = [
            "Overgeared 2023",
            "Overgeared 1080p",
            "Overgeared 2160p HDR",
            "Overgeared x264",
            "Overgeared AAC2.0",
            "Overgeared 10bit"
        ]
        for name in names {
            XCTAssertEqual(EpisodeNumberParser.parse(name), .unknown, name)
        }
    }

    func testNameWithoutANumberIsUnknownRatherThanEpisodeOne() {
        XCTAssertEqual(EpisodeNumberParser.parse("Overgeared Special"), .unknown)
    }
}
