import Foundation
import ito_runner

nonisolated struct PluginActionPresentationScope: Sendable {
    let invocationID: UUID
    /// Host monotonic uptime, not a plugin-controlled wall-clock timestamp.
    let deadline: TimeInterval
    let approvedBaseURL: URL
}

nonisolated struct PluginActionInputSubmission: Sendable {
    /// Only touched controls. Defaults are never an edit.
    let values: [String: InputValue]
    /// File controls explicitly selected by the user; service performs their actual native pick.
    let fileInputIDs: Set<String>
}

nonisolated struct PluginActionSelectedDocument: Sendable {
    let url: URL
    let mediaType: String?
}

/// Mandatory HIG-gated native presentation bridge. Each method must terminate on cancellation;
/// secure OAuth entry is masked, never automatically reads the clipboard, and invents no protocol parameters.
@MainActor protocol PluginActionPresenter: AnyObject {
    func collectInputs(for action: ActionDescriptor, scope: PluginActionPresentationScope) async throws -> PluginActionInputSubmission
    func confirm(action: ActionDescriptor, scope: PluginActionPresentationScope) async throws -> Bool
    func confirm(step: Confirmation, risk: ActionRisk, scope: PluginActionPresentationScope) async throws -> Bool
    func pickFile(selection: FileSelection, scope: PluginActionPresentationScope) async throws -> PluginActionSelectedDocument
    func shareFile(at url: URL, scope: PluginActionPresentationScope) async throws -> Bool
    /// Returns the complete original callback URL, including query/fragment, from a known provider contract.
    func authorize(request: OAuthRequest, scope: PluginActionPresentationScope) async throws -> SecretValue
    func cancel(invocationID: UUID)
}

nonisolated enum PluginActionReconciliation: Sendable {
    case terminal(invocationID: UUID, binding: PluginOriginBinding, lease: PluginDeliveryLease?, outcome: ActionOutcome)
    case stopped(invocationID: UUID, binding: PluginOriginBinding, lease: PluginDeliveryLease?, remote: RemoteDisposition)
}

/// Synchronous revocation is the dispatch/publication fence; Task.cancel only requests termination.
nonisolated final class PluginActionInvocation: @unchecked Sendable {
    let id: UUID
    let binding: PluginOriginBinding
    let evidence = PluginActionDispatchEvidence()
    let expires: TimeInterval
    private let now: @Sendable () -> TimeInterval
    private let lock = NSLock()
    private var reason: PluginActionFailure?
    private var step: UInt32 = 0
    private var consumed: [SecretValue] = []
    private var cancellations: [UUID: @Sendable () -> Void] = [:]

    init(id: UUID, binding: PluginOriginBinding, now: @escaping @Sendable () -> TimeInterval) {
        self.id = id
        self.binding = binding
        self.now = now
        expires = now() + 30 * 60
    }

    func check() throws {
        try lock.withLock {
            if let reason { throw reason }
            guard now() < expires else { throw PluginActionFailure.expired }
        }
        try Task.checkCancellation()
    }

    /// Serializes the last resume with retirement, not a second mutation lane.
    func admitDispatch(_ dispatch: () -> Void) throws {
        try lock.withLock {
            if let reason { throw reason }
            guard now() < expires else { throw PluginActionFailure.expired }
            try Task.checkCancellation()
            dispatch()
        }
    }

    func consume(_ token: SecretValue) throws -> UInt32 {
        try check()
        return try lock.withLock {
            if let reason { throw reason }
            guard now() < expires else { throw PluginActionFailure.expired }
            let value = token.exposeSecret()
            guard !value.isEmpty, value.utf8.count <= 4 * 1_024,
                  step < 8, !consumed.contains(token) else { throw PluginActionFailure.replay }
            consumed.append(token)
            step += 1
            return step
        }
    }

    func register(_ cancel: @escaping @Sendable () -> Void) -> UUID {
        let key = UUID()
        let stopped = lock.withLock {
            if reason != nil { return true }
            cancellations[key] = cancel
            return false
        }
        if stopped { cancel() }
        return key
    }

    func unregister(_ key: UUID) { lock.withLock { _ = cancellations.removeValue(forKey: key) } }

    func retire(_ failure: PluginActionFailure = .cancelled) {
        let callbacks = lock.withLock { () -> [@Sendable () -> Void] in
            if reason == nil { reason = failure }
            let callbacks = Array(cancellations.values)
            cancellations.removeAll()
            return callbacks
        }
        callbacks.forEach { $0() }
    }
}
