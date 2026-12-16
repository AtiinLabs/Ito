import Foundation
import GRDB
import Testing
import ito_runner
@testable import Ito

struct SubtitleSeriesChoiceStoreTests {
    private let chosenAt = Date(timeIntervalSince1970: 1_700_000_000)

    private func media(_ id: String = "anime-1") -> MediaIdentity {
        MediaIdentity(pluginId: "plugin.anime", canonicalMediaId: id, mediaKind: .anime)
    }

    @Test func savedChoiceAndDelayPersistAcrossReopeningTheDatabase() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = SubtitleSeriesChoiceStore(dbPool: database.dbPool)
        let target = media()

        try await store.saveChoice(
            providerSeriesKey: "anilist:1234",
            seasonNumber: 2,
            episodeOffset: 12,
            family: SubtitleSeriesChoice.anilistFamily,
            for: target,
            chosenAt: chosenAt
        )
        let stored = try await store.setDelay(-1500, family: SubtitleSeriesChoice.anilistFamily, for: target)
        #expect(stored)

        let reopened = try DatabasePool(path: database.databaseURL.path)
        let restored = SubtitleSeriesChoiceStore(dbPool: reopened)
        let choice = try #require(
            try await restored.choice(for: target, family: SubtitleSeriesChoice.anilistFamily)
        )

        #expect(choice.providerSeriesKey == "anilist:1234")
        #expect(choice.seasonNumber == 2)
        #expect(choice.episodeOffset == 12)
        #expect(choice.delayMilliseconds == -1500)
        #expect(choice.chosenAt == chosenAt)
    }

    @Test func settingDelayWithoutAChoiceReportsFalseAndStoresNothing() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = SubtitleSeriesChoiceStore(dbPool: database.dbPool)
        let target = media()

        let stored = try await store.setDelay(750, family: SubtitleSeriesChoice.anilistFamily, for: target)

        #expect(stored == false)
        #expect(try await store.choice(for: target, family: SubtitleSeriesChoice.anilistFamily) == nil)
    }

    @Test func resavingChoiceKeepsTheDelayButReplacesTheSeriesIdentity() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = SubtitleSeriesChoiceStore(dbPool: database.dbPool)
        let target = media()
        let family = SubtitleSeriesChoice.anilistFamily

        try await store.saveChoice(
            providerSeriesKey: "anilist:1234",
            seasonNumber: 1,
            episodeOffset: 0,
            family: family,
            for: target,
            chosenAt: chosenAt
        )
        _ = try await store.setDelay(2000, family: family, for: target)
        try await store.saveChoice(
            providerSeriesKey: "anilist:5678",
            seasonNumber: nil,
            episodeOffset: 24,
            family: family,
            for: target,
            chosenAt: chosenAt.addingTimeInterval(60)
        )

        let choice = try #require(try await store.choice(for: target, family: family))
        #expect(choice.providerSeriesKey == "anilist:5678")
        #expect(choice.seasonNumber == nil)
        #expect(choice.episodeOffset == 24)
        #expect(choice.delayMilliseconds == 2000)
    }

    @Test func removingChoiceDropsItsDelaySoANewChoiceStartsAtZero() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = SubtitleSeriesChoiceStore(dbPool: database.dbPool)
        let target = media()
        let family = SubtitleSeriesChoice.anilistFamily

        try await store.saveChoice(
            providerSeriesKey: "anilist:1234",
            seasonNumber: nil,
            episodeOffset: 0,
            family: family,
            for: target,
            chosenAt: chosenAt
        )
        _ = try await store.setDelay(3000, family: family, for: target)
        try await store.removeChoice(family: family, for: target)
        #expect(try await store.choice(for: target, family: family) == nil)

        try await store.saveChoice(
            providerSeriesKey: "anilist:1234",
            seasonNumber: nil,
            episodeOffset: 0,
            family: family,
            for: target,
            chosenAt: chosenAt
        )

        let choice = try #require(try await store.choice(for: target, family: family))
        #expect(choice.delayMilliseconds == 0)
    }

    @Test func choicesAndDelaysAreScopedToTheirOwnMediaAndFamily() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = SubtitleSeriesChoiceStore(dbPool: database.dbPool)
        let watched = media("anime-1")
        let other = media("anime-2")
        let family = SubtitleSeriesChoice.anilistFamily

        try await store.saveChoice(
            providerSeriesKey: "anilist:1234",
            seasonNumber: nil,
            episodeOffset: 0,
            family: family,
            for: watched,
            chosenAt: chosenAt
        )
        _ = try await store.setDelay(900, family: family, for: watched)

        #expect(try await store.choice(for: other, family: family) == nil)
        #expect(try await store.choice(for: watched, family: "mal") == nil)
        let choice = try #require(try await store.choice(for: watched, family: family))
        #expect(choice.delayMilliseconds == 900)
    }

    @Test func exportCarriesEverySavedChoiceWithItsDelayAndSeriesIdentity() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try await database.insertCompleteAppPreferenceCatalog()
        let store = SubtitleSeriesChoiceStore(dbPool: database.dbPool)
        try await store.saveChoice(
            providerSeriesKey: "anilist:1234",
            seasonNumber: 2,
            episodeOffset: 12,
            family: SubtitleSeriesChoice.anilistFamily,
            for: media("anime-1"),
            chosenAt: chosenAt
        )
        _ = try await store.setDelay(-1500, family: SubtitleSeriesChoice.anilistFamily, for: media("anime-1"))
        try await store.saveChoice(
            providerSeriesKey: "anilist:9",
            seasonNumber: nil,
            episodeOffset: 0,
            family: SubtitleSeriesChoice.anilistFamily,
            for: media("anime-2"),
            chosenAt: chosenAt
        )
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SubtitleSeriesChoiceBackupTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("choices.itobackup")

        try await BackupExportOperation(
            dbPool: database.dbPool,
            sourceDatabaseURL: database.databaseURL,
            standardApplicationDomain: "test.app",
            readinessGate: {}
        ).export(to: url)

        let exported = try DatabaseQueue(path: url.path)
        defer { try? exported.close() }
        let rows = try await exported.read { db in
            try BackupSubtitleSeriesChoice.order(Column("canonicalMediaId")).fetchAll(db)
        }
        #expect(rows.map(\.canonicalMediaId) == ["anime-1", "anime-2"])
        let first = try #require(rows.first)
        #expect(first.pluginId == "plugin.anime")
        #expect(first.family == SubtitleSeriesChoice.anilistFamily)
        #expect(first.providerSeriesKey == "anilist:1234")
        #expect(first.seasonNumber == 2)
        #expect(first.episodeOffset == 12)
        #expect(first.delayMilliseconds == -1500)
        #expect(first.chosenAt == chosenAt)
        let second = try #require(rows.last)
        #expect(second.seasonNumber == nil)
        #expect(second.delayMilliseconds == 0)
    }
}

