import Foundation
import ito_runner

/// The attempt outcome a host policy outcome ends a download with. Total: every outcome maps to one.
nonisolated extension DownloadAttemptOutcome {
    init(policy: HostNetworkPolicyOutcome) {
        switch policy {
        case .deferred(.unknownPath):
            self = .waiting(.networkUnknown)
        case .deferred(.offline):
            self = .waiting(.noConnection)
        case .deferred(.expensivePath):
            self = .waiting(.meteredNetwork)
        case .deferred(.constrainedPath):
            self = .waiting(.lowDataMode)
        case .foregroundPermissionRequired:
            self = .failed(.requiresInteractiveSource)
        case .deferred(.policyChanged):
            self = .queued
        case .sourceAuthorizationFailure:
            self = .waiting(.sourceConfigurationChanged)
        case .hardUserBlocked:
            self = .failed(.sourceError)
        }
    }
}

/// Whether the policy admits this attempt's bulk transfers right now.
nonisolated protocol DownloadAdmissionGate: Sendable {
    func admission() -> NetworkDecision
    var authorityIsCurrent: Bool { get }
    /// Whether an expensive, unconstrained path would be admitted now. The attempt's transport allows the system to
    /// use such a path only then.
    var allowsExpensiveTransport: Bool { get }
    /// Whether `context` was stamped under the policy revision in force now.
    func isCurrent(_ context: NetworkOperationContext) -> Bool
}

/// Admission decided by `NetworkPolicy` from the live configuration, the observed path and, for an exact batch,
/// its scoped consent.
nonisolated struct NetworkPathAdmissionGate: DownloadAdmissionGate {
    let observer: any NetworkPathObserving
    let policy: NetworkPolicyCenter
    var intent: NetworkIntent = .manualBulkDownload
    var consent: NetworkConsentBinding?
    var operation: PluginNetworkOperation?
    var authorizationScope: UUID?

    private var hasRequestConsent: Bool {
        guard let consent, let operation, let authorizationScope else { return false }
        guard operation.purpose == .manualBulkDownload || operation.purpose == .automaticBulkDownload else { return false }
        return policy.hasValidConsent(
            consent, reference: operation.scopedGrant, operationID: operation.operationID,
            authorizationScope: authorizationScope
        )
    }

    var authorityIsCurrent: Bool {
        guard let operation else { return true }
        guard operation.policyRevision == nil || operation.policyRevision == policy.revision else { return false }
        if let consent, authorizationScope != consent.liveAuthorizationScope() { return false }
        return operation.scopedGrant == nil || hasRequestConsent
    }

    func admission() -> NetworkDecision {
        NetworkPolicy.evaluate(intent, path: observer.current, configuration: policy.current, hasBatchConsent: hasRequestConsent)
    }

    var allowsExpensiveTransport: Bool {
        NetworkPolicy.evaluate(
            intent, path: NetworkPathSnapshot(status: .satisfied, isExpensive: true),
            configuration: policy.current, hasBatchConsent: hasRequestConsent
        ) == .allow
    }

    func isCurrent(_ context: NetworkOperationContext) -> Bool {
        guard context.policyRevision == policy.revision else { return false }
        if let authorizationScope, context.authorizationScope != authorizationScope { return false }
        if let consent {
            guard context.batchID == consent.batchID, context.sourceID == consent.sourceID,
                  context.authorizationScope == consent.liveAuthorizationScope() else { return false }
        }
        if let operation {
            guard context.operationID == operation.operationID, context.purpose == operation.purpose,
                  context.scopedGrant == operation.scopedGrant else { return false }
        }
        if context.scopedGrant != nil {
            guard context.purpose == .manualBulkDownload || context.purpose == .automaticBulkDownload else { return false }
            guard let consent, policy.hasValidConsent(
                consent, reference: context.scopedGrant, operationID: context.operationID,
                authorizationScope: context.authorizationScope
            ) else { return false }
        }
        return true
    }
}

