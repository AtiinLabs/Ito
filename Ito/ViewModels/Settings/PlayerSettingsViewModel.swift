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
            return String(localized: "Off", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Auto-find subtitles mode: never search automatically")
        case .whenSourceHasNone:
            return String(
                localized: "Only When the Video Has No Subtitles",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Auto-find subtitles mode: search only when the video has no subtitle track"
            )
        case .always:
            return String(localized: "Always", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Auto-find subtitles mode: search for every video")
        }
    }

    /// One-line explanation shown under the mode name.
    var settingsDescription: String {
        switch self {
        case .off:
            return String(
                localized: "Ito searches only when you ask it to.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Auto-find subtitles mode description: no automatic search"
            )
        case .whenSourceHasNone:
            return String(
                localized: "Searches only when the video has no subtitle track.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Auto-find subtitles mode description: search when the video has no subtitles"
            )
        case .always:
            return String(
                localized: "Uses found subtitles when the video's own subtitles aren't in your first language.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Auto-find subtitles mode description: search for every video when its subtitles don't match the first language"
            )
        }
    }
}

/// Player settings state. Values come from `AppSettingsStore` and are written back through it.
@MainActor
final class PlayerSettingsViewModel: ObservableObject {
    @Published private(set) var jimakuConnected = false
    @Published private(set) var subdlConnected = false
    @Published private(set) var openSubtitlesSignedIn = false
    @Published private(set) var appearance: VideoSubtitleAppearance
    @Published private(set) var languages: [SubtitleLanguage] = []
    @Published private(set) var autoFindMode: SubtitleAutoFindModePreference = .always
    @Published private(set) var allowTitleMatching = false
    @Published private(set) var preferHearingImpaired = false
    @Published private(set) var useQuotaAutomatically = false
    @Published private(set) var autoplayNextEpisode = true
    @Published private(set) var disabledProviders: Set<SubtitleProviderID> = []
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
        // Appearance is read once and not observed: the appearance editor writes on every drag tick,
        // and re-publishing the store value mid-drag would fight the slider.
        appearance = VideoSubtitleAppearance(rawValue: settingsStore.videoSubtitleAppearance)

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
        settingsStore.$subtitleUseQuotaAutomatically
            .sink { [weak self] in self?.useQuotaAutomatically = $0 }
            .store(in: &cancellables)
        settingsStore.$autoplayNextEpisode
            .sink { [weak self] in self?.autoplayNextEpisode = $0 }
            .store(in: &cancellables)
        settingsStore.$subtitleProviderEnabled
            .sink { [weak self] in self?.disabledProviders = SubtitleFinderPreferences.disabledProviders(fromJSON: $0) }
            .store(in: &cancellables)
    }

    /// Providers listed in Settings. The OpenSubtitles.com row exists only when this build has its app key.
    var visibleProviders: [SubtitleProviderID] {
        SubtitleProviderID.allCases.filter { provider in
            provider != .opensubtitles || OpenSubtitlesAppKey.current != nil
        }
    }

    func isProviderEnabled(_ provider: SubtitleProviderID) -> Bool {
        !disabledProviders.contains(provider)
    }

    func providerStatus(for provider: SubtitleProviderID) -> String {
        switch provider {
        case .openSubtitlesStremio:
            return String(localized: "Built In", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle provider status: built-in provider that needs no setup")
        case .opensubtitles:
            return openSubtitlesSignedIn
                ? String(localized: "Built In · Signed In", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "OpenSubtitles.com status when the account is saved")
                : String(localized: "Sign In", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "OpenSubtitles.com status when no account is saved")
        case .jimaku:
            return jimakuConnected
                ? String(localized: "Key Saved", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle provider status when an optional API key is saved")
                : String(localized: "Add Key", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle provider status when no optional API key is saved")
        case .subdl:
            return subdlConnected
                ? String(localized: "Key Saved", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle provider status when an optional API key is saved")
                : String(localized: "Add Key", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle provider status when no optional API key is saved")
        }
    }

    var languagesSummary: String {
        if !languages.isEmpty {
            return ListFormatter.localizedString(byJoining: languages.map { SubtitleLanguagePicker.displayName(for: $0) })
        }
        let defaults = SubtitleFinderPreferences.defaultLanguages()
        guard !defaults.isEmpty else {
            return String(localized: "Automatic", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle language summary when no languages can be chosen automatically")
        }
        let names = ListFormatter.localizedString(byJoining: defaults.map { SubtitleLanguagePicker.displayName(for: $0) })
        return String(
            localized: "Automatic (\(names))",
            bundle: AppLocalization.bundle,
            locale: AppLocalization.locale,
            comment: "Subtitle language summary when none are chosen; names are the languages Ito uses by default"
        )
    }

    var autoFindSummary: String {
        autoFindMode.settingsTitle
    }

    var cacheSummary: String {
        guard cache != nil else {
            return String(localized: "Unavailable", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle cache size when the cache folder cannot be opened")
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
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Error shown when subtitle provider keys cannot be read from the Keychain"
            )
        }
        await refreshCacheBytes()
    }

    func dismissFailure() {
        failureMessage = nil
    }

    func setAppearance(_ newValue: VideoSubtitleAppearance) {
        appearance = newValue
        save(newValue.rawValue, for: AppPreferenceCatalog.videoSubtitleAppearance)
    }

    func setLanguages(_ newValue: [SubtitleLanguage]) {
        let tags = newValue.map(SubtitleLanguagePicker.tag(for:))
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

    func setUseQuotaAutomatically(_ value: Bool) {
        save(value, for: AppPreferenceCatalog.subtitleUseQuotaAutomatically)
    }

    func setAutoplayNextEpisode(_ value: Bool) {
        save(value, for: AppPreferenceCatalog.autoplayNextEpisode)
    }

    func setProviderEnabled(_ provider: SubtitleProviderID, _ enabled: Bool) {
        var disabled = disabledProviders
        if enabled {
            disabled.remove(provider)
        } else {
            disabled.insert(provider)
        }
        save(SubtitleFinderPreferences.providerEnabledJSON(disabled: disabled), for: AppPreferenceCatalog.subtitleProviderEnabled)
    }

    func clearCache() async {
        guard let cache else { return }
        do {
            try await cache.clear()
            failureMessage = nil
        } catch {
            failureMessage = String(
                localized: "Couldn't clear the subtitle cache.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Error shown when the downloaded subtitle cache cannot be cleared"
            )
        }
        await refreshCacheBytes()
    }

    private static var saveFailedMessage: String {
        String(localized: "Couldn't save this setting. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Error shown when a subtitle setting cannot be saved")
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
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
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
}
