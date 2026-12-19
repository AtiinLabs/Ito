import Combine
import XCTest
import ito_runner
@testable import Ito

@MainActor
final class OnboardingFlowModelTests: XCTestCase {
    // MARK: Start

    func testStartsAtWelcomeWhenNothingIsStarted() {
        let harness = Harness(persisted: .notStarted)

        XCTAssertTrue(harness.model.isActive)
        XCTAssertEqual(harness.model.step, .welcome)
    }

    func testResumesAtChooseWhenKilledMidFlow() async {
        let harness = Harness(persisted: .choosing)

        XCTAssertEqual(harness.model.step, .choose)
        harness.model.loadPluginsIfNeeded()
        await harness.model.settle()

        XCTAssertEqual(harness.model.chooseState, .loaded)
    }

    func testNeverActivatesWhenCompleted() {
        let harness = Harness(persisted: .completed)

        XCTAssertFalse(harness.model.isActive)
    }

    func testContinueRecordsChoosingAndLoadsThePluginList() async {
        let harness = Harness()

        harness.model.continueFromWelcome()
        harness.model.continueFromWelcome()
        await harness.model.settle()

        XCTAssertEqual(harness.model.step, .choose)
        XCTAssertEqual(harness.state.recorded, [.choosing])
        XCTAssertEqual(harness.repositories.loadedURLs, [RepoManager.defaultRepositoryURL])
        XCTAssertEqual(harness.model.chooseState, .loaded)
    }

    func testGoingBackReturnsToWelcomeButNotWhileInstalling() async {
        let harness = Harness()
        await harness.reachChoose()

        harness.model.goBack()
        XCTAssertEqual(harness.model.step, .welcome)

        harness.model.continueFromWelcome()
        await harness.model.settle()
        harness.repositories.installBehavior = .suspend
        harness.model.select(packageID: "kavita")
        harness.model.installSelected()
        await harness.repositories.waitForInstallStart()
        harness.model.goBack()

        XCTAssertEqual(harness.model.step, .choose)
        harness.repositories.finishSuspendedInstall()
        await harness.model.settle()
    }

    // MARK: Plugin list

    func testListShowsOnlyTheIndexPackagesInOrderWithArchivedHidden() async {
        let harness = Harness(packages: [
            makePackage("komga", name: "Komga"),
            makePackage("old", name: "Old", archived: true),
            makePackage("kavita", name: "Kavita")
        ])

        await harness.reachChoose()

        XCTAssertEqual(harness.model.rows.map(\.id), ["komga", "kavita"])
        XCTAssertEqual(harness.model.chooseState, .loaded)
    }

    func testIncompatibleRowsAreDimmedAndCannotBeSelectedWhileInstalledRowsCan() async {
        let harness = Harness(packages: [
            makePackage("komga", name: "Komga"),
            makePackage("future", name: "Future"),
            makePackage("kavita", name: "Kavita")
        ])
        harness.repositories.refusals["future"] = .requiresNewerApp(minimumAppVersion: "99.0")
        harness.plugins.publish([makeInstalled("kavita")])

        await harness.reachChoose()

        XCTAssertEqual(
            harness.model.rows.map(\.availability),
            [.available, .incompatible, .installed]
        )
        harness.model.select(packageID: "future")
        XCTAssertNil(harness.model.selectedPackageID)
        harness.model.select(packageID: "kavita")
        XCTAssertEqual(harness.model.selectedPackageID, "kavita")
        XCTAssertEqual(harness.model.choosePrimary, .continueWithInstalled(name: "Kavita"))
    }

    func testRowSubtitleIsTheSummaryVerbatimElseTheKindLabel() {
        let withSummary = OnboardingFlowModel.Row(
            package: makePackage("a", name: "A", summary: "Your own server"),
            availability: .available
        )
        let withoutSummary = OnboardingFlowModel.Row(package: makePackage("b", name: "B"), availability: .available)

        XCTAssertEqual(withSummary.subtitle, "Your own server")
        XCTAssertEqual(withoutSummary.subtitle, MediaKind.manga.localizedKindTitle)
    }

