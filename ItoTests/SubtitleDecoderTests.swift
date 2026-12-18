import Foundation
import XCTest
@testable import Ito

final class SubtitleDecoderTests: XCTestCase {
    func testSniffedContentWinsOverMisleadingFileExtension() throws {
        let document = try SubtitleDecoder.decode(
            data(srtText),
            fileName: "subs.ass",
            language: nil,
            formatHint: nil
        )

        XCTAssertEqual(document.format, .srt)
        XCTAssertEqual(document.cues.map(cueText), ["Hi"])
    }

    func testFormatHintIsUsedWhenContentIsNotRecognized() throws {
        let unindexed = "00:00:01,000 --> 00:00:02,000\nHello\n"

        let document = try SubtitleDecoder.decode(
            data(unindexed),
            fileName: "subs.txt",
            language: nil,
            formatHint: .srt
        )

        XCTAssertEqual(document.format, .srt)
        XCTAssertEqual(document.cues.map(cueText), ["Hello"])
    }

    func testFormatHintDoesNotOverrideRecognizedContent() throws {
        let document = try SubtitleDecoder.decode(
            data(assText),
            fileName: "subs.srt",
            language: nil,
            formatHint: .srt
        )

        XCTAssertEqual(document.format, .ass)
    }

    func testBOMPrefixedSRTWithoutFileNameDecodesAsSRT() throws {
        var bytes = Data([0xEF, 0xBB, 0xBF])
        bytes.append(data(srtText))

        let document = try SubtitleDecoder.decode(bytes, fileName: nil, language: nil, formatHint: nil)

        XCTAssertEqual(document.format, .srt)
        XCTAssertEqual(document.cues.map(cueText), ["Hi"])
    }

    func testZipPayloadIsUnsupported() {
        let zip = Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00])

        XCTAssertThrowsError(
            try SubtitleDecoder.decode(zip, fileName: "subs.zip", language: nil, formatHint: nil)
        ) { error in
            XCTAssertEqual(error as? SubtitleDecodeError, .unsupportedFormat)
        }
    }

    func testSRTWithoutValidCuesThrowsNoCues() {
        let backwards = "1\n00:00:03,000 --> 00:00:02,000\nBad\n"

        XCTAssertThrowsError(
            try SubtitleDecoder.decode(data(backwards), fileName: "subs.srt", language: nil, formatHint: nil)
        ) { error in
            XCTAssertEqual(error as? SubtitleDecodeError, .noCues)
        }
    }

    func testWebVTTPathKeepsCueSettingsAndVoice() throws {
        let vtt = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000 line:10%\n<v Bob>Hi\n"

        let document = try SubtitleDecoder.decode(
            data(vtt),
            fileName: "subs.srt",
            language: nil,
            formatHint: nil
        )

        XCTAssertEqual(document.format, .vtt)
        let cue = try XCTUnwrap(document.cues.first)
        XCTAssertEqual(try XCTUnwrap(cue.presetAnchor?.line), 10, accuracy: 0.0001)
        XCTAssertEqual(cue.voice, "Bob")
        XCTAssertEqual(cue.alignment, 8)
    }

    func testUnsupportedFormatTextThrowsUnsupportedFormat() {
        let unsupported = SubtitleFormat.unsupported(extension: "sub")
        XCTAssertThrowsError(try SubtitleDecoder.decode(text: srtText, format: unsupported)) { error in
            XCTAssertEqual(error as? SubtitleDecodeError, .unsupportedFormat)
        }
    }

    func testZipAndGzipTextFormatsAreUnsupported() {
        for format in [SubtitleFormat.zip, .gzip] {
            XCTAssertThrowsError(try SubtitleDecoder.decode(text: srtText, format: format)) { error in
                XCTAssertEqual(error as? SubtitleDecodeError, .unsupportedFormat)
            }
        }
    }

    func testEmptyTextThrowsNoCues() {
        XCTAssertThrowsError(try SubtitleDecoder.decode(text: "", format: .srt)) { error in
            XCTAssertEqual(error as? SubtitleDecodeError, .noCues)
        }
    }

    private let srtText = "1\n00:00:01,000 --> 00:00:02,000\nHi\n"
    private let assText = """
    [Script Info]
    PlayResX: 1920
    PlayResY: 1080

    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
    Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,Hi

    """

    private func data(_ text: String) -> Data {
        Data(text.utf8)
    }

    private func cueText(_ cue: SubtitleDocumentCue) -> String {
        cue.runs.map(\.text).joined()
    }
}
