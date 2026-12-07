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
    /// Only explicit terminal server evidence tied to this lease may reopen unknown work.
    func reconcileUnknown(lease: PluginDeliveryLease, terminalEvidence: PluginTransportSettlement) async throws
}
