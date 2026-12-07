import Foundation
import ito_runner

/// The outcome of one push call. `response == nil && failure == nil` means the export is absent
/// (explicit Unsupported). `transport` is evidence about the request, never inferred from cancellation.
nonisolated struct PluginSyncPushResult: Sendable {
    let response: SyncPushResponse?
    let failure: (any Error)?
    let transport: PluginTransportSettlement
}

/// How the sync services reach a plugin. `permit` is checked synchronously before every guest
/// network request (a shared-lease or binding fence). The production conformer runs each call in a
/// fresh sandbox from `PluginOperationSandboxFactory`; tests substitute a spy.
nonisolated protocol PluginSyncTransport: Sendable {
    func info(binding: PluginOriginBinding) async throws -> SyncInfo?
    func categories(binding: PluginOriginBinding) async throws -> [RemoteCategory]?
    func push(_ request: SyncPushRequest, binding: PluginOriginBinding,
              permit: @escaping @Sendable () throws -> Void) async -> PluginSyncPushResult
    func pull(_ request: SyncPullRequest, binding: PluginOriginBinding,
              purpose: NetworkOperationContext.Purpose,
              permit: @escaping @Sendable () throws -> Void) async throws -> SyncPullResponse?
}

nonisolated final class PluginSyncRunnerTransport: PluginSyncTransport {
    private let factory: PluginOperationSandboxFactory

    init(factory: PluginOperationSandboxFactory) { self.factory = factory }

    func info(binding: PluginOriginBinding) async throws -> SyncInfo? {
        let sandbox = try await sandbox(binding, .sourceSetup, permit: {})
        defer { sandbox.retire() }
        return try await sandbox.runner.getSyncInfo(context: sandbox.context())
    }

    func categories(binding: PluginOriginBinding) async throws -> [RemoteCategory]? {
        let sandbox = try await sandbox(binding, .manualCatalogRefresh, permit: {})
        defer { sandbox.retire() }
        let response = try await sandbox.runner.getSyncCategories(context: sandbox.context())
        try sandbox.checkCurrent()
        return response?.categories
    }

    func push(_ request: SyncPushRequest, binding: PluginOriginBinding,
              permit: @escaping @Sendable () throws -> Void) async -> PluginSyncPushResult {
        let sandbox: PluginOperationSandbox
        do {
            sandbox = try await self.sandbox(binding, .trackerWrite, permit: permit)
        } catch {
            // No sandbox, so no request could have been sent.
            return .init(response: nil, failure: error, transport: .definitive)
        }
        defer { sandbox.retire() }
        do {
            let response = try await sandbox.runner.syncPush(request, context: sandbox.context())
            return .init(response: response, failure: nil, transport: sandbox.transportSettlement)
        } catch {
            let evidence: PluginTransportSettlement = PluginDeliveryOutcomeMapper.isUnknownMutation(error)
                ? .unknown : sandbox.transportSettlement
            return .init(response: nil, failure: error, transport: evidence)
        }
    }

    func pull(_ request: SyncPullRequest, binding: PluginOriginBinding,
              purpose: NetworkOperationContext.Purpose,
              permit: @escaping @Sendable () throws -> Void) async throws -> SyncPullResponse? {
        let sandbox = try await sandbox(binding, purpose, permit: permit)
        defer { sandbox.retire() }
        let response = try await sandbox.runner.syncPull(request, context: sandbox.context())
        // A response is publishable only while the captured binding is still current.
        try sandbox.checkCurrent()
        return response
    }

    private func sandbox(_ binding: PluginOriginBinding, _ purpose: NetworkOperationContext.Purpose,
                         permit: @escaping @Sendable () throws -> Void) async throws -> PluginOperationSandbox {
        try await factory.makeSandbox(
            binding: binding,
            operation: PluginNetworkOperation(purpose: purpose, operationID: UUID()),
            validateDispatch: permit
        )
    }
}
