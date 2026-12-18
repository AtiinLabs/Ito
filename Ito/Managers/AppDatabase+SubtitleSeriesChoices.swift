import GRDB

extension AppDatabase {
    /// Per-series subtitle identity choices and subtitle delay, scoped to one plugin media.
    ///
    /// `subtitleSeriesChoices` stores the provider series a person picked (or that a subtitle search confirmed) and the
    /// subtitle delay remembered for the series. Rows are user-owned, so backups carry them; they hold no credentials
    /// and no provider URLs. `family` names the identity source (for example `anilist`); `providerSeriesKey` is opaque.
    nonisolated static func registerSubtitleSeriesChoicesMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v31") { db in
            try db.execute(sql: """
                CREATE TABLE subtitleSeriesChoices (
                    pluginId TEXT NOT NULL CHECK(length(pluginId) > 0),
                    canonicalMediaId TEXT NOT NULL CHECK(length(canonicalMediaId) > 0),
                    family TEXT NOT NULL CHECK(length(family) > 0),
                    providerSeriesKey TEXT NOT NULL CHECK(length(providerSeriesKey) > 0),
                    seasonNumber INTEGER CHECK(seasonNumber IS NULL OR seasonNumber >= 0),
                    episodeOffset INTEGER NOT NULL DEFAULT 0,
                    delayMilliseconds INTEGER NOT NULL DEFAULT 0,
                    chosenAt DATETIME NOT NULL,
                    PRIMARY KEY (pluginId, canonicalMediaId, family)
                );
                """)
        }
    }

    /// Lets a backup carry subtitle series choices. Only `backupCapability` changes: it is rebuilt with v28's component
    /// list plus `subtitleSeriesChoices` before `legacyStateArchive`. The table (v31) is unchanged.
    nonisolated static func registerSubtitleSeriesChoicesBackupMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v32") { db in
            try db.execute(sql: "ALTER TABLE backupCapability RENAME TO backupCapability_beforeSubtitleChoices")
            try db.create(table: "backupCapability") { t in
                t.primaryKey("component", .text)
                t.column("representation", .text).notNull()
                t.check(sql: """
                    component IN (
                      'libraryCore', 'readingHistory', 'sourceMappings', 'scalarAppPreferences',
                      'readProgressAndResume', 'trackerLinks', 'updateBadges', 'repositories',
                      'userImporterAliases', 'pluginIdentityAndAliases', 'pluginSettings',
                      'legacyUnscopedMediaState', 'savedLibraryThumbnails', 'downloadPresets',
                      'automaticDownloadRules', 'chapterBookmarks', 'pluginSyncConfiguration',
                      'subtitleSeriesChoices', 'legacyStateArchive'
                    )
                    """)
                t.check(sql: "representation IN ('representedEmpty', 'representedNonempty')")
            }
            try db.execute(sql: """
                INSERT INTO backupCapability (component, representation)
                SELECT component, representation FROM backupCapability_beforeSubtitleChoices
                """)
            try db.drop(table: "backupCapability_beforeSubtitleChoices")
        }
    }
}