    func testListWithNothingToChooseIsEmptyAndContinueGoesToTrackersThenLibrary() async {
        let harness = Harness(packages: [
            makePackage("future", name: "Future"),
            makePackage("old", name: "Old", archived: true)
        ])
        harness.repositories.refusals["future"] = .requiresNewerApp(minimumAppVersion: "99.0")

        await harness.reachChoose()

        XCTAssertEqual(harness.model.chooseState, .empty)
        XCTAssertEqual(harness.model.choosePrimary, .finish)
        harness.model.performChoosePrimary()
        await harness.model.settle()
        XCTAssertEqual(harness.model.step, .trackers)
        XCTAssertTrue(harness.model.isActive)

        harness.model.finishTrackerStep()
        await harness.model.settle()
        XCTAssertFalse(harness.model.isActive)
        XCTAssertEqual(harness.state.recorded.last, .completed)
        XCTAssertEqual(harness.router.destinations, [.library])
    }

    func testFailedLoadIsOfflineOnlyWhenTheDeviceHasNoNetworkPath() async {
        let offline = Harness()
        offline.repositories.index = .failure(URLError(.notConnectedToInternet))
        offline.connectivity.setOffline(true)
        await offline.reachChoose()
        XCTAssertEqual(offline.model.chooseState, .offline)

        let online = Harness()
        online.repositories.index = .failure(URLError(.notConnectedToInternet))
        await online.reachChoose()
        XCTAssertEqual(online.model.chooseState, .loadFailed)

        let undecodable = Harness()
        undecodable.repositories.index = .failure(DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "")))
        await undecodable.reachChoose()
        XCTAssertEqual(undecodable.model.chooseState, .loadFailed)
    }

    func testComingBackOnlineRetriesOnceAutomatically() async {
        let harness = Harness()
        harness.repositories.index = .failure(URLError(.notConnectedToInternet))
        harness.connectivity.setOffline(true)
        await harness.reachChoose()
        XCTAssertEqual(harness.model.chooseState, .offline)

        harness.repositories.index = .success(harness.index)
        harness.connectivity.setOffline(false)
        await harness.model.settle()

        XCTAssertEqual(harness.model.chooseState, .loaded)
        XCTAssertEqual(harness.repositories.loadedURLs.count, 2)

        harness.connectivity.setOffline(true)
        harness.connectivity.setOffline(false)
        await harness.model.settle()
        XCTAssertEqual(harness.repositories.loadedURLs.count, 2)
    }

    func testTryAgainReloadsAfterAFailure() async {
        let harness = Harness()
        harness.repositories.index = .failure(URLError(.badServerResponse))
        await harness.reachChoose()
        XCTAssertEqual(harness.model.chooseState, .loadFailed)

        harness.repositories.index = .success(harness.index)
        harness.model.reloadPlugins()
        XCTAssertEqual(harness.model.chooseState, .loading)
        harness.model.reloadPlugins()
        await harness.model.settle()

        XCTAssertEqual(harness.model.chooseState, .loaded)
        XCTAssertEqual(harness.repositories.loadedURLs.count, 2)
    }

    func testSelectionIsSingleAndTogglesOff() async {
        let harness = Harness()
        await harness.reachChoose()
        XCTAssertEqual(harness.model.choosePrimary, .chooseDisabled)

        harness.model.select(packageID: "komga")
        harness.model.select(packageID: "kavita")
        XCTAssertEqual(harness.model.selectedPackageID, "kavita")
        XCTAssertEqual(harness.model.choosePrimary, .install(name: "Kavita"))

        harness.model.select(packageID: "kavita")
        XCTAssertNil(harness.model.selectedPackageID)
    }

    // MARK: Install

    func testInstallSuccessMovesToTheInstalledStep() async {
        let harness = Harness()
        await harness.reachChoose()

        harness.model.select(packageID: "kavita")
        harness.model.installSelected()
        XCTAssertEqual(harness.model.choosePrimary, .installing(name: "Kavita"))
        await harness.model.settle()

        XCTAssertEqual(harness.model.step, .installed)
        XCTAssertEqual(harness.model.installedPackage?.id, "kavita")
        XCTAssertEqual(harness.model.installPhase, .idle)
        XCTAssertEqual(harness.repositories.installRequests, [
            .init(packageID: "kavita", repositoryURL: RepoManager.defaultRepositoryURL)
        ])
    }

    func testKnownFailureIsBoundToItsRowWithTheMappedCauseAndOffersTryAgain() async throws {
        let harness = Harness()
        harness.repositories.installBehavior = .fail(URLError(.cannotDecodeRawData))
        await harness.reachChoose()
        var announcements: [String] = []
        let subscription = harness.model.announcements.sink { @MainActor in announcements.append($0) }
        defer { subscription.cancel() }

        harness.model.select(packageID: "kavita")
        harness.model.installSelected()
        await harness.model.settle()

        XCTAssertEqual(harness.model.step, .choose)
        let failure = try XCTUnwrap(harness.model.failure)
        XCTAssertEqual(failure.packageID, "kavita")
        XCTAssertEqual(failure.name, "Kavita")
        XCTAssertEqual(failure.cause, OnboardingInstallFailure.cause(for: URLError(.cannotDecodeRawData)))
        XCTAssertNotNil(failure.cause)
        XCTAssertEqual(harness.model.choosePrimary, .tryAgain(name: "Kavita"))
        XCTAssertEqual(announcements.count, 1)

        // Selecting another plugin clears the failure; trying again runs the same install.
        harness.model.select(packageID: "komga")
        XCTAssertEqual(harness.model.installPhase, .idle)
        harness.model.select(packageID: "kavita")
        harness.repositories.installBehavior = .succeed
        harness.model.installSelected()
        await harness.model.settle()
        XCTAssertEqual(harness.model.step, .installed)
    }

    func testUnknownFailureHasNoCauseSoRawErrorTextNeverShows() async throws {
        struct Unknown: LocalizedError {
            var errorDescription: String? { "/private/var/secret/path.ito" }
        }
        let harness = Harness()
        harness.repositories.installBehavior = .fail(Unknown())
        await harness.reachChoose()

        harness.model.select(packageID: "kavita")
        harness.model.installSelected()
        await harness.model.settle()

        let failure = try XCTUnwrap(harness.model.failure)
        XCTAssertNil(failure.cause)
    }

    func testCancelKeepsTheSelectionAndInstallsNothing() async {
        let harness = Harness()
        harness.repositories.installBehavior = .suspend
        await harness.reachChoose()

        harness.model.select(packageID: "kavita")
        harness.model.installSelected()
        await harness.repositories.waitForInstallStart()
        XCTAssertTrue(harness.model.isInstalling)
        harness.model.cancelInstall()
        await harness.model.settle()

        XCTAssertEqual(harness.repositories.cancelledPackageIDs, ["kavita"])
        XCTAssertEqual(harness.model.step, .choose)
        XCTAssertEqual(harness.model.installPhase, .idle)
        XCTAssertEqual(harness.model.selectedPackageID, "kavita")
        XCTAssertNil(harness.model.installedPackage)
        XCTAssertNil(harness.model.failure)
        XCTAssertEqual(harness.model.choosePrimary, .install(name: "Kavita"))
    }

    func testAnInstallThatFinishesDespiteACancelRequestIsInstalled() async {
        let harness = Harness()
        harness.repositories.installBehavior = .suspendIgnoringCancel
        await harness.reachChoose()

        harness.model.select(packageID: "kavita")
        harness.model.installSelected()
        await harness.repositories.waitForInstallStart()
        harness.model.cancelInstall()
        harness.repositories.finishSuspendedInstall()
        await harness.model.settle()

        XCTAssertEqual(harness.model.step, .installed)
        XCTAssertEqual(harness.model.installedPackage?.id, "kavita")
    }

    func testSkipIsIgnoredWhileInstalling() async {
        let harness = Harness()
        harness.repositories.installBehavior = .suspend
        await harness.reachChoose()
        harness.model.select(packageID: "kavita")
        harness.model.installSelected()
        await harness.repositories.waitForInstallStart()

        harness.model.skip()

        XCTAssertTrue(harness.model.isActive)
        XCTAssertTrue(harness.router.destinations.isEmpty)
        harness.repositories.finishSuspendedInstall()
        await harness.model.settle()
    }

    // MARK: Finishing

    func testSkipGoesToTrackersAndFinishingThereLandsOnLibrary() async {
        let harness = Harness()
        await harness.reachChoose()

        harness.model.skip()
        await harness.model.settle()

        XCTAssertEqual(harness.model.step, .trackers)
        XCTAssertTrue(harness.model.isActive)
        XCTAssertEqual(harness.state.recorded, [.choosing, .trackers])
        XCTAssertTrue(harness.router.destinations.isEmpty)

        harness.model.finishTrackerStep()
        harness.model.finishTrackerStep()
        await harness.model.settle()

        XCTAssertFalse(harness.model.isActive)
        XCTAssertEqual(harness.state.recorded, [.choosing, .trackers, .completed])
        XCTAssertEqual(harness.router.destinations, [.library])
    }

    func testStartUsingItoGoesToTrackersThenFinishesOnTheInstalledSource() async {
        let harness = Harness()
        await harness.install("kavita")

        harness.model.startUsingIto()
        harness.model.startUsingIto()
        await harness.model.settle()
        XCTAssertEqual(harness.model.step, .trackers)
        XCTAssertTrue(harness.router.destinations.isEmpty)

        harness.model.finishTrackerStep()
        await harness.model.settle()

        XCTAssertFalse(harness.model.isActive)
        XCTAssertEqual(harness.state.recorded.last, .completed)
        XCTAssertEqual(harness.router.destinations, [.source("kavita")])
    }

    func testResumesAtTheTrackerStepAndFinishesOnLibrary() async {
        let harness = Harness(persisted: .trackers)

        XCTAssertTrue(harness.model.isActive)
        XCTAssertEqual(harness.model.step, .trackers)
        XCTAssertFalse(harness.model.canGoBack)

        harness.model.finishTrackerStep()
        await harness.model.settle()

        XCTAssertFalse(harness.model.isActive)
        XCTAssertEqual(harness.router.destinations, [.library])
    }

    func testTrackerStepIgnoresPluginStepActions() async {
        let harness = Harness()
        await harness.reachChoose()
        harness.model.skip()
        await harness.model.settle()

        harness.model.skip()
        harness.model.startUsingIto()
        harness.model.continueWithInstalledSelection()
        harness.model.finishWithoutPlugin()
        harness.model.reloadPlugins()
        harness.model.goBack()
        await harness.model.settle()

        XCTAssertEqual(harness.model.step, .trackers)
        XCTAssertEqual(harness.state.recorded, [.choosing, .trackers])
        XCTAssertTrue(harness.router.destinations.isEmpty)
    }

    func testSecondWindowObservingTheSameModelMirrorsEveryChange() async {
        let harness = Harness()
        var first: [OnboardingFlowModel.Step] = []
        var second: [OnboardingFlowModel.Step] = []
        let one = harness.model.$step.sink { @MainActor in first.append($0) }
        let two = harness.model.$step.sink { @MainActor in second.append($0) }
        defer {
            one.cancel()
            two.cancel()
        }

        await harness.install("kavita")

        XCTAssertEqual(first, [.welcome, .choose, .installed])
        XCTAssertEqual(second, first)
    }

    // MARK: Restore

    func testRestoreCommitIsRecordedAtOnceAndAcknowledgmentFinishesOnLibrary() async throws {
        let harness = Harness()
        harness.model.presentRestore()
        XCTAssertEqual(harness.model.sheet, .restore)

        let report = try BackupRestoreReport(
            operationId: "op",
            mode: .merge,
            outcomes: [try ComponentOutcome(component: .libraryCore, inserted: 1)]
        )
        harness.backup.publish(report: report)
        await harness.model.settle()

        XCTAssertEqual(harness.state.recorded, [.completed])
        XCTAssertTrue(harness.model.isActive)
        XCTAssertTrue(harness.router.destinations.isEmpty)

        harness.backup.publish(report: nil)
        await harness.model.settle()

        XCTAssertFalse(harness.model.isActive)
        XCTAssertEqual(harness.router.destinations, [.library])
    }

    func testClosingTheRestoreSheetAfterACommitFinishesOnLibrary() async {
        let harness = Harness()
        harness.model.presentRestore()

        harness.backup.publish(committedRefreshOperationID: "op")
        harness.model.sheetDismissed()
        await harness.model.settle()

        XCTAssertFalse(harness.model.isActive)
        XCTAssertEqual(harness.router.destinations, [.library])
    }

    func testClosingTheRestoreSheetWithoutARestoreKeepsTheFlow() async {
        let harness = Harness()
        harness.model.presentRestore()

        harness.model.sheetDismissed()
        await harness.model.settle()

        XCTAssertTrue(harness.model.isActive)
        XCTAssertTrue(harness.state.recorded.isEmpty)
    }

    // MARK: Settings and server access

    func testSettingsClosingOffersConsentWhenTheProbeSaysAnAddressIsPending() async {
        let harness = Harness()
        harness.probe.pendingPluginIDs = ["kavita"]
        await harness.install("kavita")

        harness.model.setUpInstalledPlugin()
        XCTAssertEqual(harness.model.sheet, .settings(pluginID: "kavita"))
        harness.model.sheetDismissed()
        XCTAssertNil(harness.model.sheet)
        harness.model.sheetDidFinishDismissing()
        XCTAssertEqual(harness.model.sheet, .consent(pluginID: "kavita"))

        // Connect and Not Now both end the consent sheet; the tracker step follows, then the source.
        harness.model.sheetDismissed()
        await harness.model.settle()
        XCTAssertEqual(harness.model.step, .trackers)
        XCTAssertTrue(harness.router.destinations.isEmpty)

        harness.model.finishTrackerStep()
        await harness.model.settle()
        XCTAssertFalse(harness.model.isActive)
        XCTAssertEqual(harness.router.destinations, [.source("kavita")])
    }

    func testSettingsClosingWithoutPendingConsentStaysOnTheInstalledStep() async {
        let harness = Harness()
        await harness.install("kavita")

        harness.model.setUpInstalledPlugin()
        harness.model.sheetDismissed()
        harness.model.sheetDidFinishDismissing()
        await harness.model.settle()

        XCTAssertNil(harness.model.sheet)
        XCTAssertEqual(harness.model.step, .installed)
        XCTAssertTrue(harness.model.isActive)
    }

    func testLanguageSheetOpensAndClosesWithoutLeavingTheFlow() {
        let harness = Harness()

        harness.model.presentLanguage()
        XCTAssertEqual(harness.model.sheet, .language)
        harness.model.presentRestore()
        XCTAssertEqual(harness.model.sheet, .language)
        harness.model.sheetDismissed()

        XCTAssertNil(harness.model.sheet)
        XCTAssertTrue(harness.model.isActive)
    }
}

