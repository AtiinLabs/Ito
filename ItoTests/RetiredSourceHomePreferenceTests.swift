import Foundation
import GRDB
import Testing
@testable import Ito

struct RetiredSourceHomePreferenceTests {
    @Test func retiredSourceHomeLayoutKeyRemainsAnOptionalRestoreSchemaEntry() throws {
        let retired = AppPreferenceCatalogEntry.retiredSourceHomeWideLayout
        #expect(retired.rawValue == "Ito.SourceHomeWideLayout")
        #expect(retired.isOptionalInBackupCatalog)
        #expect(!retired.hasLegacyDefaultsSource)
        #expect(!retired.materializesDefaultWhenAbsent)
        #expect(!AppPreferenceCatalogEntry.materializedEntries.contains(retired))
        #expect(retired.acceptsLegacyValue("SideBySide"))
        #expect(retired.acceptsLegacyValue("Stacked"))
        #expect(!retired.acceptsLegacyValue("Unknown"))
        let oldBackupKeys = AppPreferenceCatalogEntry.backupRequiredKeys.union([retired.rawValue])
        #expect(AppPreferenceCatalogEntry.isCompleteBackupKeySet(oldBackupKeys))
    }

    @Test func restoreAcceptsBackupContainingRetiredSourceHomePreference() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let retiredKey = "Ito.SourceHomeWideLayout"
        let preferences = AppPreferenceCatalogEntry.allCases
            .filter { !$0.isOptionalInBackupCatalog }
            .map { AppPreference(key: $0.rawValue, value: $0.canonicalDefaultJSON) }
            + [AppPreference(key: retiredKey, value: Data("\"Stacked\"".utf8))]
        let backup = ImportedBackup(
            metadata: BackupMetadataRecord(formatVersion: 1, createdAt: Date(timeIntervalSince1970: 1)),
            capabilities: [BackupCapabilityRecord(component: .scalarAppPreferences, representation: .representedNonempty)],
            preferences: preferences
        )
        let operation = ComponentAwareBackupRestoreOperation(
            dbPool: database.dbPool,
            standardApplicationDomain: "test.app",
            operationIdProvider: { "retired-preference" },
            now: { Date(timeIntervalSince1970: 2) }
        )

        _ = try await operation.restore(backup, mode: .merge, operationId: "retired-preference")

        let restored = try await database.dbPool.read { db in
            try AppPreference.fetchOne(db, key: retiredKey)
        }
        #expect(restored == AppPreference(key: retiredKey, value: Data("\"Stacked\"".utf8)))
    }
}