struct SubtitleSeriesChoiceRestoreTests {
    private static let restoredAt = Date(timeIntervalSince1970: 1_700_000_000)
    private static let plugin = "plugin.anime"

    private static func choice(
        canonicalMediaId: String = "anime-1",
        family: String = SubtitleSeriesChoice.anilistFamily,
        providerSeriesKey: String = "anilist:1234",
        seasonNumber: Int? = 2
    ) -> BackupSubtitleSeriesChoice {
        BackupSubtitleSeriesChoice(
            pluginId: plugin,
            canonicalMediaId: canonicalMediaId,
            family: family,
            providerSeriesKey: providerSeriesKey,
            seasonNumber: seasonNumber,
            episodeOffset: 12,
            delayMilliseconds: -1500,
            chosenAt: restoredAt
        )
    }

    private static func backup(_ choices: [BackupSubtitleSeriesChoice]) -> ImportedBackup {
        ImportedBackup(
            metadata: BackupMetadataRecord(formatVersion: 1, createdAt: restoredAt),
            capabilities: [
                BackupCapabilityRecord(component: .subtitleSeriesChoices, representation: .representedNonempty)
            ],
            subtitleSeriesChoices: choices
        )
    }

    private static func operation(_ pool: DatabasePool) -> ComponentAwareBackupRestoreOperation {
        ComponentAwareBackupRestoreOperation(
            dbPool: pool,
            standardApplicationDomain: "test.app",
            operationIdProvider: { "generated" },
            now: { restoredAt }
        )
    }