/// Lock-protected, first-write-wins record of the host policy outcome that ended one attempt's transport.
/// A denial also runs its handler once, which cancels the attempt in flight.
nonisolated final class DownloadPolicyRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var denial: HostNetworkPolicyOutcome?
    private var handler: (@Sendable () -> Void)?

    var firstDenial: HostNetworkPolicyOutcome? {
        lock.withLock { denial }
    }

    /// The one way a download module refuses a call: records `outcome`, then throws what the recorder holds.
    /// That is the first outcome recorded, so the runner never sees an outcome the recorder lacks.
    func deny(_ outcome: HostNetworkPolicyOutcome) throws -> Never {
        throw record(outcome)
    }

    /// Stores `newOutcome` when no outcome was recorded yet, then runs the handler once. Returns the recorded
    /// outcome. The store happens under the lock before the handler runs, so a handler always sees it.
    @discardableResult
    func record(_ newOutcome: HostNetworkPolicyOutcome) -> HostNetworkPolicyOutcome {
        let (recorded, handlerToRun): (HostNetworkPolicyOutcome, (@Sendable () -> Void)?) = lock.withLock {
            if let denial { return (denial, nil) }
            denial = newOutcome
            return (newOutcome, handler)
        }
        handlerToRun?()
        return recorded
    }

    /// Runs `action` once a denial is recorded, or now when one already was.
    func onFirstDenial(_ action: @escaping @Sendable () -> Void) {
        let runNow: Bool = lock.withLock {
            if denial != nil { return true }
            handler = action
            return false
        }
        if runNow { action() }
    }
}

/// Transport for one download attempt. It refuses every request once the path stops admitting bulk
/// downloads, and it refuses every later request after the first denial, so a plugin that swallows the
/// error cannot keep fetching. The system's own refusal of a metered or Low Data Mode path is read from
/// the URL error and recorded the same way.
nonisolated final class DownloadNetModule: NetModule, ProfiledNetModule, ProfiledNetCapabilities, Sendable {
    private let inner: any NetModule
    private let gate: any DownloadAdmissionGate
    private let recorder: DownloadPolicyRecorder

    init(inner: any NetModule, gate: any DownloadAdmissionGate, recorder: DownloadPolicyRecorder) {
        self.inner = inner
        self.gate = gate
        self.recorder = recorder
    }

    func fetch(request: NetRequest, context: NetworkOperationContext) async throws -> NetResponse {
        try await admitted(context: context) { try await inner.fetch(request: request, context: context) }
    }

    /// The v3 transport goes through the same admission, recording and URL-error mapping as `fetch`, never
    /// straight to the inner transport.
    func fetch(request: NetRequestV3, context: NetworkOperationContext) async throws -> NetResponseV3 {
        let profiled = try profiledInner()
        return try await admitted(context: context) { try await profiled.fetch(request: request, context: context) }
    }

    /// A batch is admitted once, before any request takes a place in a host queue; each result then goes through
    /// the same recording and URL-error mapping as a single `fetch`. The inner transport enqueues in index order
    /// and withdraws what is still waiting when this task is cancelled.
    func fetchBatch(
        requests: [NetRequestV3],
        context: NetworkOperationContext,
        onResult: @escaping @Sendable (Int, Result<NetResponseV3, Error>) -> Void
    ) async throws -> [Result<NetResponseV3, Error>] {
        let profiled = try profiledInner()
        try checkAdmission(context)
        let results = try await profiled.fetchBatch(requests: requests, context: context) { index, result in
            onResult(index, self.recorded(result))
        }
        return results.map { recorded($0) }
    }

    func beginInvocation(context: NetworkOperationContext) {
        (inner as? any ProfiledNetModule)?.beginInvocation(context: context)
    }

    func finishInvocation(context: NetworkOperationContext) {
        (inner as? any ProfiledNetModule)?.finishInvocation(context: context)
    }

    var supportsPacing: Bool { (inner as? any ProfiledNetCapabilities)?.supportsPacing ?? false }
    var supportsRequestProfiles: Bool { (inner as? any ProfiledNetCapabilities)?.supportsRequestProfiles ?? false }

    private func profiledInner() throws -> any ProfiledNetModule {
        guard let profiled = inner as? any ProfiledNetModule else {
            throw ItoError.hostModuleError(domain: "net", message: "ProfiledNetModule not provided")
        }
        return profiled
    }

    private func checkAdmission(_ context: NetworkOperationContext) throws {
        if let denial = recorder.firstDenial { throw denial }
        // A context stamped under an earlier policy revision never decides for the current one: the attempt
        // is queued again and rebuilds its contexts under the revision in force.
        if !gate.isCurrent(context) {
            try recorder.deny(.deferred(.policyChanged))
        }
        if case .wait(let wait) = gate.admission() {
            try recorder.deny(wait.policyOutcome)
        }
    }

    private func admitted<Response: Sendable>(
        context: NetworkOperationContext,
        _ transfer: () async throws -> Response
    ) async throws -> Response {
        try checkAdmission(context)
        do {
            return try await transfer()
        } catch {
            throw recorded(error)
        }
    }

    private func recorded(_ result: Result<NetResponseV3, Error>) -> Result<NetResponseV3, Error> {
        if case .failure(let error) = result { return .failure(recorded(error)) }
        return result
    }

    /// The error to throw for `error`: a policy or system path refusal is recorded (the first one wins) and
    /// replaces it; anything else is unchanged.
    private func recorded(_ error: any Error) -> any Error {
        if let wrapped = error as? ProfiledNetTransportError {
            let outcome: HostNetworkPolicyOutcome?
            if let urlError = wrapped.underlying as? URLError {
                outcome = Self.denial(for: urlError)
            } else if let policy = wrapped.underlying as? HostNetworkPolicyOutcome {
                outcome = policy
            } else if case ItoError.networkPolicy(let policy) = wrapped.underlying {
                outcome = policy
            } else {
                outcome = nil
            }
            guard let outcome else { return error }
            return ProfiledNetTransportError(underlying: recorder.record(outcome), meta: wrapped.meta)
        }
        if let urlError = error as? URLError, let outcome = Self.denial(for: urlError) {
            return recorder.record(outcome)
        }
        return error
    }

    /// The outcome the system reports for a path that bulk downloads wait out. Other URL errors keep
    /// their own meaning.
    static func denial(for error: URLError) -> HostNetworkPolicyOutcome? {
        switch error.networkUnavailableReason {
        case .expensive?:
            return .deferred(.expensivePath)
        case .constrained?:
            return .deferred(.constrainedPath)
        default:
            return nil
        }
    }
}

