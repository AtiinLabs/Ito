import Foundation
import GRDB
import Testing
@testable import Ito

/// Who gets first-run onboarding: only a database created by the launch that opens it.
struct OnboardingStateTests {
    private func storedState(in queue: DatabaseQueue) throws -> String? {
        try queue.read { db in try String.fetchOne(db, sql: "SELECT state FROM onboardingState WHERE id = 1") }
    }

    private func storedState(atPath path: String) throws -> String? {
        let queue = try DatabaseQueue(path: path)
        defer { try? queue.close() }
        return try storedState(in: queue)
    }

    private func makeScratchDatabasePath() -> (directory: URL, path: String) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnboardingStateTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory, directory.appendingPathComponent("ItoLibrary.sqlite").path)
    }

    private func lenientConfiguration() -> Configuration {
        var configuration = Configuration()
        configuration.acceptsDoubleQuotedStringLiterals = true
        return configuration
    }

    @Test func aDatabaseCreatedByThisLaunchStartsNotStarted() throws {
        let scratch = makeScratchDatabasePath()
        defer { try? FileManager.default.removeItem(at: scratch.directory) }

        let createdFromEmpty = try AppDatabase.migrate(databaseAt: scratch.path)

        #expect(createdFromEmpty)
        #expect(try storedState(atPath: scratch.path) == "notStarted")
    }

    @Test func aDatabaseThatMigratedBeforeIsCompletedAndStaysSo() throws {
        let scratch = makeScratchDatabasePath()
        defer { try? FileManager.default.removeItem(at: scratch.directory) }
        // An installation from before the marker existed: migrated through v30 by an earlier build.
        let earlier = try DatabaseQueue(path: scratch.path, configuration: lenientConfiguration())
        try AppDatabase.makeMigrator().migrate(earlier, upTo: "v30")
        try earlier.close()

        let createdFromEmpty = try AppDatabase.migrate(databaseAt: scratch.path)

        #expect(!createdFromEmpty)
        #expect(try storedState(atPath: scratch.path) == "completed")
        // Opening it again changes nothing.
        #expect(try AppDatabase.migrate(databaseAt: scratch.path) == false)
        #expect(try storedState(atPath: scratch.path) == "completed")
    }

    @Test func aDatabaseBuiltOnlyByTheMigratorIsCompleted() throws {
        let queue = try DatabaseQueue(configuration: lenientConfiguration())
        try AppDatabase.makeMigrator().migrate(queue)
        #expect(try storedState(in: queue) == "completed")
    }

    @Test func recordingNeverMovesTheStateBackwardsAndIsIdempotent() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = OnboardingStateStore(dbPool: database.dbPool)
        #expect(store.currentState() == .notStarted)

        try await store.record(.choosing)
        #expect(store.currentState() == .choosing)
        try await store.record(.choosing)
        try await store.record(.notStarted)
        #expect(store.currentState() == .choosing)

        try await store.record(.trackers)
        #expect(store.currentState() == .trackers)
        try await store.record(.choosing)
        #expect(store.currentState() == .trackers)

        try await store.record(.completed)
        try await store.record(.completed)
        #expect(store.currentState() == .completed)
        try await store.record(.choosing)
        try await store.record(.notStarted)
        #expect(store.currentState() == .completed)
    }

    @Test func aMissingRowOrTableReadsAsCompletedAndRecordingCannotReopenIt() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = OnboardingStateStore(dbPool: database.dbPool)
        try await database.dbPool.write { db in try db.execute(sql: "DELETE FROM onboardingState") }

        #expect(store.currentState() == .completed)
        try await store.record(.choosing)
        #expect(store.currentState() == .completed)

        try await database.dbPool.write { db in try db.execute(sql: "DROP TABLE onboardingState") }
        #expect(store.currentState() == .completed)
    }
}