// MARK: - Harness and fakes

@MainActor
private final class Harness {
    let state: FakeOnboardingState
    let repositories = FakeOnboardingRepositories()
    let plugins = FakeOnboardingPlugins()
    let connectivity = FakeOnboardingConnectivity()
    let probe = FakeServerAccessProbe()
    let backup = FakeRestoreService()
    let router = FakeOnboardingRouter()
    let model: OnboardingFlowModel
    let index: RepoIndex

    init(
        persisted: OnboardingPersistedState = .notStarted,
        packages: [RepoPackage] = [
            makePackage("komga", name: "Komga"),
            makePackage("kavita", name: "Kavita")
        ]
    ) {
        state = FakeOnboardingState(initial: persisted)
        index = RepoIndex(
            repoName: "AtiinLabs",
            repoUrl: RepoManager.defaultRepositoryURL,
            description: "",
            packages: packages
        )
        repositories.index = .success(index)
        model = OnboardingFlowModel(
            dependencies: PreparedOnboardingDependencies(
                state: state,
                repositories: repositories,
                plugins: plugins,
                connectivity: connectivity,
                serverAccess: probe
            ),
            restoreService: backup,
            router: router
        )
    }

    /// Continue from the Welcome step (or resume) and wait for the plugin list.
    func reachChoose() async {
        model.continueFromWelcome()
        model.loadPluginsIfNeeded()
        await model.settle()
    }

