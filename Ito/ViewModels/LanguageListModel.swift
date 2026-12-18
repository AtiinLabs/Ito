import Foundation

/// What the language list shows, derived from the controller's rows and selection.
///
/// A pure value: formatting and selection state live here so `LanguageListView` stays a thin renderer and the
/// rules (Automatic first, every language listed, share wording) are testable without a view.
struct LanguageListModel: Equatable {
    /// How much of the app a language translates, in the wording the list uses.
    enum ShareLabel: Equatable {
        case complete
        /// More than nothing, less than 1%. A rounded percentage would read as 0% or 1%, both wrong.
        case underOnePercent
        /// A whole percentage from 0 to 99. A share that is not complete never reads as 100%.
        case percent(Int)
    }

    struct Share: Equatable {
        /// 0...1, for the bar.
        let fraction: Double
        let label: ShareLabel
        /// The visible label ("Complete", "54%", "Less than 1%").
        let text: String
        /// What VoiceOver reads for the label, since a bare "54%" does not say what it measures.
        let accessibilityText: String
    }

    struct Row: Identifiable, Equatable {
        /// `"automatic"` for the Automatic row, otherwise the bundle localization id (`"zh-Hans"`).
        let id: String
        /// What choosing this row selects.
        let selection: AppLanguageSelection
        /// A language's own name for itself, or "Automatic".
        let title: String
        let subtitle: String?
        /// Nil when no share applies: the Automatic row, or no translation statistics in this build.
        let share: Share?
        let isSelected: Bool
    }

    static let automaticRowID = "automatic"

    /// The Automatic row first, then every language in the order given.
    let rows: [Row]

    /// - Parameters:
    ///   - rows: every bundled language, already ordered by the controller.
    ///   - selection: the language the person chose, or Automatic.
    ///   - resolvedAutomatic: the language Automatic resolves to on this device.
    ///   - locale: the locale of the interface, which names languages and formats percentages.
    init(rows languageRows: [AppLanguageRow], selection: AppLanguageSelection, resolvedAutomatic: AppLanguage, locale: Locale) {
        let automatic = Row(
            id: Self.automaticRowID,
            selection: .automatic,
            title: String(localized: "Automatic", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Title of the language list row that follows the device's language"),
            subtitle: String(
                localized: "Follows your iPhone · \(resolvedAutomatic.endonym)",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Subtitle of the Automatic language row. The argument is the name of the language the device's language resolves to, in that language."
            ),
            share: nil,
            isSelected: selection == .automatic
        )
        let languages = languageRows.map { row in
            Row(
                id: row.id,
                selection: .language(row.language.code),
                title: row.language.endonym,
                subtitle: Self.subtitle(for: row.language, locale: locale),
                share: row.share.map { Self.share($0, locale: locale) },
                isSelected: selection == .language(row.language.code)
            )
        }
        rows = [automatic] + languages
    }

    /// What the Settings row shows beside "Language": "Automatic", or the chosen language's own name.
    static func summary(selection: AppLanguageSelection, effective: AppLanguage) -> String {
        switch selection {
        case .automatic:
            return String(localized: "Automatic", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Title of the language list row that follows the device's language")
        case .language:
            return effective.endonym
        }
    }

    /// Ito's strings are written in English, so English is the source rather than a translation of itself.
    private static let sourceLanguageCode = "en"

    private static func subtitle(for language: AppLanguage, locale: Locale) -> String? {
        if language.code == sourceLanguageCode {
            return String(localized: "Source language", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle of the English row in the language list: Ito's text is written in English, which the other languages translate")
        }
        let name = language.localizedName(in: locale)
        // A language shown in its own language would repeat its title.
        return name == language.endonym ? nil : name
    }

    private static func share(_ share: TranslationShare, locale: Locale) -> Share {
        if share.isComplete {
            return Share(
                fraction: 1,
                label: .complete,
                text: String(localized: "Complete", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Label beside a language's progress bar: every string is translated"),
                accessibilityText: String(localized: "Fully translated", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver label for a language whose strings are all translated")
            )
        }
        if share.isUnderOnePercent {
            return Share(
                fraction: share.fraction,
                label: .underOnePercent,
                text: String(localized: "Less than 1%", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Label beside a language's progress bar: only a handful of strings are translated"),
                accessibilityText: String(localized: "Less than 1% translated", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver label for a language with only a handful of strings translated")
            )
        }
        let percent = min(99, Int((share.fraction * 100).rounded()))
        let text = percentText(percent, locale: locale)
        return Share(
            fraction: share.fraction,
            label: .percent(percent),
            text: text,
            accessibilityText: String(
                localized: "\(text) translated",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "VoiceOver label for a language's progress. The argument is a percentage such as 54%."
            )
        )
    }

    private static func percentText(_ percent: Int, locale: Locale) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .percent
        formatter.locale = locale
        formatter.maximumFractionDigits = 0
        return formatter.string(from: NSNumber(value: Double(percent) / 100)) ?? "\(percent)%"
    }
}
