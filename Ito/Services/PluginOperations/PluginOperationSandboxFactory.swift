import Foundation
import ito_runner

/// One fresh operation's runner, frozen settings and network authority. Retire at invocation end;
/// no plugin settings or cookies written by this runner escape the operation.
nonisolated final class PluginOperationSandbox: Sendable {
    let runner: ItoRunner
    private let network: PluginCompletionNetModule
    private let operationNetwork: PluginOperationNetworkModule
    private let makeContext: @Sendable () -> NetworkOperationContext
    private let validate: @Sendable () throws -> Void

    fileprivate init(runner: ItoRunner, network: PluginCompletionNetModule,
                     operationNetwork: PluginOperationNetworkModule,
                     context: @escaping @Sendable () -> NetworkOperationContext,
                     validate: @escaping @Sendable () throws -> Void) {
        self.runner = runner
        self.network = network
        self.operationNetwork = operationNetwork
        makeContext = context
        self.validate = validate
    }

    /// Call immediately before every export/native step and again before publishing its result.
    /// The request validator also runs synchronously on every guest network request.
    func checkCurrent() throws {
        try Task.checkCancellation()
        try validate()
        guard network.isTrustCurrent else { throw PluginCompletionExecutionFailure.configurationChanged }
    }

    func context() throws -> NetworkOperationContext {
        try checkCurrent()
        return makeContext()
    }

    /// Conservative transport evidence. A failed/cancelled admitted request is never not-sent.
    var transportSettlement: PluginTransportSettlement { operationNetwork.settlement }
    var didDispatchRequest: Bool { operationNetwork.didDispatchRequest }
    /// True once a request that could change the server (not GET/HEAD/OPTIONS without a body) was sent.
    var didDispatchMutation: Bool { operationNetwork.didDispatchMutation }

    /// Transport evidence after a failed export. A guest-level timeout means an unknown mutation only
    /// when a request that could mutate was actually dispatched; a run that only read cannot have
    /// changed the server, however it ended.
    func settlement(after error: any Error) -> PluginTransportSettlement {
        if PluginDeliveryOutcomeMapper.isUnknownMutation(error), operationNetwork.didDispatchMutation { return .unknown }
        return operationNetwork.settlement
    }
    func retire() { operationNetwork.retire() }
    deinit { operationNetwork.retire() }
}

