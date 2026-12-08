import Foundation
import GRDB
import Testing
import ito_runner
@testable import Ito

struct PluginSyncBackupTests {
    private static let date = Date(timeIntervalSince1970: 1_800_000_000)
    private static let media = MediaIdentity(pluginId: "p", canonicalMediaId: "series", mediaKind: .manga)

    private static func bookmark(_ key: String = "chapter", kind: MediaKind = .manga) -> BackupChapterBookmark {
        BackupChapterBookmark(pluginId: "p", canonicalMediaId: "series", mediaKind: kind, chapterKey: key, createdAt: date)
    }

    private static func configuration(_ mask: Int64 = 16) -> BackupPluginSyncConfiguration {
        BackupPluginSyncConfiguration(pluginId: "p", outboundMask: mask, inboundMask: 16)
    }

    private static func mapping(_ id: String = "0", name: String = "Reading") -> BackupPluginCategoryMapping {
        BackupPluginCategoryMapping(pluginId: "p", remoteCategoryId: id, remoteName: "Remote", localCategoryName: name)
    }

    private static func backup(
        bookmarks: [BackupChapterBookmark] = [], configurations: [BackupPluginSyncConfiguration] = [],
        mappings: [BackupPluginCategoryMapping] = [], components: [BackupComponent]
    ) -> ImportedBackup {
        ImportedBackup(
            metadata: BackupMetadataRecord(formatVersion: 1, createdAt: date),
            capabilities: components.map { component in
                let nonempty = component == .chapterBookmarks ? !bookmarks.isEmpty : !configurations.isEmpty || !mappings.isEmpty
                return BackupCapabilityRecord(component: component, representation: nonempty ? .representedNonempty : .representedEmpty)
            },
            chapterBookmarks: bookmarks, pluginSyncConfigurations: configurations, pluginCategoryMappings: mappings
        )
    }

    private static func seedConsent(in db: Database) throws -> PluginServerScope {
        let scope = try PluginCompletionScope.bindServer(
            pluginID: "p", serverIdentity: "https://example.test/server/", rotateAccountGeneration: false, in: db
        )
        try db.execute(sql: """
            INSERT INTO pluginOriginConsent(pluginId, serverScopeId, serverIdentity, accountGeneration,
                usesMask, insecureAcknowledged, revision, approvedOutboundMask, approvedInboundMask)
            VALUES ('p', ?, ?, ?, 1, 0, 'before', 31, 29)
            """, arguments: [scope.serverScopeId, scope.serverIdentity, scope.accountGeneration])
        return scope
    }

    private static func seedChoices(in db: Database) throws {
        _ = try ChapterBookmarkStore.setLocal(
            ChapterBookmarkID(media: media, chapterKey: "chapter"), bookmarked: true, now: date, in: db
        )
        _ = try PluginSyncConfigurationStore.replace(
            PluginSyncConfiguration(pluginId: "p", outbound: .bookmarks, inbound: .bookmarks), now: date, in: db
        )
        try LibraryCategory(id: "local", name: "Reading", sortOrder: 1).insert(db)
        _ = try PluginCategoryMappingStore.setMapping(
            pluginId: "p", serverScopeId: "installation-only", remoteCategoryId: "0", remoteName: "Remote",
            itoCategoryId: "local", in: db
        )
    }

    private static func export(_ database: TestDatabase) async throws -> URL {
        try await exportWithReport(database).url
    }

    private static func exportWithReport(_ database: TestDatabase) async throws -> (url: URL, report: BackupExportReport) {
        try await database.dbPool.write { db throws in
            for entry in AppPreferenceCatalogEntry.allCases {
                try db.execute(sql: "INSERT OR REPLACE INTO appPreference(key,value) VALUES (?,?)",
                               arguments: [entry.rawValue, entry.canonicalDefaultJSON])
            }
        }
        let url = database.databaseURL.deletingLastPathComponent().appendingPathComponent("native.itobackup")
        let report = try await BackupExportOperation(dbPool: database.dbPool, sourceDatabaseURL: database.databaseURL,
                                                     readinessGate: {}).export(to: url)
        return (url, report)
    }

