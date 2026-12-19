import Foundation

/// Whether a freshly set-up source should be offered the Connect to Server step.
@MainActor
protocol OnboardingServerAccessProbing {
    /// True when the plugin offers server access and a valid server address is saved that the person has not
    /// yet consented to. False when it offers none, when no address is saved, and when consent already stands.
    func needsServerAccessReview(pluginID: String) -> Bool
}

extension PluginPlatformServices: OnboardingServerAccessProbing {
    func needsServerAccessReview(pluginID: String) -> Bool {
        guard offers(pluginID: pluginID).serverAccess else { return false }
        // `pendingConsent` yields a request only when an address resolves and consent is not yet held.
        return (try? siteAuthority.pendingConsent(pluginID: pluginID)) != nil
    }
}

/// Where no plugin platform is composed (tests, previews): nothing to review.
@MainActor
struct UnavailableServerAccessProbe: OnboardingServerAccessProbing {
    func needsServerAccessReview(pluginID: String) -> Bool {
        false
    }
}
