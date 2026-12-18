import CoreGraphics
import XCTest

@testable import Ito

@MainActor
final class SubtitleDrawingTests: XCTestCase {
    private let frame1080p = CGRect(x: 0, y: 0, width: 1920, height: 1080)

    func testSquareDrawingParsesMoveLinesAndClose() {
        let drawing = singleDrawing("{\\p1}m 0 0 l 100 0 100 100 0 100{\\p0}")

        XCTAssertEqual(drawing?.commands, [
            .move(CGPoint(x: 0, y: 0)),
            .line(CGPoint(x: 100, y: 0)),
            .line(CGPoint(x: 100, y: 100)),
            .line(CGPoint(x: 0, y: 100)),
            .close
        ])
    }

    func testCubicSegmentCarriesControlPoints() {
        let commands = singleDrawing("{\\p1}m 0 0 b 10 0 20 10 30 10{\\p0}")?.commands ?? []

        XCTAssertEqual(Array(commands.prefix(2)), [
            .move(CGPoint(x: 0, y: 0)),
            .cubic(CGPoint(x: 10, y: 0), CGPoint(x: 20, y: 10), CGPoint(x: 30, y: 10))
        ])
    }

    func testHalfResolutionDrawingHalvesCoordinates() {
        let commands = singleDrawing("{\\p2}m 0 0 l 200 0{\\p0}")?.commands ?? []

        XCTAssertEqual(Array(commands.prefix(2)), [
            .move(CGPoint(x: 0, y: 0)),
            .line(CGPoint(x: 100, y: 0))
        ])
    }

    func testMalformedCoordinateTokenDoesNotDropEarlierCommands() {
        let drawing = singleDrawing("{\\p1}m 0 0 l 100 0 1.2.3 - 100 100{\\p0}")
        let commands = drawing?.commands ?? []

        XCTAssertNotNil(drawing)
        XCTAssertEqual(Array(commands.prefix(2)), [
            .move(CGPoint(x: 0, y: 0)),
            .line(CGPoint(x: 100, y: 0))
        ])
    }

    func testDrawingWithoutGeometryProducesNoDrawingCue() {
        let document = parse(events: [dialogue(text: "{\\p1}{\\p0}")])

        XCTAssertNil(document.cues.first?.drawing)
        XCTAssertFalse(document.vttCues.contains { $0.drawing != nil })
    }

