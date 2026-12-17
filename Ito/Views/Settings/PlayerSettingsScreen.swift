import SwiftUI

/// Connects `PlayerSettingsView` to live values and owns pushes to the provider, language and auto-find screens.
struct PlayerSettingsScreen: View {
    @StateObject private var viewModel: PlayerSettingsViewModel
    private let keys: any SubtitleProviderKeyStoring
    private let credentials: any OpenSubtitlesCredentialStoring
    private let openSubtitlesVerifier: any OpenSubtitlesSignInVerifying
    private let onOpenAppearance: () -> Void

    init(
        settingsStore: AppSettingsStore,
        keys: any SubtitleProviderKeyStoring,
        cache: (any SubtitleCacheStoring)?,
        credentials: any OpenSubtitlesCredentialStoring,
        openSubtitlesVerifier: any OpenSubtitlesSignInVerifying,
        onOpenAppearance: @escaping () -> Void
    ) {
        _viewModel = StateObject(wrappedValue: PlayerSettingsViewModel(
            settingsStore: settingsStore,
            keys: keys,
            cache: cache,
            credentials: credentials
        ))
        self.keys = keys
        self.credentials = credentials
        self.openSubtitlesVerifier = openSubtitlesVerifier
        self.onOpenAppearance = onOpenAppearance
    }

    @State private var route: Route?

    enum Route: Hashable {
        case jimaku
        case openSubtitles
        case subdl
        case languages
        case autoFind
    }

    var body: some View {
        PlayerSettingsView(
            jimakuConnected: viewModel.jimakuConnected,
            subdlConnected: viewModel.subdlConnected,
            openSubtitlesSummary: viewModel.openSubtitlesSummary,
            preferredLanguagesSummary: viewModel.languagesSummary,
            autoFindSummary: viewModel.autoFindSummary,
            cacheSummary: viewModel.cacheSummary,
            allowTitleMatching: Binding(
                get: { viewModel.allowTitleMatching },
                set: { viewModel.setAllowTitleMatching($0) }
            ),
            preferHearingImpaired: Binding(
                get: { viewModel.preferHearingImpaired },
                set: { viewModel.setPreferHearingImpaired($0) }
            ),
            onOpenJimaku: { route = .jimaku },
            onOpenOpenSubtitles: { route = .openSubtitles },
            onOpenSubDL: { route = .subdl },
            onEditLanguages: { route = .languages },
            onEditAutoFind: { route = .autoFind },
            onOpenAppearance: onOpenAppearance,
            onClearCache: { Task { await viewModel.clearCache() } }
        )
        .background(pushLink)
        .task { await viewModel.refresh() }
        .alert(
            String(localized: "Subtitles", comment: "Title of the alert shown when a Player setting fails"),
            isPresented: failurePresented,
            actions: {
                Button(role: .cancel) {
                    viewModel.dismissFailure()
                } label: {
                    Text("OK", comment: "Dismiss button for a Player settings error alert")
                }
            },
            message: {
                Text(viewModel.failureMessage ?? "")
            }
        )
    }

    private var pushLink: some View {
        NavigationLink(destination: pushedDestination, isActive: routePresented) {
            EmptyView()
        }
        .hidden()
    }

    @ViewBuilder
    private var pushedDestination: some View {
        switch route {
        case .jimaku:
            SubtitleProviderAccountView(provider: .jimaku, keys: keys)
        case .openSubtitles:
            OpenSubtitlesAccountView(credentials: credentials, verifier: openSubtitlesVerifier)
        case .subdl:
            SubtitleProviderAccountView(provider: .subdl, keys: keys)
        case .languages:
            SubtitleLanguagePicker(
                languages: Binding(
                    get: { viewModel.languages },
                    set: { viewModel.setLanguages($0) }
                )
            )
        case .autoFind:
            SubtitleAutoFindModeView(
                mode: Binding(
                    get: { viewModel.autoFindMode },
                    set: { viewModel.setAutoFindMode($0) }
                )
            )
        case nil:
            EmptyView()
        }
    }

    private var routePresented: Binding<Bool> {
        Binding(
            get: { route != nil },
            set: { if !$0 { route = nil } }
        )
    }

    private var failurePresented: Binding<Bool> {
        Binding(
            get: { viewModel.failureMessage != nil },
            set: { if !$0 { viewModel.dismissFailure() } }
        )
    }
}
