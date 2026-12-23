import Combine
import Foundation
import OSLog
import ito_runner

/// The state machine of first-run onboarding: Welcome, Choose a Plugin, Installed.
///
/// One instance serves the whole app, so every window mirrors the same flow. It owns the work it starts (loading the
/// plugin list, installing, recording the persisted state), so a view that is rebuilt, for instance by a language
/// change, never cancels that work. Views call its synchronous methods and render its published state.
@MainActor
final class OnboardingFlowModel: ObservableObject {
    enum Step: Equatable {
        case welcome
        case choose
        case installed
        /// Connect a tracker. Every way out of the plugin step comes here before setup finishes.
        case trackers
    }

    /// What the Choose a Plugin list shows.
    enum ChooseState: Equatable {
        case loading
        case loaded
        /// The list could not be fetched and the device reports no network path.
        case offline
        /// The list could not be fetched, or could not be read, with a network path available.
        case loadFailed
        /// The list loaded but nothing in it can be chosen or is already installed.
        case empty
    }

    enum InstallPhase: Equatable {
        case idle
        case installing(packageID: String)
        /// `cause` is a localized sentence for known errors and nil for unknown ones.
        case failed(packageID: String, cause: String?)
    }

    enum Sheet: Identifiable, Equatable {
        case language
        case restore
        case settings(pluginID: String)
        case consent(pluginID: String)

        var id: String {
            switch self {
            case .language: "language"
            case .restore: "restore"
            case .settings(let pluginID): "settings-\(pluginID)"
            case .consent(let pluginID): "consent-\(pluginID)"
            }
        }
    }

    /// What the primary button of the Choose step shows and does.
    enum ChoosePrimary: Equatable {
        /// "Install", disabled: nothing chosen yet, the list is loading, or it could not be loaded.
        case chooseDisabled
        case install(name: String)
        case installing(name: String)
        case tryAgain(name: String)
        /// An already installed row is chosen: go on to the Installed step.
        case continueWithInstalled(name: String)
        /// No plugin can be chosen: finish setup without one.
        case finish
    }

    /// The line under the primary button.
    enum ChooseFootnote: Equatable {
        case source
        case chooseOrSkip
        case cancelStopsDownload
        case anotherOrSkip
        case skipAndAddLater
        case finishWithoutPlugin
    }

    struct Row: Identifiable, Equatable {
        enum Availability: Equatable {
            case available
            case installed
            /// Dimmed and not selectable: "Needs a newer version of Ito".
            case incompatible
        }

        let package: RepoPackage
        let availability: Availability

        var id: String { package.id }
        var isSelectable: Bool { availability != .incompatible }

        /// The index's summary verbatim, else the translated kind label, else the raw plugin type.
        var subtitle: String {
            if let summary = package.summary { return summary }
            if let kind = package.supportedKinds.first { return kind.localizedKindTitle }
            return package.pluginType.capitalized
        }
    }

    private enum Destination {
        case library
        case source(pluginID: String)
    }

    /// The default AtiinLabs repository; the only one onboarding ever reads.
    static let repositoryURL = RepoManager.defaultRepositoryURL

    @Published private(set) var isActive: Bool
    @Published private(set) var step: Step
    @Published private(set) var chooseState: ChooseState = .loading
    @Published private(set) var selectedPackageID: String?
    @Published private(set) var installPhase: InstallPhase = .idle
    /// The plugin the Installed step is about.
    @Published private(set) var installedPackage: RepoPackage?
    @Published private(set) var sheet: Sheet?
    @Published private var packages: [RepoPackage] = []
    @Published private var installedPlugins: [String: InstalledPlugin]

    /// Spoken-feedback lines for the views to post as VoiceOver announcements.
    let announcements = PassthroughSubject<String, Never>()

    private let state: any OnboardingStateStoring
    private let repositories: any OnboardingRepositoryManaging
    private let plugins: any BrowsePluginManaging
    private let connectivity: any ConnectivityServing
    private let serverAccess: any OnboardingServerAccessProbing
    private let router: any OnboardingDestinationRouting

