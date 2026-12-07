import Foundation
import Testing
import ito_runner
@testable import Ito

@MainActor
struct PluginOriginConsentViewModelTests {
    private let pluginID = "plugin.suwayomi"
    private let secureBase = PluginServerBase(scheme: "https", host: "manga.example", effectivePort: 443, path: "/server-a")
    private let plainBase = PluginServerBase(scheme: "http", host: "192.168.1.20", effectivePort: 4567, path: "")
    /// Fixed so bindings built in different places compare equal; the default is a fresh UUID per value.
    private let generation = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!

    private func binding(_ base: PluginServerBase, revision: String? = "rev-1") -> PluginOriginBinding {
        PluginOriginBinding(
            pluginID: pluginID,
            scope: PluginServerScope(serverScopeId: "scope-1", serverIdentity: base.identity, accountGeneration: "acct-1", epoch: "epoch-1"),
            base: base,
            consentRevision: revision,
            declarationGeneration: generation
        )
    }

    private func request(_ base: PluginServerBase, revision: String? = "rev-1") -> PluginOriginConsentRequest {
        PluginOriginConsentRequest(binding: binding(base, revision: revision), label: "Suwayomi", accountLabel: "reader@home", uses: [.sync, .pages])
    }

    @Test func plainHTTPCannotConnectUntilTheUserAcknowledgesIt() async {
        let authority = FakeOriginAuthority(pending: request(plainBase), status: .pendingConsent)
        let model = PluginOriginConsentViewModel(pluginID: pluginID, authority: authority)
        model.load()

        #expect(model.canConnect == false)
        await model.connect()
        #expect(authority.grantCalls.isEmpty)

        model.acknowledgesInsecureHTTP = true
        #expect(model.canConnect)
    }

    @Test func connectGrantsTheReviewedRequestAndShowsTheConsentedBinding() async {
        let reviewed = request(secureBase)
        let authority = FakeOriginAuthority(pending: reviewed, status: .pendingConsent)
        let model = PluginOriginConsentViewModel(pluginID: pluginID, authority: authority)
        model.load()

        await model.connect()

        #expect(authority.grantCalls.map(\.request) == [reviewed])
        #expect(model.state == .connected(binding(secureBase)))
    }

    @Test func staleConnectReloadsAndNeverPublishesTheOldRequest() async {
        let reviewed = request(secureBase, revision: "rev-1")
        let replacement = request(PluginServerBase(scheme: "https", host: "manga.example", effectivePort: 443, path: "/server-b"), revision: "rev-2")
        let authority = FakeOriginAuthority(pending: reviewed, status: .pendingConsent)
        authority.grantError = PluginOriginError.staleBinding
        // The server changed while the screen was open: the authority now reports the replacement as pending.
        authority.onGrantFailure = { $0.pending = replacement }
        let model = PluginOriginConsentViewModel(pluginID: pluginID, authority: authority)
        model.load()

        await model.connect()

        #expect(authority.grantCalls.count == 1)
        #expect(authority.consented == nil)
        #expect(model.state == .review(replacement, .pendingConsent))
    }

    @Test func notNowGrantsNothingAndClearsTheInsecureAcknowledgment() async {
        let authority = FakeOriginAuthority(pending: request(plainBase), status: .pendingConsent)
        let model = PluginOriginConsentViewModel(pluginID: pluginID, authority: authority)
        model.load()
        model.acknowledgesInsecureHTTP = true

        model.notNow()

        #expect(model.acknowledgesInsecureHTTP == false)
        #expect(model.state == .failed(.dismissed))
        #expect(authority.grantCalls.isEmpty)
    }

    @Test func revokeUsesTheConsentedBindingAndReturnsToReview() async {
        let authority = FakeOriginAuthority(pending: nil, status: .consented, consented: binding(secureBase))
        let model = PluginOriginConsentViewModel(pluginID: pluginID, authority: authority)
        model.load()
        #expect(model.state == .connected(binding(secureBase)))

        await model.revoke()

        #expect(authority.revokeCalls == [binding(secureBase)])
        #expect(authority.status == .revoked)
        #expect(model.state == .review(authority.pending!, .revoked))
    }

    @Test func identityChangeExposesThePreviousServerForReview() {
        let changed = request(PluginServerBase(scheme: "https", host: "manga.example", effectivePort: 443, path: "/server-b"))
        let authority = FakeOriginAuthority(
            pending: changed,
            status: .identityChanged(previous: secureBase),
            previous: (base: secureBase, hostChanged: false)
        )
        let model = PluginOriginConsentViewModel(pluginID: pluginID, authority: authority)
        model.load()

        #expect(model.state == .review(changed, .identityChanged(previous: secureBase)))
        #expect(model.previous?.base == secureBase)
        #expect(model.previous?.hostChanged == false)
    }
}

/// In-memory authority that mirrors the real consent rules: grants and revokes move the binding, and failures leave state as the authority reports it.
private final class FakeOriginAuthority: PluginOriginConsentManaging, @unchecked Sendable {
    var pending: PluginOriginConsentRequest?
    var status: PluginOriginConnectionStatus
    var consented: PluginOriginBinding?
    var previous: (base: PluginServerBase, hostChanged: Bool)?
    var grantError: Error?
    var onGrantFailure: ((FakeOriginAuthority) -> Void)?
    private(set) var grantCalls: [(request: PluginOriginConsentRequest, acknowledgeInsecureHTTP: Bool)] = []
    private(set) var revokeCalls: [PluginOriginBinding] = []

    init(
        pending: PluginOriginConsentRequest?,
        status: PluginOriginConnectionStatus,
        consented: PluginOriginBinding? = nil,
        previous: (base: PluginServerBase, hostChanged: Bool)? = nil
    ) {
        self.pending = pending
        self.status = status
        self.consented = consented
        self.previous = previous
    }

    func connectionStatus(pluginID: String) throws -> PluginOriginConnectionStatus { status }

    func pendingConsent(pluginID: String) throws -> PluginOriginConsentRequest? { pending }

    func consentedBinding(pluginID: String) throws -> PluginOriginBinding {
        guard let consented else { throw PluginOriginError.consentRequired }
        return consented
    }

    func previousServerBase(pluginID: String) throws -> (base: PluginServerBase, hostChanged: Bool)? { previous }

    func grant(_ request: PluginOriginConsentRequest, acknowledgeInsecureHTTP: Bool) async throws {
        grantCalls.append((request, acknowledgeInsecureHTTP))
        if let grantError {
            onGrantFailure?(self)
            throw grantError
        }
        consented = request.binding
        pending = nil
        status = .consented
    }

    func revoke(expected: PluginOriginBinding) async throws {
        revokeCalls.append(expected)
        guard consented == expected else { throw PluginOriginError.staleBinding }
        consented = nil
        status = .revoked
        pending = PluginOriginConsentRequest(binding: expected, label: "Suwayomi", accountLabel: "reader@home", uses: [.sync, .pages])
    }
}
