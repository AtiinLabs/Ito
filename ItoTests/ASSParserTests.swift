import CoreGraphics
import XCTest
@testable import Ito

final class ASSParserTests: XCTestCase {
    func testDialogueTimesTextAndStyleAreParsed() throws {
        let document = assDocument(events: [
            dialogue(start: "0:00:01.50", end: "0:00:03.25", text: "Hello\\Nworld")
        ])

        let cue = try XCTUnwrap(document.cues.first)
        XCTAssertEqual(document.cues.count, 1)
        XCTAssertEqual(cue.start, 1.5, accuracy: 0.0001)
        XCTAssertEqual(cue.end, 3.25, accuracy: 0.0001)
        XCTAssertEqual(cueText(cue), "Hello\nworld")
        XCTAssertEqual(cue.styleName, "Default")
        XCTAssertEqual(cue.alignment, 2)
    }

    func testCommasInDialogueTextArePreserved() throws {
        let document = assDocument(events: [
            dialogue(start: "0:00:01.00", end: "0:00:02.00", text: "Well, then, yes")
        ])

        let cue = try XCTUnwrap(document.cues.first)
        XCTAssertEqual(cueText(cue), "Well, then, yes")
    }

    func testCuesSortByStartThenLayerThenFileOrder() {
        let document = assDocument(events: [
            "Dialogue: 1,0:00:02.00,0:00:03.00,Default,,0,0,0,,Top",
            "Dialogue: 0,0:00:02.00,0:00:03.00,Default,,0,0,0,,Under",
            "Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,First",
            "Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,Tie"
        ])

        XCTAssertEqual(document.cues.map(cueText), ["First", "Tie", "Under", "Top"])
    }

    func testPositionIsConvertedToPercentOfPlayResolution() throws {
        let document = assDocument(events: [
            dialogue(start: "0:00:01.00", end: "0:00:02.00", text: "{\\pos(960,270)}Center")
        ])

        let cue = try XCTUnwrap(document.cues.first)
        XCTAssertEqual(cue.position, CGPoint(x: 960, y: 270))
        let anchor = try XCTUnwrap(document.vttCues.first?.anchor)
        XCTAssertEqual(anchor.position, 50)
        XCTAssertEqual(anchor.line, 25)
    }

    func testPositionWithoutPlayResolutionUsesTheDefaultScriptResolution() throws {
        let document = assDocument(
            info: [],
            events: [dialogue(start: "0:00:01.00", end: "0:00:02.00", text: "{\\pos(192,72)}Center")]
        )

        // ASS scripts without PlayResX/Y are authored against 384x288.
        XCTAssertEqual(document.playResolution, CGSize(width: 384, height: 288))
        let anchor = try XCTUnwrap(document.vttCues.first?.anchor)
        XCTAssertEqual(anchor.position, 50)
        XCTAssertEqual(anchor.line, 25)
    }

    func testAlignmentOverrideTopPlacesCueAtTop() {
        let document = assDocument(events: [
            dialogue(start: "0:00:01.00", end: "0:00:02.00", text: "{\\an8}Top"),
            dialogue(start: "0:00:03.00", end: "0:00:04.00", text: "Bottom")
        ])

        XCTAssertEqual(document.cues.map(\.alignment), [8, 2])
        XCTAssertEqual(document.vttCues.map(\.placement), [.top, .bottom])
    }

    func testStyleAlignmentAppliesWithoutOverride() throws {
        let document = assDocument(events: [
            dialogue(start: "0:00:01.00", end: "0:00:02.00", style: "Sign", text: "Sign text")
        ])

        let cue = try XCTUnwrap(document.cues.first)
        XCTAssertEqual(cue.alignment, 8)
        XCTAssertEqual(document.vttCues.first?.placement, .top)
    }

    func testSSALegacyStyleAlignmentMapsToNumpad() throws {
        let document = assDocument(
            format: .ssa,
            styles: [defaultStyle, ssaTopStyle],
            events: [dialogue(start: "0:00:01.00", end: "0:00:02.00", style: "Top", text: "Top")]
        )

        let cue = try XCTUnwrap(document.cues.first)
        XCTAssertEqual(cue.alignment, 8)
        XCTAssertEqual(document.vttCues.first?.placement, .top)
    }

    func testSSALegacyAlignmentOverrideTagIsApplied() throws {
        let document = assDocument(
            format: .ssa,
            events: [dialogue(start: "0:00:01.00", end: "0:00:02.00", text: "{\\a6}Top")]
        )

        let cue = try XCTUnwrap(document.cues.first)
        XCTAssertEqual(cue.alignment, 8)
    }

    func testASSIgnoresSSALegacyAlignmentOverrideTag() throws {
        let document = assDocument(events: [
            dialogue(start: "0:00:01.00", end: "0:00:02.00", text: "{\\a6}Text")
        ])

        let cue = try XCTUnwrap(document.cues.first)
        XCTAssertEqual(cue.alignment, 2)
    }

    func testItalicAndBoldOverridesApplyAndReset() throws {
        let document = assDocument(events: [
            dialogue(start: "0:00:01.00", end: "0:00:02.00", text: "{\\i1}It{\\i0} plain {\\b1}bold{\\b0}")
        ])

        let cue = try XCTUnwrap(document.cues.first)
        XCTAssertEqual(cue.runs.map(\.text), ["It", " plain ", "bold"])
        XCTAssertTrue(cue.runs[0].isItalic)
        XCTAssertFalse(cue.runs[1].isItalic)
        XCTAssertFalse(cue.runs[1].isBold)
        XCTAssertTrue(cue.runs[2].isBold)
    }

