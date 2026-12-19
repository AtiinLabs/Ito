import Foundation
import GRDB

/// Completes onboarding for an installation that already has state from before the app used a database.
///
/// An upgrade from a build that kept everything in UserDefaults gets a brand-new database, so the schema alone can't
/// tell it from a first install. By the time bootstrap extensions run, the legacy defaults migrator has left the old
/// values in `legacyDefaultsInbox`, and the installed-plugin extension has registered every plugin on disk: either
/// means this person already used Ito. Only an onboarding that hasn't started is decided here, so a plugin installed
/// during onboarding doesn't end it on the next launch.
nonisolated struct OnboardingGateBootstrapExtension: DurableStateBootstrapExtension {
    func prepare(dbPool: DatabasePool) async throws {
        let store = OnboardingStateStore(dbPool: dbPool)
        guard store.currentState() == .notStarted else { return }
        let hasLegacyState = try await dbPool.read { db in
            try LegacyDefaultsInboxRecord.fetchCount(db) > 0
                || Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM pluginIdentityRegistry)") == true
        }
        if hasLegacyState {
            try await store.record(.completed)
        }
    }
}
