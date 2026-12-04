import Foundation
import ito_runner

/// How the host describes a v3 request, the way a browser would. The host adds only what the plugin left out:
/// the plugin's own headers always win. The user agent stays host-controlled and no client hints are emitted.
nonisolated struct RequestProfile: Equatable, Sendable {
    let kind: FetchKindV3
    /// The page the request is made from; validated to lie inside the source's site by the transport.
    let initiator: URL?
    let referrerPolicy: ReferrerPolicyV3

    /// Nil for the default profile (no kind, no initiator, browser-default referrer): such a request is sent
    /// exactly as the plugin built it.
    init?(policy: RequestPolicyV3, initiator: URL?) {
        guard policy.fetchKind != .none || initiator != nil || policy.referrerPolicy != .browserDefault else { return nil }
        self.kind = policy.fetchKind
        self.initiator = initiator
        self.referrerPolicy = policy.referrerPolicy
    }

    /// `headers` with the profile's headers added where the plugin sent none (names compare case-insensitively).
    func applying(to headers: [String: String], method: String, target: URL) -> [String: String] {
        var result = headers
        let present = Set(headers.keys.map { $0.lowercased() })
        func add(_ name: String, _ value: String?) {
            guard let value, !present.contains(name.lowercased()) else { return }
            result[name] = value
        }

        switch kind {
        case .none:
            break
        case .document:
            add("Accept", "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8")
            add("Sec-Fetch-Dest", "document")
            add("Sec-Fetch-Mode", "navigate")
            add("Sec-Fetch-Site", fetchSite(of: target))
            // A navigation with no page behind it is the reader's own.
            add("Sec-Fetch-User", initiator == nil ? "?1" : nil)
        case .script:
            add("Accept", "*/*")
            add("Sec-Fetch-Dest", "script")
            add("Sec-Fetch-Mode", "no-cors")
            add("Sec-Fetch-Site", fetchSite(of: target))
        case .xhr:
            add("Accept", "*/*")
            add("Sec-Fetch-Dest", "empty")
            add("Sec-Fetch-Mode", "cors")
            add("Sec-Fetch-Site", fetchSite(of: target))
        case .image:
            add("Accept", "image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8")
            add("Sec-Fetch-Dest", "image")
            add("Sec-Fetch-Mode", "no-cors")
            add("Sec-Fetch-Site", fetchSite(of: target))
        }
        add("Origin", origin(method: method, target: target))
        add("Referer", referer(for: target))
        return result
    }

    /// Recomputes what depends on the hop's target after a redirect: `Referer` and `Sec-Fetch-Site`.
    /// Headers the plugin sent itself are left alone.
    func refresh(_ request: inout URLRequest, target: URL, pluginHeaderNames: Set<String>) {
        if !pluginHeaderNames.contains("referer") {
            request.setValue(referer(for: target), forHTTPHeaderField: "Referer")
        }
        if kind != .none, !pluginHeaderNames.contains("sec-fetch-site") {
            request.setValue(fetchSite(of: target), forHTTPHeaderField: "Sec-Fetch-Site")
        }
    }

    // MARK: Derived values

    /// `none` for a navigation without a page, otherwise how the target relates to the initiator. A request
    /// without an initiator that is not a navigation is the source's own.
    private func fetchSite(of target: URL) -> String {
        guard let initiator else { return kind == .document ? "none" : "same-origin" }
        if Self.origin(of: initiator) == Self.origin(of: target) { return "same-origin" }
        return Self.sameSite(initiator, target) ? "same-site" : "cross-site"
    }

    /// `Origin` for every method but GET and HEAD, and for a cross-origin xhr.
    private func origin(method: String, target: URL) -> String? {
        let source = initiator ?? target
        let unsafe = !["GET", "HEAD"].contains(method.uppercased())
        let crossOriginXHR = kind == .xhr && Self.origin(of: source) != Self.origin(of: target)
        guard unsafe || crossOriginXHR else { return nil }
        return Self.origin(of: source)
    }

    /// `Referer` per the referrer policy: never across an https to http downgrade, never with a fragment or
    /// user information.
    private func referer(for target: URL) -> String? {
        guard let initiator, referrerPolicy != .noReferrer,
              !(initiator.scheme?.lowercased() == "https" && target.scheme?.lowercased() == "http"),
              let origin = Self.origin(of: initiator) else { return nil }
        let sameOrigin = origin == Self.origin(of: target)
        guard referrerPolicy == .browserDefault, sameOrigin else { return origin + "/" }
        guard var components = URLComponents(url: initiator, resolvingAgainstBaseURL: false) else { return nil }
        components.fragment = nil
        components.user = nil
        components.password = nil
        return components.string
    }

    /// `scheme://host[:port]`, lowercase, the scheme's default port omitted. Nil without a scheme or host.
    static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        guard let port = url.port, port != defaultPort else { return "\(scheme)://\(host)" }
        return "\(scheme)://\(host):\(port)"
    }

    /// Whether two URLs share a scheme and a registrable domain. Without a public-suffix list the registrable
    /// domain is the last two labels, or the last three under a country code's generic second level
    /// (`example.co.uk`).
    private static func sameSite(_ lhs: URL, _ rhs: URL) -> Bool {
        guard lhs.scheme?.lowercased() == rhs.scheme?.lowercased(),
              let left = lhs.host?.lowercased(), let right = rhs.host?.lowercased() else { return false }
        return registrableDomain(left) == registrableDomain(right)
    }

    private static let genericSecondLevels: Set<String> = ["co", "com", "org", "net", "gov", "edu", "ac"]

    private static func registrableDomain(_ host: String) -> String {
        let labels = host.split(separator: ".")
        guard labels.count > 2 else { return host }
        let keep = (labels[labels.count - 1].count == 2 && genericSecondLevels.contains(String(labels[labels.count - 2]))) ? 3 : 2
        return labels.suffix(keep).joined(separator: ".")
    }
}
