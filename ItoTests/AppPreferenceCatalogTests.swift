import Foundation
import Testing
import ito_runner
@testable import Ito

struct AppPreferenceCatalogTests {
    private struct Fixture {
        let entry: AppPreferenceCatalogEntry
        let source: LegacyPreferenceSourceType
        let defaultJSON: String
        let accepted: [Any]
        let invalid: [Any]
    }

    @Test func allCatalogEntriesHaveExactDefaultsBridgesAndValidation() throws {
        let fixtures = catalogFixtures
        let retired = AppPreferenceCatalogEntry.retiredSourceHomeWideLayout
        #expect(fixtures.count == AppPreferenceCatalogEntry.allCases.count - 1)
        #expect(Set(fixtures.map(\.entry)).union([retired]) == Set(AppPreferenceCatalogEntry.allCases))

        for fixture in fixtures {
            #expect(fixture.entry.rawValue == keyName(for: fixture.entry))
            #expect(fixture.entry.acceptedSource == fixture.source)
            #expect(fixture.entry.canonicalDefaultJSON == Data(fixture.defaultJSON.utf8))
            #expect(fixture.entry.materializesDefaultWhenAbsent)
            for value in fixture.accepted {
                #expect(fixture.entry.acceptsLegacyValue(value))
            }
            for value in fixture.invalid {
                #expect(!fixture.entry.acceptsLegacyValue(value))
            }
            try assertTypedDefaultRoundTrip(fixture.entry)
        }
    }

    @Test func integerBridgesRejectUnrepresentableNonfiniteFractionalAndBooleanNumbers() {
        let adversarial: [NSNumber] = [
            NSNumber(value: Double.greatestFiniteMagnitude),
            NSNumber(value: Double(Int.min) * 2),
            NSNumber(value: Double.infinity),
            NSNumber(value: -Double.infinity),
            NSNumber(value: Double.nan),
            NSNumber(value: 4.5),
            NSNumber(value: true)
        ]

        for entry in [
            AppPreferenceCatalogEntry.libraryLayoutStyle,
            .updateInterval,
            .preloadImageCount
        ] {
            for value in adversarial {
                #expect(!entry.acceptsLegacyValue(value))
            }
        }
    }

    @Test func finitePositiveNovelFontSizeHasNoUpperBound() throws {
        #expect(AppPreferenceCatalog.novelFontSize.isValid(72.1))
        #expect(AppPreferenceCatalog.novelFontSize.isValid(Double.greatestFiniteMagnitude))
        #expect(AppPreferenceCatalogEntry.novelFontSize.acceptsLegacyValue(NSNumber(value: 144.5)))
        #expect(!AppPreferenceCatalog.novelFontSize.isValid(0))
        #expect(!AppPreferenceCatalog.novelFontSize.isValid(-1))
        #expect(!AppPreferenceCatalog.novelFontSize.isValid(.infinity))

        let preference = try AppPreference(key: AppPreferenceCatalog.novelFontSize, value: 144.5)
        #expect(try preference.decodedValue(for: AppPreferenceCatalog.novelFontSize) == 144.5)
    }

    @Test func canonicalKeyNamespaceAndRawPreferenceInitializerRemainSourceCompatible() throws {
        let raw = AppPreference(key: "non-catalog-key", value: Data([1, 2, 3]))
        #expect(raw.key == "non-catalog-key")
        #expect(raw.value == Data([1, 2, 3]))
    }

