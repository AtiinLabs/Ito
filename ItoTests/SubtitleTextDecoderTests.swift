import Foundation
import XCTest
@testable import Ito

final class SubtitleTextDecoderTests: XCTestCase {
    func testUTF8ByteOrderMarkIsRemovedFromDecodedText() throws {
        let body = "1\n00:00:01,000 --> 00:00:02,000\nHello\n"
        let data = Data([0xEF, 0xBB, 0xBF]) + Data(body.utf8)

        let decoded = try SubtitleTextDecoder.decode(data, language: nil)

        XCTAssertEqual(decoded, body)
    }

    func testUTF16LittleEndianWithBOMDecodesToText() throws {
        let body = "1\n00:00:01,000 --> 00:00:02,000\nHello\n"
        let data = Data([0xFF, 0xFE]) + (try XCTUnwrap(body.data(using: .utf16LittleEndian)))

        let decoded = try SubtitleTextDecoder.decode(data, language: nil)

        XCTAssertEqual(decoded, body)
    }

    func testUTF16BigEndianWithBOMDecodesToText() throws {
        let body = "1\n00:00:01,000 --> 00:00:02,000\nHello\n"
        let data = Data([0xFE, 0xFF]) + (try XCTUnwrap(body.data(using: .utf16BigEndian)))

        let decoded = try SubtitleTextDecoder.decode(data, language: nil)

        XCTAssertEqual(decoded, body)
    }

    func testShiftJISDecodesJapaneseSubtitles() throws {
        let body = "こんにちは世界"
        let data = try XCTUnwrap(body.data(using: .shiftJIS))

        let decoded = try SubtitleTextDecoder.decode(data, language: .japanese)

        XCTAssertEqual(decoded, body)
    }

    func testGB18030DecodesSimplifiedChineseSubtitles() throws {
        let body = "你好世界，这是字幕"
        let data = try XCTUnwrap(body.data(using: legacyEncoding(.GB_18030_2000)))

        let decoded = try SubtitleTextDecoder.decode(data, language: SubtitleLanguage(code: "zh", script: "Hans"))

        XCTAssertEqual(decoded, body)
    }

    func testBig5DecodesTraditionalChineseSubtitles() throws {
        let body = "你好世界，這是字幕"
        let data = try XCTUnwrap(body.data(using: legacyEncoding(.big5)))

        let decoded = try SubtitleTextDecoder.decode(data, language: SubtitleLanguage(code: "zh", script: "Hant"))

        XCTAssertEqual(decoded, body)
    }

    func testWindowsCyrillicDecodesRussianSubtitles() throws {
        let body = "Привет, мир"
        let data = try XCTUnwrap(body.data(using: .windowsCP1251))

        let decoded = try SubtitleTextDecoder.decode(data, language: SubtitleLanguage(code: "ru", script: nil))

        XCTAssertEqual(decoded, body)
    }

    func testWindowsLatin1DecodesWesternEuropeanSubtitles() throws {
        let body = "café crème"
        let data = try XCTUnwrap(body.data(using: .windowsCP1252))

        let decoded = try SubtitleTextDecoder.decode(data, language: .english)

        XCTAssertEqual(decoded, body)
    }

    func testValidUTF8StaysUTF8EvenWhenTheLanguageSuggestsALegacyEncoding() throws {
        let body = "こんにちは世界"
        let data = Data(body.utf8)

        let decoded = try SubtitleTextDecoder.decode(data, language: .japanese)

        XCTAssertEqual(decoded, body)
    }

    func testWindowsLineEndingsAreNormalizedToLF() throws {
        let data = Data("1\r\n00:00:01,000 --> 00:00:02,000\r\nHello\rWorld\r\n".utf8)

        let decoded = try SubtitleTextDecoder.decode(data, language: nil)

        XCTAssertEqual(decoded, "1\n00:00:01,000 --> 00:00:02,000\nHello\nWorld\n")
    }

    func testUndecodableUTF16PayloadThrowsInsteadOfReturningLossyText() {
        // A UTF-16LE BOM followed by an odd byte count cannot be decoded.
        let data = Data([0xFF, 0xFE, 0x41])

        XCTAssertThrowsError(try SubtitleTextDecoder.decode(data, language: nil)) { error in
            XCTAssertEqual(error as? SubtitleTextDecodingError, .undecodable)
        }
    }

    private func legacyEncoding(_ encoding: CFStringEncodings) -> String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(encoding.rawValue)))
    }
}
