import Foundation

/// One immutable lookup context. Capture this once when a background operation needs bundle and locale together.
nonisolated struct AppLocalizationSnapshot: Sendable {
    let code: String
    let bundle: Bundle
    let locale: Locale
}

/// Explicit public-API localization context. Nothing mutates Bundle.main or any system language preference.
nonisolated enum AppLocalization {
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var value = AppLocalizationSnapshot(
            code: Bundle.main.preferredLocalizations.first ?? "en",
            bundle: .main,
            locale: .current
        )

        func read() -> AppLocalizationSnapshot {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func write(_ snapshot: AppLocalizationSnapshot) {
            lock.lock()
            defer { lock.unlock() }
            value = snapshot
        }
    }

    private static let state = State()

    /// Ordinary String(localized:) call sites retain compiler extraction with explicit bundle and locale arguments.
    static var bundle: Bundle { state.read().bundle }
    static var locale: Locale { state.read().locale }
    static func snapshot() -> AppLocalizationSnapshot { state.read() }

    /// Builds a standalone context without changing process-wide state (also useful for previews and tests).
    static func context(for code: String, in resources: Bundle = .main) -> AppLocalizationSnapshot {
        let directory = resources.path(forResource: code, ofType: "lproj")
        let bundle = directory.flatMap { Bundle(path: $0) } ?? resources
        return AppLocalizationSnapshot(code: code, bundle: bundle, locale: Locale(identifier: code))
    }

    /// The controller publishes both lookup inputs at once, before notifying views about the selection.
    static func select(code: String) {
        state.write(context(for: code))
    }
}
