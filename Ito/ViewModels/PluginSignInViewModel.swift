import Combine
import Foundation

/// A source the user can sign in to: its website from the manifest, which must be an http(s)
/// address with a host. Sources without one offer no sign-in.
nonisolated struct PluginSignInTarget: Identifiable, Equatable, Sendable {
    let pluginID: String
    let pluginName: String
    let siteURL: URL

    var id: String { pluginID }

    init?(pluginID: String, pluginName: String, siteURL: String?) {
        guard let siteURL,
              let url = URL(string: siteURL),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        self.pluginID = pluginID
        self.pluginName = pluginName
        self.siteURL = url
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
    static var saveFailureMessage: String { String(localized: "The sign-in couldn't be saved. Try again.") }

    let target: PluginSignInTarget
    @Published private(set) var errorMessage: String?

    private let cookieJar: PluginCookieJar
    private let evictRunner: @MainActor (String) -> Void
    private let writerEpoch: PluginCookieJar.WriterEpoch
    private var isRetired = false

    var isCurrentDraft: Bool { !isRetired && cookieJar.isCurrent(writerEpoch) }

    func retire() { isRetired = true }

    init(target: PluginSignInTarget, cookieJar: PluginCookieJar, evictRunner: @escaping @MainActor (String) -> Void) {
        self.target = target
        self.cookieJar = cookieJar
        self.writerEpoch = cookieJar.captureWriterEpoch(pluginID: target.pluginID)
        self.evictRunner = evictRunner
    }

    /// The source's stored cookies, so the sign-in page opens with the current session.
    func existingCookies() -> [HTTPCookie] {
        guard isCurrentDraft else { return [] }
        return cookieJar.cookies(pluginID: target.pluginID, for: target.siteURL)
    }

    /// Saves the site's cookies from the sign-in page. Returns false, with `errorMessage` set, when
    /// they couldn't be saved; the sheet then stays open.
    func finish(with cookies: [HTTPCookie]) -> Bool {
        guard isCurrentDraft else {
            errorMessage = Self.saveFailureMessage
            return false
        }
        let siteCookies = cookies.filter { target.owns(cookieDomain: $0.domain) }
        do {
            guard try cookieJar.store(siteCookies, ifCurrent: writerEpoch) else {
                errorMessage = Self.saveFailureMessage
                return false
            }
        } catch {
            errorMessage = Self.saveFailureMessage
            return false
        }
        errorMessage = nil
        isRetired = true
        evictRunner(target.pluginID)
        return true
    }
}
