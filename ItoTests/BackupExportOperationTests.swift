import Foundation
import GRDB
import Testing
import ito_runner
@testable import Ito

struct BackupExportOperationTests {
    private let appDomain = "moe.itoapp.ito.tests"

    @Test func readinessFailurePublishesNothing() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let destination = try ExportDestination()
        defer { destination.cleanup() }
        let operation = BackupExportOperation(
            dbPool: database.dbPool,
            sourceDatabaseURL: database.databaseURL,
            standardApplicationDomain: appDomain,
            readinessGate: { throw InjectedFailure.readiness }
        )

        await #expect(throws: BackupExportError.incompleteMigration) {
            try await operation.export(to: destination.url)
        }

        #expect(!FileManager.default.fileExists(atPath: destination.url.path))
        #expect(try destination.stagingArtifacts().isEmpty)
    }

    @Test func sanitizedSnapshotPreservesEveryDurableComponentAndOpaqueValues() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try populateHostileSource(database.dbPool)
        let destination = try ExportDestination()
        defer { destination.cleanup() }
        let recorder = ExportPhaseRecorder(outputURL: destination.url)
        let operation = BackupExportOperation(
            dbPool: database.dbPool,
            sourceDatabaseURL: database.databaseURL,
            standardApplicationDomain: appDomain,
            readinessGate: {},
            clock: { Date(timeIntervalSince1970: 1_234) },
            faultHandler: { phase in recorder.record(phase) }
        )

        try await operation.export(to: destination.url)

        #expect(recorder.phases() == [
            .didCreateSnapshot,
            .didSanitize,
            .didValidate,
            .willPublish
        ])
        #expect(recorder.outputExistenceBeforePublication() == [false, false, false, false])
        #expect(FileManager.default.fileExists(atPath: destination.url.path))

        let exported = try DatabaseQueue(path: destination.url.path)
        defer { try? exported.close() }
        try await exported.read { db in
            for table in [
                "legacyDefaultsInbox",
                "legacyDefaultsOutcome",
                "legacyStateMigration",
                "pluginSettingMigrationAuthority",
                "backupRestoreJournal",
                "themeCache"
            ] {
                #expect(try rowCount(table, in: db) == 0)
            }

            let metadata = try BackupMetadataRecord.fetchAll(db)
            #expect(metadata.count == 1)
            #expect(metadata.first?.formatVersion == BackupExportOperation.currentFormatVersion)
            #expect(metadata.first?.createdAt == Date(timeIntervalSince1970: 1_234))

            let capabilities = try BackupCapabilityRecord.fetchAll(db)
            #expect(capabilities.count == BackupComponent.allCases.count)
            #expect(Set(capabilities.map(\.component)) == Set(BackupComponent.allCases))
            #expect(capabilities.filter {
                $0.component != .savedLibraryThumbnails && $0.component != .downloadPresets
                    && $0.component != .automaticDownloadRules
            }.allSatisfy { $0.representation == .representedNonempty })
            #expect(capabilities.first(where: { $0.component == .savedLibraryThumbnails })?.representation == .representedEmpty)
            #expect(capabilities.first(where: { $0.component == .downloadPresets })?.representation == .representedEmpty)
            #expect(capabilities.first(where: { $0.component == .automaticDownloadRules })?.representation == .representedEmpty)

            let pluginSecret = Data("opaque-plugin-secret".utf8)
            #expect(
                try Data.fetchOne(
                    db,
                    sql: "SELECT value FROM pluginSetting WHERE pluginId = 'plugin' AND key = ?",
                    arguments: [LegacyDefaultsSourceTuple.aniListAccessTokenKey]
                ) == pluginSecret
            )
            #expect(
                try Data.fetchOne(
                    db,
                    sql: "SELECT valuePayload FROM legacyStateArchive WHERE sourceDomain = 'plugin.domain'"
                ) == pluginSecret
            )
            #expect(
                try rowCount("legacyStateArchive", in: db) == 2
            )
            #expect(try rowCount("chapterBookmark", in: db) == 1)
            #expect(try rowCount("subtitleSeriesChoices", in: db) == 1)
            #expect(try rowCount("pluginSyncConfig", in: db) == 1)
            // The snapshot keeps the portable mapping by local list name, without local ids or the server scope.
            let mappings = try Row.fetchAll(db, sql: "SELECT * FROM pluginCategoryMapping")
            #expect(mappings.map { Set($0.columnNames) } == [["pluginId", "remoteCategoryId", "remoteName", "localCategoryName"]])
            #expect(mappings.map { $0["localCategoryName"] as String } == ["Category"])
            #expect(
                try rowCount("appPreference", in: db) == AppPreferenceCatalogEntry.allCases.count
            )
            #expect(
                Set(try String.fetchAll(db, sql: "SELECT key FROM appPreference"))
                    == Set(AppPreferenceCatalogEntry.allCases.map(\.rawValue))
            )
            #expect(
                try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM appPreference WHERE key = ?",
                    arguments: [LegacyDefaultsSourceTuple.aniListAccessTokenKey]
                ) == 0
            )
        }

        let publishedBytes = try Data(contentsOf: destination.url)
        #expect(publishedBytes.range(of: Data("archive-app-managed-secret".utf8)) == nil)
        #expect(publishedBytes.range(of: Data("preference-app-managed-secret".utf8)) == nil)
        #expect(publishedBytes.range(of: Data("opaque-plugin-secret".utf8)) != nil)

        let sourceCounts = try await database.dbPool.read { db in
            [
                try rowCount("legacyDefaultsInbox", in: db),
                try rowCount("backupRestoreJournal", in: db),
                try rowCount("themeCache", in: db),
                try rowCount("legacyStateArchive", in: db),
                try rowCount("appPreference", in: db),
                try rowCount("pluginSettingMigrationAuthority", in: db)
            ]
        }
        #expect(sourceCounts == [2, 1, 1, 3, AppPreferenceCatalogEntry.allCases.count + 1, 1])
    }

    @Test(arguments: ["bad-id", "control", "count", "kind", "order", "limit"])
    func invalidPresetSourceRefusesPublicationAndKeepsSource(problem: String) async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try await database.dbPool.write { db in
            // Simulate on-disk corruption that bypassed the normal writer and schema checks.
            try db.execute(sql: "PRAGMA ignore_check_constraints = ON")
            defer { try? db.execute(sql: "PRAGMA ignore_check_constraints = OFF") }
            for entry in AppPreferenceCatalogEntry.allCases {
                try insertPreference(entry, in: db)
            }
            for index in 0..<(problem == "limit" ? 21 : 1) {
                try DownloadPresetDefinitionRecord(
                    id: problem == "bad-id" ? "invalid" : UUID().uuidString,
                    name: problem == "control" ? "short\tname" : "Name",
                    windowKind: problem == "kind" ? "future" : "next",
                    positionCount: problem == "count" ? 1001 : 3,
                    sortIndex: problem == "order" ? 2 : index
                ).insert(db)
            }
        }
        let before = try await database.dbPool.read { db in try DownloadPresetDefinitionRecord.fetchAll(db) }
        let destination = try ExportDestination()
        defer { destination.cleanup() }
        let operation = BackupExportOperation(
            dbPool: database.dbPool,
            sourceDatabaseURL: database.databaseURL,
            standardApplicationDomain: appDomain,
            readinessGate: {}
        )
        await #expect(throws: BackupExportOperation.ValidationError.invalidDownloadPresets) {
            try await operation.export(to: destination.url)
        }
        #expect(!FileManager.default.fileExists(atPath: destination.url.path))
        #expect(try destination.stagingArtifacts().isEmpty)
        let after = try await database.dbPool.read { db in try DownloadPresetDefinitionRecord.fetchAll(db) }
        #expect(after == before)
    }

    @Test func emptyScalarCatalogRefusesPublication() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let destination = try ExportDestination()
        defer { destination.cleanup() }
        let operation = BackupExportOperation(
            dbPool: database.dbPool,
            sourceDatabaseURL: database.databaseURL,
            standardApplicationDomain: appDomain,
            readinessGate: {}
        )

        await #expect(throws: BackupExportOperation.ValidationError.invalidScalarPreferenceCatalog) {
            try await operation.export(to: destination.url)
        }

        #expect(!FileManager.default.fileExists(atPath: destination.url.path))
        #expect(try destination.stagingArtifacts().isEmpty)
    }

    @Test func partialScalarCatalogRefusesPublication() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try await database.dbPool.write { db in
            let entry = AppPreferenceCatalogEntry.appTheme
            try insertPreference(entry, in: db)
        }
        let destination = try ExportDestination()
        defer { destination.cleanup() }
        let operation = BackupExportOperation(
            dbPool: database.dbPool,
            sourceDatabaseURL: database.databaseURL,
            standardApplicationDomain: appDomain,
            readinessGate: {}
        )

        await #expect(throws: BackupExportOperation.ValidationError.invalidScalarPreferenceCatalog) {
            try await operation.export(to: destination.url)
        }

        #expect(!FileManager.default.fileExists(atPath: destination.url.path))
        #expect(try destination.stagingArtifacts().isEmpty)
    }

    @Test func unknownScalarKeyRefusesPublication() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try await database.dbPool.write { db in
            for entry in AppPreferenceCatalogEntry.allCases
                where entry != .libraryLayoutStyle {
                try insertPreference(entry, in: db)
            }
            try db.execute(
                sql: "INSERT INTO appPreference (key, value) VALUES ('unknown', X'31')"
            )
        }
        let destination = try ExportDestination()
        defer { destination.cleanup() }
        let operation = BackupExportOperation(
            dbPool: database.dbPool,
            sourceDatabaseURL: database.databaseURL,
            standardApplicationDomain: appDomain,
            readinessGate: {}
        )

        await #expect(throws: BackupExportOperation.ValidationError.invalidScalarPreferenceCatalog) {
            try await operation.export(to: destination.url)
        }

        #expect(!FileManager.default.fileExists(atPath: destination.url.path))
        #expect(try destination.stagingArtifacts().isEmpty)
    }

    @Test func invalidScalarValueRefusesPublication() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try await database.dbPool.write { db in
            try insertCompletePreferenceCatalog(in: db)
            try db.execute(
                sql: "UPDATE appPreference SET value = X'3939' WHERE key = ?",
                arguments: [AppPreferenceCatalogEntry.libraryLayoutStyle.rawValue]
            )
        }
        let destination = try ExportDestination()
        defer { destination.cleanup() }
        let operation = BackupExportOperation(
            dbPool: database.dbPool,
            sourceDatabaseURL: database.databaseURL,
            standardApplicationDomain: appDomain,
            readinessGate: {}
        )

        await #expect(throws: BackupExportOperation.ValidationError.invalidScalarPreferenceCatalog) {
            try await operation.export(to: destination.url)
        }

        #expect(!FileManager.default.fileExists(atPath: destination.url.path))
        #expect(try destination.stagingArtifacts().isEmpty)
    }

    @Test func publicationFailureDoesNotReplaceAnExistingPublishedFile() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try await database.dbPool.write { db in
            try insertCompletePreferenceCatalog(in: db)
        }
        let destination = try ExportDestination()
        defer { destination.cleanup() }
        let sentinel = Data("existing-backup".utf8)
        try sentinel.write(to: destination.url)
        let operation = BackupExportOperation(
            dbPool: database.dbPool,
            sourceDatabaseURL: database.databaseURL,
            standardApplicationDomain: appDomain,
            readinessGate: {},
            publisher: { _, _ in
                throw InjectedFailure.publication
            }
        )

        await #expect(throws: InjectedFailure.publication) {
            try await operation.export(to: destination.url)
        }

        #expect(try Data(contentsOf: destination.url) == sentinel)
        #expect(try destination.stagingArtifacts().isEmpty)
    }

    @Test func destinationSidecarsRejectPublicationAndPreserveExistingArtifacts() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let destination = try ExportDestination()
        defer { destination.cleanup() }
        let mainSentinel = Data("existing-main".utf8)
        let walSentinel = Data("existing-wal".utf8)
        try mainSentinel.write(to: destination.url)
        try walSentinel.write(to: destination.sidecarURL(suffix: "-wal"))
        let operation = BackupExportOperation(
            dbPool: database.dbPool,
            sourceDatabaseURL: database.databaseURL,
            standardApplicationDomain: appDomain,
            readinessGate: {}
        )

        await #expect(throws: BackupExportOperation.SafetyError.destinationSidecarsPresent) {
            try await operation.export(to: destination.url)
        }

        #expect(try Data(contentsOf: destination.url) == mainSentinel)
        #expect(try Data(contentsOf: destination.sidecarURL(suffix: "-wal")) == walSentinel)
        #expect(try destination.stagingArtifacts().isEmpty)
    }

    @Test func outputCannotAliasTheLiveDatabasePath() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try await database.dbPool.write { db in
            try db.execute(sql: "INSERT INTO repository (url) VALUES ('https://live.example')")
        }
        let operation = BackupExportOperation(
            dbPool: database.dbPool,
            sourceDatabaseURL: database.databaseURL,
            standardApplicationDomain: appDomain,
            readinessGate: { throw InjectedFailure.readiness }
        )

        await #expect(throws: BackupExportOperation.SafetyError.outputAliasesSourceDatabase) {
            try await operation.export(to: database.databaseURL)
        }

        let liveCount = try await database.dbPool.read { db in
            try rowCount("repository", in: db)
        }
        #expect(liveCount == 1)
    }

    @Test func outputCannotAliasTheLiveDatabaseThroughASymlink() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let aliasURL = database.databaseURL
            .deletingLastPathComponent()
            .appendingPathComponent("alias.itobackup")
        try FileManager.default.createSymbolicLink(
            at: aliasURL,
            withDestinationURL: database.databaseURL
        )
        let operation = BackupExportOperation(
            dbPool: database.dbPool,
            sourceDatabaseURL: database.databaseURL,
            standardApplicationDomain: appDomain,
            readinessGate: { throw InjectedFailure.readiness }
        )

        await #expect(throws: BackupExportOperation.SafetyError.outputAliasesSourceDatabase) {
            try await operation.export(to: aliasURL)
        }

        #expect(FileManager.default.fileExists(atPath: database.databaseURL.path))
        #expect(FileManager.default.fileExists(atPath: aliasURL.path))
    }

    private func populateHostileSource(_ dbPool: DatabasePool) throws {
        let pluginSecret = Data("opaque-plugin-secret".utf8)
        let archiveAppSecret = Data("archive-app-managed-secret".utf8)
        let preferenceAppSecret = Data("preference-app-managed-secret".utf8)
        try dbPool.write { db in
            try db.execute(
                sql: "INSERT INTO libraryCategory (id, name, sortOrder, isSystemCategory, createdAt) VALUES ('category', 'Category', 0, 0, 0)"
            )
            try db.execute(
                sql: "INSERT INTO libraryItem (id, title, pluginId, isAnime, rawPayload) VALUES ('plugin_media', 'Media', 'plugin', 0, X'01')"
            )
            try db.execute(
                sql: "INSERT INTO itemCategoryLink (itemId, categoryId, addedAt) VALUES ('plugin_media', 'category', 0)"
            )
            try db.execute(
                sql: "INSERT INTO chapterBookmark (pluginId, canonicalMediaId, mediaKind, chapterKey, createdAt) VALUES ('plugin', 'media', 'manga', 'chapter', 0)"
            )
            try db.execute(
                sql: """
                    INSERT INTO subtitleSeriesChoices
                        (pluginId, canonicalMediaId, family, providerSeriesKey, seasonNumber, episodeOffset, delayMilliseconds, chosenAt)
                    VALUES ('plugin', 'media', 'anilist', 'series-key', 2, 3, -250, 0)
                    """
            )
            try db.execute(
                sql: "INSERT INTO pluginSyncConfig (pluginId, outboundMask, inboundMask, updatedAt) VALUES ('plugin', 3, 1, 0)"
            )
            try db.execute(
                sql: """
                    INSERT INTO pluginCategoryMapping (pluginId, serverScopeId, remoteCategoryId, remoteName, itoCategoryId)
                    VALUES ('plugin', 'server', 'remote', 'Remote', 'category')
                    """
            )
            try db.execute(
                sql: "INSERT INTO readingHistory (id, mediaKey, title, pluginId, mediaKind, chapterKey, readAt) VALUES ('history', 'plugin_media', 'Media', 'plugin', 'manga', 'chapter', 0)"
            )
            try db.execute(
                sql: """
                    INSERT INTO sourceMapping
                        (canonicalProvider, canonicalMediaId, mediaType, pluginId,
                         pluginMediaKey, decision, matchMethod, confidence,
                         titleSnapshot, createdAt, updatedAt)
                    VALUES
                        ('anilist', '1', 'manga', 'plugin', 'media', 'discard',
                         'none', 1, 'Rejected', 0, 0)
                    """
            )
            try insertCompletePreferenceCatalog(in: db)
            try db.execute(
                sql: "INSERT INTO appPreference (key, value) VALUES (?, ?)",
                arguments: [
                    LegacyDefaultsSourceTuple.aniListAccessTokenKey,
                    preferenceAppSecret
                ]
            )
            try db.execute(
                sql: "INSERT INTO readProgressKey (pluginId, canonicalMediaId, mediaKind, chapterKey) VALUES ('plugin', 'media', 'manga', 'chapter')"
            )
            try db.execute(
                sql: "INSERT INTO trackerLink (pluginId, canonicalMediaId, mediaKind, providerId, remoteMediaId) VALUES ('plugin', 'media', 'manga', 'anilist', '1')"
            )
            try db.execute(
                sql: "INSERT INTO updateBadge (pluginId, canonicalMediaId, mediaKind, count) VALUES ('plugin', 'media', 'manga', 2)"
            )
            try db.execute(
                sql: "INSERT INTO repository (url) VALUES ('https://example.com/index.json')"
            )
            try db.execute(
                sql: "INSERT INTO pluginIdentityRegistry (pluginId, manifestId, lastSeenAt) VALUES ('plugin', 'plugin', 0)"
            )
            try db.execute(
                sql: "INSERT INTO pluginIdentityAlias (pluginId, aliasKind, aliasValue, suiteDomain, discoverySource, lastSeenAt) VALUES ('plugin', 'manifestId', 'plugin', 'plugin.domain', 'test', 0)"
            )
            try db.execute(
                sql: "INSERT INTO pluginMigrationAlias (foreignId, pluginId, updatedAt) VALUES ('foreign', 'plugin', 0)"
            )
            try db.execute(
                sql: "INSERT INTO pluginSetting (pluginId, key, value) VALUES ('plugin', ?, ?)",
                arguments: [LegacyDefaultsSourceTuple.aniListAccessTokenKey, pluginSecret]
            )
            try db.execute(
                sql: """
                    INSERT INTO legacyDefaultsInbox
                        (sourceDomain, sourceKey, valueType, canonicalPayload, fingerprint,
                         expectedElementCount, capturedAt, lifecycleStatus)
                    VALUES ('plugin.domain', 'authority-key', 'string', X'41',
                            'authority', 1, 0, 'resolved');
                    INSERT INTO pluginSetting (pluginId, key, value)
                    VALUES ('plugin', 'authority-key', X'41');
                    INSERT INTO pluginSettingMigrationAuthority
                        (pluginId, key, sourceDomain, sourceKey, sourceFingerprint)
                    VALUES ('plugin', 'authority-key', 'plugin.domain',
                            'authority-key', 'authority')
                    """
            )
            try db.execute(
                sql: "INSERT INTO legacyUnscopedMediaState (sourceKey, legacyMediaId, canonicalPayload, candidates, fingerprint) VALUES ('progress', 'media', X'01', X'02', 'unscoped')"
            )
            try insertArchive(
                domain: appDomain,
                key: "non-secret",
                contentClass: .appNonSecret,
                payload: Data("safe-app-state".utf8),
                fingerprint: "app",
                in: db
            )
            try insertArchive(
                domain: "plugin.domain",
                key: LegacyDefaultsSourceTuple.aniListAccessTokenKey,
                contentClass: .opaquePluginState,
                payload: pluginSecret,
                fingerprint: "plugin",
                in: db
            )
            try insertArchive(
                domain: appDomain,
                key: LegacyDefaultsSourceTuple.aniListAccessTokenKey,
                contentClass: .appNonSecret,
                payload: archiveAppSecret,
                fingerprint: "credential",
                in: db
            )

            try db.execute(
                sql: "INSERT INTO legacyDefaultsInbox (sourceDomain, sourceKey, valueType, canonicalPayload, fingerprint, expectedElementCount, capturedAt, lifecycleStatus) VALUES ('domain', 'key', 'data', X'01', 'inbox', 1, 0, 'captured')"
            )
            try db.execute(
                sql: "INSERT INTO legacyDefaultsOutcome (sourceDomain, sourceKey, fingerprint, elementPath, disposition, targetKind, targetIdentity, targetFingerprint) VALUES ('domain', 'key', 'inbox', '$', 'normalized', 'kind', 'identity', 'target')"
            )
            try db.execute(
                sql: "INSERT INTO legacyStateMigration (sourceDomain, sourceKey, fingerprint, status, updatedAt) VALUES ('domain', 'key', 'inbox', 'captured', 0)"
            )
            try db.execute(
                sql: "INSERT INTO backupRestoreJournal (operationId, status, reportPayload, updatedAt) VALUES ('operation', 'pendingRefresh', X'01', 0)"
            )
            try db.execute(
                sql: "INSERT INTO themeCache (mediaKey, dominantHex, secondaryHex) VALUES ('plugin_media', '#000000', '#ffffff')"
            )
            try db.execute(
                sql: "INSERT INTO backupMetadata (id, formatVersion, createdAt) VALUES (1, 99, 0)"
            )
            try db.execute(
                sql: "INSERT INTO backupCapability (component, representation) VALUES ('libraryCore', 'representedEmpty')"
            )
        }
    }

    private func insertCompletePreferenceCatalog(in db: Database) throws {
        for entry in AppPreferenceCatalogEntry.allCases {
            try insertPreference(entry, in: db)
        }
    }

    private func insertPreference(
        _ entry: AppPreferenceCatalogEntry,
        in db: Database
    ) throws {
        try db.execute(
            sql: "INSERT INTO appPreference (key, value) VALUES (?, ?)",
            arguments: [entry.rawValue, entry.canonicalDefaultJSON]
        )
    }

    private func insertArchive(
        domain: String,
        key: String,
        contentClass: LegacyArchiveContentClass,
        payload: Data,
        fingerprint: String,
        in db: Database
    ) throws {
        try db.execute(
            sql: """
                INSERT INTO legacyStateArchive
                    (sourceDomain, sourceKey, contentClass, valueType, valuePayload,
                     fingerprint, reason, createdAt)
                VALUES (?, ?, ?, 'data', ?, ?, 'test', 0)
                """,
            arguments: [domain, key, contentClass.rawValue, payload, fingerprint]
        )
    }

    @Test func offlineChapterTablesAreNeverExported() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let date = Date(timeIntervalSince1970: 1_234)
        try await database.dbPool.write { db in
            try insertCompletePreferenceCatalog(in: db)
            try DownloadStoreRecord(storeId: UUID().uuidString, createdAt: date).insert(db)
            try DownloadedChapterRecord(
                pluginId: "plugin.test",
                mediaKind: .manga,
                canonicalMediaId: "series-1",
                chapterKey: "chapter-1",
                authorityScope: .publicUnscoped,
                versionId: UUID().uuidString,
                state: .verified,
                damageReason: nil,
                contentKind: .images,
                pageCount: 1,
                byteCount: 4,
                manifestFormatVersion: 1,
                manifestSHA256: String(repeating: "a", count: 64),
                chapterSnapshot: Data("{}".utf8),
                seriesTitle: "Series",
                sourceEpoch: "epoch",
                verifiedAt: date
            ).insert(db)
            let batchId = UUID().uuidString
            try DownloadBatchRecord(
                id: batchId,
                pluginId: "plugin.test",
                mediaKind: .manga,
                canonicalMediaId: "series-1",
                preset: .single,
                selection: DownloadBatchRecord.sourceListSelection,
                catalogDigest: nil,
                entrySnapshot: Data("{}".utf8),
                createdAt: date
            ).insert(db)
            try DownloadJobRecord(
                id: UUID().uuidString,
                batchId: batchId,
                sequence: 0,
                pluginId: "plugin.test",
                mediaKind: .manga,
                canonicalMediaId: "series-1",
                chapterKey: "chapter-2",
                authorityScope: .publicUnscoped,
                chapterSnapshot: Data("{}".utf8),
                seriesTitle: "Series",
                sourceEpoch: "epoch",
                state: .queued,
                waitingReason: nil,
                failureReason: nil,
                stagingVersionId: nil,
                attemptCount: 0,
                createdAt: date,
                updatedAt: date
            ).insert(db)
            try DownloadSuppressionRecord(
                pluginId: "plugin.test",
                mediaKind: .manga,
                canonicalMediaId: "series-1",
                chapterKey: "chapter-3",
                authorityScope: .publicUnscoped,
                suppressedAt: date
            ).insert(db)
            // The automatic-download ledger: a rule, its baseline, a seen key, an event and a job owner.
            let subscriptionId = UUID().uuidString
            try SeriesSubscriptionRecord(
                id: subscriptionId, pluginId: "plugin.test", mediaKind: .manga, canonicalMediaId: "series-1",
                state: .enabled, pauseReason: nil, mode: .newReleases, windowSize: nil, perRunPositionCap: 5,
                selection: try EditionSelection.sourceList.storageData(), replacementRule: .off, incarnation: 1, configGeneration: 1,
                nextCheckTicket: 2, lastAttemptAt: nil, lastAttemptOutcome: nil, lastSuccessAt: nil,
                createdAt: date, updatedAt: date
            ).insert(db)
            try SubscriptionBaselineRecord(
                subscriptionId: subscriptionId, incarnation: 1, revision: 1, acceptedTicket: 1, scopeGeneration: 1,
                acquisition: .mediaUpdate, sourceEpoch: String(repeating: "a", count: 32), pluginVersion: "1.0.0",
                chapterABI: 3, catalogScope: .allEligible, catalogDigest: String(repeating: "d", count: 64), rowCount: 1,
                orderConfidence: .ambiguous, highWaterKind: nil, highWaterValue: nil, maxDateUpdated: nil,
                tombstonesTruncated: false, entrySnapshot: Data("{}".utf8), acceptedAt: date
            ).insert(db)
            try SubscriptionSeenKeyRecord(
                subscriptionId: subscriptionId, chapterKey: "chapter-2", positionKind: .exact, positionValue: "chapter-2",
                lastRevision: nil, presentInAccepted: true, acceptedRank: nil, firstSeenScopeGeneration: 1,
                firstSeenAt: date
            ).insert(db)
            try SubscriptionEventRecord(
                id: UUID().uuidString, subscriptionId: subscriptionId, incarnation: 1, kind: .newPosition,
                identityKind: .exact, identityValue: "chapter-2", qualifier: nil, decision: .undecided,
                pendingReason: nil, reviewReason: nil, candidateKeys: SubscriptionEventRecord.encode(keys: ["chapter-2"]),
                candidateRevision: 1, approvedKeys: nil, decidedKeys: nil, previousRevision: nil, targetRevision: nil,
                ordinal: 0, observedCatalogDigest: String(repeating: "d", count: 64), configGeneration: 1,
                scopeGeneration: 1, createdAt: date, decidedAt: nil
            ).insert(db)
            try db.execute(sql: """
                INSERT INTO downloadJobOwner (jobId, ownerKind, subscriptionId, subscriptionIncarnation, eventId, attachedAt)
                SELECT id, 'subscription', ?, 1, ?, 0 FROM downloadJob
                """, arguments: [subscriptionId, UUID().uuidString])
        }
        let destination = try ExportDestination()
        defer { destination.cleanup() }
        let operation = BackupExportOperation(
            dbPool: database.dbPool,
            sourceDatabaseURL: database.databaseURL,
            standardApplicationDomain: appDomain,
            readinessGate: {}
        )

        try await operation.export(to: destination.url)

        let exported = try DatabaseQueue(path: destination.url.path)
        defer { try? exported.close() }
        let tables = [
            "downloadedChapter", "downloadJob", "downloadBatch", "downloadSuppression", "downloadStore",
            "downloadJobOwner", "subscriptionBaseline", "subscriptionSeenKey", "subscriptionEvent"
        ]
        let exportedCounts = try await exported.read { db in
            try tables.map { try rowCount($0, in: db) }
        }
        #expect(exportedCounts == Array(repeating: 0, count: tables.count))
        let sourceCounts = try await database.dbPool.read { db in
            try tables.map { try rowCount($0, in: db) }
        }
        #expect(sourceCounts == Array(repeating: 1, count: tables.count))
        // The rule itself is the one automatic-download table a backup keeps, reduced to a paused restored rule.
        let rule = try await exported.read { db in try SeriesSubscriptionRecord.fetchAll(db) }
        #expect(rule.map(\.state) == [.paused])
        #expect(rule.map(\.pauseReason) == [.restored])
        #expect(rule.map(\.incarnation) == [1])
        #expect(rule.map(\.configGeneration) == [1])
        #expect(rule.map(\.nextCheckTicket) == [1])
    }

    private func rowCount(_ table: String, in db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") ?? 0
    }
}

private enum InjectedFailure: Error, Equatable {
    case readiness
    case publication
}

private final class ExportDestination {
    let url: URL

    private let directoryURL: URL

    init() throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BackupExportOperationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        self.directoryURL = directoryURL
        self.url = directoryURL.appendingPathComponent("backup.itobackup")
    }

    func stagingArtifacts() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.contains(".staging-") }
    }

    func sidecarURL(suffix: String) -> URL {
        URL(fileURLWithPath: url.path + suffix)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directoryURL)
    }
}

private final class ExportPhaseRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let outputURL: URL
    private var recordedPhases: [BackupExportOperation.Phase] = []
    private var outputExistence: [Bool] = []

    init(outputURL: URL) {
        self.outputURL = outputURL
    }

    func record(_ phase: BackupExportOperation.Phase) {
        lock.withLock {
            recordedPhases.append(phase)
            outputExistence.append(FileManager.default.fileExists(atPath: outputURL.path))
        }
    }

    func phases() -> [BackupExportOperation.Phase] {
        lock.withLock { recordedPhases }
    }

    func outputExistenceBeforePublication() -> [Bool] {
        lock.withLock { outputExistence }
    }
}
