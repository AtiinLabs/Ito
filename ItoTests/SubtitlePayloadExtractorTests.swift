import Foundation
import XCTest
import ZIPFoundation
import zlib
@testable import Ito

final class SubtitlePayloadExtractorTests: XCTestCase {
    typealias Limits = SubtitlePayloadExtractor.Limits

    func testPlainTextSubtitleIsReturnedWithItsSniffedFormat() throws {
        let data = Data(sampleSRT.utf8)

        let outcome = try extract(data, fileName: "show.srt")

        XCTAssertEqual(outcome, .subtitle(data: data, format: .srt, memberName: nil))
    }

    func testGzippedSubtitleIsInflatedBeforeItIsSniffed() throws {
        let body = Data(sampleASS.utf8)

        let outcome = try extract(gzipStored(body))

        XCTAssertEqual(outcome, .subtitle(data: body, format: .ass, memberName: nil))
    }

    func testPlainPayloadOverTheRawLimitIsRejectedAsTooLarge() {
        let data = Data(repeating: 0x20, count: Limits.rawBytes + 1)

        XCTAssertThrowsError(try extract(data, fileName: "show.srt")) { error in
            XCTAssertEqual(error as? SubtitlePayloadError, .tooLarge)
        }
    }

    func testNonSubtitlePayloadIsRejectedAsUnsupportedFormat() {
        let data = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data("binary image bytes".utf8)

        XCTAssertThrowsError(try extract(data, fileName: "cover.jpg")) { error in
            XCTAssertEqual(error as? SubtitlePayloadError, .unsupportedFormat)
        }
    }

    func testRARAndSevenZipArchivesAreRefusedAsUnsupportedArchives() {
        let signatures: [[UInt8]] = [
            [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00],
            [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]
        ]
        for signature in signatures {
            let data = Data(signature) + Data(repeating: 0, count: 32)

            XCTAssertThrowsError(try extract(data, fileName: "show.zip")) { error in
                XCTAssertEqual(error as? SubtitlePayloadError, .unsupportedArchive)
            }
        }
    }

    func testZIPIgnoresNonSubtitleEntriesAndReturnsTheSingleSubtitleMember() throws {
        let archive = try makeZIP([
            (path: "cover.jpg", data: Data([0xFF, 0xD8])),
            (path: "Show - 01.srt", data: Data(sampleSRT.utf8))
        ])

        let outcome = try extract(archive)

        XCTAssertEqual(
            outcome,
            .subtitle(data: Data(sampleSRT.utf8), format: .srt, memberName: "Show - 01.srt")
        )
    }

    func testZIPMembersAreNarrowedToTheRequestedEpisode() throws {
        let archive = try makeZIP([
            (path: "Show - 01.srt", data: Data(episodeOneSRT.utf8)),
            (path: "Show - 02.srt", data: Data(episodeTwoSRT.utf8))
        ])

        let outcome = try extract(archive, episode: 2)

        XCTAssertEqual(
            outcome,
            .subtitle(data: Data(episodeTwoSRT.utf8), format: .srt, memberName: "Show - 02.srt")
        )
    }

    func testAmbiguousZIPMembersAskForAMemberChoiceInNameOrder() throws {
        let archive = try makeZIP([
            (path: "Show - 02.srt", data: Data(episodeTwoSRT.utf8)),
            (path: "Show - 01.srt", data: Data(episodeOneSRT.utf8))
        ])

        let outcome = try extract(archive)

        XCTAssertEqual(
            outcome,
            .needsMemberChoice([
                SubtitlePayloadExtractor.MemberSummary(
                    name: "Show - 01.srt", format: .srt, episodes: [1], language: nil
                ),
                SubtitlePayloadExtractor.MemberSummary(
                    name: "Show - 02.srt", format: .srt, episodes: [2], language: nil
                )
            ])
        )
    }

    func testLanguageHintChoosesTheMatchingMemberForTheEpisode() throws {
        let archive = try makeZIP([
            (path: "Show - 01.en.srt", data: Data(episodeOneSRT.utf8)),
            (path: "Show - 01.ja.srt", data: Data(episodeOneSRT.utf8))
        ])

        let outcome = try extract(archive, episode: 1, language: .japanese)

        XCTAssertEqual(outcome, .subtitle(
            data: Data(episodeOneSRT.utf8),
            format: .srt,
            memberName: "Show - 01.ja.srt"
        ))
    }

    func testMemberWithoutAnEpisodeNumberIsUsedWhenNoMemberNamesTheRequestedEpisode() throws {
        let archive = try makeZIP([
            (path: "Show - 01.srt", data: Data(episodeOneSRT.utf8)),
            (path: "Show.srt", data: Data(episodeTwoSRT.utf8))
        ])

        let outcome = try extract(archive, episode: 5)

        XCTAssertEqual(
            outcome,
            .subtitle(data: Data(episodeTwoSRT.utf8), format: .srt, memberName: "Show.srt")
        )
    }