    func install(_ packageID: String) async {
        await reachChoose()
        model.select(packageID: packageID)
        model.installSelected()
        await model.settle()
    }
}

private func makePackage(
    _ id: String,
    name: String,
    archived: Bool = false,
    summary: String? = nil
) -> RepoPackage {
    RepoPackage(
        id: id,
        name: name,
        version: "1.0",
        minAppVersion: "1.0",
        downloadUrl: "\(id).ito",
        iconUrl: nil,
        sha256: "fixture",
        pluginType: "manga",
        archived: archived,
        archivedReason: nil,
        archivedDate: nil,
        summary: summary
    )
}

private func makeInstalled(_ id: String) -> InstalledPlugin {
    InstalledPlugin(
        url: URL(fileURLWithPath: "/plugins/\(id).ito"),
        info: PluginInfo(id: id, name: id, version: "1.0", minAppVersion: "1.0", type: .manga, kinds: nil),
        iconData: nil,
        binary: makeRunnableBinary()
    )
}

private nonisolated final class FakeOnboardingState: OnboardingStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    private let initial: OnboardingPersistedState
    private var states: [OnboardingPersistedState] = []

    init(initial: OnboardingPersistedState) {
        self.initial = initial
    }

    var recorded: [OnboardingPersistedState] {
        lock.withLock { states }
    }

    func currentState() -> OnboardingPersistedState { initial }

    func record(_ state: OnboardingPersistedState) async throws {
        lock.withLock { states.append(state) }
    }
}

