import Foundation
import GRDB
import Testing
@testable import Ito

/// Rows for the chapter-bookmark and plugin-sync-configuration components, shaped like an exported backup.
enum PluginSyncBackupFixtures {
    /// One bookmark, one preference row and one remote-to-local mapping onto `categoryID`.
    /// The mapping table is then rewritten to its portable form, as the export snapshot does.
    static func seedPortableRows(categoryID: String, in db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO chapterBookmark (pluginId, canonicalMediaId, mediaKind, chapterKey, createdAt)
                VALUES ('plugin', 'media', 'manga', 'chapter', 0);
                INSERT INTO pluginSyncConfig (pluginId, outboundMask, inboundMask, updatedAt)
                VALUES ('plugin', 3, 1, 0);
                INSERT INTO pluginCategoryMapping (pluginId, serverScopeId, remoteCategoryId, remoteName, itoCategoryId)
                VALUES ('plugin', NULL, 'remote', 'Remote', '\(categoryID)');
                """
        )
        try PluginSyncBackupSchema.makeMappingsPortable(in: db)
    }

    /// The parsed backup carries the rows of `seedPortableRows`, the mapping by the local list's name.
    static func expectSeededRows(in backup: ImportedBackup, categoryName: String) {
        #expect(backup.chapterBookmarks.map(\.chapterKey) == ["chapter"])
        #expect(backup.pluginSyncConfigurations.map(\.outboundMask) == [3])
        #expect(backup.pluginCategoryMappings.map(\.localCategoryName) == [categoryName])
    }
}