    func testMembersWithUnsafePathsAreIgnored() throws {
        let archive = try makeZIP([
            (path: "../escape/Show - 01.srt", data: Data(episodeOneSRT.utf8)),
            (path: "__MACOSX/Show - 01.srt", data: Data(episodeOneSRT.utf8)),
            (path: ".hidden/Show - 01.srt", data: Data(episodeOneSRT.utf8)),
            (path: "Show - 01.srt", data: Data(episodeOneSRT.utf8))
        ])

        let outcome = try extract(archive)

        XCTAssertEqual(
            outcome,
            .subtitle(data: Data(episodeOneSRT.utf8), format: .srt, memberName: "Show - 01.srt")
        )
    }

    func testZIPWithoutAnySubtitleMemberThrowsNoSubtitleMember() throws {
        let archive = try makeZIP([
            (path: "cover.jpg", data: Data([0xFF, 0xD8])),
            (path: "readme.nfo", data: Data("notes".utf8))
        ])

        XCTAssertThrowsError(try extract(archive)) { error in
            XCTAssertEqual(error as? SubtitlePayloadError, .noSubtitleMember)
        }
    }

    func testOversizedSubtitleMemberIsSkippedInFavorOfAValidMember() throws {
        let archive = try makeZIP([
            (path: "Show - 02.srt", data: Data(repeating: 0x20, count: Limits.memberBytes + 1)),
            (path: "Show - 01.srt", data: Data(episodeOneSRT.utf8))
        ])

        let outcome = try extract(archive)

        XCTAssertEqual(
            outcome,
            .subtitle(data: Data(episodeOneSRT.utf8), format: .srt, memberName: "Show - 01.srt")
        )
    }

    func testZIPWithHighCompressionRatioIsRejectedAsTooLarge() throws {
        let archive = try makeZIP(
            [(path: "Show - 01.srt", data: Data(repeating: 0x20, count: 2 * 1024 * 1024))],
            compressionMethod: .deflate
        )

        XCTAssertThrowsError(try extract(archive)) { error in
            XCTAssertEqual(error as? SubtitlePayloadError, .tooLarge)
        }
    }

    func testZIPWithTooManyEntriesIsRejectedAsTooLarge() throws {
        let entries = (0...Limits.entryCount).map { index in
            (path: "Extras/file\(index).jpg", data: Data())
        }
        let archive = try makeZIP(entries)

        XCTAssertThrowsError(try extract(archive)) { error in
            XCTAssertEqual(error as? SubtitlePayloadError, .tooLarge)
        }
    }

    func testArchiveLargerThanItsLimitIsRejectedBeforeItIsOpened() {
        let data = Data([0x50, 0x4B, 0x03, 0x04]) + Data(repeating: 0, count: Limits.archiveBytes)

        XCTAssertThrowsError(try extract(data)) { error in
            XCTAssertEqual(error as? SubtitlePayloadError, .tooLarge)
        }
    }

    func testCorruptZIPThrowsCorruptArchive() {
        let data = Data([0x50, 0x4B, 0x03, 0x04]) + Data(repeating: 0x41, count: 64)

        XCTAssertThrowsError(try extract(data)) { error in
            XCTAssertEqual(error as? SubtitlePayloadError, .corruptArchive)
        }
    }

    // MARK: Helpers

    private let sampleSRT = "1\n00:00:01,000 --> 00:00:02,000\nHello\n"
    private let episodeOneSRT = "1\n00:00:01,000 --> 00:00:02,000\nOne\n"
    private let episodeTwoSRT = "1\n00:00:01,000 --> 00:00:02,000\nTwo\n"
    private let sampleASS = """
    [Script Info]
    ScriptType: v4.00+

    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
    Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,Hello

    """

    private func extract(
        _ data: Data,
        fileName: String? = nil,
        episode: Int? = nil,
        language: SubtitleLanguage? = nil
    ) throws -> SubtitlePayloadExtractor.Outcome {
        try SubtitlePayloadExtractor.extract(data, fileName: fileName, episode: episode, language: language)
    }

    /// Builds a ZIP in a temporary file, the same way `makeTestPluginArchiveData` does.
    private func makeZIP(
        _ entries: [(path: String, data: Data)],
        compressionMethod: CompressionMethod = .none
    ) throws -> Data {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SubtitlePayloadExtractorTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let archiveURL = directory.appendingPathComponent("payload.zip")
        let archive = try Archive(url: archiveURL, accessMode: .create)
        for entry in entries {
            try archive.addEntry(
                with: entry.path,
                type: .file,
                uncompressedSize: Int64(entry.data.count),
                compressionMethod: compressionMethod
            ) { position, size in
                let start = Int(position)
                return entry.data.subdata(in: start..<min(start + size, entry.data.count))
            }
        }
        return try Data(contentsOf: archiveURL)
    }

    /// A gzip stream with one stored (uncompressed) deflate block, so the fixture needs no compressor.
    private func gzipStored(_ plain: Data) throws -> Data {
        let bytes = [UInt8](plain)
        let length = try XCTUnwrap(UInt16(exactly: bytes.count))
        let checksum = bytes.withUnsafeBufferPointer { buffer in
            UInt32(crc32(0, buffer.baseAddress, uInt(buffer.count)))
        }
        var gzip: [UInt8] = [0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xFF]
        gzip += [0x01]
        gzip += littleEndianBytes(length) + littleEndianBytes(~length)
        gzip += bytes
        gzip += littleEndianBytes(checksum) + littleEndianBytes(UInt32(bytes.count))
        return Data(gzip)
    }

    private func littleEndianBytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }
}
