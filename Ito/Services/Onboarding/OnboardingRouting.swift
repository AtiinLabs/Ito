import Foundation

/// Where first-run onboarding sends the person when it finishes.
@MainActor
protocol OnboardingDestinationRouting: AnyObject {
    /// Skip, an empty plugin list and a finished restore end on the Library tab.
    func showLibrary()
    /// Start Using Ito and the end of the server-access step open the installed source in Browse.
    func showSource(pluginID: String)
}

extension AppRouter: OnboardingDestinationRouting {
    func showLibrary() {
        selectedTab = .library
    }

    func showSource(pluginID: String) {
        panes.browse.select(.source(pluginID: pluginID))
        selectedTab = .browse
    }
}
