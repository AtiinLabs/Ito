import XCTest
@testable import Ito

@MainActor
final class VTTParserTests: XCTestCase {
    func testHeaderCueIdentifierHoursMinutesSecondsAndMultilineText() {
        let input = """
        WEBVTT

        cue-1
        00:01:02.500 --> 00:01:05.750
        First line
        Second <i>line</i>
        """

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].start, 62.5, accuracy: 0.000_001)
        XCTAssertEqual(cues[0].end, 65.75, accuracy: 0.000_001)
        XCTAssertEqual(cues[0].text, "First line\nSecond line")
    }

    func testMinuteTimestampCommaMillisecondsSettingsAndCRLFAreAccepted() {
        let input = "WEBVTT\r\n\r\n01:02,250  -->  01:04,500 line:20% position:10%\r\n  Text  \r\n"

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].start, 62.25, accuracy: 0.000_001)
        XCTAssertEqual(cues[0].end, 64.5, accuracy: 0.000_001)
        XCTAssertEqual(cues[0].text, "Text")
    }

    func testAdjacentCuesWithoutBlankLineFlushInInputOrder() {
        let input = """
        00:00:01.000 --> 00:00:02.000
        One
        00:00:03.000 --> 00:00:04.000
        Two
        """

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.map(\.text), ["One", "Two"])
        XCTAssertEqual(cues.map(\.start), [1, 3])
        XCTAssertEqual(cues.map(\.end), [2, 4])
    }

    func testBlankLinesAndEmptyCueTextProduceNoCue() {
        let input = """
        WEBVTT


        00:00:01.000 --> 00:00:02.000

        00:00:03.000 --> 00:00:04.000
        Kept

        """

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].text, "Kept")
    }

    func testMalformedTimestampComponentsBecomeZeroRatherThanRejectingCue() {
        let input = """
        bad:time:value --> also:bad
        Preserved
        """

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].start, 0)
        XCTAssertEqual(cues[0].end, 0)
        XCTAssertEqual(cues[0].text, "Preserved")
    }

    func testMalformedArrowLineIsIgnoredWhenNotReadingCue() {
        let input = """
        WEBVTT

        00:00:01.000 --> 00:00:02.000 --> 00:00:03.000
        Ignored text

        00:00:04.000 --> 00:00:05.000
        Kept
        """

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].start, 4)
        XCTAssertEqual(cues[0].end, 5)
        XCTAssertEqual(cues[0].text, "Kept")
    }

    func testMalformedArrowWhileReadingFlushesThenReusesPreviousTiming() {
        let input = """
        00:00:01.000 --> 00:00:02.000
        First
        00:00:03.000 --> 00:00:04.000 --> 00:00:05.000
        Attached to prior timing

        """

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues.map(\.start), [1, 1])
        XCTAssertEqual(cues.map(\.end), [2, 2])
        XCTAssertEqual(cues.map(\.text), ["First", "Attached to prior timing"])
    }

    func testMetadataAndCommentBlocksOutsideCueAreIgnored() {
        let input = """
        WEBVTT Kind: captions

        NOTE this is metadata
        another note line

        STYLE
        ::cue { color: lime }

        00:00:01.000 --> 00:00:02.000
        Caption
        """

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].text, "Caption")
    }

    func testTrailingNewlineAndNoTrailingNewlineHaveEquivalentOutput() {
        let base = "00:00:01.000 --> 00:00:02.000\nCaption"

        let withoutTrailing = VTTParser.parse(base)
        let withTrailing = VTTParser.parse(base + "\n")

        XCTAssertEqual(withoutTrailing.count, withTrailing.count)
        XCTAssertEqual(withoutTrailing.first?.start, withTrailing.first?.start)
        XCTAssertEqual(withoutTrailing.first?.end, withTrailing.first?.end)
        XCTAssertEqual(withoutTrailing.first?.text, withTrailing.first?.text)
    }

    func testMMSSTimestampsParseWithoutHourField() {
        let input = "WEBVTT\n\n01:02.500 --> 01:04.000\nText\n"

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].start, 62.5, accuracy: 0.000_001)
        XCTAssertEqual(cues[0].end, 64, accuracy: 0.000_001)
    }

    func testEndBoundIsExclusiveForActiveCues() {
        let cues = VTTParser.parse("WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nCaption\n")

        XCTAssertEqual(cues.activeCues(at: 1).map(\.text), ["Caption"])
        XCTAssertTrue(cues.activeCues(at: 2).isEmpty)
    }

    func testOverlappingCuesAreAllActiveAtOnePointInFileOrder() {
        let input = """
        WEBVTT

        00:01:19.510 --> 00:01:22.100
        Can I really finish this quest?!

        00:01:20.450 --> 00:01:24.950
        <b></b>Quest
        <b>Earl Ashur's Secret Request (S)

        """

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.activeCues(at: 81).map(\.text), [
            "Can I really finish this quest?!",
            "Quest\nEarl Ashur's Secret Request (S)"
        ])
    }

    func testTextAfterBlankLineContinuesOpenCue() {
        let input = """
        WEBVTT

        00:01:20.450 --> 00:01:24.950
        <b></b>Quest
        <b>Earl Ashur's Secret Request (S)

        </b>The ruler of Patrian has ordered you to find
         the secret tome that contains the
        techniques of the blacksmith Pagma!

        """

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.map(\.text), [
            "Quest\nEarl Ashur's Secret Request (S)\nThe ruler of Patrian has ordered you to find\nthe secret tome that contains the\ntechniques of the blacksmith Pagma!"
        ])
    }

    func testLiteralAngleBracketSignTextInsideBoldTagIsKeptAsBoldText() {
        let input = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n<b><Tomo de Pagma>Hi</b>\n"

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.map(\.runs), [
            [VTTRun(text: "<Tomo de Pagma>Hi", isItalic: false, isBold: true, isUnderlined: false)]
        ])
    }

    func testAssDrawingCueIsDropped() {
        let input = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n<b>m 0 0 l 200 0 200 44 0 44</b>\n"

        XCTAssertTrue(VTTParser.parse(input).isEmpty)
    }

    func testItalicTagProducesItalicRunAcrossLines() {
        let input = "WEBVTT\n\n00:04.790 --> 00:10.570\n<i>Humans are constantly\nworking hard and improving.</i>\n"

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.map(\.runs), [
            [VTTRun(text: "Humans are constantly\nworking hard and improving.", isItalic: true, isBold: false, isUnderlined: false)]
        ])
    }

    func testEntitiesDecodeToLiteralTextWithoutCreatingTags() {
        let input = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nTom &amp; Jerry &lt;b&gt;x&lt;/b&gt;\n"

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.map(\.runs), [
            [VTTRun(text: "Tom & Jerry <b>x</b>", isItalic: false, isBold: false, isUnderlined: false)]
        ])
    }

    func testAssAlignmentOverrideTopPlacesCueAtTopAndStripsOverride() {
        let input = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n{\\an8}Sign\n"

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.map(\.placement), [.top])
        XCTAssertEqual(cues.map(\.text), ["Sign"])
    }

    func testPercentageLineSettingNearTopPlacesCueAtTop() {
        let input = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000 line:10%\nSign\n"

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.map(\.placement), [.top])
    }

    func testExactDuplicateCuesCollapseToOne() {
        let input = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nSame\n\n00:00:01.000 --> 00:00:02.000\nSame\n"

        XCTAssertEqual(VTTParser.parse(input).map(\.text), ["Same"])
    }

    func testClassColorSpanSetsRunColorToYellow() {
        let input = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n<c.yellow>Gold</c>\n"

        let runs = VTTParser.parse(input).flatMap(\.runs)

        XCTAssertEqual(runs.first?.text, "Gold")
        XCTAssertEqual(runs.first?.color, VTTColor(red: 1, green: 1, blue: 0, alpha: 1))
    }

    func testStyleBlockCueClassRuleAppliesColorToMatchingSpan() {
        let input = "WEBVTT\n\nSTYLE\n::cue(.x) { color: #ff0000 }\n\n00:00:01.000 --> 00:00:02.000\n<c.x>Red</c>\n"

        let runs = VTTParser.parse(input).flatMap(\.runs)

        XCTAssertEqual(runs.first?.text, "Red")
        XCTAssertEqual(runs.first?.color, VTTColor(red: 1, green: 0, blue: 0, alpha: 1))
    }

    func testVoiceTagSetsCueVoice() {
        let input = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n<v Bob>Hello there\n"

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.first?.voice, "Bob")
        XCTAssertEqual(cues.first?.text, "Hello there")
    }

    func testPositionAlignAndLineSettingsPopulateAnchor() {
        let input = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000 position:10% align:start line:0%\nEdge\n"

        let anchor = VTTParser.parse(input).first?.anchor

        XCTAssertEqual(anchor?.position, 10)
        XCTAssertEqual(anchor?.line, 0)
        XCTAssertEqual(anchor?.align, .start)
    }

    func testSRTInputWithNumericIdsAndCommaTimestampsParses() {
        let input = "1\n00:00:01,000 --> 00:00:02,500\nFirst line\n\n2\n00:00:03,000 --> 00:00:04,000\nSecond line\n"

        let cues = VTTParser.parse(input)

        XCTAssertEqual(cues.map(\.start), [1, 3])
        XCTAssertEqual(cues.map(\.end), [2.5, 4])
        XCTAssertEqual(cues.map(\.text), ["First line", "Second line"])
    }

    func testKnownHTMLStyleMarkupIsConsumedWithoutLiteralTags() {
        let input = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n<font color=\"red\">Hi</font>\n"

        XCTAssertEqual(VTTParser.parse(input).map(\.text), ["Hi"])
    }

    func testEmAndStrongMapToItalicAndBoldCaseInsensitively() {
        let input = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n<em>a</em> <STRONG>b</STRONG>\n"

        let runs = VTTParser.parse(input).flatMap(\.runs)

        XCTAssertEqual(runs.first { $0.text == "a" }?.isItalic, true)
        XCTAssertEqual(runs.first { $0.text == "b" }?.isBold, true)
    }

    func testUnknownNameWithSpacesStaysLiteral() {
        let input = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n<Tomo de Pagma>Hola\n"

        XCTAssertEqual(VTTParser.parse(input).map(\.text), ["<Tomo de Pagma>Hola"])
    }
}
