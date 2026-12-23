import BackgroundTasks
import OSLog
import SwiftUI

@main
@MainActor
struct ItoApp: App {
    @StateObject private var bootstrap = DurableStateBootstrap.shared
    @StateObject private var language = AppLanguageController.shared
    @Environment(\.scenePhase) private var scenePhase

    private static let refreshTaskIdentifier = "moe.itoapp.ito.refresh"

    init() {
        // Applies the chosen language before anything else runs, including a background refresh launch that never
        // builds a scene; its notifications read app text too.
        _ = AppLanguageController.shared
        // The handler is MainActor-isolated in this target, so iOS must call it on the main queue;
        // with no queue it runs on a background one and fails the runtime isolation check.
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshTaskIdentifier, using: .main) { task in
            guard let refreshTask = task as? BGAppRefreshTask else { return }
            Self.handleAppRefresh(task: refreshTask)
        }
    }

    var body: some Scene {
        WindowGroup {
            BootstrapGateView(bootstrap: bootstrap, language: language)
                .environment(\.locale, language.locale)
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .background:
                bootstrap.setCompletionForeground(false)
                Task { await Self.scheduleAppRefresh(bootstrap: bootstrap) }
            case .active:
                bootstrap.setCompletionForeground(true)
                // Notifications may have been allowed in iOS Settings since the last check.
                Task { await bootstrap.notificationManager?.checkStatus() }
            default:
                break
            }
        }
    }

    private static func scheduleAppRefresh(bootstrap: DurableStateBootstrap) async {
        guard await bootstrap.prepare() else { return }
        do {
            guard let settingsStore = bootstrap.settingsStore else { return }
            guard settingsStore.backgroundUpdatesEnabled else {
                // Drop a check queued before the user turned updates off.
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: refreshTaskIdentifier)
                return
            }

            let request = BGAppRefreshTaskRequest(identifier: refreshTaskIdentifier)
            request.earliestBeginDate = Date(
                timeIntervalSinceNow: TimeInterval(settingsStore.updateInterval.rawValue * 3_600)
            )
            try BGTaskScheduler.shared.submit(request)
        } catch {
            AppLogger.general.error("Failed to schedule app refresh: \(error)")
        }
    }

    private static func handleAppRefresh(task: BGAppRefreshTask) {
        let completion = BackgroundTaskCompletion(task: task)
        let taskWrapper = Task { @MainActor in
            let bootstrap = DurableStateBootstrap.shared
            guard await bootstrap.prepare() else {
                completion.finish(success: false)
                return
            }

            // A request queued before the user turned updates off can still fire once.
            guard bootstrap.settingsStore?.backgroundUpdatesEnabled == true else {
                completion.finish(success: true)
                return
            }
            await scheduleAppRefresh(bootstrap: bootstrap)
            guard let updateManager = bootstrap.updateManager else {
                completion.finish(success: false)
                return
            }
            let updatedItems = await updateManager.checkForUpdatesInBackground()
            if !updatedItems.isEmpty, let notificationManager = bootstrap.notificationManager {
                await notificationManager.dispatchUpdateSummary(updatedItems: updatedItems)
            }
            completion.finish(success: true)
        }

        // iOS expects the task to finish right away once it expires; a check still in a plugin
        // call cannot be waited for. Work saved so far stays saved. `@Sendable` keeps this handler
        // off the main actor, since iOS may call it on any queue.
        task.expirationHandler = { @Sendable in
            taskWrapper.cancel()
            completion.finish(success: false)
        }
    }
}

/// Reports a background task's end to iOS exactly once, whichever path ends it first.
private nonisolated final class BackgroundTaskCompletion: @unchecked Sendable {
    private let task: BGTask
    private let once = OnceFlag()

    init(task: BGTask) {
        self.task = task
    }

    func finish(success: Bool) {
        guard once.claim() else { return }
        task.setTaskCompleted(success: success)
    }
}

@MainActor
private struct BootstrapGateView: View {
    @ObservedObject var bootstrap: DurableStateBootstrap
    let language: AppLanguageController

