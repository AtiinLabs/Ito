import Foundation
import ito_runner

/// Host-owned explicit actions. The shared delivery gate is the only mutation lane;
/// each export has a fresh sandbox and each native continuation consumes one secret token once.
@MainActor final class PluginActionService: PluginActionServicing {
    private struct Running {
        let invocation: PluginActionInvocation
        let cancel: @Sendable () -> Void
        let drain: @MainActor () async -> Void
    }
    private final class Execution {
        let invocation: PluginActionInvocation
        var lease: PluginDeliveryLease?
        var guestUnknown = false
        /// The plugin's own confirmation that a mutating action finished or started. Set only while a lease is held.
        var reported: ActionOutcome?
        /// The gate already owns the final durable state of `lease` (and has finished its flight).
        var settled = false
        init(_ invocation: PluginActionInvocation) { self.invocation = invocation }
        /// Only a leased execution can have dispatched a mutation; a leaseless `safe` action is read-only.
        var unknown: Bool { lease != nil && (guestUnknown || invocation.evidence.isUnknown) }
    }

    private let site: PluginSiteAuthority
    private let gate: PluginDeliveryGate
    private let factory: any PluginActionGuestProviding
    private let contexts: PluginNetworkContexts
    private let files: PluginActionFileStore
    private let native: PluginActionNativeSteps
    private let permitsActivity: @Sendable () -> Bool
    private let reconciliation: @MainActor (PluginActionReconciliation) -> Void
    private let now: @Sendable () -> TimeInterval
    private var running: [UUID: Running] = [:]
    private var retiringPlugins = Set<String>()
    private var retiringAll = false

    init(site: PluginSiteAuthority, gate: PluginDeliveryGate, factory: any PluginActionGuestProviding,
         contexts: PluginNetworkContexts, files: PluginActionFileStore, transfer: PluginActionTransfer,
         presenter: any PluginActionPresenter, permitsActivity: @escaping @Sendable () -> Bool,
         reconciliation: @escaping @MainActor (PluginActionReconciliation) -> Void,
         now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.site = site
        self.gate = gate
        self.factory = factory
        self.contexts = contexts
        self.files = files
        self.permitsActivity = permitsActivity
        self.reconciliation = reconciliation
        self.now = now
        native = PluginActionNativeSteps(presenter: presenter, files: files, transfer: transfer, site: site, now: now)
    }

    func offeredActions(pluginID: String, query: ActionsQuery) async throws -> [ActionDescriptor] {
        try await withInvocation(pluginID: pluginID) { invocation in
            try await self.loadActions(query: query, invocation: invocation, lease: nil)
        }
    }

    func invoke(pluginID: String, query: ActionsQuery, actionID: String,
                entry: PluginDeliveryContext?) async throws -> ActionResult {
        try await withInvocation(pluginID: pluginID) { invocation in
            try await self.execute(query: query, actionID: actionID, entry: entry, invocation: invocation)
        }
    }

    func retire(pluginID: String) async {
        retiringPlugins.insert(pluginID)
        defer { retiringPlugins.remove(pluginID) }
        await drain(running.values.filter { $0.invocation.binding.pluginID == pluginID })
    }

    func cancelAll() async {
        retiringAll = true
        defer { retiringAll = false }
        await drain(Array(running.values))
    }

    func serverNeedsCheck(pluginID: String) async throws -> Bool {
        do {
            let binding = try site.captureBinding(pluginID: pluginID, use: .actions)
            return try await gate.unknownLeases(pluginID: pluginID, expectedScope: binding.scope)
                .contains { $0.entry == nil }
        } catch is PluginOriginError {
            throw PluginActionFailure.scopeChanged
        }
    }

    /// Person-attested: after checking the server, the person releases the uncertain server-wide barrier that
    /// an asynchronous or unconfirmed action left behind. This neither says the request finished nor undoes it.
    func acknowledgeUnknownOutcome(pluginID: String) async throws {
        guard permitsActivity() else { throw PluginActionFailure.scopeChanged }
        let site = site
        let gate = gate
        // Unstructured: a cancelled caller must not tear the release apart from its outcome.
        do {
            try await Task {
                let binding = try site.captureBinding(pluginID: pluginID, use: .actions)
                try await gate.releaseUncertainBarrier(pluginID: pluginID, expectedScope: binding.scope)
            }.value
        } catch is PluginOriginError {
            throw PluginActionFailure.scopeChanged
        }
    }

    private func drain(_ victims: [Running]) async {
        // Revoke every dispatch/publication fence BEFORE requesting any asynchronous cancellation.
        for victim in victims { victim.invocation.retire() }
        for victim in victims { native.cancel(invocation: victim.invocation); victim.cancel() }
        for victim in victims {
            await victim.drain()
            files.revoke(invocation: victim.invocation.id)
        }
        files.purgeRevokedStaging()
    }