    private var hasRequestedLoad = false
    private var cancelRequested = false
    private var isFinishing = false
    private var restoreCommitted = false
    private var sawRestoreReport = false
    private var queuedSheet: Sheet?
    /// Where setup lands once the tracker step is done: the installed plugin's source, or the Library.
    private var finalDestination: Destination = .library
    private var offlineWatch: AnyCancellable?
    private var subscriptions: Set<AnyCancellable> = []
    private var tasks: [UUID: Task<Void, Never>] = [:]

    init(
        dependencies: PreparedOnboardingDependencies,
        restoreService: any BackupSettingsServing,
        router: any OnboardingDestinationRouting
    ) {
        state = dependencies.state
        repositories = dependencies.repositories
        plugins = dependencies.plugins
        connectivity = dependencies.connectivity
        serverAccess = dependencies.serverAccess
        self.router = router
        installedPlugins = dependencies.plugins.installedPlugins

        let persisted = dependencies.state.currentState()
        isActive = persisted != .completed
        switch persisted {
        case .choosing: step = .choose
        case .trackers: step = .trackers
        case .notStarted, .completed: step = .welcome
        }
        guard isActive else { return }

        plugins.installedPluginsPublisher
            .sink { @MainActor [weak self] installed in
                self?.installedPlugins = installed
            }
            .store(in: &subscriptions)
        restoreService.backupSettingsSnapshotPublisher
            .sink { @MainActor [weak self] snapshot in
                self?.handleRestoreSnapshot(snapshot)
            }
            .store(in: &subscriptions)
    }

    // MARK: - Derived state

    var rows: [Row] {
        packages.compactMap { package in
            let status = PackageInstallStatus.resolve(
                for: package,
                feedRefusal: repositories.compatibilityRefusal(for: package),
                installed: installedPlugins[package.id],
                supported: plugins.supportedABI
            )
            switch status {
            case .archived:
                return nil
            case .notInstalled, .updateAvailable, .sourceUpdateRequired, .repairUnverified:
                return Row(package: package, availability: .available)
            case .installed:
                return Row(package: package, availability: .installed)
            case .requiresNewerApp, .olderVersionAvailable, .unavailableForThisIto, .noCompatibleUpdate:
                return Row(package: package, availability: .incompatible)
            }
        }
    }

    var selectedRow: Row? {
        guard let selectedPackageID else { return nil }
        return rows.first { $0.id == selectedPackageID }
    }

    var isInstalling: Bool {
        if case .installing = installPhase { return true }
        return false
    }

    /// The failure shown under the row it belongs to.
    var failure: (packageID: String, name: String, cause: String?)? {
        guard case .failed(let packageID, let cause) = installPhase,
              let row = rows.first(where: { $0.id == packageID }) else { return nil }
        return (packageID, row.package.name, cause)
    }

    var canGoBack: Bool {
        step == .choose && !isInstalling
    }

    var choosePrimary: ChoosePrimary {
        switch chooseState {
        case .loading:
            return .chooseDisabled
        case .offline, .loadFailed:
            // Try Again sits in the message; the primary button stays a disabled "Install".
            return .chooseDisabled
        case .empty:
            return .finish
        case .loaded:
            guard let row = selectedRow else { return .chooseDisabled }
            let name = row.package.name
            switch installPhase {
            case .installing(let packageID) where packageID == row.id:
                return .installing(name: name)
            case .failed(let packageID, _) where packageID == row.id:
                return .tryAgain(name: name)
            default:
                return row.availability == .installed
                    ? .continueWithInstalled(name: name)
                    : .install(name: name)
            }
        }
    }

    var chooseFootnote: ChooseFootnote {
        switch chooseState {
        case .loading, .offline, .loadFailed:
            return .skipAndAddLater
        case .empty:
            return .finishWithoutPlugin
        case .loaded:
            switch choosePrimary {
            case .chooseDisabled: return .chooseOrSkip
            case .installing: return .cancelStopsDownload
            case .tryAgain: return .anotherOrSkip
            default: return .source
            }
        }
    }

    // MARK: - Welcome

    /// Continue on the Welcome step. Also the way the wide layout, which has no Continue step, starts choosing.
    func continueFromWelcome() {
        guard step == .welcome else { return }
        step = .choose
        spawn { [weak self] in await self?.record(.choosing) }
        loadPluginsIfNeeded()
    }

    func goBack() {
        guard canGoBack else { return }
        step = .welcome
    }

