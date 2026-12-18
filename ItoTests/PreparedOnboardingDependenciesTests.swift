import XCTest
@testable import Ito

@MainActor
final class PreparedOnboardingDependenciesTests: XCTestCase {
    func testUnavailableDependenciesNeverActivateOnboarding() {
        let dependencies = PreparedOnboardingDependencies.unavailable()
        let model = OnboardingFlowModel(
            dependencies: dependencies,
            restoreService: PreparedBackupSettingsDependencies.unavailable().service,
            router: AppRouter()
        )
        XCTAssertEqual(dependencies.state.currentState(), .completed)
        XCTAssertFalse(model.isActive)
        XCTAssertFalse(dependencies.connectivity.isOffline)
        XCTAssertFalse(dependencies.serverAccess.needsServerAccessReview(pluginID: "fixture"))
    }
}
