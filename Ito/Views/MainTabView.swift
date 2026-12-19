import SwiftUI

struct MainTabView: View {
    let appScope: AppScope
    let language: AppLanguageController

    var body: some View {
        MainTabContentView(
            appScope: appScope,
            router: appScope.router,
            messageCenter: appScope.messageCenter,
            language: language
        )
        .environment(\.sourceCoverRequests, appScope.viewFactory.sourceCoverRequests)
        .modifier(PluginActionPresentationAttachment(presenter: appScope.dependencies.platform?.actionPresenter))
    }
}

/// Attaches the runtime's single action presenter once, above every tab's navigation, and above first-run onboarding.
struct PluginActionPresentationAttachment: ViewModifier {
    let presenter: PluginActionNativePresenter?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let presenter {
            content.pluginActionPresentationRoot(presenter: presenter)
        } else {
            content
        }
    }
}

private struct MainTabContentView: View {
    let appScope: AppScope
    @ObservedObject var router: AppRouter
    @ObservedObject var messageCenter: AppMessageCenter
    /// Only told when the person changes tabs; the tabs themselves are rebuilt from above on a language change.
    let language: AppLanguageController

    var body: some View {
        ZStack {
            TabView(selection: $router.selectedTab) {
                appScope.viewFactory.makeLibraryView()
                    .tabItem {
                        Label("Library", systemImage: "books.vertical")
                    }
                    .tag(AppRootTab.library)

                appScope.viewFactory.makeBrowseView()
                    .tabItem {
                        Label("Browse", systemImage: "globe")
                    }
                    .tag(AppRootTab.browse)

                appScope.viewFactory.makeDiscoverView()
                    .tabItem {
                        Label("Discover", systemImage: "sparkles")
                    }
                    .tag(AppRootTab.discover)

                appScope.viewFactory.makeSearchView()
                    .tabItem {
                        Label("Search", systemImage: "magnifyingglass")
                    }
                    .tag(AppRootTab.search)

                appScope.viewFactory.makeSettingsView()
                    .tabItem {
                        Label("Settings", systemImage: "gearshape")
                    }
                    .tag(AppRootTab.settings)
            }

            VStack {
                Spacer()
                SnackBarOverlay(
                    messageCenter: messageCenter,
                    categoryHistoryViewFactory: appScope.viewFactory.categoryHistoryViewFactory
                )
            }

            #if DEBUG
            if UITestLaunchConfiguration.current.repositoryDeepLinkEnabled {
                VStack {
                    Button("Redeliver Repository Deep Link") {
                        UITestLaunchFixtureCoordinator.shared
                            .redeliverRepositoryDeepLink(using: router)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("redeliver-repository-deep-link")
                    Spacer()
                }
                .padding(.top, 8)
            }
            #endif
        }
        .onChange(of: router.selectedTab) { _ in
            // A language chosen in Settings applies when the person leaves it, so Settings isn't rebuilt under them.
            language.flushPendingRefresh()
        }
    }
}

struct MainTabView_Previews: PreviewProvider {
    static var previews: some View {
        Text("MainTabView requires a prepared runtime")
    }
}
