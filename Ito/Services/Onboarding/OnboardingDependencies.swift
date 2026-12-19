import Combine
import Foundation
import ito_runner

/// What first-run onboarding reads and writes, prepared once at composition.
@MainActor
struct PreparedOnboardingDependencies {
    let state: any OnboardingStateStoring
    let repositories: any OnboardingRepositoryManaging
    let plugins: any BrowsePluginManaging
    let connectivity: any ConnectivityServing
    let serverAccess: any OnboardingServerAccessProbing

    static func production(
        stateStore: any OnboardingStateStoring,
        repoManager: RepoManager,
        pluginManager: PluginManager,
        connectivity: any ConnectivityServing,
        platform: PluginPlatformServices?
    ) -> Self {
        Self(
            state: stateStore,
            repositories: repoManager,
            plugins: pluginManager,
            connectivity: connectivity,
            serverAccess: platform.map { $0 as any OnboardingServerAccessProbing } ?? UnavailableServerAccessProbe()
        )
    }

    /// Scopes composed without onboarding (tests, previews): the state reads as completed, so it never activates.
    static func unavailable() -> Self {
        Self(
            state: AlwaysCompletedOnboardingState(),
            repositories: UnavailableOnboardingRepositories(),
            plugins: UnavailableOnboardingPlugins(),
            connectivity: UnavailableConnectivity(),
            serverAccess: UnavailableServerAccessProbe()
        )
    }
}

private enum UnavailableOnboardingError: Error {
    case unavailable
}

/// Stands in where no repository manager is composed. Onboarding never runs there, because its state reads as completed.
@MainActor
private final class UnavailableOnboardingRepositories: OnboardingRepositoryManaging {
    let repositories: [Repository] = []

    var repositoriesPublisher: AnyPublisher<[Repository], Never> {
        Just([]).eraseToAnyPublisher()
    }

    func loadIndex(forRepository url: String) async throws -> RepoIndex {
        throw UnavailableOnboardingError.unavailable
    }

    func installPackage(_ package: RepoPackage, repositoryURL: String) async throws {
        throw UnavailableOnboardingError.unavailable
    }

    func cancelPackageInstallation(packageID: String) {}

    func compatibilityRefusal(for package: RepoPackage) -> PluginIncompatibility? {
        nil
    }
}

/// Stands in where no plugin manager is composed. Nothing is installed and nothing can be installed.
@MainActor
private final class UnavailableOnboardingPlugins: BrowsePluginManaging {
    let supportedABI = ItoRunner.supportedABIVersions
    let installedPlugins: [String: InstalledPlugin] = [:]

    var installedPluginsPublisher: AnyPublisher<[String: InstalledPlugin], Never> {
        Just([:]).eraseToAnyPublisher()
    }

    func withPluginDirectoryLease<Value>(_ operation: (PluginDirectoryLease) async throws -> Value) async throws -> Value {
        throw UnavailableOnboardingError.unavailable
    }

    func reloadInstalledPluginsLocked(_ lease: PluginDirectoryLease) async {}
    func holdCompletionDelivery(for pluginID: String) async throws {}
    func purgeCompletionDelivery(for pluginID: String) async {}
    func revokeTrust(for pluginID: String) throws {}
    func removeSecrets(for pluginID: String) {}
}
