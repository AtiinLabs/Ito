import Foundation
import GRDB
import Testing
@testable import Ito

@MainActor
struct SubtitlePreferencesTests {
    @Test func missingSubtitleKeysFallBackToAlwaysAndTitleMatchingOff() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = AppSettingsStore(dbPool: database.dbPool, networkPolicy: NetworkPolicyCenter())

        try await store.reload()

        #expect(store.subtitleAutoFindMode == SubtitleAutoFindModePreference.always.rawValue)
        #expect(store.subtitleAllowTitleMatching == false)
        #expect(store.subtitleUseQuotaAutomatically == false)
        #expect(store.subtitlePreferSDH == false)
        #expect(store.subtitleSearchLanguages == "[]")
        #expect(store.subtitleProviderOrder == "[\"jimaku\",\"subdl\"]")
        #expect(store.subtitleProviderEnabled == "{\"jimaku\":true,\"subdl\":true}")
    }

    @Test func malformedStoredSubtitleValuesFallBackToDefaultsAndReportIssues() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try await database.dbPool.write { db in
            try db.execute(
                sql: "INSERT INTO appPreference (key, value) VALUES (?, ?)",
                arguments: [AppPreferenceCatalog.subtitleAutoFindMode.name, Data("\"sometimes\"".utf8)]
            )
            try db.execute(
                sql: "INSERT INTO appPreference (key, value) VALUES (?, ?)",
                arguments: [AppPreferenceCatalog.subtitleAllowTitleMatching.name, Data("yes".utf8)]
            )
            try db.execute(
                sql: "INSERT INTO appPreference (key, value) VALUES (?, ?)",
                arguments: [AppPreferenceCatalog.subtitleProviderEnabled.name, Data("[true]".utf8)]
            )
        }
        let store = AppSettingsStore(dbPool: database.dbPool, networkPolicy: NetworkPolicyCenter())

        try await store.reload()

        #expect(store.subtitleAutoFindMode == SubtitleAutoFindModePreference.always.rawValue)
        #expect(store.subtitleAllowTitleMatching == false)
        #expect(store.subtitleProviderEnabled == "{\"jimaku\":true,\"subdl\":true}")
        let flagged = Set(store.loadIssues.map(\.key))
        #expect(flagged.contains(AppPreferenceCatalog.subtitleAutoFindMode.name))
        #expect(flagged.contains(AppPreferenceCatalog.subtitleAllowTitleMatching.name))
        #expect(flagged.contains(AppPreferenceCatalog.subtitleProviderEnabled.name))
    }

    @Test func explicitOptInsPersistAcrossReload() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = AppSettingsStore(dbPool: database.dbPool, networkPolicy: NetworkPolicyCenter())
        try await store.reload()
        try await store.set(
            SubtitleAutoFindModePreference.always.rawValue,
            for: AppPreferenceCatalog.subtitleAutoFindMode
        )
        try await store.set(true, for: AppPreferenceCatalog.subtitleAllowTitleMatching)

        let restored = AppSettingsStore(dbPool: database.dbPool, networkPolicy: NetworkPolicyCenter())
        try await restored.reload()

        #expect(restored.subtitleAutoFindMode == SubtitleAutoFindModePreference.always.rawValue)
        #expect(restored.subtitleAllowTitleMatching)
        #expect(restored.loadIssues.isEmpty)
    }

    @Test func invalidSubtitleAutoFindModeIsRejectedBeforeWriting() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = AppSettingsStore(dbPool: database.dbPool, networkPolicy: NetworkPolicyCenter())
        try await store.reload()

        await #expect(throws: AppPreferenceError.invalidValue(key: AppPreferenceCatalog.subtitleAutoFindMode.name)) {
            try await store.set("sometimes", for: AppPreferenceCatalog.subtitleAutoFindMode)
        }
        #expect(store.subtitleAutoFindMode == SubtitleAutoFindModePreference.always.rawValue)
    }
}