    @Test func exportRoundTripsBookmarksPreferencesAndNameKeyedMappingsWithoutInstallationState() async throws {
        let source = try TestDatabase()
        let target = try TestDatabase()
        defer { source.cleanup(); target.cleanup() }
        try await source.dbPool.write { db throws in
            try Self.seedChoices(in: db)
            let scope = try Self.seedConsent(in: db)
            try db.execute(sql: """
                INSERT INTO pluginOriginDeclaration(pluginId, baseKind, settingId, defaultURL, accountSettingIds, accountControlPolicy)
                VALUES ('p','setting','server','https://example.test/server/',?,'declared');
                INSERT INTO pluginOriginCleanup VALUES ('p','old','https://example.test/','old-account','old-epoch',1);
                INSERT INTO pluginDeliveryEntry(pluginId,serverScopeId,mediaKind,mediaKey) VALUES ('p',?,'manga','entry');
                INSERT INTO pluginDeliveryLease VALUES ('p',?,'server','token','barrier',?,1,'uncertain','instance',NULL,NULL);
                INSERT INTO pluginSyncOutbox(pluginId,serverScopeId,canonicalMediaId,mediaKind,mediaKey,topic,
                    originatingEpoch,intentSequence,status,createdAt,nextAttemptAt)
                VALUES ('p',?,'series','manga','entry','bookmark',?,1,'pending',?,?);
                INSERT INTO pluginSyncBaseline VALUES ('p',?,'manga','entry','chapter','bookmark',1,1,?);
                INSERT INTO pluginSyncTombstone VALUES ('p',?,'manga','entry',?);
                INSERT INTO pluginSyncCursor VALUES ('p',?,'library','private-cursor',?);
                INSERT INTO pluginSyncEntryBinding VALUES ('p',?,'manga','entry','chapter','series',?);
                """, arguments: [
                    try JSONEncoder().encode([String]()), scope.serverScopeId, scope.serverScopeId, scope.epoch,
                    scope.serverScopeId, scope.epoch, Self.date, Self.date, scope.serverScopeId, Self.date,
                    scope.serverScopeId, Self.date, scope.serverScopeId, Self.date, scope.serverScopeId, Self.date
                ])
        }
        let url = try await Self.export(source)
        let imported = try await ItoNativeImporter().parse(url: url)
        #expect(imported.chapterBookmarks == [Self.bookmark()])
        #expect(imported.pluginSyncConfigurations == [Self.configuration()])
        #expect(imported.pluginCategoryMappings == [Self.mapping()])
        let exported = try DatabaseQueue(path: url.path)
        try await exported.read { db throws in
            let exclusions = PluginDeliverySchema.installationLocalTableReasons.merging(
                PluginOriginConsentSchema.installationLocalTableReasons, uniquingKeysWith: { first, _ in first }
            )
            for table in exclusions.keys {
                #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") == 0)
            }
            #expect(try db.columns(in: "pluginCategoryMapping").map(\.name) == [
                "pluginId", "remoteCategoryId", "remoteName", "localCategoryName"
            ])
        }
        try exported.close()
        // Different local ids deliberately collide with the old mapping's raw id; only the name is meaningful.
        try await target.dbPool.write { db throws in
            try LibraryCategory(id: "local", name: "Wrong", sortOrder: 1).insert(db)
            try LibraryCategory(id: "correct", name: "Reading", sortOrder: 2).insert(db)
        }
        let onlyChoices = Self.backup(bookmarks: imported.chapterBookmarks,
                                      configurations: imported.pluginSyncConfigurations,
                                      mappings: imported.pluginCategoryMappings,
                                      components: [.chapterBookmarks, .pluginSyncConfiguration])
        let report = try await ComponentAwareBackupRestoreOperation(dbPool: target.dbPool).restore(onlyChoices, mode: .merge)
        #expect(report.outcomes.first { $0.component == .chapterBookmarks }?.inserted == 1)
        try await target.dbPool.read { db throws in
            #expect(try ChapterBookmarkStore.isBookmarked(ChapterBookmarkID(media: Self.media, chapterKey: "chapter"), in: db))
            #expect(try PluginSyncConfigurationStore.configuration(pluginId: "p", in: db).outbound == .bookmarks)
            let row = try #require(PluginCategoryMappingStore.restoredMappings(pluginId: "p", in: db).first)
            #expect(row.itoCategoryId == "correct")
            #expect(row.serverScopeId == nil)
            #expect(try PluginCategoryMappingStore.boundMappings(pluginId: "p", serverScopeId: "installation-only", in: db).isEmpty)
            #expect(try PluginOriginConsentStore.consent(pluginID: "p", in: db) == nil)
        }
    }

    @Test(arguments: [BackupRestoreMode.merge, .wipe])
    func canonicallyEquivalentChapterKeysStayTwoBookmarksThroughExportAndRestore(_ mode: BackupRestoreMode) async throws {
        let source = try TestDatabase()
        let target = try TestDatabase()
        defer { source.cleanup(); target.cleanup() }
        // Equal under Swift String comparison, distinct bytes: the live table keeps both rows.
        let precomposed = "caf\u{E9}"
        let decomposed = "cafe\u{301}"
        let expected: Set<[UInt8]> = [Array(precomposed.utf8), Array(decomposed.utf8)]
        @Sendable func storedKeys(_ db: Database) throws -> Set<[UInt8]> {
            Set(try String.fetchAll(db, sql: "SELECT chapterKey FROM chapterBookmark").map { Array($0.utf8) })
        }
        try await source.dbPool.write { db throws in
            for key in [precomposed, decomposed] {
                _ = try ChapterBookmarkStore.setLocal(ChapterBookmarkID(media: Self.media, chapterKey: key), bookmarked: true,
                                                      now: Self.date, in: db)
            }
            #expect(try storedKeys(db) == expected)
        }

        let imported = try await ItoNativeImporter().parse(url: try await Self.export(source))

        #expect(imported.chapterBookmarks.count == 2)
        if mode == .wipe {
            try await target.dbPool.write { db throws in
                _ = try ChapterBookmarkStore.setLocal(ChapterBookmarkID(media: Self.media, chapterKey: "stale"), bookmarked: true,
                                                      now: Self.date, in: db)
            }
        }
        let choices = Self.backup(bookmarks: imported.chapterBookmarks, components: [.chapterBookmarks])
        let report = try await ComponentAwareBackupRestoreOperation(dbPool: target.dbPool).restore(choices, mode: mode)
        #expect(report.outcomes.first { $0.component == .chapterBookmarks }?.inserted == 2)
        try await target.dbPool.read { db throws in
            #expect(try storedKeys(db) == expected)
        }
    }

    @Test func keysTheLiveStoresAcceptSurviveExportAndRestore() async throws {
        let source = try TestDatabase()
        let target = try TestDatabase()
        defer { source.cleanup(); target.cleanup() }
        // Format characters a plugin may put in a slug, and keys beyond the old 256-byte limit.
        let keys = ["a\u{200D}b", "a\u{200C}b", "a\u{00AD}b", "\u{FEFF}a", String(repeating: "k", count: 300),
                    String(repeating: "x", count: PluginSyncBackupPayload.maximumFieldBytes)]
        let media = MediaIdentity(pluginId: "p", canonicalMediaId: "se\u{200D}ries", mediaKind: .manga)
        try await source.dbPool.write { db throws in
            try LibraryCategory(id: "local", name: "Reading", sortOrder: 1).insert(db)
            for key in keys {
                _ = try ChapterBookmarkStore.setLocal(ChapterBookmarkID(media: media, chapterKey: key), bookmarked: true,
                                                      now: Self.date, in: db)
                _ = try PluginCategoryMappingStore.setMapping(
                    pluginId: "p", serverScopeId: "installation-only", remoteCategoryId: key, remoteName: "Remote",
                    itoCategoryId: "local", in: db
                )
            }
        }
        let url = try await Self.export(source)
        let imported = try await ItoNativeImporter().parse(url: url)
        #expect(Set(imported.chapterBookmarks.map(\.chapterKey)) == Set(keys))
        #expect(imported.chapterBookmarks.allSatisfy { $0.canonicalMediaId == "se\u{200D}ries" })
        #expect(Set(imported.pluginCategoryMappings.map(\.remoteCategoryId)) == Set(keys))

        try await target.dbPool.write { db throws in try LibraryCategory(id: "correct", name: "Reading", sortOrder: 1).insert(db) }
        let choices = Self.backup(bookmarks: imported.chapterBookmarks, mappings: imported.pluginCategoryMappings,
                                  components: [.chapterBookmarks, .pluginSyncConfiguration])
        _ = try await ComponentAwareBackupRestoreOperation(dbPool: target.dbPool).restore(choices, mode: .merge)
        try await target.dbPool.read { db throws in
            #expect(Set(try ChapterBookmarkStore.bookmarkedChapterKeys(for: media, in: db)) == Set(keys))
            #expect(Set(try PluginCategoryMappingStore.restoredMappings(pluginId: "p", in: db).map(\.remoteCategoryId)) == Set(keys))
        }
    }

    @Test func aRowBeyondTheAllocationBoundIsLeftOutWithoutFailingTheBackup() async throws {
        let source = try TestDatabase()
        defer { source.cleanup() }
        let tooLong = String(repeating: "y", count: PluginSyncBackupPayload.maximumFieldBytes + 1)
        try await source.dbPool.write { db throws in
            try LibraryCategory(id: "local", name: "Reading", sortOrder: 1).insert(db)
            for key in ["ok", tooLong] {
                _ = try ChapterBookmarkStore.setLocal(ChapterBookmarkID(media: Self.media, chapterKey: key), bookmarked: true,
                                                      now: Self.date, in: db)
                _ = try PluginCategoryMappingStore.setMapping(
                    pluginId: "p", serverScopeId: "installation-only", remoteCategoryId: key, remoteName: "Remote",
                    itoCategoryId: "local", in: db
                )
            }
        }

        let (url, report) = try await Self.exportWithReport(source)
        let imported = try await ItoNativeImporter().parse(url: url)

        #expect(imported.chapterBookmarks.map(\.chapterKey) == ["ok"])
        #expect(imported.pluginCategoryMappings.map(\.remoteCategoryId) == ["ok"])
        #expect(report.omittedPluginSyncRowCount == 2)
    }

    @Test func aRestoredMappingBesideABoundOneExportsAsTheBoundRow() async throws {
        let source = try TestDatabase()
        defer { source.cleanup() }
        try await source.dbPool.write { db throws in
            try LibraryCategory(id: "stale", name: "Stale", sortOrder: 1).insert(db)
            try LibraryCategory(id: "local", name: "Reading", sortOrder: 2).insert(db)
            // The restored row is written first, so only the bound-first rule can pick the other one.
            try PluginCategoryMappingStore.restoreMapping(
                pluginId: "p", remoteCategoryId: "0", remoteName: "Remote", itoCategoryId: "stale", in: db
            )
            _ = try PluginCategoryMappingStore.setMapping(
                pluginId: "p", serverScopeId: "installation-only", remoteCategoryId: "0", remoteName: "Remote",
                itoCategoryId: "local", in: db
            )
        }

        let (url, report) = try await Self.exportWithReport(source)
        let imported = try await ItoNativeImporter().parse(url: url)

        #expect(imported.pluginCategoryMappings == [Self.mapping("0", name: "Reading")])
        // A superseded restored duplicate is not data the backup lost.
        #expect(report.omittedPluginSyncRowCount == 0)
    }

    @Test func twoBoundScopesForOneRemoteCategoryExportTheCurrentScopesChoice() async throws {
        let source = try TestDatabase()
        defer { source.cleanup() }
        try await source.dbPool.write { db throws in
            let scope = try Self.seedConsent(in: db)
            try LibraryCategory(id: "old", name: "Old", sortOrder: 1).insert(db)
            try LibraryCategory(id: "local", name: "Reading", sortOrder: 2).insert(db)
            _ = try PluginCategoryMappingStore.setMapping(
                pluginId: "p", serverScopeId: "former-server", remoteCategoryId: "0", remoteName: "Remote",
                itoCategoryId: "old", in: db
            )
            _ = try PluginCategoryMappingStore.setMapping(
                pluginId: "p", serverScopeId: scope.serverScopeId, remoteCategoryId: "0", remoteName: "Remote",
                itoCategoryId: "local", in: db
            )
        }

        let imported = try await ItoNativeImporter().parse(url: try await Self.export(source))

        #expect(imported.pluginCategoryMappings == [Self.mapping("0", name: "Reading")])
    }

    @Test(arguments: [BackupRestoreMode.merge, .wipe])
    func missingComponentsPreserveChoicesAndApprovalsButExplicitEmptyUsesRestoreMode(_ mode: BackupRestoreMode) async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try await database.dbPool.write { db in try Self.seedChoices(in: db); _ = try Self.seedConsent(in: db) }
        let operation = ComponentAwareBackupRestoreOperation(dbPool: database.dbPool)
        let absent = Self.backup(components: [])
        _ = try await operation.restore(absent, mode: mode)
        try await database.dbPool.read { db throws in
            #expect(try ChapterBookmarkRecord.fetchCount(db) == 1)
            #expect(try PluginCategoryMapping.fetchCount(db) == 1)
            #expect(try PluginOriginConsentStore.consent(pluginID: "p", in: db)?.approvedOutboundMask == 31)
        }
        let empty = Self.backup(components: [.chapterBookmarks, .pluginSyncConfiguration])
        _ = try await operation.restore(empty, mode: mode)
        try await database.dbPool.read { db throws in
            #expect(try ChapterBookmarkRecord.fetchCount(db) == (mode == .wipe ? 0 : 1))
            #expect(try PluginCategoryMapping.fetchCount(db) == (mode == .wipe ? 0 : 1))
            #expect(try BackupPluginSyncConfiguration.fetchCount(db) == (mode == .wipe ? 0 : 1))
            let consent = try #require(try PluginOriginConsentStore.consent(pluginID: "p", in: db))
            #expect(consent.approvedOutboundMask == 0)
            #expect(consent.approvedInboundMask == 0)
            #expect(consent.revision != "before")
        }
    }

    @Test func mergeKeepsLocalConflictsAndWipeReplacesBookmarksAndPreferences() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try await database.dbPool.write { db in try Self.seedChoices(in: db) }
        let choices = Self.backup(bookmarks: [Self.bookmark("new")], configurations: [Self.configuration(1)],
                                  mappings: [Self.mapping()], components: [.chapterBookmarks, .pluginSyncConfiguration])
        let operation = ComponentAwareBackupRestoreOperation(dbPool: database.dbPool)
        let merged = try await operation.restore(choices, mode: .merge)
        #expect(merged.outcomes.first { $0.component == .pluginSyncConfiguration }?.preservedLocal == 2)
        try await database.dbPool.read { db throws in
            #expect(try ChapterBookmarkStore.bookmarkedChapterKeys(for: Self.media, in: db) == ["chapter", "new"])
            #expect(try PluginSyncConfigurationStore.configuration(pluginId: "p", in: db).outbound == .bookmarks)
            #expect(try PluginCategoryMapping.fetchOne(db)?.serverScopeId == "installation-only")
        }
        _ = try await operation.restore(choices, mode: .wipe)
        try await database.dbPool.read { db throws in
            #expect(try ChapterBookmarkStore.bookmarkedChapterKeys(for: Self.media, in: db) == ["new"])
            #expect(try PluginSyncConfigurationStore.configuration(pluginId: "p", in: db).outbound == .library)
            #expect(try PluginCategoryMapping.fetchOne(db)?.serverScopeId == nil)
        }
    }

    @Test func unresolvedSystemAndAmbiguousCategoryNamesNeverGuessAnIdOrCreateAList() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let categoriesBefore = try await database.dbPool.write { db throws in
            try LibraryCategory(id: "system", name: "Default", sortOrder: 0, isSystemCategory: true).insert(db)
            try LibraryCategory(id: "one", name: "Duplicate", sortOrder: 1).insert(db)
            try LibraryCategory(id: "two", name: "Duplicate", sortOrder: 2).insert(db)
            return try LibraryCategory.fetchCount(db)
        }
        let choices = Self.backup(mappings: [Self.mapping("0", name: "Default"), Self.mapping("1", name: "Duplicate"),
                                            Self.mapping("2", name: "Missing")], components: [.pluginSyncConfiguration])
        let report = try await ComponentAwareBackupRestoreOperation(dbPool: database.dbPool).restore(choices, mode: .merge)
        #expect(report.outcomes.first { $0.component == .pluginSyncConfiguration }?.unresolved == 3)
        try await database.dbPool.read { db throws in
            #expect(try PluginCategoryMapping.fetchCount(db) == 0)
            #expect(try LibraryCategory.fetchCount(db) == categoriesBefore)
        }
    }

    @Test(arguments: ["username", "auth_mode", "theme"])
    func ordinarySettingsRestoreRotatesOnlyDeclaredAccountKeys(_ key: String) async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let before = try await database.dbPool.write { db throws in
            try PluginIdentityRecord(pluginId: "p", manifestId: nil, lastSeenAt: Self.date).insert(db)
            try PluginSettingRecord(pluginId: "p", key: "server", value: Data("https://example.test/server/".utf8)).insert(db)
            try db.execute(sql: """
                INSERT INTO pluginOriginDeclaration(pluginId, baseKind, settingId, defaultURL, accountSettingIds, accountControlPolicy)
                VALUES ('p','setting','server','https://example.test/server/',?,'declared')
                """,
                           arguments: [try JSONEncoder().encode(["username", "auth_mode"])])
            return try Self.seedConsent(in: db)
        }
        let imported = ImportedBackup(
            metadata: BackupMetadataRecord(formatVersion: 1, createdAt: Self.date),
            capabilities: [BackupCapabilityRecord(component: .pluginSettings, representation: .representedNonempty)],
            pluginSettings: [PluginSettingRecord(pluginId: "p", key: key, value: Data("ordinary-choice".utf8))]
        )
        _ = try await ComponentAwareBackupRestoreOperation(dbPool: database.dbPool).restore(imported, mode: .merge)
        try await database.dbPool.read { db throws in
            let after = try #require(try PluginCompletionScope.serverScope(pluginID: "p", in: db))
            #expect((after.accountGeneration != before.accountGeneration) == (key != "theme"))
            #expect(after.epoch != before.epoch)
            if key == "theme" {
                let consent = try #require(try PluginOriginConsentStore.consent(pluginID: "p", in: db))
                #expect(consent.approvedOutboundMask == 0)
                #expect(consent.approvedInboundMask == 0)
            } else {
                #expect(try PluginOriginConsentStore.consent(pluginID: "p", in: db) == nil)
                #expect(try PluginOriginConsentStore.hasCleanup(pluginID: "p", in: db))
            }
        }
    }

    @Test func urlSettingRestoreRebindsTheCanonicalBaseAndRollbackKeepsTheOldAuthority() async throws {
        struct LateFailure: Error {}
        let database = try TestDatabase()
        defer { database.cleanup() }
        let before = try await database.dbPool.write { db throws in
            try PluginIdentityRecord(pluginId: "p", manifestId: nil, lastSeenAt: Self.date).insert(db)
            try PluginSettingRecord(pluginId: "p", key: "server", value: Data("https://example.test/server/".utf8)).insert(db)
            try db.execute(sql: """
                INSERT INTO pluginOriginDeclaration(pluginId, baseKind, settingId, defaultURL, accountSettingIds, accountControlPolicy)
                VALUES ('p','setting','server','https://example.test/server/',?,'declared')
                """,
                           arguments: [try JSONEncoder().encode([String]())])
            return try Self.seedConsent(in: db)
        }
        let imported = ImportedBackup(
            metadata: BackupMetadataRecord(formatVersion: 1, createdAt: Self.date),
            capabilities: [BackupCapabilityRecord(component: .pluginSettings, representation: .representedNonempty)],
            pluginSettings: [PluginSettingRecord(pluginId: "p", key: "server", value: Data("https://example.test/other/".utf8))]
        )
        await #expect(throws: LateFailure.self) {
            _ = try await ComponentAwareBackupRestoreOperation(dbPool: database.dbPool, lateTransactionFailure: { _ in
                throw LateFailure()
            }).restore(imported, mode: .wipe)
        }
        let rolledBack = try await database.dbPool.read { db throws in
            (try PluginCompletionScope.serverScope(pluginID: "p", in: db),
             try PluginOriginConsentStore.consent(pluginID: "p", in: db)?.approvedOutboundMask)
        }
        #expect(rolledBack.0 == before)
        #expect(rolledBack.1 == 31)
        _ = try await ComponentAwareBackupRestoreOperation(dbPool: database.dbPool).restore(imported, mode: .wipe)
        let restored = try await database.dbPool.read { db throws in
            (try PluginCompletionScope.serverScope(pluginID: "p", in: db),
             try PluginOriginConsentStore.hasCleanup(pluginID: "p", in: db))
        }
        let after = try #require(restored.0)
        #expect(after.serverScopeId != before.serverScopeId)
        #expect(after.serverIdentity == "https://example.test/other")
        #expect(restored.1)
    }

    @Test func oldNativeBackupWithNoNewTablesLeavesBothComponentsAbsent() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let path = database.databaseURL.deletingLastPathComponent().appendingPathComponent("old.itobackup")
        let queue = try DatabaseQueue(path: path.path)
        try await queue.write { db throws in
            try db.execute(sql: """
                CREATE TABLE backupMetadata(id INTEGER PRIMARY KEY, formatVersion INTEGER, createdAt DATETIME);
                CREATE TABLE backupCapability(component TEXT, representation TEXT);
                """)
            try BackupMetadataRecord(formatVersion: 1, createdAt: Self.date).insert(db)
        }
        try queue.close()
        let imported = try await ItoNativeImporter().parse(url: path)
        #expect(imported.representation(of: .chapterBookmarks) == .unrepresented)
        #expect(imported.representation(of: .pluginSyncConfiguration) == .unrepresented)
        try await database.dbPool.write { db in try Self.seedChoices(in: db) }
        _ = try await ComponentAwareBackupRestoreOperation(dbPool: database.dbPool).restore(imported, mode: .wipe)
        try await database.dbPool.read { db throws in
            #expect(try ChapterBookmarkRecord.fetchCount(db) == 1)
            #expect(try PluginCategoryMapping.fetchCount(db) == 1)
            #expect(try BackupPluginSyncConfiguration.fetchCount(db) == 1)
        }
    }

    @Test(arguments: ["missingMappingTable", "unknownKind", "emptyKey", "unrepresentedRows"])
    func importerRejectsPartialOrUntrustedComponentData(_ corruption: String) async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try await database.dbPool.write { db in try Self.seedChoices(in: db) }
        let url = try await Self.export(database)
        let queue = try DatabaseQueue(path: url.path)
        try await queue.write { db throws in
            switch corruption {
            case "missingMappingTable": try db.execute(sql: "DROP TABLE pluginCategoryMapping")
            case "unknownKind":
                try db.execute(sql: "PRAGMA ignore_check_constraints=ON")
                try db.execute(sql: "UPDATE chapterBookmark SET mediaKind='unknown'")
            case "emptyKey":
                try db.execute(sql: "PRAGMA ignore_check_constraints=ON")
                try db.execute(sql: "UPDATE chapterBookmark SET chapterKey=''")
            default: try db.execute(sql: "DELETE FROM backupCapability WHERE component='chapterBookmarks'")
            }
        }
        try queue.close()
        await #expect(throws: BackupPreflightError.self) { _ = try await ItoNativeImporter().parse(url: url) }
    }

    @Test func invalidDirectPayloadCannotClearExistingBookmarksOrApprovals() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try await database.dbPool.write { db in try Self.seedChoices(in: db); _ = try Self.seedConsent(in: db) }
        let invalid = Self.backup(bookmarks: [Self.bookmark("")], configurations: [Self.configuration()],
                                  components: [.chapterBookmarks, .pluginSyncConfiguration])
        await #expect(throws: BackupPreflightError.self) {
            _ = try await ComponentAwareBackupRestoreOperation(dbPool: database.dbPool).restore(invalid, mode: .wipe)
        }
        try await database.dbPool.read { db throws in
            #expect(try ChapterBookmarkRecord.fetchCount(db) == 1)
            #expect(try PluginOriginConsentStore.consent(pluginID: "p", in: db)?.approvedOutboundMask == 31)
        }
    }

    @MainActor @Test func sourceAndCanonicalRelinkingCarryBookmarksByKindNotRawLibraryRowIds() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try await database.dbPool.write { db throws in
            try LibraryItem(id: "series", title: "Series", coverUrl: nil, pluginId: "p", isAnime: false,
                            pluginType: .manga, rawPayload: Data(), anilistId: nil).insert(db)
            try Self.seedChoices(in: db)
            _ = try ChapterBookmarkStore.setLocal(ChapterBookmarkID(media: MediaIdentity(
                pluginId: "p", canonicalMediaId: "series", mediaKind: .novel
            ), chapterKey: "untouched"), bookmarked: true, now: Self.date, in: db)
        }
        let remapper = LibrarySourceRemapper(dbPool: database.dbPool)
        _ = try await remapper.remap(oldPluginId: "p", newPluginId: "q", affectedItemIds: ["series"])
        _ = try await remapper.relink(pluginId: "q", mediaKind: .manga, possibleSourceItemIds: ["q_series"],
                                     destinationItemId: "q_relinked", title: "Series", coverUrl: nil, rawPayload: Data())
        try await database.dbPool.read { db throws in
            let moved = MediaIdentity(pluginId: "q", canonicalMediaId: "relinked", mediaKind: .manga)
            #expect(try ChapterBookmarkStore.bookmarkedChapterKeys(for: moved, in: db) == ["chapter"])
            #expect(try ChapterBookmarkStore.bookmarkedChapterKeys(for: Self.media, in: db).isEmpty)
            let novel = MediaIdentity(pluginId: "p", canonicalMediaId: "series", mediaKind: .novel)
            #expect(try ChapterBookmarkStore.bookmarkedChapterKeys(for: novel, in: db) == ["untouched"])
        }
    }

    @Test func capabilitySchemaExtensionPreservesRowsAndRejectsUnknownValues() throws {
        let queue = try DatabaseQueue()
        try queue.write { db throws in
            try db.execute(sql: "CREATE TABLE backupCapability(component TEXT PRIMARY KEY NOT NULL, representation TEXT NOT NULL)")
            try BackupCapabilityRecord(component: .libraryCore, representation: .representedEmpty).insert(db)
            try PluginSyncBackupSchema.install(db)
            #expect(try BackupCapabilityRecord.fetchOne(db, key: "libraryCore")?.representation == .representedEmpty)
            for component in [BackupComponent.chapterBookmarks, .pluginSyncConfiguration] {
                try BackupCapabilityRecord(component: component, representation: .representedNonempty).insert(db)
            }
            #expect(throws: DatabaseError.self) {
                try db.execute(sql: "INSERT INTO backupCapability VALUES ('invented','representedEmpty')")
            }
            #expect(throws: DatabaseError.self) {
                try db.execute(sql: "UPDATE backupCapability SET representation='unrepresented' WHERE component='libraryCore'")
            }
        }
    }
}
