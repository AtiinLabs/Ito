import Combine
import Foundation

/// The app's language: what the person chose, what *Automatic* resolves to, and the switch that applies a choice
/// right away.
///
/// A device-local app preference selects an explicit .lproj bundle for app-owned string lookups and a SwiftUI
/// locale. This does not change system UI or the language control in iOS Settings.
@MainActor
final class AppLanguageController: ObservableObject {
    /// The controller the app runs with. UI-test fixture builds keep their choice in memory.
    static let shared: AppLanguageController = {
        let store: any AppLanguageSelectionStoring
        #if DEBUG
        store = UITestLaunchConfiguration.current.isEnabled
            ? InMemoryAppLanguageSelectionStore()
            : UserDefaultsAppLanguageSelectionStore()
        #else
        store = UserDefaultsAppLanguageSelectionStore()
        #endif
        return AppLanguageController(
            store: store, progress: BundleTranslationProgressSource(), applyLanguage: AppLocalization.select
        )
    }()

    nonisolated static let helpTranslateURL = URL(string: "https://hosted.weblate.org/projects/ito/")!

    @Published private(set) var selection: AppLanguageSelection
    /// Changes whenever the screens should be rebuilt to show the new language. Content below the presenter uses it
    /// as its identity; anything cached in a `String` is stale until then.
    @Published private(set) var contentRevision = 0

    private let store: any AppLanguageSelectionStoring
    private let progress: TranslationProgress?
    private let localizations: [String]
    private var hasPendingRefresh = false
    private let applyLanguage: @MainActor (String) -> Void

    init(
        store: any AppLanguageSelectionStoring,
        progress: any TranslationProgressSource,
        localizations: [String] = Bundle.main.localizations,
        applyLanguage: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        var unique: [String] = []
        for code in localizations where code != "Base" && !unique.contains(code) {
            unique.append(code)
        }
        self.store = store
        self.progress = progress.load()
        self.localizations = unique
        self.applyLanguage = applyLanguage
        self.selection = Self.persistedSelection(explicit: store.explicitLanguages, in: unique)
        applyLanguage(effectiveLanguage.code)
    }

    /// The effective locale, for `.environment(\.locale, ...)`: the chosen language with the device's formats.
    var locale: Locale { AppLocalization.locale(for: effectiveLanguage.code) }

    /// The language shown: the selected one, or what *Automatic* resolves to.
    var effectiveLanguage: AppLanguage {
        switch selection {
        case .automatic: return resolvedAutomaticLanguage
        case .language(let code): return AppLanguage(code: code)
        }
    }

    /// The bundled language the device's own language list resolves to.
    var resolvedAutomaticLanguage: AppLanguage {
        AppLanguage(code: Self.resolve(store.deviceLanguages, in: localizations))
    }

    /// Every bundled language, ordered by its own name.
    var rows: [AppLanguageRow] {
        localizations
            .map { code in
                (row: AppLanguageRow(language: AppLanguage(code: code), share: progress?.share(for: code)),
                 name: AppLanguage(code: code).endonym)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map(\.row)
    }

    /// Applies a choice: stores it, redirects the app's string lookups, publishes the new selection and locale, and
    /// then rebuilds content now or leaves that to `flushPendingRefresh`. Choosing what is already chosen does
    /// nothing; a language the app doesn't bundle is ignored.
    func select(_ newSelection: AppLanguageSelection, refresh: AppLanguageRefreshTiming = .immediately) {
        if case .language(let code) = newSelection, !localizations.contains(code) { return }
        guard newSelection != selection else { return }

        let device = store.deviceLanguages
        let code: String
        switch newSelection {
        case .automatic:
            store.setExplicitLanguages(nil)
            code = Self.resolve(device, in: localizations)
        case .language(let chosen):
            store.setExplicitLanguages([chosen])
            code = chosen
        }
        applyLanguage(code)
        selection = newSelection

        switch refresh {
        case .immediately:
            hasPendingRefresh = false
            contentRevision += 1
        case .whenLeaving:
            hasPendingRefresh = true
        }
    }

    /// Rebuilds content if a `.whenLeaving` selection is waiting for it.
    func flushPendingRefresh() {
        guard hasPendingRefresh else { return }
        hasPendingRefresh = false
        contentRevision += 1
    }

    // MARK: - Resolution

    /// The bundled language `preferences` resolves to; English when nothing bundled matches.
    nonisolated static func resolve(_ preferences: [String], in localizations: [String]) -> String {
        for preference in preferences {
            guard let match = Bundle.preferredLocalizations(from: localizations, forPreferences: [preference]).first,
                  languageCode(preference) == languageCode(match) else { continue }
            let requestedScript = Locale(identifier: preference).scriptCode
            let bundledScript = Locale(identifier: match).scriptCode
            if let requestedScript, let bundledScript, requestedScript != bundledScript { continue }
            return match
        }
        return "en"
    }

    /// A persisted choice that this build cannot resolve to a bundled language becomes Automatic.
    private nonisolated static func persistedSelection(explicit: [String]?, in localizations: [String]) -> AppLanguageSelection {
        guard let explicit, !explicit.isEmpty,
              let match = Bundle.preferredLocalizations(from: localizations, forPreferences: explicit).first,
              explicit.contains(where: { languageCode($0) == languageCode(match) })
        else { return .automatic }
        return .language(match)
    }

    /// The language part of a tag: `zh` for `zh-Hans-CN`.
    private nonisolated static func languageCode(_ tag: String) -> String {
        tag.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map { $0.lowercased() } ?? tag.lowercased()
    }
}
