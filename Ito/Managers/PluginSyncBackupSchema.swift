import GRDB

nonisolated enum PluginSyncBackupSchema {
    /// Extends only the envelope CHECK, preserving all existing capability rows.
    static func install(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE backupCapability RENAME TO backupCapability_beforePluginSync")
        try db.create(table: "backupCapability") { table in
            table.primaryKey("component", .text)
            table.column("representation", .text).notNull()
            table.check(sql: """
                component IN (
                  'libraryCore', 'readingHistory', 'sourceMappings', 'scalarAppPreferences',
                  'readProgressAndResume', 'trackerLinks', 'updateBadges', 'repositories',
                  'userImporterAliases', 'pluginIdentityAndAliases', 'pluginSettings',
                  'legacyUnscopedMediaState', 'savedLibraryThumbnails', 'downloadPresets',
                  'automaticDownloadRules', 'chapterBookmarks', 'pluginSyncConfiguration', 'legacyStateArchive'
                )
                """)
            table.check(sql: "representation IN ('representedEmpty', 'representedNonempty')")
        }
        try db.execute(sql: """
            INSERT INTO backupCapability(component, representation)
            SELECT component, representation FROM backupCapability_beforePluginSync
            """)
        try db.drop(table: "backupCapability_beforePluginSync")
    }

    /// Leaves out what the portable form cannot carry, so one such row never fails the whole backup. Runs on the
    /// export snapshot before its row counts are taken.
    ///
    /// A bookmark or mapping with a text field beyond the allocation bound is dropped, as is a mapping whose Ito
    /// list has no portable name; the result counts those rows so the export can say so. The live table keeps a
    /// restored (unscoped) mapping beside a bound one for the same remote category; the portable table holds one
    /// row per `(pluginId, remoteCategoryId)`, so a bound row wins, preferring the plugin's current server scope.
    /// The restored row is a superseded duplicate, not lost data, so it is not counted.
    @discardableResult
    static func selectPortableRows(in db: Database) throws -> Int {
        let limit = PluginSyncBackupPayload.maximumFieldBytes
        try db.execute(sql: """
            DELETE FROM chapterBookmark
            WHERE length(CAST(pluginId AS BLOB)) > \(limit) OR length(CAST(canonicalMediaId AS BLOB)) > \(limit)
               OR length(CAST(chapterKey AS BLOB)) > \(limit)
            """)
        var omitted = db.changesCount
        try db.execute(sql: """
            DELETE FROM pluginCategoryMapping
            WHERE length(CAST(pluginId AS BLOB)) > \(limit) OR length(CAST(remoteCategoryId AS BLOB)) > \(limit)
               OR length(CAST(remoteName AS BLOB)) > \(limit)
               OR itoCategoryId IN (
                    SELECT id FROM libraryCategory
                    WHERE isSystemCategory = 1 OR name = '' OR length(CAST(name AS BLOB)) > \(limit)
               )
            """)
        omitted += db.changesCount
        try db.execute(sql: """
            DELETE FROM pluginCategoryMapping WHERE id IN (
                SELECT id FROM (
                    SELECT mapping.id AS id, ROW_NUMBER() OVER (
                        PARTITION BY mapping.pluginId, mapping.remoteCategoryId
                        ORDER BY mapping.serverScopeId IS NULL,
                                 mapping.serverScopeId IS NOT (
                                     SELECT scope.serverScopeId FROM pluginCompletionScope scope
                                     WHERE scope.pluginId = mapping.pluginId
                                 ),
                                 mapping.id
                    ) AS rank
                    FROM pluginCategoryMapping mapping
                ) WHERE rank > 1
            )
            """)
        return omitted
    }

    /// The snapshot uses names instead of local category ids and carries no scope or row id.
    /// These changes affect only the disposable export database, never the live schema.
    static func makeMappingsPortable(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE backupPluginCategoryMapping (
                pluginId TEXT NOT NULL, remoteCategoryId TEXT NOT NULL,
                remoteName TEXT NOT NULL, localCategoryName TEXT NOT NULL,
                PRIMARY KEY(pluginId, remoteCategoryId)
            );
            """)
        do {
            try db.execute(sql: """
                INSERT INTO backupPluginCategoryMapping(pluginId, remoteCategoryId, remoteName, localCategoryName)
                SELECT mapping.pluginId, mapping.remoteCategoryId, mapping.remoteName, category.name
                FROM pluginCategoryMapping mapping JOIN libraryCategory category ON category.id = mapping.itoCategoryId
                WHERE category.isSystemCategory = 0;
                """)
        } catch {
            throw PluginSyncBackupPayload.invalid(.pluginSyncConfiguration, "ambiguousMapping")
        }
        try db.execute(sql: """
            DROP TRIGGER pluginCategoryMapping_rejects_system_insert;
            DROP TRIGGER pluginCategoryMapping_rejects_system_update;
            DROP TRIGGER libraryCategory_system_drops_plugin_mappings;
            DROP TABLE pluginCategoryMapping;
            ALTER TABLE backupPluginCategoryMapping RENAME TO pluginCategoryMapping;
            """)
    }
}
