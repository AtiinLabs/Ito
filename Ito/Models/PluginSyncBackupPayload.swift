import Foundation
import GRDB
import ito_runner

/// Chapter identity is canonical, never a Library row id or a remote entry binding.
nonisolated public struct BackupChapterBookmark: Codable, Hashable, Sendable, FetchableRecord, TableRecord {
    public static let databaseTableName = "chapterBookmark"
    public let pluginId: String
    public let canonicalMediaId: String
    public let mediaKind: MediaKind
    public let chapterKey: String
    public let createdAt: Date
}

/// User preferences only. Neither mask conveys permission to contact a server.
nonisolated public struct BackupPluginSyncConfiguration: Codable, Hashable, Sendable, FetchableRecord, TableRecord {
    public static let databaseTableName = "pluginSyncConfig"
    public let pluginId: String
    public let outboundMask: Int64
    public let inboundMask: Int64
}

/// A portable mapping retains the opaque remote id but resolves its local list by name.
nonisolated public struct BackupPluginCategoryMapping: Codable, Hashable, Sendable, FetchableRecord, TableRecord {
    public static let databaseTableName = "pluginCategoryMapping"
    public let pluginId: String
    public let remoteCategoryId: String
    public let remoteName: String
    public let localCategoryName: String
}

nonisolated enum PluginSyncBackupPayload {
    struct Contents {
        let bookmarks: [BackupChapterBookmark]
        let configurations: [BackupPluginSyncConfiguration]
        let mappings: [BackupPluginCategoryMapping]
    }

    static func read(capabilities: [BackupCapabilityRecord], in db: Database) throws -> Contents {
        let represented = Set(capabilities.map(\.component))
        let bookmarks = try rows(BackupChapterBookmark.self, component: .chapterBookmarks,
                                 columns: ["pluginId", "canonicalMediaId", "mediaKind", "chapterKey", "createdAt"],
                                 represented: represented, in: db)
        let configurations = try rows(BackupPluginSyncConfiguration.self, component: .pluginSyncConfiguration,
                                      columns: ["pluginId", "outboundMask", "inboundMask"], represented: represented, in: db)
        let mappings = try rows(BackupPluginCategoryMapping.self, component: .pluginSyncConfiguration,
                                columns: ["pluginId", "remoteCategoryId", "remoteName", "localCategoryName"],
                                represented: represented, in: db)
        try validate(bookmarks: bookmarks, configurations: configurations, mappings: mappings)
        return Contents(bookmarks: bookmarks, configurations: configurations, mappings: mappings)
    }

    private static func rows<Record: FetchableRecord & TableRecord>(
        _ type: Record.Type, component: BackupComponent, columns: [String],
        represented: Set<BackupComponent>, in db: Database
    ) throws -> [Record] {
        let exists = try db.tableExists(Record.databaseTableName)
        guard represented.contains(component) else {
            if exists, try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(Record.databaseTableName)") != 0 {
                throw invalid(component, "unrepresentedContainsRows")
            }
            return []
        }
        guard exists, Set(try db.columns(in: Record.databaseTableName).map(\.name)).isSuperset(of: columns) else {
            throw invalid(component, "incompleteComponentTables")
        }
        let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(Record.databaseTableName)") ?? 0
        guard count <= 500_000 else { throw invalid(component, "tooManyRows") }
        // Bound allocation before decoding an untrusted SQLite row, including TEXT stored as BLOB.
        for column in columns {
            let oversized = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM \(Record.databaseTableName)
                WHERE length(CAST(\(column) AS BLOB)) > 4096)
                """) == true
            guard !oversized else { throw invalid(component, "oversizedField") }
        }
        do { return try Record.fetchAll(db) } catch { throw invalid(component, "invalidRow") }
    }

    static func validate(bookmarks: [BackupChapterBookmark], configurations: [BackupPluginSyncConfiguration],
                         mappings: [BackupPluginCategoryMapping]) throws {
        var bookmarkIDs = Set<[String]>()
        for row in bookmarks {
            guard identifier(row.pluginId), identifier(row.canonicalMediaId), identifier(row.chapterKey),
                  row.createdAt.timeIntervalSince1970.isFinite,
                  bookmarkIDs.insert([row.pluginId, row.mediaKind.rawValue, row.canonicalMediaId, row.chapterKey]).inserted else {
                throw invalid(.chapterBookmarks, "invalidBookmark")
            }
        }
        var plugins = Set<String>()
        for row in configurations {
            guard identifier(row.pluginId), row.outboundMask >= 0, row.inboundMask >= 0,
                  plugins.insert(row.pluginId).inserted else {
                throw invalid(.pluginSyncConfiguration, "invalidConfiguration")
            }
        }
        var mappingIDs = Set<[String]>()
        for row in mappings {
            guard identifier(row.pluginId), identifier(row.remoteCategoryId),
                  !row.localCategoryName.isEmpty, row.localCategoryName.utf8.count <= 4096,
                  row.remoteName.utf8.count <= 4096,
                  mappingIDs.insert([row.pluginId, row.remoteCategoryId]).inserted else {
                throw invalid(.pluginSyncConfiguration, "invalidMapping")
            }
        }
    }

    private static func identifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    static func invalid(_ component: BackupComponent, _ code: String) -> BackupPreflightError {
        .rejected(.invalidComponentData(component: component, code: code))
    }
}
