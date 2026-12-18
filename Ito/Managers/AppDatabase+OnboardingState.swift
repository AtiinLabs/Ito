import GRDB

extension AppDatabase {
    /// The installation-local first-run onboarding marker.
    ///
    /// The migration inserts `completed` for every database that migrates through it, so an existing installation,
    /// an upgrade from any older schema and every test database built from `makeMigrator()` never onboards. Only
    /// `migrate(databaseAt:)` knows the file was empty before this launch, and it then calls
    /// `OnboardingStateSchema.markFreshInstall`. A crash between the two statements leaves `completed`: the failure
    /// is a missing onboarding, never a spurious one.
    nonisolated static func registerOnboardingStateMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v33") { db in
            try db.execute(sql: """
                CREATE TABLE onboardingState (
                    id INTEGER NOT NULL PRIMARY KEY CHECK (id = 1),
                    state TEXT NOT NULL CHECK (state IN ('notStarted', 'choosing', 'trackers', 'completed')),
                    updatedAt DATETIME NOT NULL
                );
                INSERT INTO onboardingState (id, state, updatedAt) VALUES (1, 'completed', CURRENT_TIMESTAMP);
                """)
        }
    }
}

nonisolated enum OnboardingStateSchema {
    /// Marks the one row `notStarted` after a migration that ran on an empty file.
    static func markFreshInstall(in writer: some DatabaseWriter) throws {
        try writer.write { db in
            try db.execute(
                sql: "UPDATE onboardingState SET state = 'notStarted', updatedAt = CURRENT_TIMESTAMP WHERE id = 1"
            )
        }
    }
}