/// Answers every Cloudflare challenge with a refusal. Downloads never solve challenges, so they can
/// never cancel or present one for the reader. A clearance the reader already earned stays usable: the
/// host's WebKit user agent is read, never changed, so the clearance's requests match.
nonisolated struct RefusingCloudflareHandler: AppNetCloudflareHandling {
    let recorder: DownloadPolicyRecorder
    let userAgent: WebKitUserAgent

    nonisolated func cachedUserAgent(for host: String) async throws -> String {
        try await userAgent.value() ?? ""
    }

    nonisolated func resolveChallenge(for url: URL, authority: NetworkRequestAuthority?) async throws -> AppNetCloudflareResolution {
        try recorder.deny(.foregroundPermissionRequired)
    }
}

/// Refuses every web view request a plugin makes during a download. Downloads never load pages.
nonisolated struct DownloadWebviewModule: WebviewModule {
    let recorder: DownloadPolicyRecorder

    func loadUrl(request: WebviewRequest, context: NetworkOperationContext) async throws -> WebviewResponse {
        try recorder.deny(.foregroundPermissionRequired)
    }

    func executeJs(script: String, context: NetworkOperationContext) async throws -> String {
        try recorder.deny(.foregroundPermissionRequired)
    }
}

extension PluginRunnerHostModules {
    /// The modules of one download attempt: the bulk transport with Cloudflare refused, and a web view
    /// that refuses. Both report to the attempt's recorder. `declaredSites` are the source's site origins
    /// (`AppNetModule.siteOrigins(declaredBy:)`) a v3 `followWithinSite` redirect may reach; empty refuses all.
    @MainActor
    static func download(
        pluginID: String,
        cookieJar: PluginCookieJar,
        trust: PluginTrustStore,
        gate: any DownloadAdmissionGate,
        recorder: DownloadPolicyRecorder,
        userAgent: WebKitUserAgent,
        declaredSites: Set<String> = [],
        scheduler: HostRequestScheduler? = nil
    ) -> PluginRunnerHostModules {
        let transport = AppNetModule(
            configuration: .bulkDownload(allowingExpensiveAccess: gate.allowsExpensiveTransport),
            cloudflare: RefusingCloudflareHandler(recorder: recorder, userAgent: userAgent),
            retryLogger: OSLogAppNetRetryLogger(),
            pluginID: pluginID,
            cookieJar: cookieJar,
            trust: trust,
            admitContext: { context in
                if let denial = recorder.firstDenial { throw denial }
                guard gate.isCurrent(context) else { try recorder.deny(.deferred(.policyChanged)) }
                if case .wait(let reason) = gate.admission() { try recorder.deny(reason.policyOutcome) }
            },
            declaredSites: declaredSites,
            scheduler: scheduler
        )
        return PluginRunnerHostModules(
            net: DownloadNetModule(inner: transport, gate: gate, recorder: recorder),
            webview: DownloadWebviewModule(recorder: recorder)
        )
    }
}