    var body: some View {
        switch bootstrap.state {
        case .idle, .preparing:
            ProgressView("Preparing your library…")
                .task { _ = await bootstrap.prepare() }
        case .awaitingRestoreAcknowledgment(let report):
            BackupRestoreReportView(report: report) {
                Task { _ = await bootstrap.acknowledgeRestoreReport() }
            }
            .interactiveDismissDisabled()
        case .restoreCommittedRefreshPending:
            VStack(spacing: 16) {
                Image(systemName: "arrow.clockwise.circle")
                    .font(.largeTitle)
                Text("Restore committed; refresh pending")
                    .font(.headline)
                Text("Your restored data is saved. Refresh must finish before the app can continue.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Retry") {
                    Task { _ = await bootstrap.retry() }
                }
                .itoProminentButtonStyle()
            }
            .padding()
        case .ready:
            if bootstrap.hasCompleteRuntimeDependencies,
               let settingsStore = bootstrap.settingsStore,
               let trackerManager = bootstrap.trackerManager,
               let libraryManager = bootstrap.libraryManager,
               let backupManager = bootstrap.backupManager,
               let appScope = bootstrap.appScope {
                DurableApplicationView(
                    settingsStore: settingsStore,
                    trackerManager: trackerManager,
                    libraryManager: libraryManager,
                    backupManager: backupManager,
                    appScope: appScope,
                    language: language
                )
            } else {
                BootstrapFailureView(
                    title: String(localized: "Couldn’t start the app", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                    message: String(localized: "Required runtime services are unavailable. Retry to prepare them again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
                ) {
                    Task { _ = await bootstrap.retryRuntimeInvariantFailure() }
                }
            }
        case .failed(let message):
            BootstrapFailureView(
                title: String(localized: "Couldn’t prepare your library", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                message: message
            ) {
                Task { _ = await bootstrap.retry() }
            }
        }
    }
}

private struct BootstrapFailureView: View {
    let title: String
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "arrow.clockwise.circle")
                .font(.largeTitle)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Retry", action: retry)
                .itoProminentButtonStyle()
        }
        .padding()
    }
}

@MainActor
private struct DurableApplicationView: View {
    @ObservedObject var settingsStore: AppSettingsStore
    let libraryManager: LibraryManager
    let backupManager: BackupManager
    let appScope: AppScope
    private let trackerCredentialLifecycle: TrackerCredentialLifecycle
    @ObservedObject private var onboarding: OnboardingFlowModel
    @ObservedObject private var language: AppLanguageController
    @Environment(\.scenePhase) private var scenePhase
#if DEBUG
    @State private var videoUITestURL: URL?
    @State private var didPrepareUITestFixtures = false
#endif

    init(
        settingsStore: AppSettingsStore,
        trackerManager: TrackerManager,
        libraryManager: LibraryManager,
        backupManager: BackupManager,
        appScope: AppScope,
        language: AppLanguageController
    ) {
        self.settingsStore = settingsStore
        self.libraryManager = libraryManager
        self.backupManager = backupManager
        self.appScope = appScope
        _language = ObservedObject(wrappedValue: language)
        // The one flow every window of this app mirrors.
        _onboarding = ObservedObject(wrappedValue: appScope.rootModels.onboardingModel)
        trackerCredentialLifecycle = TrackerCredentialLifecycle(manager: trackerManager)
    }

    @ViewBuilder
    private var applicationContent: some View {
#if DEBUG
        if UITestLaunchConfiguration.current.videoPlayerEnabled {
            if let videoUITestURL {
                VideoPlayerUITestFixture.playerView(url: videoUITestURL)
            } else {
                Color.black
            }
        } else {
            MainTabView(appScope: appScope, language: language)
        }
#else
        MainTabView(appScope: appScope, language: language)
#endif
    }

    var body: some View {
        Group {
            if onboarding.isActive {
                OnboardingRootView(model: onboarding, appScope: appScope, language: language)
            } else {
                applicationContent
                    .id(language.contentRevision)
            }
        }
            .background(DisplayLogProbe(name: "app").ignoresSafeArea())
            .preferredColorScheme(settingsStore.appTheme.colorScheme)
            .onOpenURL { url in
                appScope.router.handleRepositoryDeepLink(url)
            }
            .task {
#if DEBUG
                if UITestLaunchConfiguration.current.videoPlayerEnabled {
                    videoUITestURL = try? VideoPlayerUITestFixture.prepare()
                    return
                }
#endif
                await trackerCredentialLifecycle.appDidLaunch()
#if DEBUG
                if !didPrepareUITestFixtures {
                    didPrepareUITestFixtures = true
                    await UITestLaunchFixtureCoordinator.shared.prepareIfNeeded(
                        appScope: appScope,
                        backupManager: backupManager,
                        libraryManager: libraryManager
                    )
                }
#endif
            }
            .onChange(of: scenePhase) { phase in
                guard phase == .active else { return }
                Task { await trackerCredentialLifecycle.appDidBecomeActive() }
            }
    }
}
