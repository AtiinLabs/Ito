import Foundation
import GRDB
import Security
import Testing
import ito_runner
@testable import Ito

@Suite(.serialized)
struct SubtitleCredentialStoreTests {
    private static let productionService = "moe.itoapp.ito.subtitles.credential"

    @Test func savedKeyIsReadBackForItsProviderAndNeverStoredUnderAnotherAccount() async throws {
        let client = ScriptedSubtitleKeychainClient(copyResults: [(errSecSuccess, Data("jimaku-key".utf8))])
        let store = SubtitleCredentialStore(client: client)

        try await store.setKey("jimaku-key", for: .jimaku)
        let key = try await store.key(for: .jimaku)

        #expect(key == "jimaku-key")
        #expect(client.recordedOperations.contains(.update(service: Self.productionService, account: "jimaku")))
        #expect(client.recordedOperations.allSatisfy { operation in
            switch operation {
            case .copy(_, let account), .update(_, let account), .add(_, let account), .delete(_, let account):
                account == "jimaku"
            }
        })
    }

    @Test func missingKeyReadsAsNilInsteadOfAnError() async throws {
        let store = SubtitleCredentialStore(client: ScriptedSubtitleKeychainClient())

        let key = try await store.key(for: .subdl)

        #expect(key == nil)
    }

    @Test func emptyStoredDataIsReportedAsInvalidNotAsAKey() async throws {
        let client = ScriptedSubtitleKeychainClient(copyResults: [(errSecSuccess, Data())])
        let store = SubtitleCredentialStore(client: client)

        await #expect(throws: SubtitleCredentialStoreError.invalidData) {
            try await store.key(for: .jimaku)
        }
    }

    @Test func emptyKeyIsRejectedWithoutTouchingTheKeychain() async throws {
        let client = ScriptedSubtitleKeychainClient()
        let store = SubtitleCredentialStore(client: client)

        await #expect(throws: SubtitleCredentialStoreError.invalidData) {
            try await store.setKey("", for: .jimaku)
        }
        #expect(client.recordedOperations.isEmpty)
    }

    @Test func failedKeychainStatusesMapToTypedErrorsWithTheirOSStatus() async throws {
        let client = ScriptedSubtitleKeychainClient(
            copyResults: [(errSecInteractionNotAllowed, nil), (errSecAuthFailed, nil), (errSecParam, nil)]
        )
        let store = SubtitleCredentialStore(client: client)

        await #expect(throws: SubtitleCredentialStoreError.protectedDataUnavailable(errSecInteractionNotAllowed)) {
            try await store.key(for: .jimaku)
        }
        await #expect(throws: SubtitleCredentialStoreError.accessDenied(errSecAuthFailed)) {
            try await store.key(for: .jimaku)
        }
        await #expect(throws: SubtitleCredentialStoreError.configuration(errSecParam)) {
            try await store.key(for: .jimaku)
        }
    }

    @Test func unknownKeychainStatusKeepsItsOperationForDiagnosis() async throws {
        let client = ScriptedSubtitleKeychainClient(deleteResults: [errSecIO])
        let store = SubtitleCredentialStore(client: client)

        await #expect(throws: SubtitleCredentialStoreError.unexpected(operation: .delete, status: errSecIO)) {
            try await store.removeKey(for: .jimaku)
        }
    }

    @Test func saveAndRemoveReplaceTheCredentialEpochSoStaleRequestsCanBeDetected() async throws {
        let client = ScriptedSubtitleKeychainClient()
        let store = SubtitleCredentialStore(client: client)
        let initial = await store.credentialEpoch

        try await store.setKey("first", for: .jimaku)
        let afterSave = await store.credentialEpoch
        try await store.removeKey(for: .jimaku)
        let afterRemove = await store.credentialEpoch

        #expect(afterSave != initial)
        #expect(afterRemove != afterSave)
    }

    @Test func failedSaveLeavesTheCredentialEpochUnchanged() async throws {
        let client = ScriptedSubtitleKeychainClient(updateResults: [errSecAuthFailed])
        let store = SubtitleCredentialStore(client: client)
        let before = await store.credentialEpoch

        await #expect(throws: SubtitleCredentialStoreError.accessDenied(errSecAuthFailed)) {
            try await store.setKey("rejected", for: .jimaku)
        }

        #expect(await store.credentialEpoch == before)
    }

    @Test func removingAMissingKeyIsNotAnError() async throws {
        let client = ScriptedSubtitleKeychainClient(deleteResults: [errSecItemNotFound])
        let store = SubtitleCredentialStore(client: client)

        try await store.removeKey(for: .subdl)

        #expect(client.recordedOperations == [.delete(service: Self.productionService, account: "subdl")])
    }

    @Test func duplicateItemWithADifferentStoredKeyIsOverwritten() async throws {
        let client = ScriptedSubtitleKeychainClient(
            copyResults: [(errSecSuccess, Data("stale".utf8))],
            updateResults: [errSecItemNotFound, errSecSuccess],
            addResults: [errSecDuplicateItem]
        )
        let store = SubtitleCredentialStore(client: client)

        try await store.setKey("fresh", for: .jimaku)

        #expect(client.recordedOperations == [
            .update(service: Self.productionService, account: "jimaku"),
            .add(service: Self.productionService, account: "jimaku"),
            .copy(service: Self.productionService, account: "jimaku"),
            .update(service: Self.productionService, account: "jimaku")
        ])
    }

    @Test func credentialLookupReturnsTheStoredSecretForTheProvider() async throws {
        let client = ScriptedSubtitleKeychainClient(copyResults: [(errSecSuccess, Data("subdl-key".utf8))])
        let store = SubtitleCredentialStore(client: client)

        let credential = await store.credential(for: .subdl)

        #expect(credential?.provider == .subdl)
        #expect(credential?.secret == "subdl-key")
    }

    @Test func credentialLookupFailureReadsAsNoCredentialWithoutThrowing() async throws {
        let client = ScriptedSubtitleKeychainClient(copyResults: [(errSecInteractionNotAllowed, nil)])
        let store = SubtitleCredentialStore(client: client)

        let credential = await store.credential(for: .jimaku)

        #expect(credential == nil)
    }
}

