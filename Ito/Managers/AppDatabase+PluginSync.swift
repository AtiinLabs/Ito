import GRDB

extension AppDatabase {
    /// Plugin sync metadata and delivery state.
    ///
    /// The user-owned tables created here are `chapterBookmark` (a local reading aid kept like read progress),
    /// `pluginSyncConfig` (per-plugin direction choices, all off by default) and `pluginCategoryMapping`
    /// (explicit remote-to-Ito category links, scoped to one server identity; restored rows carry no scope and
    /// stay inert). `PluginDeliverySchema` then installs the installation-local delivery tables and
    /// `PluginOriginConsentSchema` the installation-local origin consent table.
    ///
    /// Foreign-key checks are deferred by GRDB around the migration, so this migration issues no PRAGMA of its own.
    nonisolated static func registerPluginSyncMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v30") { db in
            try db.execute(sql: """
                CREATE TABLE chapterBookmark (
                    pluginId TEXT NOT NULL,
                    canonicalMediaId TEXT NOT NULL,
                    mediaKind TEXT NOT NULL CHECK(mediaKind IN ('manga', 'anime', 'novel')),
                    chapterKey TEXT NOT NULL CHECK(length(chapterKey) > 0),
                    createdAt DATETIME NOT NULL,
                    PRIMARY KEY (pluginId, canonicalMediaId, mediaKind, chapterKey)
                );
                CREATE TABLE pluginSyncConfig (
                    pluginId TEXT PRIMARY KEY NOT NULL,
                    outboundMask INTEGER NOT NULL DEFAULT 0 CHECK(outboundMask >= 0),
                    inboundMask INTEGER NOT NULL DEFAULT 0 CHECK(inboundMask >= 0),
                    updatedAt DATETIME NOT NULL
                );
                CREATE TABLE pluginCategoryMapping (
                    id INTEGER PRIMARY KEY NOT NULL,
                    pluginId TEXT NOT NULL,
                    serverScopeId TEXT CHECK(serverScopeId IS NULL OR length(serverScopeId) > 0),
                    remoteCategoryId TEXT NOT NULL CHECK(length(remoteCategoryId) > 0),
                    remoteName TEXT NOT NULL,
                    itoCategoryId TEXT NOT NULL REFERENCES libraryCategory(id) ON DELETE CASCADE
                );
                CREATE UNIQUE INDEX pluginCategoryMapping_remote
                    ON pluginCategoryMapping(pluginId, COALESCE(serverScopeId, ''), remoteCategoryId);
                CREATE INDEX pluginCategoryMapping_itoCategory ON pluginCategoryMapping(itoCategoryId);
                CREATE TRIGGER pluginCategoryMapping_rejects_system_insert
                BEFORE INSERT ON pluginCategoryMapping
                WHEN (SELECT isSystemCategory FROM libraryCategory WHERE id = NEW.itoCategoryId) = 1
                BEGIN
                    SELECT RAISE(ABORT, 'system category cannot be mapped');
                END;
                CREATE TRIGGER pluginCategoryMapping_rejects_system_update
                BEFORE UPDATE OF itoCategoryId ON pluginCategoryMapping
                WHEN (SELECT isSystemCategory FROM libraryCategory WHERE id = NEW.itoCategoryId) = 1
                BEGIN
                    SELECT RAISE(ABORT, 'system category cannot be mapped');
                END;
                CREATE TRIGGER libraryCategory_system_drops_plugin_mappings
                AFTER UPDATE OF isSystemCategory ON libraryCategory
                WHEN NEW.isSystemCategory = 1
                BEGIN
                    DELETE FROM pluginCategoryMapping WHERE itoCategoryId = NEW.id;
                END;
                """)
            try PluginDeliverySchema.install(db)
            try PluginOriginConsentSchema.install(db)
            try PluginSyncBackupSchema.install(db)
        }
    }
}