    func testBoldWeightAtLeast600IsBoldAndLighterWeightIsNot() throws {
        let document = assDocument(events: [
            dialogue(start: "0:00:01.00", end: "0:00:02.00", text: "{\\b700}Heavy{\\b400}Light")
        ])

        let cue = try XCTUnwrap(document.cues.first)
        XCTAssertEqual(cue.runs.map(\.text), ["Heavy", "Light"])
        XCTAssertTrue(cue.runs[0].isBold)
        XCTAssertFalse(cue.runs[1].isBold)
    }

    func testStyleFlagsFontAndColorReachTheRuns() throws {
        let document = assDocument(events: [
            dialogue(start: "0:00:01.00", end: "0:00:02.00", style: "Sign", text: "Styled")
        ])

        let sign = try XCTUnwrap(document.styles["Sign"])
        XCTAssertEqual(sign.fontName, "Georgia")
        XCTAssertTrue(sign.isBold)
        XCTAssertEqual(sign.primaryColor, VTTColor(red: 1, green: 0, blue: 0, alpha: 1))
        let run = try XCTUnwrap(document.cues.first?.runs.first)
        XCTAssertTrue(run.isBold)
        XCTAssertEqual(run.color, VTTColor(red: 1, green: 0, blue: 0, alpha: 1))
    }

    func testDrawingDialogueProducesDrawingCueWithoutText() throws {
        let document = assDocument(events: [
            dialogue(start: "0:00:01.00", end: "0:00:02.00", text: "{\\p1}m 0 0 l 100 0{\\p0}")
        ])

        let cue = try XCTUnwrap(document.cues.first)
        XCTAssertNotNil(cue.drawing)
        XCTAssertTrue(cue.runs.isEmpty)
        let rendered = document.vttCues
        XCTAssertEqual(rendered.count, 1)
        XCTAssertNotNil(rendered.first?.drawing)
        XCTAssertTrue(rendered.first?.runs.isEmpty ?? false)
    }

    func testMalformedDialogueLinesAreDropped() {
        let document = assDocument(events: [
            dialogue(start: "0:00:03.00", end: "0:00:02.00", text: "Backwards"),
            "Dialogue: 0,0:00:01.00",
            dialogue(start: "0:00:04.00", end: "0:00:05.00", text: "Valid")
        ])

        XCTAssertEqual(document.cues.map(cueText), ["Valid"])
    }

    func testDialogueOutsideEventsSectionIsIgnored() {
        let input = """
        [Script Info]
        PlayResX: 1920
        PlayResY: 1080

        [Fonts]
        Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,Not an event

        [Events]
        \(assEventFormat)
        \(dialogue(start: "0:00:03.00", end: "0:00:04.00", text: "Event"))
        """

        let document = ASSParser.parse(input, format: .ass)

        XCTAssertEqual(document.cues.map(cueText), ["Event"])
    }

    func testSoftLineBreakFollowsWrapStyle() throws {
        let plain = assDocument(events: [
            dialogue(start: "0:00:01.00", end: "0:00:02.00", text: "Line\\nNext")
        ])
        let wrapped = assDocument(
            info: ["PlayResX: 1920", "PlayResY: 1080", "WrapStyle: 2"],
            events: [dialogue(start: "0:00:01.00", end: "0:00:02.00", text: "Line\\nNext")]
        )

        XCTAssertEqual(cueText(try XCTUnwrap(plain.cues.first)), "Line Next")
        XCTAssertEqual(cueText(try XCTUnwrap(wrapped.cues.first)), "Line\nNext")
    }

    private func cueText(_ cue: SubtitleDocumentCue) -> String {
        cue.runs.map(\.text).joined()
    }
}

private let assStyleFormat = "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, "
    + "BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, "
    + "Shadow, Alignment, MarginL, MarginR, MarginV, Encoding"
private let assEventFormat = "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text"
private let defaultStyle = "Style: Default,Arial,48,&H00FFFFFF,&H000000FF,&H00000000,&H64000000,"
    + "0,0,0,0,100,100,0,0,1,2,1,2,10,10,20,1"
private let signStyle = "Style: Sign,Georgia,36,&H000000FF,&H00FFFFFF,&H00000000,&H00000000,"
    + "-1,0,0,0,100,100,0,0,1,2,0,8,10,10,10,1"
private let ssaTopStyle = "Style: Top,Arial,48,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,"
    + "0,0,0,0,100,100,0,0,1,2,0,6,10,10,10,1"

private func dialogue(start: String, end: String, style: String = "Default", text: String) -> String {
    "Dialogue: 0,\(start),\(end),\(style),,0,0,0,,\(text)"
}

private func assDocument(
    format: SubtitleFormat = .ass,
    info: [String] = ["PlayResX: 1920", "PlayResY: 1080"],
    styles: [String] = [defaultStyle, signStyle],
    events: [String]
) -> SubtitleDocument {
    let lines = ["[Script Info]"] + info
        + ["", "[V4+ Styles]", assStyleFormat] + styles
        + ["", "[Events]", assEventFormat] + events
    return ASSParser.parse(lines.joined(separator: "\n"), format: format)
}
