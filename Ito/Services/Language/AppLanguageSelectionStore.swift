import Foundation

/// A device-local app preference, independent of iOS Settings' per-app language control and excluded from backups.
protocol AppLanguageSelectionStoring: AnyObject {
    var explicitLanguages: [String]? { get }
    var deviceLanguages: [String] { get }
    func setExplicitLanguages(_ languages: [String]?)
}

final class UserDefaultsAppLanguageSelectionStore: AppLanguageSelectionStoring {
    nonisolated static let key = "appLanguageOverride"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var explicitLanguages: [String]? { defaults.stringArray(forKey: Self.key) }
    var deviceLanguages: [String] { Locale.preferredLanguages }

    func setExplicitLanguages(_ languages: [String]?) {
        if let languages {
            defaults.set(languages, forKey: Self.key)
        } else {
            defaults.removeObject(forKey: Self.key)
        }
    }
}

/// UI-test fixtures and unit tests never write a real defaults domain.
final class InMemoryAppLanguageSelectionStore: AppLanguageSelectionStoring {
    private(set) var explicitLanguages: [String]?
    var deviceLanguages: [String]

    init(explicitLanguages: [String]? = nil, deviceLanguages: [String] = Locale.preferredLanguages) {
        self.explicitLanguages = explicitLanguages
        self.deviceLanguages = deviceLanguages
    }

    func setExplicitLanguages(_ languages: [String]?) {
        explicitLanguages = languages
    }
}
