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
