import Foundation

/// Extracts episode numbers from release or subtitle file names. Pure and deterministic; a name without a
/// parsable number yields an empty result, which callers must treat as unknown, never as exact.
nonisolated enum EpisodeNumberParser {
    struct Result: Equatable, Sendable {
        /// Episode numbers named by the text. A batch range such as "01-12" expands to every number in it.
        let episodes: Set<Int>
        /// Season named explicitly by an "S01E05" or "1x05" token.
        let season: Int?

        static let unknown = Result(episodes: [], season: nil)
    }

    /// Ranges wider than this are treated as noise rather than a batch.
    private static let maxRangeWidth = 300

    private static let noisePatterns = [
        #"(?i)\b(?:x26[45]|h\.?26[45]|hevc|10bit|8bit|aac2\.0|flac2\.0|ddp5\.1)\b"#,
        #"(?i)\b(?:480|576|720|1080|2160)p\b"#,
        #"\b(?:19|20)\d{2}\b"#
    ]

    /// Compiled once. A pattern that fails to compile disables parsing (every name reads as unknown) instead of
    /// crashing; the patterns are constants, so this path is not expected to run.
    private static let patterns: Patterns? = Patterns.compile()

    /// Parses episode numbers from `text`, a file or release name.
    static func parse(_ text: String) -> Result {
        guard let patterns else { return .unknown }
        let cleaned = stripNoise(text, with: patterns.noise)
        let full = NSRange(cleaned.startIndex..., in: cleaned)
        var season: Int?
        if let match = patterns.seasonEpisode.firstMatch(in: cleaned, range: full)
            ?? patterns.altSeasonEpisode.firstMatch(in: cleaned, range: full) {
            season = number(in: cleaned, match, group: 1)
            if let episode = number(in: cleaned, match, group: 2) {
                return Result(episodes: [episode], season: season)
            }
        }
        if let range = rangeMatch(in: cleaned, range: full, regex: patterns.range) {
            return Result(episodes: range, season: season)
        }
        for regex in [patterns.episodeMarker, patterns.japaneseEpisode, patterns.hash] {
            if let episode = lastNumber(regex, in: cleaned, range: full) {
                return Result(episodes: [episode], season: season)
            }
        }
        if let episode = lastNumber(patterns.bareNumber, in: cleaned, range: full) {
            return Result(episodes: [episode], season: season)
        }
        return Result(episodes: [], season: season)
    }

    private static func stripNoise(_ text: String, with regexes: [NSRegularExpression]) -> String {
        var result = text
        for regex in regexes {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: " ")
        }
        return result
    }

    private static func number(in text: String, _ match: NSTextCheckingResult, group: Int) -> Int? {
        let nsRange = match.range(at: group)
        guard nsRange.location != NSNotFound, let range = Range(nsRange, in: text) else { return nil }
        return Int(text[range])
    }

    private static func rangeMatch(in text: String, range: NSRange, regex: NSRegularExpression) -> Set<Int>? {
        guard let match = regex.firstMatch(in: text, range: range),
              let lower = number(in: text, match, group: 1),
              let upper = number(in: text, match, group: 2),
              lower <= upper, upper - lower <= maxRangeWidth else {
            return nil
        }
        return Set(lower...upper)
    }

    private static func lastNumber(_ regex: NSRegularExpression, in text: String, range: NSRange) -> Int? {
        var last: Int?
        regex.enumerateMatches(in: text, range: range) { match, _, _ in
            guard let match else { return }
            for group in 1..<match.numberOfRanges {
                if let value = number(in: text, match, group: group) {
                    last = value
                    return
                }
            }
        }
        return last
    }

    private struct Patterns {
        let noise: [NSRegularExpression]
        let seasonEpisode: NSRegularExpression
        let altSeasonEpisode: NSRegularExpression
        let range: NSRegularExpression
        let episodeMarker: NSRegularExpression
        let japaneseEpisode: NSRegularExpression
        let hash: NSRegularExpression
        let bareNumber: NSRegularExpression

        static func compile() -> Patterns? {
            do {
                return try Patterns(
                    noise: noisePatterns.map { try NSRegularExpression(pattern: $0) },
                    seasonEpisode: NSRegularExpression(pattern: #"(?i)\bS(\d{1,2})\s?E(\d{1,3})(?!\d)"#),
                    altSeasonEpisode: NSRegularExpression(pattern: #"(?<!\d)(\d{1,2})x(\d{1,3})(?!\d)"#),
                    range: NSRegularExpression(pattern: #"(?<!\d)(\d{1,3})\s*[-~～]\s*(\d{1,3})(?!\d)"#),
                    episodeMarker: NSRegularExpression(pattern: #"(?i)\bE(?:p\.?)?\s?(\d{1,3})(?:v\d+)?(?!\d)"#),
                    japaneseEpisode: NSRegularExpression(
                        pattern: #"(?:第\s*(\d{1,3})\s*[話话集]|(?<!\d)(\d{1,3})\s*[話话集])"#
                    ),
                    hash: NSRegularExpression(pattern: #"#\s?(\d{1,3})(?!\d)"#),
                    bareNumber: NSRegularExpression(
                        pattern: #"(?<=^|[\s_\-\[\(])(\d{1,3})(?:v\d+)?(?=$|[\s_\]\[\)\.])"#
                    )
                )
            } catch {
                return nil
            }
        }
    }
}
