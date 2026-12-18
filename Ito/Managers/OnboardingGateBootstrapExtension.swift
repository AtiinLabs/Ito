import Foundation
import GRDB

/// Completes onboarding for an installation that already has state from before the app used a database.
///
/// An upgrade from a build that kept everything in UserDefaults gets a brand-new database, so the schema alone can't
/// tell it from a first install. The legacy defaults migrator has run by the time bootstrap extensions do, and it
/// leaves the old values in `legacyDefaultsInbox`: any row there means this person already used Ito.
nonisolated struct OnboardingGateBootstrapExtension: DurableStateBootstrapExtension {
    func prepare(dbPool: DatabasePool) async throws {
        let store = OnboardingStateStore(dbPool: dbPool)
        guard store.currentState() != .completed else { return }
        let hasLegacyState = try await dbPool.read { db in
            try LegacyDefaultsInboxRecord.fetchCount(db) > 0
        }
        if hasLegacyState {
            try await store.record(.completed)
        }
    }
}