/// The single sandbox convention for completion, sync, actions and management. Settings capture
/// uses the existing secret/token lock order; an epoch/binding change across capture fails closed.
nonisolated final class PluginOperationSandboxFactory: Sendable {
    private let settings: PluginSettingsStore
    private let authority: PluginSiteAuthority
    private let locatePlugin: @MainActor @Sendable (String) throws -> URL

    init(settings: PluginSettingsStore, authority: PluginSiteAuthority,
         locatePlugin: @escaping @MainActor @Sendable (String) throws -> URL) {
        self.settings = settings
        self.authority = authority
        self.locatePlugin = locatePlugin
    }

    func makeSandbox(
        binding: PluginOriginBinding,
        operation: PluginNetworkOperation,
        validateDispatch: @escaping @Sendable () throws -> Void
    ) async throws -> PluginOperationSandbox {
        let settings = settings
        let authority = authority
        let check: @Sendable () throws -> Void = {
            try authority.checkBinding(binding)
            try validateDispatch()
        }
        try check()
        let pluginURL = try await locatePlugin(binding.pluginID)
        let captured = try await Task.detached(priority: .utility) {
            try check()
            let values = try settings.snapshot(pluginId: binding.pluginID)
            try check()
            return values
        }.value
        try check()
        let network = PluginCompletionNetModule(
            cookies: { url in settings.cookies.cookies(pluginID: binding.pluginID, for: url) },
            trust: (binding.pluginID, settings.trust), contexts: settings.networkContexts
        )
        let context: @Sendable () -> NetworkOperationContext = {
            settings.networkContexts.context(pluginID: binding.pluginID, operation, frozenScope: binding.scope.epoch)
        }
        return try await Self.build(settings: captured, pluginURL: pluginURL, network: network,
                                    context: context, validate: check, validateRequest: { request in
                guard let url = URL(string: request.url),
                      authority.allowsServerURL(url, binding: binding, allowQuery: true) else {
                    throw PluginOriginError.invalidURL
                }
            })
    }

    /// Completion supplies its already atomically captured legacy/scoped intent snapshot. Keeping
    /// this entry point preserves legacy settings-default recovery and test transport injection.
    static func build(
        settings: [String: String], pluginURL: URL, network: PluginCompletionNetModule,
        context: @escaping @Sendable () -> NetworkOperationContext,
        validate: @escaping @Sendable () throws -> Void,
        validateRequest: (@Sendable (NetRequest) throws -> Void)? = nil
    ) async throws -> PluginOperationSandbox {
        let defaults = PluginCompletionDefaults(settings: settings)
        let operationNetwork = PluginOperationNetworkModule(
            network: network, validate: validate, validateRequest: validateRequest
        )
        do {
            var runner = try await load(pluginURL, defaults: defaults, network: operationNetwork)
            do {
                try validate()
                let surface = try await runner.getSettingsSurface(context: context())
                let stored = await MainActor.run { surface?.storedDefaults ?? [:] }
                defaults.useSchemaDefaults(stored)
            } catch let error as ItoError {
                switch error {
                case .wasmTrap, .memoryOutOfBounds:
                    runner = try await load(pluginURL, defaults: defaults, network: operationNetwork)
                default: break // Legacy completion tolerates an unavailable settings surface.
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A failed binding check must not be swallowed as optional schema failure.
                try validate()
            }
            try Task.checkCancellation()
            try validate()
            return PluginOperationSandbox(runner: runner, network: network, operationNetwork: operationNetwork,
                                          context: context, validate: validate)
        } catch {
            network.invalidate()
            throw error
        }
    }

    private static func load(_ url: URL, defaults: PluginCompletionDefaults,
                             network: PluginOperationNetworkModule) async throws -> ItoRunner {
        let runner = ItoRunner() // Default SystemClockModule; never substitutes guest clock data.
        await runner.setNetModule(network)
        await runner.setStdModule(PluginCompletionStdModule())
        await runner.setDefaultsModule(defaults)
        await runner.setHtmlModule(DefaultHtmlModule())
        await runner.setWebviewModule(PluginCompletionWebviewModule())
        _ = try await runner.loadBundle(from: url)
        return runner
    }
}

/// Wraps the real ephemeral transport rather than replacing TLS, cookies or network policy.
/// A guard is checked on every request; mutation safety never relies on runner cancellation.
nonisolated final class PluginOperationNetworkModule: NetModule, @unchecked Sendable {
    private let network: PluginCompletionNetModule
    private let validate: @Sendable () throws -> Void
    private let validateRequest: (@Sendable (NetRequest) throws -> Void)?
    private let lock = NSLock()
    private var outstanding = 0
    private var uncertain = false
    private var retired = false
    private var dispatched = false
    private var dispatchedMutating = false

    var didDispatchRequest: Bool { lock.withLock { dispatched } }
    var didDispatchMutation: Bool { lock.withLock { dispatchedMutating } }

    func retire() {
        lock.withLock {
            retired = true
            network.invalidate()
        }
    }

    init(network: PluginCompletionNetModule, validate: @escaping @Sendable () throws -> Void,
         validateRequest: (@Sendable (NetRequest) throws -> Void)?) {
        self.network = network
        self.validate = validate
        self.validateRequest = validateRequest
    }

    var settlement: PluginTransportSettlement {
        lock.withLock { uncertain || outstanding > 0 ? .unknown : .definitive }
    }

    func fetch(request: NetRequest, context: NetworkOperationContext) async throws -> NetResponse {
        try Task.checkCancellation()
        try validate()
        try validateRequest?(request)
        // A read cannot change the server, so an uncertain read never makes the operation uncertain.
        let mutates = Self.canMutate(request)
        try lock.withLock {
            guard !retired else { throw CancellationError() }
            dispatched = true
            if mutates {
                dispatchedMutating = true
                outstanding += 1
            }
        }
        do {
            let response = try await network.fetch(request: request, context: context)
            if mutates { lock.withLock { outstanding -= 1 } }
            return response
        } catch {
            if mutates {
                lock.withLock {
                    outstanding -= 1
                    if !Self.provablyUnsent(error) { uncertain = true }
                }
            }
            throw error
        }
    }

    /// GET, HEAD and OPTIONS without a body are safe; every other request may change the server.
    private static func canMutate(_ request: NetRequest) -> Bool {
        switch request.method.uppercased() {
        case "GET", "HEAD", "OPTIONS": return !(request.body?.isEmpty ?? true)
        default: return true
        }
    }

    /// Only failures that end before any request bytes could leave the device are definitive. A
    /// cancellation, timeout, dropped connection or any unclassified failure may have reached the server.
    private static func provablyUnsent(_ error: any Error) -> Bool {
        if error is PluginCompletionExecutionFailure { return true }
        if let ito = error as? ItoError, case .networkPolicy = ito { return true }
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .badURL, .unsupportedURL, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .notConnectedToInternet, .secureConnectionFailed, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired:
            return true
        default:
            return false
        }
    }
}