@MainActor
@Suite(.serialized)
struct SubtitleCredentialResetTests {
    @Test func firstRunSetupClearsSubtitleKeysAndLeavesTrackerTokensAlone() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let keychain = SharedKeychainFake()
        let subtitles = SubtitleCredentialStore(client: keychain)
        let tracker = KeychainTrackerCredentialStore(client: keychain)
        try await subtitles.setKey("jimaku-key", for: .jimaku)
        try await tracker.setToken("anilist-token", for: "anilist")

        try await Self.firstRunSetup(subtitles: subtitles).prepare(dbPool: database.dbPool)

        #expect(try await subtitles.key(for: .jimaku) == nil)
        #expect(try await tracker.token(for: "anilist") == "anilist-token")
        let records = try await database.dbPool.read { try FirstRunSetupRecord.fetchCount($0) }
        #expect(records == 1)
    }

    @Test func aLockedSubtitleKeychainDefersFirstRunSetupUntilARetrySucceeds() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let locked = ScriptedSubtitleKeychainClient(deleteResults: [errSecInteractionNotAllowed])
        try await Self.firstRunSetup(subtitles: SubtitleCredentialStore(client: locked))
            .prepare(dbPool: database.dbPool)
        let recordsAfterDeferral = try await database.dbPool.read { try FirstRunSetupRecord.fetchCount($0) }
        let repositoriesAfterDeferral = try await database.dbPool.read { try RepositoryRecord.fetchCount($0) }
        #expect(recordsAfterDeferral == 0)
        #expect(repositoriesAfterDeferral == 0)

        let subtitles = SubtitleCredentialStore(client: SharedKeychainFake())
        try await subtitles.setKey("jimaku-key", for: .jimaku)
        try await Self.firstRunSetup(subtitles: subtitles).prepare(dbPool: database.dbPool)

        #expect(try await subtitles.key(for: .jimaku) == nil)
        let recordsAfterRetry = try await database.dbPool.read { try FirstRunSetupRecord.fetchCount($0) }
        #expect(recordsAfterRetry == 1)
    }

    @Test func wipeRestoreClearsSubtitleKeysButKeepsTrackerTokens() async throws {
        let keychain = SharedKeychainFake()
        let subtitles = SubtitleCredentialStore(client: keychain)
        let tracker = KeychainTrackerCredentialStore(client: keychain)
        try await subtitles.setKey("jimaku-key", for: .jimaku)
        try await tracker.setToken("anilist-token", for: "anilist")
        let source = try TestDatabase()
        defer { source.cleanup() }
        let backup = try await Self.exportBackup(from: source)
        let target = try TestDatabase()
        defer { target.cleanup() }
        let manager = Self.makeManager(target: target) { try await subtitles.removeAllKeys() }

        _ = try await manager.restoreBackup(from: backup, mode: .wipe)

        #expect(try await subtitles.key(for: .jimaku) == nil)
        #expect(try await tracker.token(for: "anilist") == "anilist-token")
    }

    @Test func mergeRestoreLeavesSubtitleKeysInPlace() async throws {
        let keychain = SharedKeychainFake()
        let subtitles = SubtitleCredentialStore(client: keychain)
        try await subtitles.setKey("jimaku-key", for: .jimaku)
        let source = try TestDatabase()
        defer { source.cleanup() }
        let backup = try await Self.exportBackup(from: source)
        let target = try TestDatabase()
        defer { target.cleanup() }
        let manager = Self.makeManager(target: target) { try await subtitles.removeAllKeys() }

        _ = try await manager.restoreBackup(from: backup, mode: .merge)

        #expect(try await subtitles.key(for: .jimaku) == "jimaku-key")
    }

    @Test func aFailedSubtitleEraseAfterAWipeKeepsTheCommittedRestore() async throws {
        let source = try TestDatabase()
        defer { source.cleanup() }
        try await SubtitleSeriesChoiceStore(dbPool: source.dbPool).saveChoice(
            providerSeriesKey: "anilist:1234",
            seasonNumber: nil,
            episodeOffset: 0,
            family: SubtitleSeriesChoice.anilistFamily,
            for: Self.anime(),
            chosenAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let backup = try await Self.exportBackup(from: source)
        let target = try TestDatabase()
        defer { target.cleanup() }
        let manager = Self.makeManager(target: target) {
            throw SubtitleCredentialStoreError.accessDenied(errSecInteractionNotAllowed)
        }

        _ = try await manager.restoreBackup(from: backup, mode: .wipe)

        let restored = try await SubtitleSeriesChoiceStore(dbPool: target.dbPool)
            .choice(for: Self.anime(), family: SubtitleSeriesChoice.anilistFamily)
        #expect(restored?.providerSeriesKey == "anilist:1234")
    }

    private static func anime() -> MediaIdentity {
        MediaIdentity(pluginId: "plugin.anime", canonicalMediaId: "anime-1", mediaKind: .anime)
    }

    private static func firstRunSetup(subtitles: SubtitleCredentialStore) -> FirstRunSetupBootstrapExtension {
        FirstRunSetupBootstrapExtension(
            secrets: PluginSecretStore(keychain: InMemoryPluginSecretKeychain()),
            cookies: PluginCookieJar(keychain: InMemoryPluginSecretKeychain()),
            tokens: PluginSecretStore(keychain: InMemoryPluginSecretKeychain()),
            trust: PluginTrustStore(keychain: InMemoryPluginSecretKeychain()),
            subtitleCredentials: subtitles
        )
    }

    private static func exportBackup(from source: TestDatabase) async throws -> URL {
        try await source.insertCompleteAppPreferenceCatalog()
        let url = source.databaseURL.deletingLastPathComponent()
            .appendingPathComponent("reset-\(UUID().uuidString).itobackup")
        try await BackupExportOperation(
            dbPool: source.dbPool,
            sourceDatabaseURL: source.databaseURL,
            standardApplicationDomain: "test.app",
            readinessGate: {}
        ).export(to: url)
        return url
    }

    private static func makeManager(
        target: TestDatabase,
        eraseSubtitleCredentials: @escaping @Sendable () async throws -> Void
    ) -> BackupManager {
        let noOperation: BackupRestoreRefresher.RefreshOperations.Operation = {}
        let refresher = BackupRestoreRefresher(
            dbPool: target.dbPool,
            operations: .init(
                appSettings: noOperation,
                pluginIdentity: noOperation,
                pluginSettings: noOperation,
                repositories: noOperation,
                userImporterAliases: noOperation,
                library: noOperation,
                history: noOperation,
                readProgress: noOperation,
                trackerLinks: noOperation,
                updateBadges: noOperation,
                storage: noOperation,
                appearance: noOperation
            )
        )
        return BackupManager(
            dbPool: target.dbPool,
            sourceDatabaseURL: target.databaseURL,
            exportReadiness: {},
            restoreRefresher: refresher,
            pluginSecrets: PluginSecretStore(keychain: InMemoryPluginSecretKeychain()),
            eraseSubtitleCredentials: eraseSubtitleCredentials
        )
    }
}

