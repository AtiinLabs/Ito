import Combine
import Foundation

/// The subset of `PluginSiteAuthority` the consent screen may call. Every mutation is revalidated by the authority.
nonisolated protocol PluginOriginConsentManaging: AnyObject, Sendable {
    func connectionStatus(pluginID: String) throws -> PluginOriginConnectionStatus
    func pendingConsent(pluginID: String) throws -> PluginOriginConsentRequest?
    func consentedBinding(pluginID: String) throws -> PluginOriginBinding
    func previousServerBase(pluginID: String) throws -> (base: PluginServerBase, hostChanged: Bool)?
    func grant(_ request: PluginOriginConsentRequest, acknowledgeInsecureHTTP: Bool) async throws
    func revoke(expected: PluginOriginBinding) async throws
}

extension PluginSiteAuthority: PluginOriginConsentManaging {}

@MainActor
final class PluginOriginConsentViewModel: ObservableObject {
    enum State: Equatable {
        case loading
        /// Consent is required for the exact binding in the request. The status says why (new, revoked, or changed).
        case review(PluginOriginConsentRequest, PluginOriginConnectionStatus)
        /// Consent already holds for the current binding.
        case connected(PluginOriginBinding)
        case connecting
        case revoking
        case failed(PluginOriginConsentFailure)
    }

    @Published private(set) var state: State = .loading
    /// Previous server, present only after an identity change. Drives the Review Server Change sheet.
    @Published private(set) var previous: (base: PluginServerBase, hostChanged: Bool)?
    /// Required before Connect is enabled for an `http` base. Never inferred from the URL.
    @Published var acknowledgesInsecureHTTP = false

    let pluginID: String
    private let authority: PluginOriginConsentManaging
    /// Advances on every load or action so a stale completion cannot publish over a newer state.
    private var generation = 0

    init(pluginID: String, authority: PluginOriginConsentManaging) {
        self.pluginID = pluginID
        self.authority = authority
    }

    var canConnect: Bool {
        guard case .review(let request, _) = state else { return false }
        return !request.requiresInsecureAcknowledgment || acknowledgesInsecureHTTP
    }

    /// Recomputes state from the authority. Pending requests are re-read, never reused from an older load.
    func load() {
        generation += 1
        do {
            let status = try authority.connectionStatus(pluginID: pluginID)
            previous = try authority.previousServerBase(pluginID: pluginID)
            switch status {
            case .consented:
                state = .connected(try authority.consentedBinding(pluginID: pluginID))
            case .pendingConsent, .neverConnected, .revoked, .identityChanged:
                guard let request = try authority.pendingConsent(pluginID: pluginID) else {
                    state = .connected(try authority.consentedBinding(pluginID: pluginID))
                    return
                }
                state = .review(request, status)
            }
        } catch {
            state = .failed(PluginOriginConsentFailure(error))
        }
    }

    func connect() async {
        guard case .review(let request, _) = state, canConnect else { return }
        generation += 1
        let token = generation
        state = .connecting
        do {
            try await authority.grant(request, acknowledgeInsecureHTTP: acknowledgesInsecureHTTP)
            guard token == generation else { return }
            load()
        } catch {
            guard token == generation else { return }
            // A stale binding means the server or account changed under review. Reload instead of retrying the old request.
            state = .failed(PluginOriginConsentFailure(error))
            if (error as? PluginOriginError) == .staleBinding { load() }
        }
    }

    /// Dismisses the review without granting anything.
    func notNow() {
        generation += 1
        acknowledgesInsecureHTTP = false
        state = .failed(.dismissed)
    }

    func revoke() async {
        generation += 1
        let token = generation
        do {
            let binding = try authority.consentedBinding(pluginID: pluginID)
            state = .revoking
            try await authority.revoke(expected: binding)
            guard token == generation else { return }
            load()
        } catch {
            guard token == generation else { return }
            state = .failed(PluginOriginConsentFailure(error))
        }
    }
}

enum PluginOriginConsentFailure: Equatable {
    case dismissed
    /// Server access is off for this plugin. The user reviews and connects again.
    case consentRequired
    /// The server or account changed while the screen was open. Nothing was approved.
    case staleBinding
    case insecureTransport
    case cleanupPending
    case invalidDeclaration
    case invalidURL
    case unknown

    init(_ error: Error) {
        switch error as? PluginOriginError {
        case .consentRequired: self = .consentRequired
        case .staleBinding: self = .staleBinding
        case .insecureTransport: self = .insecureTransport
        case .cleanupPending: self = .cleanupPending
        case .invalidDeclaration: self = .invalidDeclaration
        case .invalidURL: self = .invalidURL
        default: self = .unknown
        }
    }
}
