import Combine
import Foundation

/// Cache seam for downloaded subtitle files. `SubtitleFileCache` conforms.
protocol SubtitleCacheStoring: Sendable {
    func totalBytes() async throws -> Int
    func clear() async throws
}

extension SubtitleFileCache: SubtitleCacheStoring {}

extension SubtitleAutoFindModePreference {
    /// Localized mode name for Player settings.
    var settingsTitle: String {
        switch self {
        case .off:
            return String(localized: "Off", comment: "Auto-find subtitles mode: never search automatically")
        case .whenSourceHasNone:
            return String(localized: "When Source Has None", comment: "Auto-find subtitles mode: search only when the video has no subtitle track")
        case .always:
            return String(localized: "Always", comment: "Auto-find subtitles mode: search for every video")
        }
    }
}

/// Player settings state. Values come from `AppSettingsStore` and are written back through it.
@MainActor
final class PlayerSettingsViewModel: ObservableObject {
    @Published private(set) var jimakuConnected = false
    @Published private(set) var subdlConnected = false
    @Published private(set) var openSubtitlesSignedIn = false
    @Published private(set) var languages: [SubtitleLanguage] = []
    @Published private(set) var autoFindMode: SubtitleAutoFindModePreference = .always
    @Published private(set) var allowTitleMatching = false
    @Published private(set) var preferHearingImpaired = false
    @Published private(set) var cacheBytes: Int?
    @Published private(set) var failureMessage: String?

    private let settingsStore: AppSettingsStore
    private let keys: any SubtitleProviderKeyStoring
    private let credentials: any OpenSubtitlesCredentialStoring
    private let cache: (any SubtitleCacheStoring)?
    private var cancellables = Set<AnyCancellable>()

    /// `cache` is nil when the cache directory cannot be opened; the cache row then shows as unavailable.
    init(
        settingsStore: AppSettingsStore,
        keys: any SubtitleProviderKeyStoring,
        cache: (any SubtitleCacheStoring)?,
        credentials: any OpenSubtitlesCredentialStoring
    ) {
        self.settingsStore = settingsStore
        self.keys = keys
        self.credentials = credentials
        self.cache = cache

        settingsStore.$subtitleSearchLanguages
            .sink { [weak self] in self?.languages = Self.decodeLanguages($0) }
            .store(in: &cancellables)
        settingsStore.$subtitleAutoFindMode
            .sink { [weak self] in self?.autoFindMode = SubtitleAutoFindModePreference(rawValue: $0) ?? .always }
            .store(in: &cancellables)
        settingsStore.$subtitleAllowTitleMatching
            .sink { [weak self] in self?.allowTitleMatching = $0 }
            .store(in: &cancellables)
        settingsStore.$subtitlePreferSDH
            .sink { [weak self] in self?.preferHearingImpaired = $0 }
            .store(in: &cancellables)
    }

    var languagesSummary: String {
        guard !languages.isEmpty else {
            return String(localized: "Automatic", comment: "Subtitle language summary when no preferred languages are chosen")
        }
        return ListFormatter.localizedString(byJoining: languages.map { SubtitleLanguagePicker.displayName(for: $0) })
    }

    var autoFindSummary: String {
        autoFindMode.settingsTitle
    }

    var openSubtitlesSummary: String {
        guard OpenSubtitlesAppKey.current != nil else {
            return String(localized: "Not Set Up", comment: "OpenSubtitles row value when this build has no OpenSubtitles API key")
        }
        return openSubtitlesSignedIn
            ? String(localized: "Built In · Signed In", comment: "OpenSubtitles row value when the built-in account is saved")
            : String(localized: "Built In · Sign In", comment: "OpenSubtitles row value when no built-in account is saved")
    }

    var cacheSummary: String {
        guard cache != nil else {
            return String(localized: "Unavailable", comment: "Subtitle cache size when the cache folder cannot be opened")
        }
        guard let cacheBytes else { return "" }
        return ByteCountFormatter.string(fromByteCount: Int64(cacheBytes), countStyle: .file)
    }

    func refresh() async {
        do {
            jimakuConnected = try await keys.key(for: .jimaku) != nil
            subdlConnected = try await keys.key(for: .subdl) != nil
            let username = try await credentials.accountSecret(.openSubtitlesUsername)
            let password = try await credentials.accountSecret(.openSubtitlesPassword)
            openSubtitlesSignedIn = username != nil && password != nil
        } catch {
            failureMessage = String(
                localized: "Subtitle keys couldn't be read from the Keychain.",
                comment: "Error shown when subtitle provider keys cannot be read from the Keychain"
            )
        }
        await refreshCacheBytes()
    }

    func dismissFailure() {
        failureMessage = nil
    }

    func setLanguages(_ newValue: [SubtitleLanguage]) {
        let tags = newValue.map(Self.tag(for:))
        guard let data = try? JSONEncoder().encode(tags), let json = String(data: data, encoding: .utf8) else {
            failureMessage = Self.saveFailedMessage
            return
        }
        save(json, for: AppPreferenceCatalog.subtitleSearchLanguages)
    }

    func setAutoFindMode(_ mode: SubtitleAutoFindModePreference) {
        save(mode.rawValue, for: AppPreferenceCatalog.subtitleAutoFindMode)
    }

    func setAllowTitleMatching(_ value: Bool) {
        save(value, for: AppPreferenceCatalog.subtitleAllowTitleMatching)
    }

    func setPreferHearingImpaired(_ value: Bool) {
        save(value, for: AppPreferenceCatalog.subtitlePreferSDH)
    }

    func clearCache() async {
        guard let cache else { return }
        do {
            try await cache.clear()
            failureMessage = nil
        } catch {
            failureMessage = String(
                localized: "Couldn't clear the subtitle cache.",
                comment: "Error shown when the downloaded subtitle cache cannot be cleared"
            )
        }
        await refreshCacheBytes()
    }

    private static var saveFailedMessage: String {
        String(localized: "Couldn't save this setting. Try again.", comment: "Error shown when a subtitle setting cannot be saved")
    }

    private func save<Value: Codable & Sendable>(_ value: Value, for key: AppPreferenceKey<Value>) {
        Task {
            do {
                try await settingsStore.set(value, for: key)
                failureMessage = nil
            } catch {
                failureMessage = Self.saveFailedMessage
            }
        }
    }

    private func refreshCacheBytes() async {
        guard let cache else {
            cacheBytes = nil
            return
        }
        do {
            cacheBytes = try await cache.totalBytes()
        } catch {
            cacheBytes = nil
            failureMessage = String(
                localized: "Couldn't measure the subtitle cache.",
                comment: "Error shown when the downloaded subtitle cache size cannot be read"
            )
        }
    }

    private static func decodeLanguages(_ json: String) -> [SubtitleLanguage] {
        guard let data = json.data(using: .utf8),
              let tags = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return tags.compactMap(SubtitleLanguage.init(tag:))
    }

    private static func tag(for language: SubtitleLanguage) -> String {
        [language.code, language.script, language.region].compactMap { $0 }.joined(separator: "-")
    }
}