    @Test func credentialExclusionIsExactSourceTuple() {
        let standardDomain = "moe.itoapp.ito"
        #expect(LegacyDefaultsSourceTuple(
            sourceDomain: standardDomain,
            sourceKey: "anilist_access_token"
        ).classification(standardApplicationDomain: standardDomain) == .appManagedCredential)
        #expect(LegacyDefaultsSourceTuple(
            sourceDomain: standardDomain,
            sourceKey: "selectedTheme"
        ).classification(standardApplicationDomain: standardDomain) == .appNonSecret)
        #expect(LegacyDefaultsSourceTuple(
            sourceDomain: "moe.ito.runners.plugin",
            sourceKey: "anilist_access_token"
        ).classification(standardApplicationDomain: standardDomain) == .opaquePluginState)
    }

    private var catalogFixtures: [Fixture] {
        let boolInvalid: [Any] = [NSNumber(value: 0), NSNumber(value: 1), "true"]
        let numericInvalid: [Any] = [NSNumber(value: true), NSNumber(value: Double.nan), "1"]
        return [
            .init(entry: .libraryLayoutStyle, source: .integerNSNumber, defaultJSON: "1", accepted: [NSNumber(value: 0), NSNumber(value: 1)], invalid: [NSNumber(value: -1), NSNumber(value: 2), NSNumber(value: 0.5), NSNumber(value: true)]),
            .init(entry: .alwaysShowCategoryPicker, source: .booleanNSNumber, defaultJSON: "false", accepted: [NSNumber(value: false), NSNumber(value: true)], invalid: boolInvalid),
            .init(entry: .backgroundUpdatesEnabled, source: .booleanNSNumber, defaultJSON: "false", accepted: [NSNumber(value: false), NSNumber(value: true)], invalid: boolInvalid),
            .init(entry: .updateInterval, source: .integerNSNumber, defaultJSON: "4", accepted: [1, 2, 4, 6, 12, 24].map(NSNumber.init(value:)), invalid: [NSNumber(value: 0), NSNumber(value: 3), NSNumber(value: 24.5), NSNumber(value: true)]),
            .init(entry: .skipCompleted, source: .booleanNSNumber, defaultJSON: "false", accepted: [NSNumber(value: false), NSNumber(value: true)], invalid: boolInvalid),
            .init(entry: .updateNotifications, source: .booleanNSNumber, defaultJSON: "true", accepted: [NSNumber(value: false), NSNumber(value: true)], invalid: boolInvalid),
            .init(entry: .wifiOnlyUpdates, source: .booleanNSNumber, defaultJSON: "false", accepted: [NSNumber(value: false), NSNumber(value: true)], invalid: boolInvalid),
            .init(entry: .discordRPCEnabled, source: .booleanNSNumber, defaultJSON: "false", accepted: [NSNumber(value: false), NSNumber(value: true)], invalid: boolInvalid),
            .init(entry: .discordRPCURL, source: .string, defaultJSON: "\"ws://127.0.0.1:3000\"", accepted: ["ws://127.0.0.1:3000", "wss://example.com/socket"], invalid: ["", "https://example.com", NSNumber(value: 1)]),
            .init(entry: .appTheme, source: .string, defaultJSON: "\"System\"", accepted: AppThemePreference.allCases.map(\.rawValue), invalid: ["system", "Blue", NSNumber(value: 1)]),
            .init(entry: .novelFontSize, source: .numericNSNumber, defaultJSON: "18", accepted: [NSNumber(value: Double.leastNonzeroMagnitude), NSNumber(value: 72.1), NSNumber(value: Double.greatestFiniteMagnitude)], invalid: numericInvalid + [NSNumber(value: 0), NSNumber(value: -1), NSNumber(value: Double.infinity)]),
            .init(entry: .novelLineSpacing, source: .numericNSNumber, defaultJSON: "8", accepted: [NSNumber(value: 0), NSNumber(value: 40), NSNumber(value: 12.5)], invalid: numericInvalid + [NSNumber(value: -0.1), NSNumber(value: 40.1)]),
            .init(entry: .novelFontFamily, source: .string, defaultJSON: "\"System\"", accepted: NovelFontPreference.allCases.map(\.rawValue), invalid: ["Unknown", "system", NSNumber(value: 1)]),
            .init(entry: .novelTheme, source: .string, defaultJSON: "\"System\"", accepted: NovelThemePreference.allCases.map(\.rawValue), invalid: ["Unknown", "system", NSNumber(value: 1)]),
            .init(entry: .novelIsPaging, source: .booleanNSNumber, defaultJSON: "false", accepted: [NSNumber(value: false), NSNumber(value: true)], invalid: boolInvalid),
            .init(entry: .novelPrefetchChapters, source: .booleanNSNumber, defaultJSON: "true", accepted: [NSNumber(value: false), NSNumber(value: true)], invalid: boolInvalid),
            .init(entry: .preloadImageCount, source: .integerNSNumber, defaultJSON: "5", accepted: [0, 3, 5, 10, 15, 20].map(NSNumber.init(value:)), invalid: [NSNumber(value: -1), NSNumber(value: 1), NSNumber(value: 20.5), NSNumber(value: true)]),
            .init(entry: .askBeforeSwitchingGroups, source: .booleanNSNumber, defaultJSON: "false", accepted: [NSNumber(value: false), NSNumber(value: true)], invalid: boolInvalid),
            .init(entry: .incognitoMode, source: .booleanNSNumber, defaultJSON: "false", accepted: [NSNumber(value: false), NSNumber(value: true)], invalid: boolInvalid),
            .init(entry: .autoSyncTrackersToLocal, source: .booleanNSNumber, defaultJSON: "true", accepted: [NSNumber(value: false), NSNumber(value: true)], invalid: boolInvalid),
            .init(entry: .networkDownloadMode, source: .string, defaultJSON: "\"unmeteredOnly\"", accepted: NetworkDownloadMode.allCases.map(\.rawValue), invalid: ["Unknown", "", NSNumber(value: true)]),
            .init(entry: .adjacentChapterPrefetchCount, source: .integerNSNumber, defaultJSON: "2", accepted: [0, 1, 2].map(NSNumber.init(value:)), invalid: [NSNumber(value: -1), NSNumber(value: 3), NSNumber(value: 0.5), NSNumber(value: true)]),
            .init(entry: .automaticDownloadQueueLimit, source: .integerNSNumber, defaultJSON: "100", accepted: [10, 100, 500].map(NSNumber.init(value:)), invalid: [NSNumber(value: 9), NSNumber(value: 501), NSNumber(value: 0), NSNumber(value: -1), NSNumber(value: 10.5), NSNumber(value: true)]),
            .init(entry: .automaticDownloadQuotaGiB, source: .integerNSNumber, defaultJSON: "5", accepted: [1, 5, 200].map(NSNumber.init(value:)), invalid: [NSNumber(value: 0), NSNumber(value: 201), NSNumber(value: -1), NSNumber(value: 2.5), NSNumber(value: true)]),
            .init(entry: .subscriptionAttentionNotifications, source: .booleanNSNumber, defaultJSON: "false", accepted: [NSNumber(value: false), NSNumber(value: true)], invalid: boolInvalid),
            .init(entry: .videoSubtitleAppearance, source: .string, defaultJSON: "\"\"", accepted: ["", "{\"futureSetting\":true}"], invalid: [NSNumber(value: 1), NSNumber(value: false)]),
            .init(entry: .subtitleSearchLanguages, source: .string, defaultJSON: "\"[]\"", accepted: ["[]", "[\"en\",\"ja\"]"], invalid: ["{}", "not json", NSNumber(value: 1)]),
            .init(entry: .subtitleAutoFindMode, source: .string, defaultJSON: "\"always\"", accepted: SubtitleAutoFindModePreference.allCases.map(\.rawValue), invalid: ["Off", "", NSNumber(value: 1)]),
            .init(entry: .librarySort, source: .string, defaultJSON: "\"title:ascending\"", accepted: ["title:ascending", "recentlyAdded:descending", "newChapterCount:ascending"], invalid: ["title", "title:up", "newest:descending", "", NSNumber(value: 1)]),
            .init(entry: .subtitlePreferSDH, source: .booleanNSNumber, defaultJSON: "false", accepted: [NSNumber(value: false), NSNumber(value: true)], invalid: boolInvalid),
            .init(entry: .subtitleUseQuotaAutomatically, source: .booleanNSNumber, defaultJSON: "false", accepted: [NSNumber(value: false), NSNumber(value: true)], invalid: boolInvalid),
            .init(entry: .subtitleAllowTitleMatching, source: .booleanNSNumber, defaultJSON: "false", accepted: [NSNumber(value: false), NSNumber(value: true)], invalid: boolInvalid),
            .init(entry: .autoplayNextEpisode, source: .booleanNSNumber, defaultJSON: "true", accepted: [NSNumber(value: false), NSNumber(value: true)], invalid: boolInvalid),
            .init(entry: .subtitleProviderOrder, source: .string, defaultJSON: #""[\"jimaku\",\"subdl\"]""#, accepted: ["[]", "[\"jimaku\"]"], invalid: ["{}", "[1]", "not json", NSNumber(value: 1)]),
            .init(entry: .subtitleProviderEnabled, source: .string, defaultJSON: #""{\"jimaku\":true,\"subdl\":true}""#, accepted: ["{}", "{\"jimaku\":false}"], invalid: ["[]", "{\"jimaku\":1}", "not json", NSNumber(value: 1)]),
            .init(entry: .diskCacheLimitGB, source: .numericNSNumber, defaultJSON: "10", accepted: [NSNumber(value: 1), NSNumber(value: 50)], invalid: numericInvalid + [NSNumber(value: 0), NSNumber(value: 2.5), NSNumber(value: 51)])
        ]
    }

    private func keyName(for entry: AppPreferenceCatalogEntry) -> String {
        switch entry {
        case .libraryLayoutStyle: AppPreferenceKeys.libraryLayoutStyle
        case .alwaysShowCategoryPicker: AppPreferenceKeys.alwaysShowCategoryPicker
        case .backgroundUpdatesEnabled: AppPreferenceKeys.backgroundUpdatesEnabled
        case .updateInterval: AppPreferenceKeys.updateInterval
        case .skipCompleted: AppPreferenceKeys.skipCompleted
        case .updateNotifications: AppPreferenceKeys.updateNotifications
        case .wifiOnlyUpdates: AppPreferenceKeys.wifiOnlyUpdates
        case .discordRPCEnabled: AppPreferenceKeys.discordRPCEnabled
        case .discordRPCURL: AppPreferenceKeys.discordRPCURL
        case .appTheme: AppPreferenceKeys.appTheme
        case .novelFontSize: AppPreferenceKeys.novelFontSize
        case .novelLineSpacing: AppPreferenceKeys.novelLineSpacing
        case .novelFontFamily: AppPreferenceKeys.novelFontFamily
        case .novelTheme: AppPreferenceKeys.novelTheme
        case .novelIsPaging: AppPreferenceKeys.novelIsPaging
        case .novelPrefetchChapters: AppPreferenceKeys.novelPrefetchChapters
        case .preloadImageCount: AppPreferenceKeys.preloadImageCount
        case .askBeforeSwitchingGroups: AppPreferenceKeys.askBeforeSwitchingGroups
        case .incognitoMode: AppPreferenceKeys.incognitoMode
        case .autoSyncTrackersToLocal: AppPreferenceKeys.autoSyncTrackersToLocal
        case .diskCacheLimitGB: AppPreferenceKeys.diskCacheLimitGB
        case .networkDownloadMode: AppPreferenceKeys.networkDownloadMode
        case .adjacentChapterPrefetchCount: AppPreferenceKeys.adjacentChapterPrefetchCount
        case .automaticDownloadQueueLimit: AppPreferenceKeys.automaticDownloadQueueLimit
        case .automaticDownloadQuotaGiB: AppPreferenceKeys.automaticDownloadQuotaGiB
        case .subscriptionAttentionNotifications: AppPreferenceKeys.subscriptionAttentionNotifications
        case .videoSubtitleAppearance: AppPreferenceKeys.videoSubtitleAppearance
        case .subtitleSearchLanguages: AppPreferenceKeys.subtitleSearchLanguages
        case .subtitleAutoFindMode: AppPreferenceKeys.subtitleAutoFindMode
        case .librarySort: AppPreferenceKeys.librarySort
        case .subtitlePreferSDH: AppPreferenceKeys.subtitlePreferSDH
        case .subtitleUseQuotaAutomatically: AppPreferenceKeys.subtitleUseQuotaAutomatically
        case .subtitleAllowTitleMatching: AppPreferenceKeys.subtitleAllowTitleMatching
        case .autoplayNextEpisode: AppPreferenceKeys.autoplayNextEpisode
        case .subtitleProviderOrder: AppPreferenceKeys.subtitleProviderOrder
        case .subtitleProviderEnabled: AppPreferenceKeys.subtitleProviderEnabled
        case .retiredSourceHomeWideLayout: entry.rawValue
        }
    }

    private func assertTypedDefaultRoundTrip(_ entry: AppPreferenceCatalogEntry) throws {
        switch entry {
        case .libraryLayoutStyle: try assertRoundTrip(AppPreferenceCatalog.libraryLayoutStyle)
        case .alwaysShowCategoryPicker: try assertRoundTrip(AppPreferenceCatalog.alwaysShowCategoryPicker)
        case .backgroundUpdatesEnabled: try assertRoundTrip(AppPreferenceCatalog.backgroundUpdatesEnabled)
        case .updateInterval: try assertRoundTrip(AppPreferenceCatalog.updateInterval)
        case .skipCompleted: try assertRoundTrip(AppPreferenceCatalog.skipCompleted)
        case .updateNotifications: try assertRoundTrip(AppPreferenceCatalog.updateNotifications)
        case .wifiOnlyUpdates: try assertRoundTrip(AppPreferenceCatalog.wifiOnlyUpdates)
        case .discordRPCEnabled: try assertRoundTrip(AppPreferenceCatalog.discordRPCEnabled)
        case .discordRPCURL: try assertRoundTrip(AppPreferenceCatalog.discordRPCURL)
        case .appTheme: try assertRoundTrip(AppPreferenceCatalog.appTheme)
        case .novelFontSize: try assertRoundTrip(AppPreferenceCatalog.novelFontSize)
        case .novelLineSpacing: try assertRoundTrip(AppPreferenceCatalog.novelLineSpacing)
        case .novelFontFamily: try assertRoundTrip(AppPreferenceCatalog.novelFontFamily)
        case .novelTheme: try assertRoundTrip(AppPreferenceCatalog.novelTheme)
        case .novelIsPaging: try assertRoundTrip(AppPreferenceCatalog.novelIsPaging)
        case .novelPrefetchChapters: try assertRoundTrip(AppPreferenceCatalog.novelPrefetchChapters)
        case .preloadImageCount: try assertRoundTrip(AppPreferenceCatalog.preloadImageCount)
        case .askBeforeSwitchingGroups: try assertRoundTrip(AppPreferenceCatalog.askBeforeSwitchingGroups)
        case .incognitoMode: try assertRoundTrip(AppPreferenceCatalog.incognitoMode)
        case .autoSyncTrackersToLocal: try assertRoundTrip(AppPreferenceCatalog.autoSyncTrackersToLocal)
        case .diskCacheLimitGB: try assertRoundTrip(AppPreferenceCatalog.diskCacheLimitGB)
        case .networkDownloadMode: try assertRoundTrip(AppPreferenceCatalog.networkDownloadMode)
        case .adjacentChapterPrefetchCount: try assertRoundTrip(AppPreferenceCatalog.adjacentChapterPrefetchCount)
        case .automaticDownloadQueueLimit: try assertRoundTrip(AppPreferenceCatalog.automaticDownloadQueueLimit)
        case .automaticDownloadQuotaGiB: try assertRoundTrip(AppPreferenceCatalog.automaticDownloadQuotaGiB)
        case .subscriptionAttentionNotifications: try assertRoundTrip(AppPreferenceCatalog.subscriptionAttentionNotifications)
        case .videoSubtitleAppearance: try assertRoundTrip(AppPreferenceCatalog.videoSubtitleAppearance)
        case .subtitleSearchLanguages: try assertRoundTrip(AppPreferenceCatalog.subtitleSearchLanguages)
        case .subtitleAutoFindMode: try assertRoundTrip(AppPreferenceCatalog.subtitleAutoFindMode)
        case .librarySort: try assertRoundTrip(AppPreferenceCatalog.librarySort)
        case .subtitlePreferSDH: try assertRoundTrip(AppPreferenceCatalog.subtitlePreferSDH)
        case .subtitleUseQuotaAutomatically: try assertRoundTrip(AppPreferenceCatalog.subtitleUseQuotaAutomatically)
        case .subtitleAllowTitleMatching: try assertRoundTrip(AppPreferenceCatalog.subtitleAllowTitleMatching)
        case .autoplayNextEpisode: try assertRoundTrip(AppPreferenceCatalog.autoplayNextEpisode)
        case .subtitleProviderOrder: try assertRoundTrip(AppPreferenceCatalog.subtitleProviderOrder)
        case .subtitleProviderEnabled: try assertRoundTrip(AppPreferenceCatalog.subtitleProviderEnabled)
        case .retiredSourceHomeWideLayout: break
        }
    }

    private func assertRoundTrip<Value: Codable & Equatable & Sendable>(_ key: AppPreferenceKey<Value>) throws {
        let preference = try AppPreference(key: key, value: key.defaultValue)
        let encodedDefault = try JSONEncoder().encode(key.defaultValue)
        #expect(preference.key == key.name)
        #expect(preference.value == encodedDefault)
        #expect(try preference.decodedValue(for: key) == key.defaultValue)
    }
}