nonisolated private final class ScriptedSubtitleKeychainClient: KeychainSecurityClient, @unchecked Sendable {
    nonisolated enum Operation: Equatable {
        case copy(service: String, account: String)
        case update(service: String, account: String)
        case add(service: String, account: String)
        case delete(service: String, account: String)
    }

    private let lock = NSLock()
    private var copyResults: [(OSStatus, Data?)]
    private var updateResults: [OSStatus]
    private var addResults: [OSStatus]
    private var deleteResults: [OSStatus]
    private var operations: [Operation] = []

    init(
        copyResults: [(OSStatus, Data?)] = [],
        updateResults: [OSStatus] = [],
        addResults: [OSStatus] = [],
        deleteResults: [OSStatus] = []
    ) {
        self.copyResults = copyResults
        self.updateResults = updateResults
        self.addResults = addResults
        self.deleteResults = deleteResults
    }

    var recordedOperations: [Operation] {
        lock.withLock { operations }
    }

    func copyTokenData(service: String, account: String) -> (OSStatus, Data?) {
        lock.withLock {
            operations.append(.copy(service: service, account: account))
            return copyResults.isEmpty ? (errSecItemNotFound, nil) : copyResults.removeFirst()
        }
    }

    func updateTokenData(_ data: Data, service: String, account: String) -> OSStatus {
        lock.withLock {
            operations.append(.update(service: service, account: account))
            return updateResults.isEmpty ? errSecSuccess : updateResults.removeFirst()
        }
    }

    func addTokenData(_ data: Data, service: String, account: String) -> OSStatus {
        lock.withLock {
            operations.append(.add(service: service, account: account))
            return addResults.isEmpty ? errSecSuccess : addResults.removeFirst()
        }
    }

    func deleteTokenData(service: String, account: String) -> OSStatus {
        lock.withLock {
            operations.append(.delete(service: service, account: account))
            return deleteResults.isEmpty ? errSecSuccess : deleteResults.removeFirst()
        }
    }
}

nonisolated private final class SharedKeychainFake: KeychainSecurityClient, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    func copyTokenData(service: String, account: String) -> (OSStatus, Data?) {
        lock.withLock {
            guard let data = items[Self.itemKey(service, account)] else {
                return (errSecItemNotFound, nil)
            }
            return (errSecSuccess, data)
        }
    }

    func updateTokenData(_ data: Data, service: String, account: String) -> OSStatus {
        lock.withLock {
            let itemKey = Self.itemKey(service, account)
            guard items[itemKey] != nil else { return errSecItemNotFound }
            items[itemKey] = data
            return errSecSuccess
        }
    }

    func addTokenData(_ data: Data, service: String, account: String) -> OSStatus {
        lock.withLock {
            let itemKey = Self.itemKey(service, account)
            guard items[itemKey] == nil else { return errSecDuplicateItem }
            items[itemKey] = data
            return errSecSuccess
        }
    }

    func deleteTokenData(service: String, account: String) -> OSStatus {
        lock.withLock {
            items.removeValue(forKey: Self.itemKey(service, account)) == nil ? errSecItemNotFound : errSecSuccess
        }
    }

    private static func itemKey(_ service: String, _ account: String) -> String {
        "\(service)/\(account)"
    }
}
