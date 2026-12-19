import SwiftUI

/// Connects `PlayerSettingsView` to live values and owns pushes to the provider, language, auto-find and appearance screens.
struct PlayerSettingsScreen: View {
    @StateObject private var viewModel: PlayerSettingsViewModel
    private let keys: any SubtitleProviderKeyStoring
    private let credentials: any OpenSubtitlesCredentialStoring
    private let openSubtitlesVerifier: any OpenSubtitlesSignInVerifying

    init(
        settingsStore: AppSettingsStore,
        keys: any SubtitleProviderKeyStoring,
        cache: (any SubtitleCacheStoring)?,
        credentials: any OpenSubtitlesCredentialStoring,
        openSubtitlesVerifier: any OpenSubtitlesSignInVerifying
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
    }

    @State private var route: Route?

    enum Route: Hashable {
        case jimaku
        case openSubtitles
        case subdl
        case languages
        case autoFind
        case appearance
    }

    var body: some View {
        PlayerSettingsView(
            providers: providerRows,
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
            useQuotaAutomatically: Binding(
                get: { viewModel.useQuotaAutomatically },
                set: { viewModel.setUseQuotaAutomatically($0) }
            ),
            autoplayNextEpisode: Binding(
                get: { viewModel.autoplayNextEpisode },
                set: { viewModel.setAutoplayNextEpisode($0) }
            ),
            onOpenProvider: { provider in route = Self.accountRoute(for: provider) },
            onSetProviderEnabled: { viewModel.setProviderEnabled($0, $1) },
            onEditLanguages: { route = .languages },
            onEditAutoFind: { route = .autoFind },
            onOpenAppearance: { route = .appearance },
            onClearCache: { Task { await viewModel.clearCache() } }
        )
        .background(pushLink)
        .task { await viewModel.refresh() }
        .onChange(of: route) { newRoute in
            // Account screens can save or remove keys; re-read status when returning to this list.
            if newRoute == nil {
                Task { await viewModel.refresh() }
            }
        }
        .alert(
            String(localized: "Subtitles", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Title of the alert shown when a Player setting fails"),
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

    private var providerRows: [SubtitleProviderSettingsRow] {
        viewModel.visibleProviders.map { provider in
            SubtitleProviderSettingsRow(
                provider: provider,
                status: viewModel.providerStatus(for: provider),
                isEnabled: viewModel.isProviderEnabled(provider),
                hasAccount: Self.accountRoute(for: provider) != nil
            )
        }
    }

    /// The account screen for a provider, or nil when the provider has no key or sign-in to manage.
    private static func accountRoute(for provider: SubtitleProviderID) -> Route? {
        switch provider {
        case .jimaku:
            return .jimaku
        case .subdl:
            return .subdl
        case .opensubtitles:
            return .openSubtitles
        case .openSubtitlesStremio:
            return nil
        }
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
        case .appearance:
            VideoSubtitleAppearanceView(
                appearance: Binding(
                    get: { viewModel.appearance },
                    set: { viewModel.setAppearance($0) }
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
