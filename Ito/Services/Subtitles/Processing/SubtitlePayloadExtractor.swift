import Foundation
import ZIPFoundation
import zlib

/// Turns a downloaded payload (plain text, gzip, or ZIP) into one subtitle body, under the §3.6 caps.
/// RAR and 7z are recognized and refused; they are never extracted.
nonisolated enum SubtitlePayloadExtractor {
    enum Limits {
        static let rawBytes = 4 * 1024 * 1024
        static let archiveBytes = 16 * 1024 * 1024
        static let memberBytes = 8 * 1024 * 1024
        static let totalDecompressedBytes = 32 * 1024 * 1024
        static let entryCount = 500
        static let maxCompressionRatio: UInt64 = 100
    }

    struct MemberSummary: Equatable, Sendable {
        let name: String
        let format: SubtitleFormat
        let episodes: Set<Int>
        let language: SubtitleLanguage?
    }

    enum Outcome: Equatable, Sendable {
        case subtitle(data: Data, format: SubtitleFormat, memberName: String?)
        case needsMemberChoice([MemberSummary])
    }

    static func extract(
        _ data: Data,
        fileName: String?,
        episode: Int?,
        language: SubtitleLanguage?
    ) throws -> Outcome {
        if data.starts(with: [0x52, 0x61, 0x72, 0x21]) || data.starts(with: [0x37, 0x7A, 0xBC, 0xAF]) {
            throw SubtitlePayloadError.unsupportedArchive
        }
        if data.starts(with: [0x50, 0x4B, 0x03, 0x04]) || data.starts(with: [0x50, 0x4B, 0x05, 0x06]) {
            return try extractArchive(data, episode: episode, language: language)
        }
        if data.starts(with: [0x1F, 0x8B]) {
            guard data.count <= Limits.archiveBytes else { throw SubtitlePayloadError.tooLarge }
            let inflated = try gunzip(data, limit: Limits.rawBytes)
            return try textOutcome(inflated, fileName: nil)
        }
        guard data.count <= Limits.rawBytes else { throw SubtitlePayloadError.tooLarge }
        return try textOutcome(data, fileName: fileName)
    }

    private static func textOutcome(_ data: Data, fileName: String?) throws -> Outcome {
        let format = SubtitleFormatSniffer.format(for: data, fileName: fileName)
        guard format.isTextSubtitle else { throw SubtitlePayloadError.unsupportedFormat }
        return .subtitle(data: data, format: format, memberName: nil)
    }

    // MARK: ZIP

    private static func extractArchive(_ data: Data, episode: Int?, language: SubtitleLanguage?) throws -> Outcome {
        guard data.count <= Limits.archiveBytes else { throw SubtitlePayloadError.tooLarge }
        let archive: Archive
        do {
            archive = try Archive(data: data, accessMode: .read)
        } catch {
            throw SubtitlePayloadError.corruptArchive
        }
        var members: [ArchiveMember] = []
        var entries = 0
        var total: UInt64 = 0
        for entry in archive {
            entries += 1
            guard entries <= Limits.entryCount else { throw SubtitlePayloadError.tooLarge }
            guard entry.type == .file else { continue }
            let path = entry.path
            guard isSafeMemberPath(path) else { continue }
            let format = SubtitleFormat(fileExtension: (path as NSString).pathExtension.lowercased())
            guard format.isTextSubtitle else { continue }
            if entry.compressedSize > 0, entry.uncompressedSize > entry.compressedSize * Limits.maxCompressionRatio {
                throw SubtitlePayloadError.tooLarge
            }
            total += entry.uncompressedSize
            guard total <= UInt64(Limits.totalDecompressedBytes) else { throw SubtitlePayloadError.tooLarge }
            guard entry.uncompressedSize <= UInt64(Limits.memberBytes) else { continue }
            let episodes = EpisodeNumberParser.parse(path).episodes
            members.append(ArchiveMember(entry: entry, name: path, format: format, episodes: episodes,
                                         language: languageTag(in: path)))
        }
        guard !members.isEmpty else { throw SubtitlePayloadError.noSubtitleMember }
        let narrowed = narrow(members, episode: episode, language: language)
        guard narrowed.count == 1, let chosen = narrowed.first else {
            return .needsMemberChoice(narrowed.map(\.summary))
        }
        let body = try read(chosen, from: archive)
        let format = SubtitleFormatSniffer.format(for: body, fileName: chosen.name)
        guard format.isTextSubtitle else { throw SubtitlePayloadError.unsupportedFormat }
        return .subtitle(data: body, format: format, memberName: chosen.name)
    }

    private struct ArchiveMember {
        let entry: Entry
        let name: String
        let format: SubtitleFormat
        let episodes: Set<Int>
        let language: SubtitleLanguage?

        var summary: MemberSummary {
            MemberSummary(name: name, format: format, episodes: episodes, language: language)
        }
    }

    /// Narrows by episode first, then by language. A member with no parsable episode is kept only when nothing
    /// names the requested episode. The result is sorted for stable display.
    private static func narrow(_ members: [ArchiveMember], episode: Int?, language: SubtitleLanguage?) -> [ArchiveMember] {
        var result = members
        if let episode {
            let exact = result.filter { $0.episodes.contains(episode) }
            result = exact.isEmpty ? result.filter { $0.episodes.isEmpty } : exact
        }
        if let language {
            let matched = result.filter { $0.language?.matches(language) == true }
            if !matched.isEmpty { result = matched }
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func read(_ member: ArchiveMember, from archive: Archive) throws -> Data {
        var buffer = Data()
        do {
            _ = try archive.extract(member.entry) { chunk in
                buffer.append(chunk)
                if buffer.count > Limits.memberBytes { throw SubtitlePayloadError.tooLarge }
            }
        } catch let error as SubtitlePayloadError {
            throw error
        } catch {
            throw SubtitlePayloadError.corruptArchive
        }
        return buffer
    }

    private static func isSafeMemberPath(_ path: String) -> Bool {
        if path.hasPrefix("/") || path.contains("\\") { return false }
        for component in path.split(separator: "/") {
            if component == ".." || component == "__MACOSX" || component.hasPrefix(".") { return false }
        }
        return true
    }

    /// Language from a member name's tokens, e.g. "[JPN]", ".ja.srt", "_eng". Only the Jimaku-observed tokens.
    private static func languageTag(in name: String) -> SubtitleLanguage? {
        let tokens = name.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        for token in tokens {
            switch token {
            case "ja", "jp", "jpn": return .japanese
            case "en", "eng": return .english
            case "chs", "zh", "chi", "cn": return SubtitleLanguage(code: "zh", script: "Hans")
            case "cht": return SubtitleLanguage(code: "zh", script: "Hant")
            default: continue
            }
        }
        return nil
    }

    // MARK: gzip

    private static func gunzip(_ data: Data, limit: Int) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, 15 + 16, zlibVersion(), Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw SubtitlePayloadError.corruptArchive
        }
        defer { inflateEnd(&stream) }
        let input = [UInt8](data)
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        try input.withUnsafeBufferPointer { inBuffer in
            stream.next_in = UnsafeMutablePointer(mutating: inBuffer.baseAddress)
            stream.avail_in = uInt(inBuffer.count)
            while true {
                let status: Int32 = chunk.withUnsafeMutableBufferPointer { outBuffer in
                    stream.next_out = outBuffer.baseAddress
                    stream.avail_out = uInt(outBuffer.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let produced = chunk.count - Int(stream.avail_out)
                output.append(contentsOf: chunk[0..<produced])
                if output.count > limit { throw SubtitlePayloadError.tooLarge }
                if status == Z_STREAM_END { return }
                if status != Z_OK || (stream.avail_in == 0 && stream.avail_out != 0) {
                    throw SubtitlePayloadError.corruptArchive
                }
            }
        }
        return output
    }
}

nonisolated enum SubtitlePayloadError: Error, Equatable, Sendable {
    case tooLarge
    case unsupportedArchive
    case unsupportedFormat
    case noSubtitleMember
    case corruptArchive
}
