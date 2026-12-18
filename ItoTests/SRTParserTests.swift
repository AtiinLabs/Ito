import XCTest
@testable import Ito

final class SRTParserTests: XCTestCase {
    func testIndexedCuesKeepTimesAndMultilineText() {
        let input = """
        1
        00:00:01,000 --> 00:00:02,500
        First line
        Second line

        2
        00:01:02,250 --> 00:01:04,000
        Next
        """

        let document = SRTParser.parse(input)

        XCTAssertEqual(document.format, .srt)
        XCTAssertEqual(document.cues.count, 2)
        XCTAssertEqual(document.cues[0].start, 1, accuracy: 0.0001)
        XCTAssertEqual(document.cues[0].end, 2.5, accuracy: 0.0001)
        XCTAssertEqual(cueText(document.cues[0]), "First line\nSecond line")
        XCTAssertEqual(document.cues[1].start, 62.25, accuracy: 0.0001)
        XCTAssertEqual(cueText(document.cues[1]), "Next")
    }

    func testDotSeparatorMissingHourAndTrailingPositionSettingsAreAccepted() {
        let input = """
        00:01.500 --> 00:02.000
        Short hour

        3
        01:02:03.004 --> 01:02:04,000 X1:20 Y1:20
        Long hour
        """

        let document = SRTParser.parse(input)

        XCTAssertEqual(document.cues.count, 2)
        XCTAssertEqual(document.cues[0].start, 1.5, accuracy: 0.0001)
        XCTAssertEqual(document.cues[0].end, 2.0, accuracy: 0.0001)
        XCTAssertEqual(document.cues[1].start, 3723.004, accuracy: 0.0001)
        XCTAssertEqual(document.cues[1].end, 3724.0, accuracy: 0.0001)
    }

    func testTextAfterBlankLineWithoutTimingStaysWithCueAbove() {
        let input = """
        1
        00:00:01,000 --> 00:00:02,000
        Line one

        Line two
        """

        let document = SRTParser.parse(input)

        XCTAssertEqual(document.cues.count, 1)
        XCTAssertEqual(cueText(document.cues[0]), "Line one\nLine two")
    }

    func testCuesAreSortedByStartAndEqualStartsKeepFileOrder() {
        let input = """
        1
        00:00:03,000 --> 00:00:04,000
        C

        2
        00:00:01,000 --> 00:00:02,000
        A

        3
        00:00:01,000 --> 00:00:02,000
        B
        """

        let document = SRTParser.parse(input)

        XCTAssertEqual(document.cues.map(cueText), ["A", "B", "C"])
    }

    func testCueWithEndNotAfterStartIsDropped() {
        let input = """
        1
        00:00:02,000 --> 00:00:02,000
        Zero length

        2
        00:00:03,000 --> 00:00:04,000
        Kept
        """

        let document = SRTParser.parse(input)

        XCTAssertEqual(document.cues.map(cueText), ["Kept"])
    }

    func testUnparseableTimingDoesNotAttachFollowingTextToEarlierCue() {
        let input = """
        1
        00:00:01,000 --> 00:00:02,000
        Keep

        00:00:05,000 --> nonsense
        Drop me
        """

        let document = SRTParser.parse(input)

        XCTAssertEqual(document.cues.count, 1)
        XCTAssertFalse(cueText(document.cues[0]).contains("Drop me"))
    }

    func testNumericOnlyTextLineIsKeptAsText() {
        let input = """
        1
        00:00:01,000 --> 00:00:02,000
        42
        """

        let document = SRTParser.parse(input)

        XCTAssertEqual(document.cues.map(cueText), ["42"])
    }

    func testItalicAndBoldTagsBecomeRunStyles() throws {
        let input = """
        1
        00:00:01,000 --> 00:00:02,000
        <i>Hi</i> there
        """

        let document = SRTParser.parse(input)

        let cue = try XCTUnwrap(document.cues.first)
        let first = try XCTUnwrap(cue.runs.first)
        XCTAssertEqual(first.text, "Hi")
        XCTAssertTrue(first.isItalic)
        XCTAssertEqual(cue.runs.last?.text, " there")
        XCTAssertFalse(cue.runs.last?.isItalic ?? true)
    }

    func testUnknownHTMLTagsAreDroppedAndTextKept() {
        let input = """
        1
        00:00:01,000 --> 00:00:02,000
        <font color="red">Red</font> text
        """

        let document = SRTParser.parse(input)

        XCTAssertEqual(document.cues.map(cueText), ["Red text"])
    }

    func testAlignmentOverrideIsReadAndDefaultsToBottomCenter() {
        let input = """
        1
        00:00:01,000 --> 00:00:02,000
        {\\an8}Top line

        2
        00:00:03,000 --> 00:00:04,000
        Plain
        """

        let document = SRTParser.parse(input)

        XCTAssertEqual(document.cues.map(\.alignment), [8, 2])
    }

    func testCueWithOnlyFormattingTagsIsDropped() {
        let input = """
        1
        00:00:01,000 --> 00:00:02,000
        <i></i>

        2
        00:00:03,000 --> 00:00:04,000
        Real
        """

        let document = SRTParser.parse(input)

        XCTAssertEqual(document.cues.map(cueText), ["Real"])
    }

    private func cueText(_ cue: SubtitleDocumentCue) -> String {
        cue.runs.map(\.text).joined()
    }
}
