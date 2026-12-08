import Foundation
import ito_runner

/// Holds no runner or transport. Each export uses the shared operation sandbox, not a browsing runner.
@MainActor final class PluginManagementSandboxLoader: PluginManagementLoading {
    private let factory: PluginOperationSandboxFactory
    private let authority: PluginSiteAuthority
    private let binaryFeatures: @MainActor @Sendable (String) -> PluginFeatures

    init(factory: PluginOperationSandboxFactory, authority: PluginSiteAuthority,
         binaryFeatures: @escaping @MainActor @Sendable (String) -> PluginFeatures) {
        self.factory = factory
        self.authority = authority
        self.binaryFeatures = binaryFeatures
    }

    func capture(pluginID: String) throws -> PluginOriginBinding {
        guard binaryFeatures(pluginID).contains(.pages) else {
            throw PluginManagementFailure.unsupported
        }
        do { return try authority.captureBinding(pluginID: pluginID, use: .pages) } catch {
            throw PluginManagementFailure.authorizationRequired
        }
    }

    func check(_ binding: PluginOriginBinding) throws {
        guard (try? capture(pluginID: binding.pluginID)) == binding else { throw PluginManagementFailure.staleBinding }
    }

    func index(binding: PluginOriginBinding) async throws -> ManagementIndex? {
        try await run(binding: binding) { runner, context in
            try await runner.getManagementIndex(context: context)
        }
    }

    func page(_ request: PageRequest, binding: PluginOriginBinding) async throws -> ManagementPage? {
        try await run(binding: binding) { runner, context in
            try await runner.getPage(request, context: context)
        }
    }

    private func run<Value: Sendable>(
        binding: PluginOriginBinding,
        operation: (ItoRunner, NetworkOperationContext) async throws -> Value?
    ) async throws -> Value? {
        try check(binding)
        let dispatch = PluginManagementDispatchFence()
        let network = PluginNetworkOperation(purpose: .manualCatalogRefresh, operationID: UUID())
        return try await withTaskCancellationHandler {
            let sandbox = try await factory.makeSandbox(binding: binding, operation: network, validateDispatch: dispatch.check)
            defer { sandbox.retire() }
            // Also confirm what the newly loaded runner actually reports, not just installed metadata.
            guard await sandbox.runner.getFeatures().contains(.pages) else {
                throw PluginManagementFailure.unsupported
            }
            try check(binding)
            let value = try await operation(sandbox.runner, sandbox.context())
            try sandbox.checkCurrent()
            return value
        } onCancel: { dispatch.cancel() }
    }
}

/// Guest network callbacks and settings capture can run outside the cancelled caller's task.
private nonisolated final class PluginManagementDispatchFence: @unchecked Sendable {
    private let lock = NSLock()
    private var revoked = false

    func check() throws {
        guard !lock.withLock({ revoked }) else { throw CancellationError() }
    }

    func cancel() { lock.withLock { revoked = true } }
}