    func testInlineColourAndAlphaTagsUseBGRAndAlphaByte() {
        let fill = singleDrawing("{\\p1\\1c&H0000FF&\\1a&H80&}m 0 0 l 10 0 10 10{\\p0}")?.fill

        XCTAssertEqual(fill?.red ?? -1, 1, accuracy: 0.001)
        XCTAssertEqual(fill?.green ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(fill?.blue ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(fill?.alpha ?? -1, 127.0 / 255.0, accuracy: 0.001)
    }

    func testStyleSuppliesFillOutlineAndShadowWhenNoOverrides() {
        let box = "Style: Box,Arial,48,&H00FF0000,&H000000FF,&H0000FF00,&H00000000,0,0,0,0,100,100,0,0,1,4,3,2,10,10,20,1"
        let drawing = singleDrawing("{\\p1}m 0 0 l 10 0 10 10{\\p0}", styles: [box], style: "Box")

        assertColour(drawing?.fill, red: 0, green: 0, blue: 1)
        assertColour(drawing?.outline, red: 0, green: 1, blue: 0)
        assertColour(drawing?.shadow, red: 0, green: 0, blue: 0)
        XCTAssertEqual(drawing?.outlineWidth(in: frame1080p) ?? -1, 4, accuracy: 0.001)
        XCTAssertEqual(drawing?.shadowOffset(in: frame1080p) ?? -1, 3, accuracy: 0.001)
    }

    func testInlineBorderShadowAndOutlineColourOverrideStyle() {
        let drawing = singleDrawing("{\\p1\\bord5\\shad2\\3c&H0000FF&}m 0 0 l 10 0 10 10{\\p0}")

        XCTAssertEqual(drawing?.outlineWidth(in: frame1080p) ?? -1, 5, accuracy: 0.001)
        XCTAssertEqual(drawing?.shadowOffset(in: frame1080p) ?? -1, 2, accuracy: 0.001)
        assertColour(drawing?.outline, red: 1, green: 0, blue: 0)
    }

    func testPositionAnchorsFollowAlignmentColumnAndRow() {
        assertRect(drawingBounds("\\an7\\pos(100,200)", frame: frame1080p), x: 100, y: 200, width: 100, height: 100)
        assertRect(drawingBounds("\\an5\\pos(100,200)", frame: frame1080p), x: 50, y: 150, width: 100, height: 100)
        assertRect(drawingBounds("\\an3\\pos(100,200)", frame: frame1080p), x: 0, y: 100, width: 100, height: 100)
    }

    func testLargerTargetRectScalesPathAndOutlineTogether() {
        let doubled = CGRect(x: 0, y: 0, width: 3840, height: 2160)
        let drawing = singleDrawing("{\\p1\\an7\\pos(0,0)\\bord4}m 0 0 l 100 0 100 100 0 100{\\p0}")

        assertRect(drawing?.path(in: doubled)?.boundingBoxOfPath, x: 0, y: 0, width: 200, height: 200)
        XCTAssertEqual(drawing?.outlineWidth(in: doubled) ?? -1, 8, accuracy: 0.001)
        XCTAssertEqual(drawing?.outlineWidth(in: frame1080p) ?? -1, 4, accuracy: 0.001)
    }

    func testFontScaleXStretchesDrawingWidth() {
        let drawing = singleDrawing("{\\p1\\an7\\pos(0,0)\\fscx200}m 0 0 l 100 0 100 100 0 100{\\p0}")

        assertRect(drawing?.path(in: frame1080p)?.boundingBoxOfPath, x: 0, y: 0, width: 200, height: 100)
    }

    func testRotationSwapsBoundingBoxDimensions() {
        let drawing = singleDrawing("{\\p1\\an7\\pos(500,500)\\frz90}m 0 0 l 200 0 200 100 0 100{\\p0}")
        let bounds = drawing?.path(in: frame1080p)?.boundingBoxOfPath

        XCTAssertEqual(bounds?.width ?? -1, 100, accuracy: 0.001)
        XCTAssertEqual(bounds?.height ?? -1, 200, accuracy: 0.001)
    }

    func testMissingPlayResDefaultsTo384By288() {
        let document = parse(playRes: [])

        XCTAssertEqual(document.playResolution, CGSize(width: 384, height: 288))
    }

    func testSinglePlayResAxisDerivesFourByThreeRatio() {
        XCTAssertEqual(parse(playRes: ["PlayResX: 960"]).playResolution, CGSize(width: 960, height: 720))
        XCTAssertEqual(parse(playRes: ["PlayResY: 540"]).playResolution, CGSize(width: 720, height: 540))
    }

    func testTextAndDrawingInOneDialogueYieldTwoCues() {
        let document = parse(events: [dialogue(text: "Hi {\\p1}m 0 0 l 100 0 100 100{\\p0}")])

        XCTAssertEqual(document.cues.count, 1)
        XCTAssertFalse(document.cues.first?.runs.isEmpty ?? true)
        XCTAssertNotNil(document.cues.first?.drawing)

        let vttCues = document.vttCues
        XCTAssertEqual(vttCues.count, 2)
        XCTAssertEqual(vttCues.filter { $0.drawing != nil }.count, 1)
        XCTAssertTrue(vttCues.first { $0.drawing != nil }?.runs.isEmpty ?? false)
    }

    func testPictureRectLetterboxesWideVideoInsideTallFrame() {
        let rect = VideoPlayerView.pictureRect(
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            presentation: CGSize(width: 1920, height: 1080),
            zoom: 1
        )

        assertRect(rect, x: 0, y: 75, width: 800, height: 450)
    }

    func testPictureRectIsCentredInOffsetFrame() {
        let rect = VideoPlayerView.pictureRect(
            frame: CGRect(x: 100, y: 50, width: 800, height: 600),
            presentation: CGSize(width: 1920, height: 1080),
            zoom: 1
        )

        assertRect(rect, x: 100, y: 125, width: 800, height: 450)
    }

    func testZoomScalesPictureAboutFrameCentre() {
        let rect = VideoPlayerView.pictureRect(
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            presentation: CGSize(width: 1920, height: 1080),
            zoom: 2
        )

        assertRect(rect, x: -400, y: -150, width: 1600, height: 900)
    }

    func testPictureRectIsNilForEmptySizes() {
        let frame = CGRect(x: 0, y: 0, width: 800, height: 600)

        XCTAssertNil(VideoPlayerView.pictureRect(frame: frame, presentation: .zero, zoom: 1))
        XCTAssertNil(VideoPlayerView.pictureRect(frame: .zero, presentation: CGSize(width: 1920, height: 1080), zoom: 1))
    }

    func testRasterizerFillsDrawingAtItsPositionWithTopLeftOrigin() throws {
        let drawings = parsedDrawings(
            "{\\p1\\an7\\pos(20,20)\\1c&H0000FF&}m 0 0 l 40 0 40 40 0 40{\\p0}",
            playRes: ["PlayResX: 400", "PlayResY: 300"]
        )
        let image = try XCTUnwrap(VideoSubtitleDrawingRasterizer.image(drawings: drawings, width: 400, height: 300))
        let bytes = try XCTUnwrap(rgbaPixels(of: image))

        XCTAssertEqual(pixel(bytes, width: 400, x: 40, y: 40), [255, 0, 0, 255])
        XCTAssertEqual(pixel(bytes, width: 400, x: 40, y: 260), [0, 0, 0, 0])
        XCTAssertEqual(pixel(bytes, width: 400, x: 300, y: 40), [0, 0, 0, 0])
        XCTAssertEqual(pixel(bytes, width: 400, x: 5, y: 5), [0, 0, 0, 0])
    }

    func testRasterizerReturnsNilWithoutDrawingsOrCanvas() {
        let drawings = parsedDrawings("{\\p1}m 0 0 l 40 0 40 40{\\p0}")

        XCTAssertNil(VideoSubtitleDrawingRasterizer.image(drawings: [], width: 400, height: 300))
        XCTAssertNil(VideoSubtitleDrawingRasterizer.image(drawings: drawings, width: 0, height: 300))
    }

    // MARK: - Helpers

    private func parse(
        styles: [String] = [defaultStyle],
        events: [String] = [],
        playRes: [String] = ["PlayResX: 1920", "PlayResY: 1080"]
    ) -> SubtitleDocument {
        var lines = ["[Script Info]"] + playRes
        lines += ["", "[V4+ Styles]", styleFormat] + styles
        lines += ["", "[Events]", eventFormat] + events
        return ASSParser.parse(lines.joined(separator: "\n"))
    }

    private func singleDrawing(
        _ text: String,
        styles: [String] = [defaultStyle],
        style: String = "Default"
    ) -> SubtitleDrawing? {
        parse(styles: styles, events: [dialogue(style: style, text: text)]).cues.first?.drawing
    }

    private func parsedDrawings(
        _ text: String,
        playRes: [String] = ["PlayResX: 1920", "PlayResY: 1080"]
    ) -> [SubtitleDrawing] {
        parse(events: [dialogue(text: text)], playRes: playRes).cues.compactMap(\.drawing)
    }

    private func drawingBounds(_ tags: String, frame: CGRect) -> CGRect? {
        singleDrawing("{\\p1\(tags)}m 0 0 l 100 0 100 100 0 100{\\p0}")?.path(in: frame)?.boundingBoxOfPath
    }

    private func assertColour(
        _ colour: SubtitleRGBA?,
        red: Double,
        green: Double,
        blue: Double,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let colour else {
            XCTFail("missing colour", file: file, line: line)
            return
        }
        XCTAssertEqual(colour.red, red, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(colour.green, green, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(colour.blue, blue, accuracy: 0.001, file: file, line: line)
    }

    private func assertRect(
        _ rect: CGRect?,
        x: CGFloat,
        y: CGFloat,
        width: CGFloat,
        height: CGFloat,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let rect else {
            XCTFail("missing rect", file: file, line: line)
            return
        }
        XCTAssertEqual(rect.minX, x, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(rect.minY, y, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(rect.width, width, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(rect.height, height, accuracy: 0.001, file: file, line: line)
    }

    /// Reads back a rasterized image as top-down premultiplied RGBA bytes.
    private func rgbaPixels(of image: CGImage) -> [UInt8]? {
        let width = image.width
        let height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? bytes : nil
    }

    private func pixel(_ bytes: [UInt8], width: Int, x: Int, y: Int) -> [UInt8] {
        let offset = (y * width + x) * 4
        return Array(bytes[offset ..< offset + 4])
    }
}

private let styleFormat = "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding"
private let eventFormat = "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text"
private let defaultStyle = "Style: Default,Arial,48,&H00FFFFFF,&H000000FF,&H00000000,&H64000000,0,0,0,0,100,100,0,0,1,2,1,2,10,10,20,1"

private func dialogue(style: String = "Default", text: String) -> String {
    "Dialogue: 0,0:00:00.00,0:00:01.00,\(style),,0,0,0,,\(text)"
}
