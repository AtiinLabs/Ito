import CoreFoundation
import Foundation

nonisolated public struct AppPreferenceKey<Value: Codable & Sendable>: Sendable {
    public let name: String
    public let defaultValue: Value
    private let validator: @Sendable (Value) -> Bool

    nonisolated public init(name: String, defaultValue: Value, validator: @escaping @Sendable (Value) -> Bool) {
        self.name = name
        self.defaultValue = defaultValue
        self.validator = validator
    }

    nonisolated public func isValid(_ value: Value) -> Bool {
        validator(value)
    }
}

nonisolated public enum AppThemePreference: String, Codable, CaseIterable, Sendable {
    case system = "System"
    case light = "Light"
    case dark = "Dark"

    public var localizedTitle: String {
        switch self {
        case .system: return String(localized: "System", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .light: return String(localized: "Light", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .dark: return String(localized: "Dark", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
    }
}

nonisolated public enum NovelFontPreference: String, Codable, CaseIterable, Sendable {
    case system = "System"
    case serif = "Serif"
    case monospaced = "Monospace"
    case rounded = "Rounded"
    case lora = "Lora"
    case karla = "Karla"
    case rubik = "Rubik"
    case cardo = "Cardo"
    case nunito = "Nunito"
    case merriweather = "Merriweather"
}

nonisolated public enum NovelThemePreference: String, Codable, CaseIterable, Sendable {
    case system = "System"
    case white = "White"
    case cream = "Cream"
    case mint = "Mint"
    case sepia = "Sepia"
    case dark = "Dark"
}

nonisolated public enum UpdateIntervalPreference: Int, Codable, CaseIterable, Sendable {
    case hourly = 1
    case twoHours = 2
    case fourHours = 4
    case sixHours = 6
    case twelveHours = 12
    case daily = 24
}

nonisolated public enum ImagePreloadCountPreference: Int, Codable, CaseIterable, Sendable {
    case none = 0
    case three = 3
    case five = 5
    case ten = 10
    case fifteen = 15
    case twenty = 20

    public var localizedTitle: String {
        self == .none ? String(localized: "Off", bundle: AppLocalization.bundle, locale: AppLocalization.locale) : String(localized: "\(rawValue) images", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
    }
}

/// What bulk downloads may do on an expensive path (cellular, personal hotspot).
nonisolated public enum NetworkDownloadMode: String, Codable, CaseIterable, Sendable {
    /// Bulk downloads wait for an unmetered path.
    case unmeteredOnly
    /// A bulk batch needs the user's direct confirmation before it uses an expensive path.
    case askMetered
    /// Bulk downloads use an expensive path without asking.
    case allowMetered
}

/// How many adjacent manga chapter page lists are prefetched: none, next, or next and previous.
nonisolated public enum AdjacentChapterPrefetchPreference: Int, Codable, CaseIterable, Sendable {
    case none = 0
    case one = 1
    case two = 2

    /// `one` is the following chapter only; `two` adds the preceding one.
    public var localizedTitle: String {
        switch self {
        case .none: String(localized: "No Adjacent Chapters", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Adjacent chapter prefetch picker value: no neighbouring chapter is prefetched. The picker is in Settings, under the reader's chapter prefetch.")
        case .one: String(localized: "Next Chapter Only", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Adjacent chapter prefetch picker value: only the following chapter is prefetched. The picker is in Settings, under the reader's chapter prefetch.")
        case .two: String(localized: "Next and Previous", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Adjacent chapter prefetch: the following and the preceding chapter are prefetched")
        }
    }
}

/// How the subtitle finder decides to search on its own when a video opens. Off until the person turns it on.
nonisolated public enum SubtitleAutoFindModePreference: String, Codable, CaseIterable, Sendable {
    case off
    case whenSourceHasNone
    case always
}

nonisolated public enum AppPreferenceKeys {
    public static let libraryLayoutStyle = "ito_library_layout_style"
    public static let alwaysShowCategoryPicker = "ito_always_show_category_picker"
    public static let backgroundUpdatesEnabled = "ito_bg_updates_enabled"
    public static let updateInterval = "ito_update_interval"
    public static let skipCompleted = "ito_skip_completed"
    public static let updateNotifications = "ito_update_notifications"
    public static let wifiOnlyUpdates = "ito_wifi_only_updates"
    public static let discordRPCEnabled = "ito_discord_rpc_enabled"
    public static let discordRPCURL = "ito_discord_rpc_url"
    public static let appTheme = "selectedTheme"
    public static let novelFontSize = "Ito.NovelFontSize"
    public static let novelLineSpacing = "Ito.NovelLineSpacing"
    public static let novelFontFamily = "Ito.NovelFontFamily"
    public static let novelTheme = "Ito.NovelTheme"
    public static let novelIsPaging = "Ito.NovelIsPaging"
    public static let novelPrefetchChapters = "Ito.NovelPrefetchChapters"
    public static let preloadImageCount = "Ito.PreloadImageCount"
    public static let askBeforeSwitchingGroups = "Ito.AskBeforeSwitchingGroups"
    public static let incognitoMode = "Ito.IncognitoMode"
    public static let autoSyncTrackersToLocal = "Ito.AutoSyncTrackersToLocal"
    public static let diskCacheLimitGB = "Ito.DiskCacheLimitGB"
    public static let networkDownloadMode = "Ito.NetworkDownloadMode"
    public static let adjacentChapterPrefetchCount = "Ito.AdjacentChapterPrefetchCount"
    public static let automaticDownloadQueueLimit = "Ito.AutomaticDownloadQueueLimit"
    public static let automaticDownloadQuotaGiB = "Ito.AutomaticDownloadQuotaGiB"
    public static let subscriptionAttentionNotifications = "Ito.SubscriptionAttentionNotifications"
    public static let videoSubtitleAppearance = "Ito.VideoSubtitleAppearance"
    public static let subtitleSearchLanguages = "Ito.SubtitleSearchLanguages"
    public static let subtitleAutoFindMode = "Ito.SubtitleAutoFindMode"
    public static let librarySort = "Ito.LibrarySort"
    public static let subtitlePreferSDH = "Ito.SubtitlePreferSDH"
    public static let subtitleUseQuotaAutomatically = "Ito.SubtitleUseQuotaAutomatically"
    public static let subtitleAllowTitleMatching = "Ito.SubtitleAllowTitleMatching"
    public static let autoplayNextEpisode = "Ito.AutoplayNextEpisode"
    public static let subtitleProviderOrder = "Ito.SubtitleProviderOrder"
    public static let subtitleProviderEnabled = "Ito.SubtitleProviderEnabled"
}

nonisolated public enum AppPreferenceCatalog {
    public static let libraryLayoutStyle = AppPreferenceKey<Int>(name: AppPreferenceKeys.libraryLayoutStyle, defaultValue: 1) { [0, 1].contains($0) }
    public static let alwaysShowCategoryPicker = boolean(AppPreferenceKeys.alwaysShowCategoryPicker, defaultValue: false)
    public static let backgroundUpdatesEnabled = boolean(AppPreferenceKeys.backgroundUpdatesEnabled, defaultValue: false)
    public static let updateInterval = AppPreferenceKey<UpdateIntervalPreference>(name: AppPreferenceKeys.updateInterval, defaultValue: .fourHours) { _ in true }
    public static let skipCompleted = boolean(AppPreferenceKeys.skipCompleted, defaultValue: false)
    public static let updateNotifications = boolean(AppPreferenceKeys.updateNotifications, defaultValue: true)
    public static let wifiOnlyUpdates = boolean(AppPreferenceKeys.wifiOnlyUpdates, defaultValue: false)
    public static let discordRPCEnabled = boolean(AppPreferenceKeys.discordRPCEnabled, defaultValue: false)
    public static let discordRPCURL = AppPreferenceKey<String>(name: AppPreferenceKeys.discordRPCURL, defaultValue: "ws://127.0.0.1:3000") { value in
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased() else { return false }
        return ["ws", "wss"].contains(scheme) && !(url.host ?? "").isEmpty
    }
    public static let appTheme = AppPreferenceKey<AppThemePreference>(name: AppPreferenceKeys.appTheme, defaultValue: .system) { _ in true }
    public static let novelFontSize = AppPreferenceKey<Double>(name: AppPreferenceKeys.novelFontSize, defaultValue: 18) { $0.isFinite && $0 > 0 }
    public static let novelLineSpacing = AppPreferenceKey<Double>(name: AppPreferenceKeys.novelLineSpacing, defaultValue: 8) { $0.isFinite && (0...40).contains($0) }
    public static let novelFontFamily = AppPreferenceKey<NovelFontPreference>(name: AppPreferenceKeys.novelFontFamily, defaultValue: .system) { _ in true }
    public static let novelTheme = AppPreferenceKey<NovelThemePreference>(name: AppPreferenceKeys.novelTheme, defaultValue: .system) { _ in true }
    public static let novelIsPaging = boolean(AppPreferenceKeys.novelIsPaging, defaultValue: false)
    public static let novelPrefetchChapters = boolean(AppPreferenceKeys.novelPrefetchChapters, defaultValue: true)
    public static let preloadImageCount = AppPreferenceKey<ImagePreloadCountPreference>(name: AppPreferenceKeys.preloadImageCount, defaultValue: .five) { _ in true }
    public static let askBeforeSwitchingGroups = boolean(AppPreferenceKeys.askBeforeSwitchingGroups, defaultValue: false)
    public static let incognitoMode = boolean(AppPreferenceKeys.incognitoMode, defaultValue: false)
    public static let autoSyncTrackersToLocal = boolean(AppPreferenceKeys.autoSyncTrackersToLocal, defaultValue: true)
    public static let diskCacheLimitGB = AppPreferenceKey<Double>(name: AppPreferenceKeys.diskCacheLimitGB, defaultValue: 10) {
        $0.isFinite && $0.rounded() == $0 && (1...50).contains($0)
    }
    public static let networkDownloadMode = AppPreferenceKey<NetworkDownloadMode>(name: AppPreferenceKeys.networkDownloadMode, defaultValue: .unmeteredOnly) { _ in true }
    public static let adjacentChapterPrefetchCount = AppPreferenceKey<AdjacentChapterPrefetchPreference>(name: AppPreferenceKeys.adjacentChapterPrefetchCount, defaultValue: .two) { _ in true }

    /// The most jobs, of every owner, the queue may hold before automatic downloads wait. Not the disk cache limit.
    public static let automaticDownloadQueueLimit = AppPreferenceKey<Int>(name: AppPreferenceKeys.automaticDownloadQueueLimit, defaultValue: 100) {
        (10...500).contains($0)
    }
    /// The disk space, in GiB, automatic downloads may fill, counting stored copies and an estimate for queued jobs.
    public static let automaticDownloadQuotaGiB = AppPreferenceKey<Int>(name: AppPreferenceKeys.automaticDownloadQuotaGiB, defaultValue: 5) {
        (1...200).contains($0)
    }
    /// Whether a notification may say that an automatic download rule needs a decision. Off until the person turns it on.
    public static let subscriptionAttentionNotifications = boolean(AppPreferenceKeys.subscriptionAttentionNotifications, defaultValue: false)
    public static let videoSubtitleAppearance = AppPreferenceKey<String>(
        name: AppPreferenceKeys.videoSubtitleAppearance, defaultValue: ""
    ) { _ in true }
    /// JSON array of language tags. An empty array means the device-derived default.
    public static let subtitleSearchLanguages = AppPreferenceKey<String>(
        name: AppPreferenceKeys.subtitleSearchLanguages, defaultValue: "[]"
    ) { isJSONArrayOfStrings($0) }
    public static let subtitleAutoFindMode = AppPreferenceKey<String>(
        name: AppPreferenceKeys.subtitleAutoFindMode, defaultValue: SubtitleAutoFindModePreference.always.rawValue
    ) { SubtitleAutoFindModePreference(rawValue: $0) != nil }
    /// The Library's order, `option:ascending` or `option:descending`.
    public static let librarySort = AppPreferenceKey<String>(
        name: AppPreferenceKeys.librarySort, defaultValue: LibrarySort.default.rawValue
    ) { LibrarySort(rawValue: $0) != nil }
    public static let subtitlePreferSDH = boolean(AppPreferenceKeys.subtitlePreferSDH, defaultValue: false)
    public static let subtitleUseQuotaAutomatically = boolean(AppPreferenceKeys.subtitleUseQuotaAutomatically, defaultValue: false)
    public static let subtitleAllowTitleMatching = boolean(AppPreferenceKeys.subtitleAllowTitleMatching, defaultValue: false)
    public static let autoplayNextEpisode = boolean(AppPreferenceKeys.autoplayNextEpisode, defaultValue: true)
    /// JSON array of provider raw values in search order.
    public static let subtitleProviderOrder = AppPreferenceKey<String>(
        name: AppPreferenceKeys.subtitleProviderOrder, defaultValue: "[\"jimaku\",\"subdl\"]"
    ) { isJSONArrayOfStrings($0) }
    /// JSON object mapping provider raw values to enabled flags.
    public static let subtitleProviderEnabled = AppPreferenceKey<String>(
        name: AppPreferenceKeys.subtitleProviderEnabled, defaultValue: "{\"jimaku\":true,\"subdl\":true}"
    ) { isJSONObjectOfBools($0) }

    private static func boolean(_ name: String, defaultValue: Bool) -> AppPreferenceKey<Bool> {
        AppPreferenceKey(name: name, defaultValue: defaultValue) { _ in true }
    }

    static func isJSONArrayOfStrings(_ value: String) -> Bool {
        (try? JSONDecoder().decode([String].self, from: Data(value.utf8))) != nil
    }

    static func isJSONObjectOfBools(_ value: String) -> Bool {
        (try? JSONDecoder().decode([String: Bool].self, from: Data(value.utf8))) != nil
    }
}

nonisolated public enum LegacyPreferenceSourceType: String, Sendable {
    case booleanNSNumber
    case integerNSNumber
    case numericNSNumber
    case string
}

nonisolated public enum AppPreferenceCatalogEntry: String, CaseIterable, Sendable {
    case libraryLayoutStyle = "ito_library_layout_style"
    case alwaysShowCategoryPicker = "ito_always_show_category_picker"
    case backgroundUpdatesEnabled = "ito_bg_updates_enabled"
    case updateInterval = "ito_update_interval"
    case skipCompleted = "ito_skip_completed"
    case updateNotifications = "ito_update_notifications"
    case wifiOnlyUpdates = "ito_wifi_only_updates"
    case discordRPCEnabled = "ito_discord_rpc_enabled"
    case discordRPCURL = "ito_discord_rpc_url"
    case appTheme = "selectedTheme"
    case novelFontSize = "Ito.NovelFontSize"
    case novelLineSpacing = "Ito.NovelLineSpacing"
    case novelFontFamily = "Ito.NovelFontFamily"
    case novelTheme = "Ito.NovelTheme"
    case novelIsPaging = "Ito.NovelIsPaging"
    case novelPrefetchChapters = "Ito.NovelPrefetchChapters"
    case preloadImageCount = "Ito.PreloadImageCount"
    case askBeforeSwitchingGroups = "Ito.AskBeforeSwitchingGroups"
    case incognitoMode = "Ito.IncognitoMode"
    case autoSyncTrackersToLocal = "Ito.AutoSyncTrackersToLocal"
    case diskCacheLimitGB = "Ito.DiskCacheLimitGB"
    case networkDownloadMode = "Ito.NetworkDownloadMode"
    case adjacentChapterPrefetchCount = "Ito.AdjacentChapterPrefetchCount"
    case automaticDownloadQueueLimit = "Ito.AutomaticDownloadQueueLimit"
    case automaticDownloadQuotaGiB = "Ito.AutomaticDownloadQuotaGiB"
    case subscriptionAttentionNotifications = "Ito.SubscriptionAttentionNotifications"
    case videoSubtitleAppearance = "Ito.VideoSubtitleAppearance"
    case subtitleSearchLanguages = "Ito.SubtitleSearchLanguages"
    case subtitleAutoFindMode = "Ito.SubtitleAutoFindMode"
    case subtitlePreferSDH = "Ito.SubtitlePreferSDH"
    case subtitleUseQuotaAutomatically = "Ito.SubtitleUseQuotaAutomatically"
    case subtitleAllowTitleMatching = "Ito.SubtitleAllowTitleMatching"
    case autoplayNextEpisode = "Ito.AutoplayNextEpisode"
    case subtitleProviderOrder = "Ito.SubtitleProviderOrder"
    case subtitleProviderEnabled = "Ito.SubtitleProviderEnabled"
    case librarySort = "Ito.LibrarySort"
    /// Schema-only tombstone: old complete backups may carry this exact key.
    case retiredSourceHomeWideLayout = "Ito.SourceHomeWideLayout"

    public var acceptedSource: LegacyPreferenceSourceType {
        switch self {
        case .alwaysShowCategoryPicker, .backgroundUpdatesEnabled, .skipCompleted,
             .updateNotifications, .wifiOnlyUpdates, .discordRPCEnabled,
             .novelIsPaging, .novelPrefetchChapters, .incognitoMode,
             .autoSyncTrackersToLocal, .askBeforeSwitchingGroups, .subscriptionAttentionNotifications:
            return .booleanNSNumber
        case .subtitlePreferSDH, .subtitleUseQuotaAutomatically, .subtitleAllowTitleMatching, .autoplayNextEpisode:
            return .booleanNSNumber
        case .libraryLayoutStyle, .updateInterval, .preloadImageCount, .adjacentChapterPrefetchCount,
             .automaticDownloadQueueLimit, .automaticDownloadQuotaGiB:
            return .integerNSNumber
        case .novelFontSize, .novelLineSpacing, .diskCacheLimitGB:
            return .numericNSNumber
        case .discordRPCURL, .appTheme, .novelFontFamily, .novelTheme, .networkDownloadMode,
             .retiredSourceHomeWideLayout, .videoSubtitleAppearance,
             .subtitleSearchLanguages, .subtitleAutoFindMode, .subtitleProviderOrder, .subtitleProviderEnabled,
             .librarySort:
            return .string
        }
    }

    public var canonicalDefaultJSON: Data {
        switch self {
        case .libraryLayoutStyle: encode(1)
        case .alwaysShowCategoryPicker, .backgroundUpdatesEnabled, .skipCompleted,
             .wifiOnlyUpdates, .discordRPCEnabled, .novelIsPaging, .incognitoMode, .askBeforeSwitchingGroups,
             .subscriptionAttentionNotifications:
            encode(false)
        case .updateInterval: encode(4)
        case .updateNotifications, .novelPrefetchChapters, .autoSyncTrackersToLocal, .autoplayNextEpisode:
            encode(true)
        case .discordRPCURL: encode("ws://127.0.0.1:3000")
        case .appTheme, .novelFontFamily, .novelTheme: encode("System")
        case .novelFontSize: encode(18.0)
        case .novelLineSpacing: encode(8.0)
        case .preloadImageCount: encode(5)
        case .networkDownloadMode: encode(NetworkDownloadMode.unmeteredOnly.rawValue)
        case .adjacentChapterPrefetchCount: encode(AdjacentChapterPrefetchPreference.two.rawValue)
        case .retiredSourceHomeWideLayout: encode("SideBySide")
        case .automaticDownloadQueueLimit: encode(AppPreferenceCatalog.automaticDownloadQueueLimit.defaultValue)
        case .automaticDownloadQuotaGiB: encode(AppPreferenceCatalog.automaticDownloadQuotaGiB.defaultValue)
        case .diskCacheLimitGB: encode(10.0)
        case .videoSubtitleAppearance: encode(AppPreferenceCatalog.videoSubtitleAppearance.defaultValue)
        case .subtitlePreferSDH, .subtitleUseQuotaAutomatically, .subtitleAllowTitleMatching: encode(false)
        case .subtitleSearchLanguages: encode(AppPreferenceCatalog.subtitleSearchLanguages.defaultValue)
        case .subtitleAutoFindMode: encode(AppPreferenceCatalog.subtitleAutoFindMode.defaultValue)
        case .subtitleProviderOrder: encode(AppPreferenceCatalog.subtitleProviderOrder.defaultValue)
        case .subtitleProviderEnabled: encode(AppPreferenceCatalog.subtitleProviderEnabled.defaultValue)
        case .librarySort: encode(AppPreferenceCatalog.librarySort.defaultValue)
        }
    }

    /// Whether the settings store writes this preference's default when it is absent. A retired entry stays in the
    /// catalog only so older backups that carry it still restore; nothing reads it, so its default is never written.
    public var materializesDefaultWhenAbsent: Bool {
        self != .retiredSourceHomeWideLayout
    }

    /// The preferences the settings store keeps: every catalog entry except the retired ones.
    public static var materializedEntries: [AppPreferenceCatalogEntry] {
        allCases.filter(\.materializesDefaultWhenAbsent)
    }

    /// Whether older builds could have kept this preference in UserDefaults. Preferences introduced in
    /// GRDB never had a legacy source, so the migrator does not look for them.
    public var hasLegacyDefaultsSource: Bool {
        switch self {
        case .networkDownloadMode, .adjacentChapterPrefetchCount, .askBeforeSwitchingGroups,
             .automaticDownloadQueueLimit, .automaticDownloadQuotaGiB, .subscriptionAttentionNotifications,
             .subtitlePreferSDH, .subtitleUseQuotaAutomatically, .subtitleAllowTitleMatching, .subtitleSearchLanguages,
             .subtitleAutoFindMode, .subtitleProviderOrder, .subtitleProviderEnabled, .librarySort,
             .autoplayNextEpisode,
             .retiredSourceHomeWideLayout, .videoSubtitleAppearance: false
        default: true
        }
    }

    /// Whether a complete-catalog backup made before this preference existed is still complete without it.
    /// Restore derives or defaults an absent optional preference instead of rejecting the backup.
    public var isOptionalInBackupCatalog: Bool {
        switch self {
        case .networkDownloadMode, .adjacentChapterPrefetchCount, .askBeforeSwitchingGroups,
             .automaticDownloadQueueLimit, .automaticDownloadQuotaGiB, .subscriptionAttentionNotifications,
             .subtitlePreferSDH, .subtitleUseQuotaAutomatically, .subtitleAllowTitleMatching, .subtitleSearchLanguages,
             .subtitleAutoFindMode, .subtitleProviderOrder, .subtitleProviderEnabled, .librarySort,
             .autoplayNextEpisode,
             .retiredSourceHomeWideLayout, .videoSubtitleAppearance: true
        default: false
        }
    }

    /// Keys every complete-catalog backup carries.
    public static var backupRequiredKeys: Set<String> {
        Set(allCases.filter { !$0.isOptionalInBackupCatalog }.map(\.rawValue))
    }

    /// Whether `keys` is a complete-catalog backup key set: every required key, and nothing outside the catalog.
    public static func isCompleteBackupKeySet(_ keys: Set<String>) -> Bool {
        keys.isSuperset(of: backupRequiredKeys) && keys.isSubset(of: Set(allCases.map(\.rawValue)))
    }

    public func canonicalJSON(forLegacyValue value: Any) -> Data? {
        guard acceptsLegacyValue(value) else { return nil }

        switch acceptedSource {
        case .booleanNSNumber:
            guard let number = value as? NSNumber else { return nil }
            return encode(number.boolValue)
        case .integerNSNumber:
            guard let number = value as? NSNumber else { return nil }
            return encode(number.intValue)
        case .numericNSNumber:
            guard let number = value as? NSNumber else { return nil }
            return encode(number.doubleValue)
        case .string:
            guard let string = value as? String else { return nil }
            return encode(string)
        }
    }

    public func acceptsLegacyValue(_ value: Any) -> Bool {
        switch acceptedSource {
        case .booleanNSNumber:
            guard let number = value as? NSNumber, isBoolean(number) else { return false }
            return validates(number.boolValue)
        case .integerNSNumber:
            guard let number = value as? NSNumber, !isBoolean(number) else { return false }
            let double = number.doubleValue
            guard double.isFinite, double.rounded() == double, let integer = Int(exactly: double) else { return false }
            return validates(integer)
        case .numericNSNumber:
            guard let number = value as? NSNumber, !isBoolean(number) else { return false }
            return validates(number.doubleValue)
        case .string:
            guard let string = value as? String else { return false }
            return validates(string)
        }
    }

    private func validates(_ value: Any) -> Bool {
        switch self {
        case .libraryLayoutStyle:
            return (value as? Int).map { [0, 1].contains($0) } ?? false
        case .updateInterval:
            return (value as? Int).map { [1, 2, 4, 6, 12, 24].contains($0) } ?? false
        case .preloadImageCount:
            return (value as? Int).map { [0, 3, 5, 10, 15, 20].contains($0) } ?? false
        case .discordRPCURL:
            guard let string = value as? String, let url = URL(string: string), let scheme = url.scheme?.lowercased() else { return false }
            return ["ws", "wss"].contains(scheme) && !(url.host ?? "").isEmpty
        case .appTheme:
            return (value as? String).map { ["System", "Light", "Dark"].contains($0) } ?? false
        case .novelFontSize:
            return (value as? Double).map { $0.isFinite && $0 > 0 } ?? false
        case .novelLineSpacing:
            return (value as? Double).map { $0.isFinite && (0...40).contains($0) } ?? false
        case .novelFontFamily:
            return (value as? String).map { Set(NovelFontPreference.allCases.map(\.rawValue)).contains($0) } ?? false
        case .novelTheme:
            return (value as? String).map { Set(NovelThemePreference.allCases.map(\.rawValue)).contains($0) } ?? false
        case .retiredSourceHomeWideLayout:
            return (value as? String).map { ["SideBySide", "Stacked"].contains($0) } ?? false
        case .diskCacheLimitGB:
            return (value as? Double).map { $0.isFinite && $0.rounded() == $0 && (1...50).contains($0) } ?? false
        case .alwaysShowCategoryPicker, .backgroundUpdatesEnabled, .skipCompleted,
             .updateNotifications, .wifiOnlyUpdates, .discordRPCEnabled,
             .novelIsPaging, .novelPrefetchChapters, .incognitoMode,
             .autoSyncTrackersToLocal, .askBeforeSwitchingGroups, .subscriptionAttentionNotifications:
            return value is Bool
        case .networkDownloadMode:
            return (value as? String).map { NetworkDownloadMode(rawValue: $0) != nil } ?? false
        case .adjacentChapterPrefetchCount:
            return (value as? Int).map { AdjacentChapterPrefetchPreference(rawValue: $0) != nil } ?? false
        case .automaticDownloadQueueLimit:
            return (value as? Int).map { AppPreferenceCatalog.automaticDownloadQueueLimit.isValid($0) } ?? false
        case .automaticDownloadQuotaGiB:
            return (value as? Int).map { AppPreferenceCatalog.automaticDownloadQuotaGiB.isValid($0) } ?? false
        case .videoSubtitleAppearance:
            return value is String
        case .subtitlePreferSDH, .subtitleUseQuotaAutomatically, .subtitleAllowTitleMatching, .autoplayNextEpisode:
            return value is Bool
        case .subtitleSearchLanguages, .subtitleProviderOrder:
            return (value as? String).map { AppPreferenceCatalog.isJSONArrayOfStrings($0) } ?? false
        case .subtitleProviderEnabled:
            return (value as? String).map { AppPreferenceCatalog.isJSONObjectOfBools($0) } ?? false
        case .subtitleAutoFindMode:
            return (value as? String).map { SubtitleAutoFindModePreference(rawValue: $0) != nil } ?? false
        case .librarySort:
            return (value as? String).map { LibrarySort(rawValue: $0) != nil } ?? false
        }
    }

    private func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private func encode<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard let data = try? encoder.encode(value) else {
            preconditionFailure("Catalog defaults must be JSON-encodable")
        }
        return data
    }
}
