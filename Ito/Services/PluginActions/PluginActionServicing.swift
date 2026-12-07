import Foundation
import ito_runner

/// UI consumers display plugin data, then let the service freshly offer/confirm/execute it.
/// Native forms are the required presenter, not caller-synthesized confirmation or default values.
@MainActor protocol PluginActionServicing: AnyObject {
    func offeredActions(pluginID: String, query: ActionsQuery) async throws -> [ActionDescriptor]
    func invoke(pluginID: String, query: ActionsQuery, actionID: String,
                entry: PluginDeliveryContext?) async throws -> ActionResult
    /// Fences first, then cancels and drains presentations/transports. Never claims server rollback.
    func retire(pluginID: String) async
    func cancelAll() async
    /// Person-attested release of the server-wide barrier an asynchronous (`Started`) or unconfirmed action left
    /// uncertain, after the person checked the server. It does not say the request finished and never undoes it.
    /// Throws `PluginActionFailure.scopeChanged` when the server or account changed; no-op without a barrier.
    func acknowledgeUnknownOutcome(pluginID: String) async throws
}
