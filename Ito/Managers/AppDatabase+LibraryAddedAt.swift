import GRDB

extension AppDatabase {
    // MARK: - v34: Library add date
    /// Records when a series joined the Library. Existing rows take the earliest of their list links, the closest
    /// durable evidence; a row without a link stays NULL. The database stamps new rows itself, so no insert path has
    /// to remember to, and a struct saved without a date never erases the stored one.
    ///
    /// The stamp uses the text format GRDB writes for `Date` ("yyyy-MM-dd HH:mm:ss.SSS", UTC), so both read back
    /// through `Date` and compare with dates GRDB wrote. SQLite's `recursive_triggers` stays off (GRDB never turns
    /// it on), and the restoring update would not satisfy its own `WHEN` clause anyway.
    nonisolated static func registerLibraryAddedAtMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v34") { db in
            try db.execute(sql: """
                ALTER TABLE libraryItem ADD COLUMN addedAt DATETIME;
                UPDATE libraryItem SET addedAt = (
                    SELECT MIN(itemCategoryLink.addedAt) FROM itemCategoryLink
                    WHERE itemCategoryLink.itemId = libraryItem.id
                ) WHERE addedAt IS NULL;
                CREATE TRIGGER libraryItem_addedAt_insert
                AFTER INSERT ON libraryItem
                WHEN NEW.addedAt IS NULL
                BEGIN
                    UPDATE libraryItem SET addedAt = strftime('%Y-%m-%d %H:%M:%f', 'now') WHERE rowid = NEW.rowid;
                END;
                CREATE TRIGGER libraryItem_addedAt_keep
                AFTER UPDATE OF addedAt ON libraryItem
                WHEN NEW.addedAt IS NULL AND OLD.addedAt IS NOT NULL
                BEGIN
                    UPDATE libraryItem SET addedAt = OLD.addedAt WHERE rowid = NEW.rowid;
                END;
                """)
        }
    }
}
