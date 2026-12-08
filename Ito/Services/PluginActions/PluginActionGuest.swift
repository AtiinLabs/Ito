import Foundation
import ito_runner

/// The one fresh guest an action export runs in. This is the seam between the action service's
/// lease/settlement logic and the WASM runner, so the former can be exercised without a plugin binary.
nonisolated protocol PluginActionGuest: Sendable {
    func features() async -> PluginFeatures
    func offeredActions(_ query: ActionsQuery) async throws -> ActionsResponse?
    func runAction(_ request: ActionRequest) async throws -> ActionResult?
    /// Call before publishing any result and before every native step.
    func checkCurrent() throws
    func retire()
    /// True once any guest request left through the transport.
    var didDispatchRequest: Bool { get }
    /// True once a request that could change the server left; a read never makes an outcome unknown.
    var didDispatchMutation: Bool { get }
    var transportSettlement: PluginTransportSettlement { get }
}

nonisolated protocol PluginActionGuestProviding: Sendable {
    func makeGuest(binding: PluginOriginBinding, operation: PluginNetworkOperation,
                   validateDispatch: @escaping @Sendable () throws -> Void) async throws -> any PluginActionGuest
}

nonisolated struct PluginOperationActionGuest: PluginActionGuest {
    let sandbox: PluginOperationSandbox

    func features() async -> PluginFeatures { await sandbox.runner.getFeatures() }

    func offeredActions(_ query: ActionsQuery) async throws -> ActionsResponse? {
        try await sandbox.runner.getActions(query, context: sandbox.context())
    }

    func runAction(_ request: ActionRequest) async throws -> ActionResult? {
        try await sandbox.runner.runAction(request, context: sandbox.context())
    }

    func checkCurrent() throws { try sandbox.checkCurrent() }
    func retire() { sandbox.retire() }
    var didDispatchRequest: Bool { sandbox.didDispatchRequest }
    var didDispatchMutation: Bool { sandbox.didDispatchMutation }
    var transportSettlement: PluginTransportSettlement { sandbox.transportSettlement }
}

nonisolated extension PluginOperationSandboxFactory: PluginActionGuestProviding {
    func makeGuest(binding: PluginOriginBinding, operation: PluginNetworkOperation,
                   validateDispatch: @escaping @Sendable () throws -> Void) async throws -> any PluginActionGuest {
        PluginOperationActionGuest(sandbox: try await makeSandbox(binding: binding, operation: operation,
                                                                  validateDispatch: validateDispatch))
    }
}
