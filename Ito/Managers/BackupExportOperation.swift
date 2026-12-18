import Foundation
import GRDB

/// What an export left out. A backup that omits rows is still complete and valid for everything it holds.
nonisolated public struct BackupExportReport: Equatable, Sendable {
    /// Chapter bookmarks and category mappings whose keys exceed the portable size limit.
    public let omittedPluginSyncRowCount: Int

    public init(omittedPluginSyncRowCount: Int = 0) {
        self.omittedPluginSyncRowCount = omittedPluginSyncRowCount
    }
}

nonisolated public struct BackupExportOperation: Sendable {
    public static let currentFormatVersion = 1

    public enum Phase: Equatable, Sendable {
        case didCreateSnapshot
        case didSanitize
        case didValidate
        case willPublish
    }

    public enum ValidationError: Error, Equatable, Sendable {
        case missingTable(String)
        case durableRowCountChanged(BackupComponent)
        case excludedRowsRemain(String)
        case credentialPayloadRemains
        case invalidScalarPreferenceCatalog
        case invalidMetadata
        case invalidDownloadPresets
        case invalidAutomaticDownloadRules
        case invalidCapabilities
        case integrityCheckFailed(String)
        case foreignKeyCheckFailed
        case invalidThumbnail
    }

    public enum SafetyError: Error, Equatable, Sendable {
        case destinationSidecarsPresent
        case outputAliasesSourceDatabase
    }

    public typealias ReadinessGate = @Sendable () async throws -> Void
    public typealias FaultHandler = @Sendable (Phase) throws -> Void
    public typealias Publisher = @Sendable (_ stagingURL: URL, _ outputURL: URL) throws -> Void

    private static let databaseArtifactSuffixes = ["", "-wal", "-shm", "-journal"]
    private static let destinationSidecarSuffixes = ["-wal", "-shm", "-journal"]
    static let sanitizedTables: [String] = PluginDeliverySchema.installationLocalTableReasons.keys.sorted()
        + PluginOriginConsentSchema.installationLocalTableReasons.keys.sorted() + [
        LegacyDefaultsOutcomeRecord.databaseTableName,
        LegacyDefaultsInboxRecord.databaseTableName,
        LegacyStateMigrationRecord.databaseTableName,
        PluginSettingMigrationAuthorityRecord.databaseTableName,
        BackupRestoreJournalRecord.databaseTableName,
        ThemeCacheRecord.databaseTableName,
        FirstRunSetupRecord.databaseTableName,
        OnboardingStateRecord.databaseTableName,
        PluginImageCacheEpoch.tableName,
        PluginCompletionScope.outboxTableName,
        PluginCompletionScope.tableName,
        DownloadedChapterRecord.databaseTableName,
        // Jobs reference their batch and their owners, and owners reference the subscription: children go first.
        DownloadReplacementIntent.databaseTableName,
        DownloadJobOwnerRecord.databaseTableName,
        DownloadJobRecord.databaseTableName,
        DownloadBatchRecord.databaseTableName,
        DownloadSuppressionRecord.databaseTableName,
        DownloadStoreRecord.databaseTableName,
        LibrarySnapshotStateRecord.databaseTableName,
        SeriesEditionPreferenceRecord.databaseTableName,
        SubscriptionEventRecord.databaseTableName,
        SubscriptionSeenKeyRecord.databaseTableName,
        SubscriptionBaselineRecord.databaseTableName
    ]

    static let excludedTableReasons: [String: String] = baseExcludedTableReasons
        .merging(PluginDeliverySchema.installationLocalTableReasons, uniquingKeysWith: { first, _ in first })
        .merging(PluginOriginConsentSchema.installationLocalTableReasons, uniquingKeysWith: { first, _ in first })

    private static let baseExcludedTableReasons: [String: String] = [
        LegacyDefaultsOutcomeRecord.databaseTableName:
            "Installation-local migration bookkeeping; rebuilt from migration inputs.",
        LegacyDefaultsInboxRecord.databaseTableName:
            "Installation-local migration capture; never restored onto another installation.",
        LegacyStateMigrationRecord.databaseTableName:
            "Installation-local migration lifecycle ledger.",
        PluginSettingMigrationAuthorityRecord.databaseTableName:
            "Installation-local authority tying migrated settings to one capture.",
        BackupRestoreJournalRecord.databaseTableName:
            "Transient restore presentation journal.",
        ThemeCacheRecord.databaseTableName:
            "Derived visual cache that is regenerated from media artwork.",
        BackupMetadataRecord.databaseTableName:
            "Backup envelope metadata rewritten for every export.",
        BackupCapabilityRecord.databaseTableName:
            "Backup envelope capabilities recomputed from exported durable rows.",
        FirstRunSetupRecord.databaseTableName:
            "Installation-local marker that this device's one-time setup has run.",
        OnboardingStateRecord.databaseTableName:
            "Installation-local marker that this device's first-run onboarding has finished; never exported or restored.",
        PluginImageCacheEpoch.tableName:
            "Installation-local cache invalidation epoch; never exported in backups.",
        PluginCompletionScope.outboxTableName:
            "Installation-local remote completion authorization; never replayed from a backup.",
        PluginCompletionScope.tableName:
            "Installation-local source/account authorization scopes; never exported in backups.",
        DownloadedChapterRecord.databaseTableName:
            "Installation-local pointers to offline media files that backups never contain.",
        DownloadJobRecord.databaseTableName:
            "Installation-local download queue; restored rules start paused and never replay from a backup.",
        DownloadReplacementIntent.databaseTableName:
            "Installation-local replacement approval bound to one downloaded version; never replayed from a backup.",
        DownloadBatchRecord.databaseTableName:
            "Installation-local download batches; frozen selections never replay from a backup.",
        DownloadSuppressionRecord.databaseTableName:
            "Installation-local record of deliberately deleted downloads.",
        DownloadStoreRecord.databaseTableName:
            "Installation-local binding between the database and its offline media directory.",
        LibrarySnapshotStateRecord.databaseTableName:
            "Installation-local freshness of saved series details; a restored payload has unknown age.",
        SeriesEditionPreferenceRecord.databaseTableName:
            "Installation-local scanlator choices for downloads; never carried by a backup.",
        DownloadJobOwnerRecord.databaseTableName:
            "Installation-local record of who asked for each queued download; never replayed from a backup.",
        SubscriptionBaselineRecord.databaseTableName: Self.automaticDownloadRuleReason,
        SubscriptionSeenKeyRecord.databaseTableName: Self.automaticDownloadRuleReason,
        SubscriptionEventRecord.databaseTableName: Self.automaticDownloadRuleReason
    ]

    private static let automaticDownloadRuleReason =
        "Installation-local catalog evidence of automatic download rules; only a rule's own choices travel, in its component."

    static let durableTablesByComponent: [BackupComponent: [String]] = [
        .libraryCore: [
            LibraryCategory.databaseTableName,
            LibraryItem.databaseTableName,
            ItemCategoryLink.databaseTableName
        ],
        .savedLibraryThumbnails: [LibraryCoverThumbnailRecord.databaseTableName],
        .readingHistory: [ReadingHistoryRecord.databaseTableName],
        .sourceMappings: [SourceMappingRecord.databaseTableName],
        .scalarAppPreferences: [AppPreference.databaseTableName],
        .readProgressAndResume: [
            ReadProgressKeyRecord.databaseTableName,
            ReadProgressNumberRecord.databaseTableName,
            MediaReadProgressRecord.databaseTableName
        ],
        .trackerLinks: [TrackerLinkRecord.databaseTableName],
        .updateBadges: [UpdateBadgeRecord.databaseTableName],
        .repositories: [RepositoryRecord.databaseTableName],
        .userImporterAliases: [PluginMigrationAliasRecord.databaseTableName],
        .pluginIdentityAndAliases: [
            PluginIdentityRecord.databaseTableName,
            PluginIdentityAliasRecord.databaseTableName
        ],
        .pluginSettings: [PluginSettingRecord.databaseTableName],
        .legacyUnscopedMediaState: [LegacyUnscopedMediaStateRecord.databaseTableName],
        .downloadPresets: [DownloadPresetDefinitionRecord.databaseTableName],
        .automaticDownloadRules: [SeriesSubscriptionRecord.databaseTableName],
        .chapterBookmarks: ["chapterBookmark"],
        .pluginSyncConfiguration: ["pluginSyncConfig", "pluginCategoryMapping"],
        .legacyStateArchive: [LegacyStateArchiveRecord.databaseTableName],
        .subtitleSeriesChoices: [BackupSubtitleSeriesChoice.databaseTableName]
    ]

    private let dbPool: DatabasePool
    private let sourceDatabaseURL: URL
    private let readinessGate: ReadinessGate
    private let standardApplicationDomain: String
    private let clock: @Sendable () -> Date
    private let faultHandler: FaultHandler
    private let publisher: Publisher?

    public init(
        dbPool: DatabasePool,
        sourceDatabaseURL: URL,
        standardApplicationDomain: String = Bundle.main.bundleIdentifier ?? "moe.itoapp.ito",
        readinessGate: @escaping ReadinessGate,
        clock: @escaping @Sendable () -> Date = Date.init,
        faultHandler: @escaping FaultHandler = { _ in },
        publisher: Publisher? = nil
    ) {
        self.dbPool = dbPool
        self.sourceDatabaseURL = sourceDatabaseURL
        self.standardApplicationDomain = standardApplicationDomain
        self.readinessGate = readinessGate
        self.clock = clock
        self.faultHandler = faultHandler
        self.publisher = publisher
    }

    /// Writes the backup and reports what it had to leave out. Omitted rows never fail the export.
    @discardableResult
    public func export(to outputURL: URL) async throws -> BackupExportReport {
        try preflightDestination(outputURL)
        do {
            try await readinessGate()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw BackupExportError.incompleteMigration
        }

        let fileManager = FileManager.default
        let stagingURL = outputURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(outputURL.lastPathComponent).staging-\(UUID().uuidString)")
        var stagingDatabase: DatabaseQueue?

        defer {
            try? stagingDatabase?.close()
            Self.removeDatabaseArtifacts(at: stagingURL, using: fileManager)
        }

        let database = try DatabaseQueue(path: stagingURL.path)
        stagingDatabase = database
        try dbPool.backup(to: database)
        try faultHandler(.didCreateSnapshot)
        try Self.selectPortableThumbnails(in: database)
        let omittedPluginSyncRows = try await database.write { db in try PluginSyncBackupSchema.selectPortableRows(in: db) }
        let expectedCounts = try await database.read { db in
            try expectedDurableCounts(db)
        }
        try sanitize(database)
        try faultHandler(.didSanitize)
        try validate(database, expectedCounts: expectedCounts)
        try faultHandler(.didValidate)

        try database.close()
        stagingDatabase = nil
        try faultHandler(.willPublish)
        try preflightDestination(outputURL)
        if let publisher {
            try publisher(stagingURL, outputURL)
        } else {
            try Self.publish(stagingURL: stagingURL, outputURL: outputURL)
        }
        return BackupExportReport(omittedPluginSyncRowCount: omittedPluginSyncRows)
    }

    private func sanitize(_ database: DatabaseQueue) throws {
        try database.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA secure_delete = ON")
        }
        try database.write { db in
            for table in Self.sanitizedTables {
                try db.execute(sql: "DELETE FROM \(table)")
            }
            // The rules are the one automatic-download table a backup keeps. A disabled rule is nothing the user
            // asked to keep. Every kept rule is reduced to its choices as a new paused rule: it has no history,
            // and the restoring installation must review it before it checks anything.
            try db.execute(sql: "DELETE FROM seriesSubscription WHERE state = 'disabled'")
            try db.execute(sql: """
                UPDATE seriesSubscription
                SET state = 'paused', pauseReason = 'restored', incarnation = 1, configGeneration = 1,
                    nextCheckTicket = 1, lastAttemptAt = NULL, lastAttemptOutcome = NULL, lastSuccessAt = NULL
                """)
            try PluginSyncBackupSchema.makeMappingsPortable(in: db)

            try db.execute(
                sql: """
                    DELETE FROM legacyStateArchive
                    WHERE contentClass NOT IN (?, ?)
                       OR (sourceDomain = ? AND sourceKey = ?)
                    """,
                arguments: [
                    LegacyArchiveContentClass.appNonSecret.rawValue,
                    LegacyArchiveContentClass.opaquePluginState.rawValue,
                    standardApplicationDomain,
                    LegacyDefaultsSourceTuple.aniListAccessTokenKey
                ]
            )
            try db.execute(
                sql: "DELETE FROM appPreference WHERE key = ?",
                arguments: [LegacyDefaultsSourceTuple.aniListAccessTokenKey]
            )
            try Self.validateScalarPreferences(in: db)

            try db.execute(sql: "DELETE FROM backupMetadata")
            try BackupMetadataRecord(
                formatVersion: Self.currentFormatVersion,
                createdAt: clock()
            ).insert(db)

            try db.execute(sql: "DELETE FROM backupCapability")
            for component in BackupComponent.allCases {
                let representation = try Self.representation(for: component, in: db)
                try BackupCapabilityRecord(
                    component: component,
                    representation: representation
                ).insert(db)
            }
        }

        try database.writeWithoutTransaction { db in
            try db.execute(sql: "VACUUM")
        }
    }

    private func validate(
        _ database: DatabaseQueue,
        expectedCounts: [BackupComponent: Int]
    ) throws {
        try database.read { db in
            for table in Self.requiredTables {
                guard try db.tableExists(table) else {
                    throw ValidationError.missingTable(table)
                }
            }

            for component in BackupComponent.allCases {
                guard try Self.durableRowCount(for: component, in: db) == expectedCounts[component] else {
                    throw ValidationError.durableRowCountChanged(component)
                }
            }

            for table in Self.sanitizedTables where try Self.rowCount(table: table, in: db) != 0 {
                throw ValidationError.excludedRowsRemain(table)
            }

            let credentialCount = try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) FROM legacyStateArchive
                    WHERE sourceDomain = ? AND sourceKey = ?
                    """,
                arguments: [
                    standardApplicationDomain,
                    LegacyDefaultsSourceTuple.aniListAccessTokenKey
                ]
            ) ?? 0
            guard credentialCount == 0 else {
                throw ValidationError.credentialPayloadRemains
            }
            guard try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM appPreference WHERE key = ?",
                arguments: [LegacyDefaultsSourceTuple.aniListAccessTokenKey]
            ) == 0 else {
                throw ValidationError.credentialPayloadRemains
            }

            let contentClasses = try String.fetchAll(
                db,
                sql: "SELECT DISTINCT contentClass FROM legacyStateArchive"
            )
            guard Set(contentClasses).isSubset(of: Set(LegacyArchiveContentClass.allCases.map(\.rawValue))) else {
                throw ValidationError.credentialPayloadRemains
            }
            try Self.validateScalarPreferences(in: db)

            try Self.validateThumbnails(in: db)
            try Self.validateDownloadPresets(in: db)
            try Self.validateAutomaticDownloadRules(in: db)

            let metadata = try BackupMetadataRecord.fetchAll(db)
            guard metadata.count == 1,
                  metadata[0].id == 1,
                  metadata[0].formatVersion == Self.currentFormatVersion
            else {
                throw ValidationError.invalidMetadata
            }

            let capabilities = try BackupCapabilityRecord.fetchAll(db)
            _ = try PluginSyncBackupPayload.read(capabilities: capabilities, in: db)
            let capabilitiesByComponent = Dictionary(
                capabilities.map { ($0.component, $0.representation) },
                uniquingKeysWith: { first, _ in first }
            )
            guard capabilities.count == BackupComponent.allCases.count,
                  capabilitiesByComponent.count == BackupComponent.allCases.count
            else {
                throw ValidationError.invalidCapabilities
            }
            for component in BackupComponent.allCases {
                let expected = try Self.representation(for: component, in: db)
                guard capabilitiesByComponent[component] == expected else {
                    throw ValidationError.invalidCapabilities
                }
            }

            let integrityRows = try String.fetchAll(db, sql: "PRAGMA integrity_check")
            guard integrityRows == ["ok"] else {
                throw ValidationError.integrityCheckFailed(integrityRows.joined(separator: ","))
            }
            guard try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty else {
                throw ValidationError.foreignKeyCheckFailed
            }
        }
    }

    private static var requiredTables: Set<String> {
        Set(durableTablesByComponent.values.flatMap { $0 })
            .union(excludedTableReasons.keys)
    }

    private func expectedDurableCounts(_ db: Database) throws -> [BackupComponent: Int] {
        var counts: [BackupComponent: Int] = [:]
        for component in BackupComponent.allCases {
            switch component {
            case .scalarAppPreferences:
                counts[component] = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM appPreference WHERE key != ?",
                    arguments: [LegacyDefaultsSourceTuple.aniListAccessTokenKey]
                ) ?? 0
            case .automaticDownloadRules:
                counts[component] = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM seriesSubscription WHERE state != 'disabled'"
                ) ?? 0
            case .legacyStateArchive:
                counts[component] = try Int.fetchOne(
                    db,
                    sql: """
                        SELECT COUNT(*) FROM legacyStateArchive
                        WHERE contentClass IN (?, ?)
                          AND NOT (sourceDomain = ? AND sourceKey = ?)
                        """,
                    arguments: [
                        LegacyArchiveContentClass.appNonSecret.rawValue,
                        LegacyArchiveContentClass.opaquePluginState.rawValue,
                        standardApplicationDomain,
                        LegacyDefaultsSourceTuple.aniListAccessTokenKey
                    ]
                ) ?? 0
            default:
                counts[component] = try Self.durableRowCount(for: component, in: db)
            }
        }
        return counts
    }

    /// Keeps, newest first, the thumbnails that suit a backup until the byte budget is spent, and drops the
    /// rest from the copy. A thumbnail is a cache of its cover, so one that is malformed, stale or over budget
    /// is left out rather than failing the backup; this runs before the expected counts are taken.
    private static func selectPortableThumbnails(in database: DatabaseQueue) throws {
        try database.write { db in
            let coverURLs = try coverURLsByItemID(in: db)
            var keptBytes = 0
            var dropped: [String] = []
            let thumbnails = try LibraryCoverThumbnailRecord.fetchCursor(
                db,
                sql: "SELECT * FROM libraryCoverThumbnail ORDER BY storedAt DESC, libraryItemId"
            )
            while let thumbnail = try thumbnails.next() {
                let fits = keptBytes + thumbnail.imageData.count
                    <= LibraryCoverThumbnailRecord.maximumPortableAggregateByteCount
                if fits, thumbnail.isPortable(coverUrl: coverURLs[thumbnail.libraryItemId]) {
                    keptBytes += thumbnail.imageData.count
                } else {
                    dropped.append(thumbnail.libraryItemId)
                }
            }
            _ = try LibraryCoverThumbnailRecord.deleteAll(db, keys: dropped)
        }
    }

    private static func validateThumbnails(in db: Database) throws {
        let coverURLs = try coverURLsByItemID(in: db)
        var bytes = 0
        let thumbnails = try LibraryCoverThumbnailRecord.fetchCursor(db)
        while let thumbnail = try thumbnails.next() {
            bytes += thumbnail.imageData.count
            guard bytes <= LibraryCoverThumbnailRecord.maximumPortableAggregateByteCount,
                  thumbnail.isPortable(coverUrl: coverURLs[thumbnail.libraryItemId])
            else {
                throw ValidationError.invalidThumbnail
            }
        }
    }

    /// Only the cover address of each Library item: a thumbnail is checked against it, so the items' saved
    /// payloads are never loaded for this.
    private static func coverURLsByItemID(in db: Database) throws -> [String: String] {
        var coverURLs: [String: String] = [:]
        let rows = try Row.fetchCursor(db, sql: "SELECT id, coverUrl FROM libraryItem WHERE coverUrl IS NOT NULL")
        while let row = try rows.next() {
            let id: String = row["id"]
            let coverUrl: String = row["coverUrl"]
            coverURLs[id] = coverUrl
        }
        return coverURLs
    }

    /// The store is the only writer, so a violation means corruption: at most 20 definitions, every row valid, and a
    /// dense order from 0. The export fails rather than publishing a backup that restore would reject.
    private static func validateDownloadPresets(in db: Database) throws {
        let records = try DownloadPresetDefinitionRecord.order(Column("sortIndex")).fetchAll(db)
        guard records.count <= DownloadPresetDefinitionRecord.maximumCount,
              records.map(\.sortIndex) == Array(records.indices),
              Set(records.map(\.id)).count == records.count,
              (try? records.map { try $0.validated() }) != nil
        else {
            throw ValidationError.invalidDownloadPresets
        }
    }

    /// Every rule that is kept must be exactly the sanitized form, bounded, and one that restore accepts: the store is
    /// the only writer, so a violation means corruption and the export fails rather than publishing a backup that
    /// import would reject.
    private static func validateAutomaticDownloadRules(in db: Database) throws {
        let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM seriesSubscription") ?? 0
        let unbounded = try Int.fetchOne(
            db,
            sql: """
                SELECT COUNT(*) FROM seriesSubscription
                WHERE typeof(selection) != 'blob' OR length(selection) > ?
                """,
            arguments: [PortableSubscriptionRule.maximumSelectionByteCount]
        ) ?? 0
        let totalSelectionBytes = try Int.fetchOne(
            db,
            sql: "SELECT COALESCE(SUM(length(selection)), 0) FROM seriesSubscription"
        ) ?? 0
        guard count <= PortableSubscriptionRule.maximumCount,
              unbounded == 0,
              totalSelectionBytes <= PortableSubscriptionRule.maximumTotalSelectionByteCount else {
            throw ValidationError.invalidAutomaticDownloadRules
        }
        var identities = Set<MediaIdentity>()
        for record in try SeriesSubscriptionRecord.fetchAll(db) {
            let portable = PortableSubscriptionRule(record: record)
            guard record.state == .paused,
                  record.pauseReason == .restored,
                  record.incarnation == 1,
                  record.configGeneration == 1,
                  record.nextCheckTicket == 1,
                  record.lastAttemptAt == nil,
                  record.lastAttemptOutcome == nil,
                  record.lastSuccessAt == nil,
                  portable.isStructurallyValid,
                  portable.configuration?.isValid == true,
                  identities.insert(portable.media).inserted
            else {
                throw ValidationError.invalidAutomaticDownloadRules
            }
        }
    }

    private static func validateScalarPreferences(in db: Database) throws {
        let preferences = try AppPreference.fetchAll(db)
        let entriesByKey = Dictionary(
            uniqueKeysWithValues: AppPreferenceCatalogEntry.allCases.map { ($0.rawValue, $0) }
        )
        guard preferences.count == entriesByKey.count,
              Set(preferences.map(\.key)) == Set(entriesByKey.keys)
        else {
            throw ValidationError.invalidScalarPreferenceCatalog
        }

        for preference in preferences {
            guard let entry = entriesByKey[preference.key],
                  let value = try? JSONSerialization.jsonObject(
                    with: preference.value,
                    options: .fragmentsAllowed
                  ),
                  entry.acceptsLegacyValue(value)
            else {
                throw ValidationError.invalidScalarPreferenceCatalog
            }
        }
    }

    private static func representation(
        for component: BackupComponent,
        in db: Database
    ) throws -> BackupRepresentation {
        if component == .scalarAppPreferences {
            try validateScalarPreferences(in: db)
            return .representedNonempty
        }
        return try durableRowCount(for: component, in: db) == 0
            ? .representedEmpty
            : .representedNonempty
    }

    private static func durableRowCount(
        for component: BackupComponent,
        in db: Database
    ) throws -> Int {
        guard let tables = durableTablesByComponent[component] else { return 0 }
        return try tables.reduce(into: 0) { count, table in
            count += try rowCount(table: table, in: db)
        }
    }

    private static func rowCount(table: String, in db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") ?? 0
    }

    private func preflightDestination(_ outputURL: URL) throws {
        let outputArtifacts = Self.databaseArtifactURLs(for: outputURL)
        let sourceArtifacts = Self.databaseArtifactURLs(for: sourceDatabaseURL)
        for outputArtifact in outputArtifacts {
            for sourceArtifact in sourceArtifacts where Self.urlsAlias(outputArtifact, sourceArtifact) {
                throw SafetyError.outputAliasesSourceDatabase
            }
        }

        let fileManager = FileManager.default
        for suffix in Self.destinationSidecarSuffixes {
            let sidecarURL = Self.resolvedURL(
                URL(fileURLWithPath: outputURL.path + suffix)
            )
            if fileManager.fileExists(atPath: sidecarURL.path) {
                throw SafetyError.destinationSidecarsPresent
            }
        }
    }

    private static func databaseArtifactURLs(for url: URL) -> [URL] {
        databaseArtifactSuffixes.map {
            resolvedURL(URL(fileURLWithPath: url.path + $0))
        }
    }

    private static func resolvedURL(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    private static func urlsAlias(_ lhs: URL, _ rhs: URL) -> Bool {
        let lhs = resolvedURL(lhs)
        let rhs = resolvedURL(rhs)
        if lhs.path == rhs.path {
            return true
        }

        let fileManager = FileManager.default
        guard let lhsAttributes = try? fileManager.attributesOfItem(atPath: lhs.path),
              let rhsAttributes = try? fileManager.attributesOfItem(atPath: rhs.path),
              let lhsDevice = lhsAttributes[.systemNumber] as? NSNumber,
              let rhsDevice = rhsAttributes[.systemNumber] as? NSNumber,
              let lhsFile = lhsAttributes[.systemFileNumber] as? NSNumber,
              let rhsFile = rhsAttributes[.systemFileNumber] as? NSNumber
        else {
            return false
        }
        return lhsDevice == rhsDevice && lhsFile == rhsFile
    }

    private static func publish(stagingURL: URL, outputURL: URL) throws {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: outputURL.path) {
            _ = try fileManager.replaceItemAt(outputURL, withItemAt: stagingURL)
        } else {
            try fileManager.moveItem(at: stagingURL, to: outputURL)
        }
    }

    private static func removeDatabaseArtifacts(at url: URL, using fileManager: FileManager) {
        for suffix in databaseArtifactSuffixes {
            try? fileManager.removeItem(atPath: url.path + suffix)
        }
    }
}
