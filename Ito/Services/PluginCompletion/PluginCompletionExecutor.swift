import Foundation
import ito_runner

/// Delivers one completion intent to its source and reports how it ended. The dispatcher calls
/// `beginAttempt` before this and `finish` after it; an executor never touches the queue itself.
///
/// An executor returns `.cancelled` only when its own task was cancelled. Anything else that
/// stops delivery is a real outcome, so a stuck attempt cannot loop without backoff.
nonisolated protocol PluginCompletionExecuting: Sendable {
    func execute(intent: PluginCompletionIntent) async -> PluginCompletionOutcome
}

/// Why an attempt could not reach the plugin at all. Fixed cases only: no remote text, URL or
/// credential is ever carried.
nonisolated enum PluginCompletionExecutionFailure: Error, Equatable, Sendable {
    /// The source is not installed, or its file cannot be located.
    case sourceUnavailable
    /// The server or account the intent was recorded under no longer matches current settings.
    case configurationChanged
    /// The attempt's settings or credentials could not be captured, so the account is unverified.
    case unverifiableConfiguration
}

/// The production executor. Every attempt gets its own runner: a fresh WASM instance with an
/// ephemeral network session, the settings captured with the intent as in-memory defaults, and
/// host modules that cannot touch live settings, cookies, logs or UI. Nothing is cached, and
/// nothing of a runner or its session outlives the attempt.
nonisolated final class PluginCompletionExecutor: PluginCompletionExecuting, Sendable {
    private let store: PluginCompletionStore
    private let locatePlugin: @MainActor @Sendable (String) throws -> URL
    private let makeNetModule: @Sendable (_ pluginID: String) -> PluginCompletionNetModule
    private let contexts: PluginNetworkContexts

    /// `locatePlugin` returns the installed file of a source that can run in this app, and throws
    /// when it is not installed or needs a newer app. `cookies` holds the sources' website
    /// cookies, sent read-only. `contexts` supplies the host context of each delivery.
    convenience init(
        store: PluginCompletionStore,
        cookies: PluginCookieJar,
        trust: PluginTrustStore,
        contexts: PluginNetworkContexts,
        locatePlugin: @escaping @MainActor @Sendable (String) throws -> URL
    ) {
        self.init(store: store, contexts: contexts, locatePlugin: locatePlugin, makeNetModule: { pluginID in
            PluginCompletionNetModule(
                cookies: { url in cookies.cookies(pluginID: pluginID, for: url) },
                trust: (pluginID, trust),
                contexts: contexts
            )
        })
    }

    init(
        store: PluginCompletionStore,
        contexts: PluginNetworkContexts,
        locatePlugin: @escaping @MainActor @Sendable (String) throws -> URL,
        makeNetModule: @escaping @Sendable (_ pluginID: String) -> PluginCompletionNetModule
    ) {
        self.store = store
        self.contexts = contexts
        self.locatePlugin = locatePlugin
        self.makeNetModule = makeNetModule
    }

    func execute(intent: PluginCompletionIntent) async -> PluginCompletionOutcome {
        do {
            let delivered = try await deliver(intent)
            return delivered ? .acknowledged : .unsupported
        } catch {
            return Self.outcome(forFailure: error)
        }
    }

    private func deliver(_ intent: PluginCompletionIntent) async throws -> Bool {
        try Task.checkCancellation()
        let pluginURL = try await locate(intent.pluginId)
        try Task.checkCancellation()
        let snapshot = try await captureSnapshot(for: intent)
        try Task.checkCancellation()
        return try await run(snapshot, from: pluginURL)
    }

    private func locate(_ pluginID: String) async throws -> URL {
        do {
            return try await locatePlugin(pluginID)
        } catch let refusal as PluginIncompatibility {
            throw refusal
        } catch {
            throw PluginCompletionExecutionFailure.sourceUnavailable
        }
    }

    /// Captures the attempt's settings and secrets under the secret lock, off the main actor. The
    /// capture is finite and blocking, so cancellation is observed again once it returns.
    private func captureSnapshot(for intent: PluginCompletionIntent) async throws -> PluginCompletionSnapshot {
        let store = store
        let capture = Task.detached(priority: .utility) { try store.snapshot(for: intent) }
        do {
            return try await withTaskCancellationHandler {
                try await capture.value
            } onCancel: {
                capture.cancel()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch PluginCompletionScopeError.configurationChanged {
            throw PluginCompletionExecutionFailure.configurationChanged
        } catch {
            throw PluginCompletionExecutionFailure.unverifiableConfiguration
        }
    }

    private func run(_ snapshot: PluginCompletionSnapshot, from pluginURL: URL) async throws -> Bool {
        let intent = snapshot.intent
        // An unverified origin never falls back to the current configuration.
        guard let frozenScope = intent.originatingEpoch else {
            throw PluginCompletionExecutionFailure.unverifiableConfiguration
        }
        // One operation per delivered intent: the settings read and the completion share its ID and scope.
        let operation = PluginNetworkOperation(purpose: .trackerWrite, operationID: UUID())
        let contexts = self.contexts
        let context: () -> NetworkOperationContext = {
            contexts.context(pluginID: intent.pluginId, operation, frozenScope: frozenScope)
        }
        let defaults = PluginCompletionDefaults(settings: snapshot.settings)
        let network = makeNetModule(intent.pluginId)
        defer { network.invalidate() }

        do {
            let delivered = try await mark(intent, defaults: defaults, network: network, from: pluginURL, context: context)
            // A source may swallow its cut-off transfer and report anything, even success, so no
            // result counts once the trusted certificates changed. Delivery is idempotent, so
            // pausing until the source is checked again is safe.
            guard network.isTrustCurrent else { throw PluginCompletionExecutionFailure.configurationChanged }
            return delivered
        } catch {
            // Whatever the source made of its cancelled transfer, pause rather than retry an
            // unchanged intent.
            if !network.isTrustCurrent { throw PluginCompletionExecutionFailure.configurationChanged }
            throw error
        }
    }

    private func mark(
        _ intent: PluginCompletionIntent,
        defaults: PluginCompletionDefaults,
        network: PluginCompletionNetModule,
        from pluginURL: URL,
        context: () -> NetworkOperationContext
    ) async throws -> Bool {
        var runner = try await load(pluginURL, defaults: defaults, network: network)
        let schemaRead = try await readSchemaDefaults(from: runner, into: defaults, context: context)
        if !schemaRead {
            // The plugin crashed describing its settings, so that instance may be broken. Deliver
            // with a fresh one, as the app's own runner does, without the schema defaults.
            runner = try await load(pluginURL, defaults: defaults, network: network)
        }
        try Task.checkCancellation()

        let kind: MediaKind
        switch intent.kind {
        case .manga: kind = .manga
        case .novel: kind = .novel
        case .anime: kind = .anime
        }
        return try await runner.markCompleted(
            kind: kind, mediaKey: intent.mediaKey, unitKey: intent.unitKey, context: context()
        )
    }

    private func load(
        _ pluginURL: URL,
        defaults: PluginCompletionDefaults,
        network: PluginCompletionNetModule
    ) async throws -> ItoRunner {
        let runner = ItoRunner()
        await runner.setNetModule(network)
        await runner.setStdModule(PluginCompletionStdModule())
        await runner.setDefaultsModule(defaults)
        await runner.setHtmlModule(DefaultHtmlModule())
        await runner.setWebviewModule(PluginCompletionWebviewModule())
        _ = try await runner.loadBundle(from: pluginURL)
        return runner
    }

    /// Adds the schema's defaults to the sandbox so an unset key reads as the reader shows it.
    /// False when the plugin crashed describing its settings. Any other failure only leaves the
    /// plugin without defaults.
    private func readSchemaDefaults(
        from runner: ItoRunner,
        into defaults: PluginCompletionDefaults,
        context: () -> NetworkOperationContext
    ) async throws -> Bool {
        do {
            let surface = try await runner.getSettingsSurface(context: context())
            let stored = await MainActor.run { surface?.storedDefaults ?? [:] }
            defaults.useSchemaDefaults(stored)
            return true
        } catch let error as ItoError {
            return !Self.isCrash(error)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return true
        }
    }

    private static func isCrash(_ error: ItoError) -> Bool {
        switch error {
        case .wasmTrap, .memoryOutOfBounds:
            return true
        default:
            return false
        }
    }

    /// How a failed attempt is recorded. Only network and server failures retry on their own;
    /// everything the user or the source must fix pauses, and cancellation leaves the intent as
    /// it was.
    static func outcome(forFailure error: any Error) -> PluginCompletionOutcome {
        if Task.isCancelled || error is CancellationError { return .cancelled }
        switch error {
        case let error as ItoError:
            return outcome(for: error)
        case let failure as PluginCompletionExecutionFailure:
            switch failure {
            case .sourceUnavailable: return .paused(.sourceUnavailable, .sourceUnavailable)
            case .configurationChanged: return .paused(.configurationChanged, .configurationChanged)
            case .unverifiableConfiguration: return .paused(.unknownOrigin, .unknownOrigin)
            }
        case is PluginIncompatibility:
            return .paused(.incompatible, .incompatible)
        default:
            return .paused(.sourceError, .sourceError)
        }
    }

    private static func outcome(for error: ItoError) -> PluginCompletionOutcome {
        switch error {
        case .pluginFailed(_, _, let category):
            switch category {
            case .unsupported: return .unsupported
            case .needsSetup: return .paused(.configurationChanged, .configurationChanged)
            case .unauthorized, .needsLogin: return .paused(.credentials, .credentials)
            case .notFound: return .paused(.missingRemote, .missingRemote)
            case .network: return .retryable(.network)
            case .server: return .retryable(.server)
            case .other: return .paused(.sourceError, .sourceError)
            case .contractViolation: return .paused(.incompatible, .incompatible)
            }
        case .requiresNewerHost, .unsupportedABI, .postcardDecodingError, .postcardEncodingError,
             .controlContractViolation, .catalogContractViolation, .chapterEditionsViolation:
            return .paused(.incompatible, .incompatible)
        case .hostModuleError(let domain, _):
            // The plugin needs a capability a headless completion deliberately lacks.
            return domain == "webview" || domain == "js"
                ? .paused(.incompatible, .incompatible)
                : .paused(.sourceError, .sourceError)
        case .networkPolicy(let outcome):
            switch outcome {
            case .deferred:
                // A transient path condition: backoff and the retry limit apply.
                return .retryable(.network)
            case .sourceAuthorizationFailure:
                return .paused(.configurationChanged, .configurationChanged)
            case .foregroundPermissionRequired, .hardUserBlocked:
                // Headless delivery cannot get foreground permission; pausing never drops data.
                return .paused(.sourceError, .sourceError)
            }
        case .hostCallTimedOut(.net), .hostCallTimedOut(.protectedSource):
            // The remote write may have completed before the watchdog fired. Do not replay it automatically.
            return .paused(.sourceError, .sourceError)
        case .hostCallTimedOut(.webview):
            // Headless delivery has no web view; a web view outcome is never retried on its own.
            return .paused(.incompatible, .incompatible)
        case .reloadDuringActiveExport, .pluginReloaded:
            // Unreachable while every attempt loads fresh runners. Fail closed rather than retry.
            return .paused(.sourceError, .sourceError)
        case .wasmTrap, .memoryOutOfBounds:
            return .paused(.sourceError, .sourceError)
        }
    }
}
