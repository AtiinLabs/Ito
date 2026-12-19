import Foundation

/// How much of the app each bundled language has translated, as the build measured it
/// (`localization.py install` writes `TranslationProgress.json` into the app).
nonisolated struct TranslationProgress: Equatable, Sendable {
    let sourceLanguage: String
    /// The number of translatable entries in the source language.
    let total: Int
    /// Entries with a usable translation, by language. The source language is not listed.
    let translated: [String: Int]

    /// `code`'s share, or nil when the file says nothing about it. The source language is complete by definition.
    func share(for code: String) -> TranslationShare? {
        if code == sourceLanguage {
            return TranslationShare(translated: total, total: total)
        }
        guard let count = translated[code] else { return nil }
        return TranslationShare(translated: min(count, total), total: total)
    }

    /// Reads the file's JSON. Anything unreadable, or a total that can't be divided by, is nil rather than a guess.
    static func decode(_ data: Data) -> TranslationProgress? {
        guard let file = try? JSONDecoder().decode(File.self, from: data),
              let total = file.total, total > 0,
              let source = file.sourceLanguage, !source.isEmpty
        else { return nil }
        var translated: [String: Int] = [:]
        for (code, entry) in file.languages ?? [:] {
            guard let count = entry.translated, count >= 0 else { continue }
            translated[code] = count
        }
        return TranslationProgress(sourceLanguage: source, total: total, translated: translated)
    }

    private nonisolated struct File: Decodable {
        let sourceLanguage: String?
        let total: Int?
        let languages: [String: Entry]?

        nonisolated struct Entry: Decodable {
            let translated: Int?
        }
    }
}

nonisolated protocol TranslationProgressSource: Sendable {
    /// The progress, or nil when it isn't available. The language list then shows every language without a share.
    func load() -> TranslationProgress?
}

/// Reads `TranslationProgress.json` from a bundle's resources.
nonisolated struct BundleTranslationProgressSource: TranslationProgressSource {
    static let resourceName = "TranslationProgress"

    private let bundle: Bundle

    init(bundle: Bundle = .main) {
        self.bundle = bundle
    }

    func load() -> TranslationProgress? {
        guard let url = bundle.url(forResource: Self.resourceName, withExtension: "json"),
              let data = try? Data(contentsOf: url)
        else { return nil }
        return TranslationProgress.decode(data)
    }
}

/// A fixed answer, for tests and previews.
nonisolated struct StaticTranslationProgressSource: TranslationProgressSource {
    let progress: TranslationProgress?

    func load() -> TranslationProgress? { progress }
}
