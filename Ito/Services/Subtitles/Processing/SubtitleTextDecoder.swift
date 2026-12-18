import Foundation

/// Turns subtitle bytes into normalized text. Order: BOM, strict UTF-8, then legacy encodings suggested by the
/// language. Lossy conversions are never accepted.
nonisolated enum SubtitleTextDecoder {
    static func decode(_ data: Data, language: SubtitleLanguage?) throws -> String {
        normalize(try decodeRaw(data, language: language))
    }

    private static func decodeRaw(_ data: Data, language: SubtitleLanguage?) throws -> String {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            if let text = String(data: data.dropFirst(3), encoding: .utf8) { return text }
            throw SubtitleTextDecodingError.undecodable
        }
        if data.starts(with: [0xFF, 0xFE]) {
            return try decodeUTF16(data.dropFirst(2), bigEndian: false)
        }
        if data.starts(with: [0xFE, 0xFF]) {
            return try decodeUTF16(data.dropFirst(2), bigEndian: true)
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        for encoding in legacyEncodings(for: language) {
            if let text = String(data: data, encoding: encoding) { return text }
        }
        throw SubtitleTextDecodingError.undecodable
    }

    /// Strict UTF-16: an odd byte count or an unpaired surrogate is undecodable, never replaced.
    private static func decodeUTF16(_ bytes: Data, bigEndian: Bool) throws -> String {
        guard bytes.count.isMultiple(of: 2) else { throw SubtitleTextDecodingError.undecodable }
        var units: [UInt16] = []
        units.reserveCapacity(bytes.count / 2)
        for index in stride(from: bytes.startIndex, to: bytes.endIndex, by: 2) {
            let first = UInt16(bytes[index])
            let second = UInt16(bytes[index + 1])
            units.append(bigEndian ? (first << 8) | second : (second << 8) | first)
        }
        var scalars = String.UnicodeScalarView()
        var decoder = Unicode.UTF16()
        var iterator = units.makeIterator()
        while true {
            switch decoder.decode(&iterator) {
            case let .scalarValue(scalar): scalars.append(scalar)
            case .emptyInput: return String(scalars)
            case .error: throw SubtitleTextDecodingError.undecodable
            }
        }
    }

    /// Strips a leading BOM and NULs, and converts CRLF and CR to LF.
    private static func normalize(_ text: String) -> String {
        var result = text
        if result.hasPrefix("\u{FEFF}") { result.removeFirst() }
        return result
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    /// String encoding for a Windows code page number (for example 1252 or 936). Returns an encoding that
    /// `String(data:encoding:)` rejects when the platform does not support the code page.
    private static func codePage(_ number: UInt32) -> String.Encoding {
        let cfEncoding = CFStringConvertWindowsCodepageToEncoding(number)
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
    }

    /// Legacy encodings to try, most likely first for the language. Unknown language: Windows-1252.
    private static func legacyEncodings(for language: SubtitleLanguage?) -> [String.Encoding] {
        switch language?.code {
        case "ja":
            return [.shiftJIS, .japaneseEUC, .iso2022JP]
        case "zh":
            if language?.script == "Hant" {
                return [codePage(950), codePage(54936)]
            }
            return [codePage(54936), codePage(950)]
        case "ko":
            return [codePage(949)]
        case "ru", "uk", "bg":
            return [codePage(1251), codePage(20866)]
        case "ar":
            return [codePage(1256)]
        case "he":
            return [codePage(1255)]
        case "el":
            return [codePage(1253)]
        case "tr":
            return [codePage(1254)]
        case "pl", "cs", "sk", "hu", "ro", "hr", "sl":
            return [codePage(1250)]
        default:
            return [codePage(1252)]
        }
    }
}

nonisolated enum SubtitleTextDecodingError: Error, Equatable, Sendable {
    case undecodable
}
