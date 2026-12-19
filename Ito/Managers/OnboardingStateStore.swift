import Foundation
import GRDB

/// Where this installation is in first-run onboarding. Declaration order is rank: the state only moves forward.
nonisolated enum OnboardingPersistedState: String, Sendable, Equatable, Codable, CaseIterable {
    case notStarted
    case choosing
    /// The plugin step is behind; the tracker step is where a relaunch resumes.
    case trackers
    case completed

    fileprivate var rank: Int {
        switch self {
        case .notStarted: return 0
        case .choosing: return 1
        case .trackers: return 2
        case .completed: return 3
        }
    }
}

nonisolated protocol OnboardingStateStoring: Sendable {
    /// Synchronous single-row read so the root can decide before first render. Absent row or error -> `.completed`
    /// (fail closed: a database that can't answer never onboards).
    func currentState() -> OnboardingPersistedState
    /// Monotonic: never moves backwards; `.completed` is terminal. Idempotent. Recording against a database with no
    /// marker row changes nothing.
    func record(_ state: OnboardingPersistedState) async throws
}

nonisolated final class OnboardingStateStore: OnboardingStateStoring {
    private let dbPool: DatabasePool

    init(dbPool: DatabasePool) {
        self.dbPool = dbPool
    }

    func currentState() -> OnboardingPersistedState {
        let record = try? dbPool.read { db in try OnboardingStateRecord.fetchOne(db, key: 1) }
        return record?.state ?? .completed
    }

    func record(_ state: OnboardingPersistedState) async throws {
        try await dbPool.write { db in
            guard let current = try OnboardingStateRecord.fetchOne(db, key: 1), state.rank > current.state.rank else {
                return
            }
            try db.execute(
                sql: "UPDATE onboardingState SET state = ?, updatedAt = ? WHERE id = 1",
                arguments: [state.rawValue, Date()]
            )
        }
    }
}

/// Never onboards. For tests, previews and a scope built without a database.
nonisolated struct AlwaysCompletedOnboardingState: OnboardingStateStoring {
    func currentState() -> OnboardingPersistedState { .completed }

    func record(_ state: OnboardingPersistedState) async throws {}
}