    // MARK: - Choose

    /// Fetches the plugin list the first time the Choose step is shown.
    func loadPluginsIfNeeded() {
        guard !hasRequestedLoad else { return }
        hasRequestedLoad = true
        startLoading()
    }

    /// Try Again after the list could not be loaded.
    func reloadPlugins() {
        guard step == .choose, !isInstalling, chooseState != .loading else { return }
        startLoading()
    }

    func select(packageID: String) {
        guard !isInstalling, chooseState == .loaded,
              let row = rows.first(where: { $0.id == packageID }), row.isSelectable else { return }
        selectedPackageID = selectedPackageID == packageID ? nil : packageID
        if case .failed(let failedID, _) = installPhase, failedID != selectedPackageID {
            installPhase = .idle
        }
    }

    /// The primary button of the Choose step.
    func performChoosePrimary() {
        switch choosePrimary {
        case .install, .tryAgain:
            installSelected()
        case .continueWithInstalled:
            continueWithInstalledSelection()
        case .finish:
            finishWithoutPlugin()
        case .chooseDisabled, .installing:
            break
        }
    }

    func installSelected() {
        guard !isInstalling, chooseState == .loaded,
              let row = selectedRow, row.availability == .available else { return }
        installPhase = .installing(packageID: row.id)
        cancelRequested = false
        spawn { [weak self] in await self?.runInstall(row.package) }
    }

    /// Cancel while installing: stops the install, keeps the selection.
    func cancelInstall() {
        guard case .installing(let packageID) = installPhase else { return }
        cancelRequested = true
        repositories.cancelPackageInstallation(packageID: packageID)
    }

    func continueWithInstalledSelection() {
        guard step == .choose, !isInstalling, let row = selectedRow, row.availability == .installed else { return }
        installedPackage = row.package
        step = .installed
    }

    /// Skip on the Choose step: go on to the tracker step without a plugin.
    func skip() {
        guard step == .choose, !isInstalling else { return }
        goToTrackers(then: .library)
    }

    /// Continue on an empty plugin list: go on without a plugin.
    func finishWithoutPlugin() {
        guard step == .choose, chooseState == .empty else { return }
        goToTrackers(then: .library)
    }

    // MARK: - Installed

    /// Set Up <Name>: the plugin's own settings sheet.
    func setUpInstalledPlugin() {
        guard step == .installed, sheet == nil, let package = installedPackage else { return }
        sheet = .settings(pluginID: package.id)
    }

    /// Start Using Ito: go on to the tracker step, then open the new source in Browse.
    func startUsingIto() {
        guard step == .installed, let package = installedPackage else { return }
        goToTrackers(then: .source(pluginID: package.id))
    }

    // MARK: - Trackers

    /// Continue or Skip on the tracker step: setup is done.
    func finishTrackerStep() {
        guard step == .trackers else { return }
        finish(finalDestination)
    }

    private func goToTrackers(then destination: Destination) {
        guard isActive, step != .trackers, !isFinishing else { return }
        finalDestination = destination
        step = .trackers
        spawn { [weak self] in await self?.record(.trackers) }
    }

    // MARK: - Sheets

    func presentLanguage() {
        guard sheet == nil else { return }
        sheet = .language
    }

    func presentRestore() {
        guard sheet == nil, !isInstalling else { return }
        sheet = .restore
    }

    /// The presented sheet went away, by its own button or by a swipe. Decides what follows it.
    func sheetDismissed() {
        guard let dismissed = sheet else { return }
        sheet = nil
        switch dismissed {
        case .language:
            break
        case .restore:
            if restoreCommitted { finish(.library) }
        case .settings(let pluginID):
            if serverAccess.needsServerAccessReview(pluginID: pluginID) {
                queuedSheet = .consent(pluginID: pluginID)
            }
        case .consent(let pluginID):
            // Connect and Not Now both move on to the tracker step, then to the source.
            goToTrackers(then: .source(pluginID: pluginID))
        }
    }

    /// The system finished dismissing a sheet: now the next queued one can be presented.
    func sheetDidFinishDismissing() {
        guard sheet == nil, let next = queuedSheet else { return }
        queuedSheet = nil
        sheet = next
    }

    // MARK: - Test support

