import Foundation

/// A subtitle language as a normalized BCP-47-like code. Matching is conservative: a script mismatch
/// (zh-Hans vs zh-Hant) never counts as the same language.
nonisolated struct SubtitleLanguage: Hashable, Sendable {
    /// Lowercased primary language subtag, e.g. "ja", "en", "zh".
    let code: String
    /// Script subtag in Title case, e.g. "Hans" or "Hant", when known.
    let script: String?
    /// Region subtag, uppercased, e.g. "US", when known.
    let region: String?

    init(code: String, script: String? = nil, region: String? = nil) {
        self.code = code.lowercased()
        self.script = script.map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
        self.region = region?.uppercased()
    }

    /// Parses a tag such as "ja", "pt-BR", "zh-Hans" or "zh_Hant_TW". Returns nil for malformed tags.
    init?(tag: String) {
        let parts = tag.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
        guard let primary = parts.first,
              (2...3).contains(primary.count),
              primary.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            return nil
        }
        var script: String?
        var region: String?
        for part in parts.dropFirst() {
            if part.count == 4, part.allSatisfy({ $0.isASCII && $0.isLetter }) {
                script = part
            } else if (part.count == 2 && part.allSatisfy({ $0.isASCII && $0.isLetter }))
                || (part.count == 3 && part.allSatisfy(\.isNumber)) {
                region = part
            } else {
                return nil
            }
        }
        self.init(code: primary, script: script, region: region)
    }

    /// Whether `other` denotes the same language for selection purposes. An unknown script on either side
    /// matches; two different known scripts never match.
    func matches(_ other: SubtitleLanguage) -> Bool {
        guard code == other.code else { return false }
        if let script, let otherScript = other.script, script != otherScript { return false }
        return true
    }

    static let japanese = SubtitleLanguage(code: "ja")
    static let english = SubtitleLanguage(code: "en")
}
