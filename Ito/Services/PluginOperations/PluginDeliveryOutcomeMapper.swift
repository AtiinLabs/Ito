import Foundation
import ito_runner

/// The one fail-closed classification of a failed plugin delivery, shared by reader completion and
/// sync. Only network and server failures retry on their own; everything the user or the source
/// must fix pauses, and cancellation leaves the intent as it was. A malformed response envelope is
/// an incompatibility, and a timed-out export or host call is an unknown mutation outcome that is
/// never replayed automatically.
nonisolated enum PluginDeliveryOutcomeMapper {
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
        case is PluginOriginError, is PluginDeliveryError:
            return .paused(.configurationChanged, .configurationChanged)
        default:
            return .paused(.sourceError, .sourceError)
        }
    }

    /// True when the request may have reached the server although the call failed: a watchdog or an
    /// export deadline fired. Such a failure is never definitive transport evidence.
    static func isUnknownMutation(_ error: any Error) -> Bool {
        guard let error = error as? ItoError else { return false }
        switch error {
        case .exportTimedOut, .hostCallTimedOut(.net), .hostCallTimedOut(.protectedSource):
            return true
        default:
            return false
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
        case .envelopeContractViolation:
            // A malformed envelope is fixed by updating the source or Ito, never by retrying.
            return .paused(.incompatible, .incompatible)
        case .exportTimedOut:
            // The plugin may have dispatched the write before its export timed out.
            return .paused(.sourceError, .sourceError)
        case .requiresNewerHost, .unsupportedABI, .postcardDecodingError, .postcardEncodingError,
             .controlContractViolation, .catalogContractViolation, .chapterEditionsViolation:
            return .paused(.incompatible, .incompatible)
        case .hostModuleError(let domain, _):
            // The plugin needs a capability a headless delivery deliberately lacks.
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
