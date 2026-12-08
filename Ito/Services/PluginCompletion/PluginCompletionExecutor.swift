import Foundation
import ito_runner

/// How one completion attempt ended, with whether its transport definitively finished. A scoped
/// completion settles through the shared delivery gate with this evidence; the legacy lane ignores it.
nonisolated struct PluginCompletionDelivery: Sendable {
    let outcome: PluginCompletionOutcome
    let transport: PluginTransportSettlement
}

/// Delivers one completion intent to its source and reports how it ended. The dispatcher calls
/// `beginAttempt` before this and `finish` after it; an executor never touches the queue itself.
///
/// An executor returns `.cancelled` only when its own task was cancelled. Anything else that
/// stops delivery is a real outcome, so a stuck attempt cannot loop without backoff.
nonisolated protocol PluginCompletionExecuting: Sendable {
    func execute(intent: PluginCompletionIntent) async -> PluginCompletionOutcome
    /// The outcome plus transport evidence. The default is conservative: only an acknowledged or
    /// unsupported delivery is treated as finished. `permit` is the shared gate's dispatch check, run
    /// before every guest request; throwing refuses unsent work and says nothing about sent work.
    func executeDelivery(intent: PluginCompletionIntent,
                         permit: @escaping @Sendable () throws -> Void) async -> PluginCompletionDelivery
}

extension PluginCompletionExecuting {
    func executeDelivery(intent: PluginCompletionIntent,
                         permit: @escaping @Sendable () throws -> Void) async -> PluginCompletionDelivery {
        let outcome = await execute(intent: intent)
        switch outcome {
        case .acknowledged, .unsupported: return .init(outcome: outcome, transport: .definitive)
        default: return .init(outcome: outcome, transport: .unknown)
        }
    }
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

/// A failure after the sandbox existed, carrying what the transport proved.
private nonisolated struct PluginCompletionSentFailure: Error, Sendable {
    let underlying: any Error
    let transport: PluginTransportSettlement
}

/// The production executor. Every attempt gets its own runner through the shared operation
/// factory: a fresh WASM instance with an ephemeral network session, the settings captured with
/// the intent as in-memory defaults, and host modules that cannot touch live settings, cookies,
/// logs or UI. Nothing is cached, and nothing of a runner or its session outlives the attempt.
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
        await executeDelivery(intent: intent, permit: {}).outcome
    }

    func executeDelivery(intent: PluginCompletionIntent,
                         permit: @escaping @Sendable () throws -> Void) async -> PluginCompletionDelivery {
        do {
            let (delivered, transport) = try await deliver(intent, permit: permit)
            return .init(outcome: delivered ? .acknowledged : .unsupported, transport: transport)
        } catch let failure as PluginCompletionSentFailure {
            return .init(outcome: Self.outcome(forFailure: failure.underlying), transport: failure.transport)
        } catch {
            // Nothing reached a sandbox, so nothing was sent.
            return .init(outcome: Self.outcome(forFailure: error), transport: .definitive)
        }
    }

    private func deliver(_ intent: PluginCompletionIntent,
                         permit: @escaping @Sendable () throws -> Void) async throws -> (Bool, PluginTransportSettlement) {
        try Task.checkCancellation()
        let pluginURL = try await locate(intent.pluginId)
        try Task.checkCancellation()
        let snapshot = try await captureSnapshot(for: intent)
        try Task.checkCancellation()
        return try await run(snapshot, from: pluginURL, permit: permit)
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

    private func run(
        _ snapshot: PluginCompletionSnapshot,
        from pluginURL: URL,
        permit: @escaping @Sendable () throws -> Void
    ) async throws -> (Bool, PluginTransportSettlement) {
        let intent = snapshot.intent
        // An unverified origin never falls back to the current configuration.
        guard let frozenScope = intent.originatingEpoch else {
            throw PluginCompletionExecutionFailure.unverifiableConfiguration
        }
        // One operation per delivered intent: the settings read and the completion share its ID and scope.
        let operation = PluginNetworkOperation(purpose: .trackerWrite, operationID: UUID())
        let contexts = self.contexts
        let context: @Sendable () -> NetworkOperationContext = {
            contexts.context(pluginID: intent.pluginId, operation, frozenScope: frozenScope)
        }
        let network = makeNetModule(intent.pluginId)
        let sandbox = try await PluginOperationSandboxFactory.build(
            settings: snapshot.settings, pluginURL: pluginURL, network: network,
            context: context,
            validate: {
                guard network.isTrustCurrent else {
                    throw PluginCompletionExecutionFailure.configurationChanged
                }
                try permit()
            }
        )
        defer { sandbox.retire() }
        let kind: MediaKind
        switch intent.kind {
        case .manga: kind = .manga
        case .novel: kind = .novel
        case .anime: kind = .anime
        }
        do {
            let delivered = try await sandbox.runner.markCompleted(
                kind: kind, mediaKey: intent.mediaKey, unitKey: intent.unitKey,
                context: sandbox.context()
            )
            // A source may swallow its cut-off transfer and report anything, even success, so no
            // result counts once the trusted certificates changed. Delivery is idempotent, so
            // pausing until the source is checked again is safe.
            let evidence = sandbox.transportSettlement
            try sandbox.checkCurrent()
            return (delivered, evidence)
        } catch {
            // Whatever the source made of its cancelled transfer, pause rather than retry an
            // unchanged intent.
            let evidence = sandbox.settlement(after: error)
            if !network.isTrustCurrent {
                throw PluginCompletionSentFailure(
                    underlying: PluginCompletionExecutionFailure.configurationChanged, transport: evidence
                )
            }
            throw PluginCompletionSentFailure(underlying: error, transport: evidence)
        }
    }

    /// How a failed attempt is recorded; see `PluginDeliveryOutcomeMapper`.
    static func outcome(forFailure error: any Error) -> PluginCompletionOutcome {
        PluginDeliveryOutcomeMapper.outcome(forFailure: error)
    }
}
