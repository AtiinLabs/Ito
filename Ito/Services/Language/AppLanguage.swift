import Foundation

/// What the person chose in the language list.
nonisolated enum AppLanguageSelection: Hashable, Sendable {
    /// Follows the device's language.
    case automatic
    /// One bundled localization, by its bundle identifier (`"zh-Hans"`).
    case language(String)
}

/// One localization the app bundles.
nonisolated struct AppLanguage: Hashable, Identifiable, Sendable {
    /// The bundle localization identifier, such as `"en"` or `"zh-Hans"`.
    let code: String

    var id: String { code }

    /// The language's own name, capitalized the way that language writes it (`"简体中文"`, `"Bahasa Indonesia"`).
    var endonym: String {
        let locale = Locale(identifier: code)
        return Self.capitalizingFirst(locale.localizedString(forIdentifier: code) ?? code, in: locale)
    }

    /// The language's name in the language of the interface (`"Chinese, Simplified"`).
    func localizedName(in locale: Locale) -> String {
        Self.capitalizingFirst(locale.localizedString(forIdentifier: code) ?? code, in: locale)
    }

    private static func capitalizingFirst(_ name: String, in locale: Locale) -> String {
        String(name.prefix(1)).uppercased(with: locale) + name.dropFirst()
    }
}

/// How much of the app's text a language has translated.
nonisolated struct TranslationShare: Equatable, Sendable {
    let translated: Int
    let total: Int

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, max(0, Double(translated) / Double(total)))
    }

    var isComplete: Bool { total > 0 && translated >= total }

    /// Some text is translated, but under 1% of it: a percentage would read "0%" or overstate the work.
    var isUnderOnePercent: Bool { translated > 0 && fraction < 0.01 }
}

/// A language list row: the language and its translated share, which is nil when the progress isn't available.
struct AppLanguageRow: Identifiable, Equatable {
    let language: AppLanguage
    let share: TranslationShare?

    var id: String { language.code }
}

/// When the content below the language list is rebuilt in the new language.
enum AppLanguageRefreshTiming {
    /// Now: the screen showing the list is the one that has to change.
    case immediately
    /// When the person leaves the list (`flushPendingRefresh`): rebuilding now would tear down the screen they are on.
    case whenLeaving
}