    /// Waits for every task the model started itself. Tests call it instead of sleeping.
    func settle() async {
        while let task = tasks.values.first {
            await task.value
        }
    }

    // MARK: - Work

    private func spawn(_ operation: @escaping @MainActor () async -> Void) {
        let id = UUID()
        tasks[id] = Task { @MainActor [weak self] in
            await operation()
            self?.tasks[id] = nil
        }
    }

    private func startLoading() {
        chooseState = .loading
        offlineWatch = nil
        announcements.send(String(
            localized: "Loading plugins",
            bundle: AppLocalization.bundle,
            locale: AppLocalization.locale,
            comment: "VoiceOver announcement while the first-run plugin list is loading."
        ))
        spawn { [weak self] in await self?.loadPlugins() }
    }

    private func loadPlugins() async {
        do {
            let index = try await repositories.loadIndex(forRepository: Self.repositoryURL)
            packages = index.packages
            let hasChoice = rows.contains { $0.availability != .incompatible }
            chooseState = hasChoice ? .loaded : .empty
            if let selectedPackageID, !rows.contains(where: { $0.id == selectedPackageID }) {
                self.selectedPackageID = nil
            }
        } catch {
            if connectivity.isOffline {
                chooseState = .offline
                watchForConnectivity()
            } else {
                chooseState = .loadFailed
            }
        }
    }

    /// Retries once when the network path comes back while the Offline state is showing.
    private func watchForConnectivity() {
        offlineWatch = connectivity.isOfflinePublisher
            .sink { @MainActor [weak self] isOffline in
                guard let self, !isOffline, self.chooseState == .offline else { return }
                self.offlineWatch = nil
                self.reloadPlugins()
            }
    }

    private func runInstall(_ package: RepoPackage) async {
        do {
            // Cancel may arrive before this model-owned task has entered the repository.
            if cancelRequested { throw CancellationError() }
            try await repositories.installPackage(package, repositoryURL: Self.repositoryURL)
            // An install that finished despite a cancel request is installed: the truth wins.
            installPhase = .idle
            installedPackage = package
            if step == .choose { step = .installed }
        } catch {
            switch OnboardingInstallFailure.outcome(for: error, cancelRequested: cancelRequested) {
            case .cancelled:
                installPhase = .idle
            case .failed(let cause):
                installPhase = .failed(packageID: package.id, cause: cause)
                announcements.send(Self.failureAnnouncement(name: package.name))
            }
        }
        cancelRequested = false
    }

    /// Only the headline is announced; moving VoiceOver focus to the failure line reads the cause with it.
    private static func failureAnnouncement(name: String) -> String {
        String(
            localized: "Couldn’t install \(name).",
            bundle: AppLocalization.bundle,
            locale: AppLocalization.locale,
            comment: "Shown and announced when a plugin could not be installed during first-run setup. The placeholder is the plugin's name."
        )
    }

    private func record(_ persisted: OnboardingPersistedState) async {
        do {
            try await state.record(persisted)
        } catch {
            AppLogger.database.error("Onboarding progress could not be saved")
        }
    }

    private func finish(_ destination: Destination) {
        guard isActive, !isFinishing else { return }
        isFinishing = true
        spawn { [weak self] in
            guard let self else { return }
            await self.record(.completed)
            switch destination {
            case .library:
                self.router.showLibrary()
            case .source(let pluginID):
                self.router.showSource(pluginID: pluginID)
            }
            self.sheet = nil
            self.queuedSheet = nil
            self.offlineWatch = nil
            self.subscriptions.removeAll()
            self.isActive = false
        }
    }

    // MARK: - Restore

    private func handleRestoreSnapshot(_ snapshot: BackupSettingsManagerSnapshot) {
        guard isActive else { return }
        let committed = snapshot.lastRestoreReport != nil || snapshot.committedRefreshPendingOperationId != nil
        if committed {
            if !restoreCommitted {
                // Durable at once: a restored library never shows first-run setup again, even if the app is killed
                // before the report is acknowledged.
                restoreCommitted = true
                spawn { [weak self] in await self?.record(.completed) }
            }
            if snapshot.lastRestoreReport != nil { sawRestoreReport = true }
        } else if restoreCommitted, sawRestoreReport {
            // The report was acknowledged.
            finish(.library)
        }
    }
}