struct OnboardingGateBootstrapExtensionTests {
    private func insertLegacyInboxRow(into dbPool: DatabasePool) async throws {
        try await dbPool.write { db in
            try LegacyDefaultsInboxRecord(
                sourceDomain: "domain",
                sourceKey: "key",
                valueType: "data",
                canonicalPayload: Data([1]),
                fingerprint: "inbox",
                expectedElementCount: 0,
                capturedAt: Date(timeIntervalSince1970: 1),
                lifecycleStatus: .captured
            ).insert(db)
        }
    }

    @Test func stateFromAPreDatabaseBuildCompletesOnboarding() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try await insertLegacyInboxRow(into: database.dbPool)

        try await OnboardingGateBootstrapExtension().prepare(dbPool: database.dbPool)

        #expect(OnboardingStateStore(dbPool: database.dbPool).currentState() == .completed)
    }

    @Test func pluginsAlreadyOnDiskCompleteOnboarding() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try await registerPlugin(in: database.dbPool)

        try await OnboardingGateBootstrapExtension().prepare(dbPool: database.dbPool)

        #expect(OnboardingStateStore(dbPool: database.dbPool).currentState() == .completed)
    }

    @Test func aPluginInstalledDuringOnboardingDoesNotEndIt() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = OnboardingStateStore(dbPool: database.dbPool)
        try await store.record(.choosing)
        try await registerPlugin(in: database.dbPool)

        try await OnboardingGateBootstrapExtension().prepare(dbPool: database.dbPool)

        #expect(store.currentState() == .choosing)
    }

    private func registerPlugin(in dbPool: DatabasePool) async throws {
        try await dbPool.write { db in
            try db.execute(
                sql: "INSERT INTO pluginIdentityRegistry (pluginId, manifestId, lastSeenAt) VALUES (?, ?, ?)",
                arguments: ["moe.itoapp.kavita", "moe.itoapp.kavita", Date(timeIntervalSince1970: 1)]
            )
        }
    }

    @Test func aFirstInstallWithNoLegacyStateStaysNotStarted() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }

        try await OnboardingGateBootstrapExtension().prepare(dbPool: database.dbPool)

        #expect(OnboardingStateStore(dbPool: database.dbPool).currentState() == .notStarted)
    }

    @Test func aStateOnboardingAlreadyReachedIsLeftAlone() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let store = OnboardingStateStore(dbPool: database.dbPool)
        try await store.record(.choosing)

        try await OnboardingGateBootstrapExtension().prepare(dbPool: database.dbPool)
        #expect(store.currentState() == .choosing)

        try await store.record(.completed)
        try await insertLegacyInboxRow(into: database.dbPool)
        try await OnboardingGateBootstrapExtension().prepare(dbPool: database.dbPool)
        #expect(store.currentState() == .completed)
    }
}

/// The marker belongs to this device: a backup never carries it, and restoring one never touches it.
struct OnboardingStateBackupTests {
    @Test func theMarkerIsNeverExportedAndARestoreLeavesItUntouched() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try await database.dbPool.write { db in
            for entry in AppPreferenceCatalogEntry.allCases {
                try AppPreference(canonicalDefaultOf: entry).insert(db)
            }
        }
        let store = OnboardingStateStore(dbPool: database.dbPool)

        let backupURL = database.databaseURL
            .deletingLastPathComponent()
            .appendingPathComponent("onboarding-state.itobackup")
        try await BackupExportOperation(
            dbPool: database.dbPool,
            sourceDatabaseURL: database.databaseURL,
            readinessGate: {}
        ).export(to: backupURL)

        let exported = try DatabaseQueue(path: backupURL.path)
        defer { try? exported.close() }
        #expect(try await exported.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM onboardingState") } == 0)
        // Exporting a snapshot leaves the live marker where it was.
        #expect(store.currentState() == .notStarted)

        let backup = try await ItoNativeImporter().parse(url: backupURL)
        _ = try await ComponentAwareBackupRestoreOperation(
            dbPool: database.dbPool,
            operationIdProvider: { "onboarding-restore" },
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        ).restore(backup, mode: .merge, operationId: "onboarding-restore")

        #expect(store.currentState() == .notStarted)
    }
}