@MainActor
private final class FakeOnboardingRepositories: OnboardingRepositoryManaging {
    enum InstallBehavior {
        case succeed
        case fail(Error)
        /// Waits until finished; a cancel request ends it with `CancellationError`.
        case suspend
        /// Waits until finished; a cancel request is recorded and otherwise ignored.
        case suspendIgnoringCancel
    }

    struct InstallRequest: Equatable {
        let packageID: String
        let repositoryURL: String
    }

    let repositories: [Repository] = []
    var repositoriesPublisher: AnyPublisher<[Repository], Never> { Just([]).eraseToAnyPublisher() }
    var index: Result<RepoIndex, Error> = .failure(URLError(.badURL))
    var refusals: [String: PluginIncompatibility] = [:]
    var installBehavior: InstallBehavior = .succeed
    private(set) var loadedURLs: [String] = []
    private(set) var installRequests: [InstallRequest] = []
    private(set) var cancelledPackageIDs: [String] = []
    private var continuation: CheckedContinuation<Void, Error>?
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var hasStarted = false
    private var ignoresCancel = false

    func loadIndex(forRepository url: String) async throws -> RepoIndex {
        loadedURLs.append(url)
        return try index.get()
    }

    func installPackage(_ package: RepoPackage, repositoryURL: String) async throws {
        installRequests.append(InstallRequest(packageID: package.id, repositoryURL: repositoryURL))
        switch installBehavior {
        case .succeed:
            return
        case .fail(let error):
            throw error
        case .suspend, .suspendIgnoringCancel:
            if case .suspendIgnoringCancel = installBehavior { ignoresCancel = true }
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                hasStarted = true
                startWaiter?.resume()
                startWaiter = nil
            }
        }
    }

    func cancelPackageInstallation(packageID: String) {
        cancelledPackageIDs.append(packageID)
        guard !ignoresCancel, let continuation else { return }
        self.continuation = nil
        continuation.resume(throwing: CancellationError())
    }

    func compatibilityRefusal(for package: RepoPackage) -> PluginIncompatibility? {
        refusals[package.id]
    }

    func waitForInstallStart() async {
        if hasStarted { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func finishSuspendedInstall() {
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
private final class FakeOnboardingPlugins: BrowsePluginManaging {
    let supportedABI = ItoRunner.supportedABIVersions
    private let subject = CurrentValueSubject<[String: InstalledPlugin], Never>([:])

    var installedPlugins: [String: InstalledPlugin] { subject.value }
    var installedPluginsPublisher: AnyPublisher<[String: InstalledPlugin], Never> { subject.eraseToAnyPublisher() }

    func publish(_ plugins: [InstalledPlugin]) {
        subject.value = Dictionary(uniqueKeysWithValues: plugins.map { ($0.id, $0) })
    }

    func withPluginDirectoryLease<Value>(_ operation: (PluginDirectoryLease) async throws -> Value) async throws -> Value {
        try await operation(PluginDirectoryLease())
    }

    func reloadInstalledPluginsLocked(_ lease: PluginDirectoryLease) async {}
    func holdCompletionDelivery(for pluginID: String) async throws {}
    func purgeCompletionDelivery(for pluginID: String) async {}
    func revokeTrust(for pluginID: String) throws {}
    func removeSecrets(for pluginID: String) {}
}

@MainActor
private final class FakeOnboardingConnectivity: ConnectivityServing {
    private let subject = CurrentValueSubject<Bool, Never>(false)

    var isOffline: Bool { subject.value }
    var isOfflinePublisher: AnyPublisher<Bool, Never> { subject.removeDuplicates().eraseToAnyPublisher() }

    func setOffline(_ offline: Bool) {
        subject.value = offline
    }
}

@MainActor
private final class FakeServerAccessProbe: OnboardingServerAccessProbing {
    var pendingPluginIDs: Set<String> = []

    func needsServerAccessReview(pluginID: String) -> Bool {
        pendingPluginIDs.contains(pluginID)
    }
}

@MainActor
private final class FakeOnboardingRouter: OnboardingDestinationRouting {
    enum Destination: Equatable {
        case library
        case source(String)
    }

    private(set) var destinations: [Destination] = []

    func showLibrary() { destinations.append(.library) }
    func showSource(pluginID: String) { destinations.append(.source(pluginID)) }
}

@MainActor
private final class FakeRestoreService: BackupSettingsServing {
    private let subject = CurrentValueSubject<BackupSettingsManagerSnapshot, Never>(
        BackupSettingsManagerSnapshot(
            isExporting: false,
            isRestoring: false,
            lastRestoreReport: nil,
            committedRefreshPendingOperationId: nil
        )
    )

    var backupSettingsSnapshot: BackupSettingsManagerSnapshot { subject.value }
    var backupSettingsSnapshotPublisher: AnyPublisher<BackupSettingsManagerSnapshot, Never> {
        subject.eraseToAnyPublisher()
    }
    let lastExportReport: BackupExportReport? = nil

    func publish(report: BackupRestoreReport?) {
        subject.value = BackupSettingsManagerSnapshot(
            isExporting: false,
            isRestoring: false,
            lastRestoreReport: report,
            committedRefreshPendingOperationId: nil
        )
    }

    func publish(committedRefreshOperationID: String) {
        subject.value = BackupSettingsManagerSnapshot(
            isExporting: false,
            isRestoring: false,
            lastRestoreReport: nil,
            committedRefreshPendingOperationId: committedRefreshOperationID
        )
    }

    func createBackupFile() async throws -> URL { throw URLError(.unsupportedURL) }
    func analyzeMerge(from url: URL) async throws -> [MergeConflict] { throw URLError(.unsupportedURL) }
    func restoreBackup(
        from url: URL,
        mode: BackupRestoreMode,
        resolvedConflicts: [String: ConflictResolution]
    ) async throws -> BackupRestoreReport {
        throw URLError(.unsupportedURL)
    }
    func retryCommittedRefresh() async throws {}
    func acknowledgeRestoreReport() async throws -> Bool { true }
}