    private func withInvocation<Value: Sendable>(
        pluginID: String,
        operation: @escaping @MainActor (PluginActionInvocation) async throws -> Value) async throws -> Value {
        guard !retiringAll, !retiringPlugins.contains(pluginID), permitsActivity(), running.count < 16 else {
            throw PluginActionFailure.busy
        }
        let binding = try site.captureBinding(pluginID: pluginID, use: .actions)
        let invocation = PluginActionInvocation(id: UUID(), binding: binding, now: now)
        try files.begin(invocation: invocation.id)
        let task = Task { @MainActor in try await operation(invocation) }
        let cancellation = invocation.register { task.cancel() }
        running[invocation.id] = Running(invocation: invocation, cancel: { task.cancel() }, drain: { _ = await task.result })
        let native = native
        let presentationCancellation = invocation.register {
            Task { @MainActor in native.cancel(invocation: invocation) }
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + max(0, invocation.expires - now()))
        timer.setEventHandler { invocation.retire(.expired) }
        timer.resume()
        defer {
            timer.cancel()
            invocation.unregister(cancellation)
            invocation.unregister(presentationCancellation)
            running[invocation.id] = nil
            files.revoke(invocation: invocation.id)
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: {
            invocation.retire()
            task.cancel()
        }
    }

    private func checker(_ invocation: PluginActionInvocation, lease: PluginDeliveryLease?) -> @Sendable () throws -> Void {
        let site = site
        let gate = gate
        let permitsActivity = permitsActivity
        return {
            try invocation.check()
            guard permitsActivity() else { throw PluginActionFailure.scopeChanged }
            try site.checkBinding(invocation.binding)
            if let lease, !gate.permitsDispatch(lease: lease) { throw PluginActionFailure.scopeChanged }
        }
    }

    private func loadActions(query: ActionsQuery, invocation: PluginActionInvocation,
                             lease: PluginDeliveryLease?) async throws -> [ActionDescriptor] {
        let check = checker(invocation, lease: lease)
        try EnvelopeValidation.request(query)
        let guest = try await factory.makeGuest(binding: invocation.binding,
            operation: PluginNetworkOperation(purpose: .sourceSetup, operationID: invocation.id), validateDispatch: check)
        let registration = invocation.register { guest.retire() }
        defer { invocation.unregister(registration); guest.retire() }
        guard await guest.features().contains(.actions),
              let offered = try await guest.offeredActions(query) else {
            throw PluginActionFailure.unavailable
        }
        try guest.checkCurrent()
        var ids = Set<String>()
        for descriptor in offered.actions {
            guard ids.insert(descriptor.id).inserted else { throw PluginActionFailure.invalidResponse }
        }
        return offered.actions
    }

    private func execute(query: ActionsQuery, actionID: String, entry: PluginDeliveryContext?,
                         invocation: PluginActionInvocation) async throws -> ActionResult {
        let execution = Execution(invocation)
        do {
            return try await perform(query: query, actionID: actionID, entry: entry, execution: execution)
        } catch {
            throw await conclude(execution, failure: error)
        }
    }

    // The linear flow reads better whole than split further.
    // swiftlint:disable:next cyclomatic_complexity
    private func perform(query: ActionsQuery, actionID: String, entry: PluginDeliveryContext?,
                         execution: Execution) async throws -> ActionResult {
        let invocation = execution.invocation
        let actions = try await loadActions(query: query, invocation: invocation, lease: nil)
        guard let action = actions.first(where: { $0.id == actionID }), action.enabled,
              action.risk != .unknown else { throw PluginActionFailure.unavailable }
        let check = checker(invocation, lease: nil)
        let inputs = try await native.collect(action: action, invocation: invocation, check: check)
        try await native.confirm(action: action, invocation: invocation, check: check)
        try check()
        try validateTarget(query.target, entry: entry, binding: invocation.binding)
        // A `safe` action is read-only by declaration: it takes no lease, so it neither excludes sync nor fences
        // pulls by bumping generations. A host upload step (the one mutation a guest can ask the host for) takes
        // the lease at that point instead.
        var dispatchCheck = check
        if action.risk != .safe {
            dispatchCheck = try await beginMutation(action: action, query: query, entry: entry, execution: execution)
        }
        var request = ActionRequest(nowMs: Self.wallMilliseconds(), target: query.target, actionId: actionID,
            inputs: inputs, confirmed: action.risk != .safe || action.confirm != nil, invocationId: invocation.id.uuidString)
        while true {
            let result = try await run(request, execution: execution, check: dispatchCheck)
            switch result.outcome {
            case .needsHostStep(let token, let step):
                guard result.effects.isEmpty, result.message == nil else { throw PluginActionFailure.invalidResponse }
                guard !execution.unknown else { throw PluginActionFailure.unknownMutationOutcome }
                let number = try invocation.consume(token)
                if case .multipartUpload = step {
                    if !request.confirmed {
                        var mutation = action
                        mutation.risk = .stateChanging
                        try await native.confirm(action: mutation, invocation: invocation, check: dispatchCheck)
                        request.confirmed = true
                    }
                    if execution.lease == nil {
                        dispatchCheck = try await beginMutation(action: action, query: query, entry: entry,
                                                                execution: execution)
                    }
                }
                let hostResult: HostStepResult
                do {
                    let operation = PluginNetworkOperation(purpose: .sourceSetup, operationID: invocation.id)
                    let context = contexts.context(pluginID: invocation.binding.pluginID, operation,
                                                   frozenScope: invocation.binding.scope.epoch)
                    hostResult = try await native.execute(step, invocation: invocation,
                        authority: NetworkRequestAuthority(contexts: contexts, context: context), check: dispatchCheck)
                } catch {
                    try dispatchCheck()
                    if error is CancellationError || error as? PluginActionFailure == .cancelled { throw error }
                    hostResult = .failed(code: Self.hostFailure(error), httpStatus: nil,
                                         remote: execution.unknown ? .unknown : .notSent)
                }
                try dispatchCheck()
                request = ActionRequest(nowMs: Self.wallMilliseconds(), target: query.target, actionId: actionID,
                    inputs: [:], confirmed: request.confirmed, invocationId: invocation.id.uuidString,
                    continuation: ActionContinuation(step: number, token: token, result: hostResult))
            case .unknown:
                execution.guestUnknown = true
                throw PluginActionFailure.unknownMutationOutcome
            case .done, .noChange, .partial, .started:
                if execution.lease != nil {
                    switch result.outcome {
                    case .done, .partial, .started: execution.reported = result.outcome
                    default: break
                    }
                }
                try dispatchCheck()
                guard !execution.unknown else { throw PluginActionFailure.unknownMutationOutcome }
                if let lease = execution.lease {
                    // An accepted asynchronous job keeps the uncertain lease until a person releases it.
                    let transport: PluginTransportSettlement
                    if case .started = result.outcome { transport = .unknown } else { transport = .definitive }
                    let settlement = try await settle(lease, transport: transport)
                    execution.settled = true
                    switch settlement {
                    case .stale: throw PluginActionFailure.scopeChanged
                    case .blockedUnknown:
                        guard case .started = result.outcome else { throw PluginActionFailure.unknownMutationOutcome }
                    case .settled: break
                    }
                }
                try checker(invocation, lease: nil)()
                reconciliation(.terminal(invocationID: invocation.id, binding: invocation.binding,
                                         lease: execution.lease, outcome: result.outcome))
                return result
            }
        }
    }

    /// Takes the shared mutation lease (entry lease with an entry context, otherwise the server-wide barrier),
    /// then re-offers the action so a changed descriptor cannot run under the earlier confirmation.
    private func beginMutation(action: ActionDescriptor, query: ActionsQuery, entry: PluginDeliveryContext?,
                               execution: Execution) async throws -> @Sendable () throws -> Void {
        let invocation = execution.invocation
        let claimed: PluginDeliveryLease?
        if let entry {
            claimed = try await gate.claimEntry(entry: entry, expectedScope: invocation.binding.scope)
        } else {
            claimed = try await gate.claimBarrier(pluginID: invocation.binding.pluginID,
                                                  expectedScope: invocation.binding.scope)
        }
        guard let lease = claimed else { throw await refusal(entry: entry, binding: invocation.binding) }
        execution.lease = lease
        await gate.registerCancellation(lease: lease) { invocation.retire(.scopeChanged) }
        let dispatchCheck = checker(invocation, lease: lease)
        try dispatchCheck()
        let refreshed = try await loadActions(query: query, invocation: invocation, lease: lease)
        guard refreshed.first(where: { $0.id == action.id }) == action else { throw PluginActionFailure.scopeChanged }
        return dispatchCheck
    }

    /// A refused claim is "another action is running" unless an earlier request's outcome is unknown and
    /// blocking this one; then only the person's release (not waiting) can help, so say so.
    private func refusal(entry: PluginDeliveryContext?, binding: PluginOriginBinding) async -> PluginActionFailure {
        let uncertain = (try? await gate.unknownLeases(pluginID: binding.pluginID, expectedScope: binding.scope)) ?? []
        // The server-wide barrier is released from Manage Server; an entry's lease only from Waiting Changes.
        if uncertain.contains(where: { $0.entry == nil }) { return .awaitingCheck }
        if uncertain.contains(where: { held in entry.map { held.entry == $0.entry } ?? true }) { return .awaitingEntryCheck }
        return .busy
    }

    /// Settlement must complete even when this invocation's task is cancelled: GRDB refuses writes from a
    /// cancelled task, so it runs unstructured.
    private func settle(_ lease: PluginDeliveryLease,
                        transport: PluginTransportSettlement) async throws -> PluginDeliverySettlement {
        let gate = gate
        return try await Task { try await gate.settle(lease: lease, transport: transport, now: Date()) }.value
    }

    /// Every failure exit: settle durable state (cancellation-proof), end the in-memory flight, notify, and
    /// choose the truthful error. Once a mutation may have left the device, nothing reads as "not sent".
    private func conclude(_ execution: Execution, failure error: Error) async -> Error {
        let invocation = execution.invocation
        let unknown = execution.unknown || error as? PluginActionFailure == .unknownMutationOutcome
        if let lease = execution.lease, !execution.settled {
            var transport = PluginTransportSettlement.definitive
            if unknown { transport = .unknown }
            if case .started? = execution.reported { transport = .unknown }
            let written = (try? await settle(lease, transport: transport)) != nil
            // A failed durable write must not leave this flight waiting forever (drain would never return).
            if !written { await gate.cancelFlight(lease.token) }
        }
        let confirmed = execution.reported != nil
        reconciliation(.stopped(invocationID: invocation.id, binding: invocation.binding, lease: execution.lease,
                                remote: unknown || confirmed ? .unknown : .notSent))
        if error as? PluginActionFailure == .unknownMutationOutcome { return error }
        if unknown { return PluginActionFailure.unknownMutationOutcome }
        switch execution.reported {
        case .started?: return PluginActionFailure.unknownMutationOutcome
        case .done?, .partial?: return PluginActionFailure.confirmedResultNotShown
        default: return error
        }
    }

    private func run(_ request: ActionRequest, execution: Execution,
                     check: @escaping @Sendable () throws -> Void) async throws -> ActionResult {
        try check()
        try EnvelopeValidation.request(request)
        let invocation = execution.invocation
        let guest = try await factory.makeGuest(binding: invocation.binding,
            operation: PluginNetworkOperation(purpose: .sourceSetup, operationID: invocation.id), validateDispatch: check)
        let registration = invocation.register { guest.retire() }
        var produced = false
        defer {
            // A transmitted request without a recognized plugin outcome is outcome-unknown, never notSent.
            if !produced, guest.didDispatchMutation { execution.guestUnknown = true }
            if case .unknown = guest.transportSettlement, !produced { execution.guestUnknown = true }
            invocation.unregister(registration)
            guest.retire()
        }
        let features = await guest.features()
        guard features.contains(.actions), request.continuation == nil || features.contains(.actionHostSteps),
              request.inputs.isEmpty || features.contains(.actionInputs) else { throw PluginActionFailure.unavailable }
        do {
            guard let result = try await guest.runAction(request) else {
                throw PluginActionFailure.unavailable
            }
            try guest.checkCurrent()
            produced = true
            return result
        } catch {
            // Without terminal action acknowledgment, a transmitted asynchronous mutation may still land.
            // The concrete sandbox tracks failed admitted requests; export timeout is always unknown too.
            if case ItoError.exportTimedOut = error { execution.guestUnknown = true }
            throw error
        }
    }

    private func validateTarget(_ target: ActionTarget, entry: PluginDeliveryContext?, binding: PluginOriginBinding) throws {
        let reference: EntryRef?
        switch target {
        case .entry(let value), .chapter(let value, _), .chapters(let value, _): reference = value
        case .source, .page, .row: reference = nil
        case .unknown: throw PluginActionFailure.invalidInput
        }
        guard let reference else {
            guard entry == nil else { throw PluginActionFailure.invalidInput }
            return
        }
        guard let entry, entry.scope == binding.scope, entry.entry.pluginID == binding.pluginID,
              entry.entry.mediaKey == reference.key,
              Self.kind(entry.entry.mediaKind) == reference.kind else { throw PluginActionFailure.scopeChanged }
    }

    private static func kind(_ kind: PluginCompletionKind) -> MediaKindWire {
        switch kind {
        case .manga: return .manga
        case .novel: return .novel
        case .anime: return .anime
        }
    }

    private static func wallMilliseconds() -> Int64 { Int64(Date().timeIntervalSince1970 * 1_000) }

    private static func hostFailure(_ error: Error) -> HostFailureCode {
        switch error {
        case PluginActionFailure.sizeLimit: return .sizeLimit
        case PluginActionFailure.expired: return .expired
        case PluginActionFailure.scopeChanged: return .scopeChanged
        case PluginActionFailure.policyDenied, PluginActionFailure.invalidInput: return .policyDenied
        case PluginActionFailure.invalidResponse, PluginActionFailure.invalidCallback: return .invalidResponse
        case let url as URLError where url.code == .timedOut: return .timeout
        default: return .transport
        }
    }
}