    private static func storedChoices(_ database: TestDatabase) throws -> [BackupSubtitleSeriesChoice] {
        try database.dbPool.read { db in
            try BackupSubtitleSeriesChoice.order(Column("canonicalMediaId")).fetchAll(db)
        }
    }

    private static func assertRejected(_ rows: [BackupSubtitleSeriesChoice], code: String) async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        await #expect(throws: BackupPreflightError.rejected(
            .invalidComponentData(component: .subtitleSeriesChoices, code: code)
        )) {
            _ = try await Self.operation(database.dbPool).restore(Self.backup(rows), mode: .merge)
        }
        #expect(try Self.storedChoices(database).isEmpty)
    }

    @Test func exportedChoicesRestoreIntoAFreshDatabaseUnchanged() async throws {
        let source = try TestDatabase()
        defer { source.cleanup() }
        try await source.insertCompleteAppPreferenceCatalog()
        let store = SubtitleSeriesChoiceStore(dbPool: source.dbPool)
        let first = MediaIdentity(pluginId: Self.plugin, canonicalMediaId: "anime-1", mediaKind: .anime)
        let second = MediaIdentity(pluginId: Self.plugin, canonicalMediaId: "anime-2", mediaKind: .anime)
        try await store.saveChoice(
            providerSeriesKey: "anilist:1234",
            seasonNumber: 2,
            episodeOffset: 12,
            family: SubtitleSeriesChoice.anilistFamily,
            for: first,
            chosenAt: Self.restoredAt
        )
        _ = try await store.setDelay(-1500, family: SubtitleSeriesChoice.anilistFamily, for: first)
        try await store.saveChoice(
            providerSeriesKey: "anilist:9",
            seasonNumber: nil,
            episodeOffset: 0,
            family: SubtitleSeriesChoice.anilistFamily,
            for: second,
            chosenAt: Self.restoredAt
        )
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SubtitleSeriesChoiceRestoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("choices.itobackup")
        try await BackupExportOperation(
            dbPool: source.dbPool,
            sourceDatabaseURL: source.databaseURL,
            standardApplicationDomain: "test.app",
            readinessGate: {}
        ).export(to: url)

        let imported = try await ItoNativeImporter(standardApplicationDomain: "test.app").parse(url: url)
        let target = try TestDatabase()
        defer { target.cleanup() }
        let report = try await Self.operation(target.dbPool).restore(imported, mode: .merge)

        let outcome = try #require(report.outcomes.first { $0.component == .subtitleSeriesChoices })
        #expect(outcome.inserted == 2)
        let original = try Self.storedChoices(source)
        let restored = try Self.storedChoices(target)
        #expect(original.count == 2)
        #expect(restored == original)
    }

    @Test func emptyProviderSeriesKeyIsRejectedBeforeAnyRowIsStored() async throws {
        try await Self.assertRejected([Self.choice(providerSeriesKey: "")], code: "invalidChoice")
    }

    @Test func negativeSeasonNumberIsRejectedBeforeAnyRowIsStored() async throws {
        try await Self.assertRejected([Self.choice(seasonNumber: -1)], code: "invalidChoice")
    }

    @Test func emptyFamilyIsRejectedBeforeAnyRowIsStored() async throws {
        try await Self.assertRejected([Self.choice(family: "")], code: "invalidChoice")
    }

    @Test func duplicateChoiceKeysInOneBackupAreRejectedWithoutStoringAnyRow() async throws {
        try await Self.assertRejected(
            [Self.choice(providerSeriesKey: "anilist:1234"), Self.choice(providerSeriesKey: "anilist:9")],
            code: "duplicateChoice"
        )
    }

    @Test func aBackupOverTheRowLimitIsRejectedWithoutStoringAnyRow() async throws {
        let rows = (0...BackupSubtitleSeriesChoice.maximumCount).map { Self.choice(canonicalMediaId: "anime-\($0)") }
        try await Self.assertRejected(rows, code: "invalidChoice")
    }
}
