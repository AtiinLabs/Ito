import Combine
import Foundation

/// A source the user can sign in to: its website, which must be an http(s) address with a host.
/// Sources without one offer no sign-in. `binding` is the consented server the sign-in belongs to;
/// it is nil for sources without a user-consented server.
nonisolated struct PluginSignInTarget: Identifiable, Equatable, Sendable {
    let pluginID: String
    let pluginName: String
    let siteURL: URL
    let binding: PluginOriginBinding?

    var id: String { pluginID }

    init?(pluginID: String, pluginName: String, siteURL: String?) {
        guard let siteURL, let url = URL(string: siteURL) else { return nil }
        self.init(pluginID: pluginID, pluginName: pluginName, url: url, binding: nil)
    }

    init?(pluginID: String, pluginName: String, url: URL, binding: PluginOriginBinding?) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        self.pluginID = pluginID
        self.pluginName = pluginName
        self.siteURL = url
        self.binding = binding
    }

    /// Whether a cookie set while signing in belongs to this source's site: the site's host, a
    /// subdomain of it, or a parent domain of it that is not a public suffix (as `www.` sites set).
    /// A bare top-level domain such as `.com`, a registry suffix such as `.co.uk` and a shared-hosting
    /// suffix such as `github.io` never belong to a site.
    func owns(cookieDomain: String) -> Bool {
        SiteCookieDomains.owns(cookieDomain: cookieDomain, siteHost: siteURL.host)
    }
}

/// Keeps the cookies a sign-in left for one source and reloads that source.
@MainActor
final class PluginSignInViewModel: ObservableObject {
    static var saveFailureMessage: String { String(localized: "The sign-in couldn't be saved. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale) }

    let target: PluginSignInTarget
    @Published private(set) var errorMessage: String?

    private let cookieJar: PluginCookieJar
    private let evictRunner: @MainActor (String) -> Void
    private let authority: PluginSiteAuthority?
    private let writerEpoch: PluginCookieJar.WriterEpoch
    private var isRetired = false

    var isCurrentDraft: Bool { !isRetired && cookieJar.isCurrent(writerEpoch) }

    func retire() { isRetired = true }

    /// `authority` completes the sign-in for a target bound to a consented server.
    init(
        target: PluginSignInTarget,
        cookieJar: PluginCookieJar,
        evictRunner: @escaping @MainActor (String) -> Void,
        authority: PluginSiteAuthority? = nil
    ) {
        self.target = target
        self.cookieJar = cookieJar
        self.writerEpoch = cookieJar.captureWriterEpoch(pluginID: target.pluginID)
        self.evictRunner = evictRunner
        self.authority = authority
    }

    /// The source's stored cookies, so the sign-in page opens with the current session.
    func existingCookies() -> [HTTPCookie] {
        guard isCurrentDraft else { return [] }
        return cookieJar.cookies(pluginID: target.pluginID, for: target.siteURL)
    }

    /// Saves the site's cookies from the sign-in page. A consented target checks its binding, saves the cookies,
    /// then records the explicit login against that binding. If recording fails before the account rotated, the
    /// cookies just saved are removed again, so none stay committed under an unrotated account. Returns false,
    /// with `errorMessage` set, when a step fails; the sheet then stays open.
    func finish(with cookies: [HTTPCookie]) async -> Bool {
        guard isCurrentDraft else { return fail() }
        let siteCookies = cookies.filter { target.owns(cookieDomain: $0.domain) }
        do {
            if let binding = target.binding {
                guard let authority else { return fail() }
                try authority.checkBinding(binding)
                guard try cookieJar.store(siteCookies, ifCurrent: writerEpoch) else { return fail() }
                do {
                    try await authority.explicitLoginCompleted(expected: binding)
                } catch {
                    // A rotated account moved the writer epoch, so this removes only when nothing rotated.
                    _ = try? cookieJar.remove(Set(siteCookies.map(CookieIdentity.init)), ifCurrent: writerEpoch)
                    throw error
                }
            } else {
                guard try cookieJar.store(siteCookies, ifCurrent: writerEpoch) else { return fail() }
            }
        } catch {
            return fail()
        }
        errorMessage = nil
        isRetired = true
        evictRunner(target.pluginID)
        return true
    }

    private func fail() -> Bool {
        errorMessage = Self.saveFailureMessage
        return false
    }
}
