import Combine
import Foundation
import ito_runner

/// The cookie coordinator of one site partition of a source, as `SourceWebsiteContexts.cookieCoordinator(for:site:cookieJar:)`
/// returns it. The module and the page solver ask for it by the operation's context and the declared site.
typealias VerificationCookieCoordinatorProvider = @Sendable @MainActor (NetworkOperationContext, String) throws -> SourceCookieCoordinator

/// Verification leases and Turnstile solves for one installed plugin, over its declared https site only.
///
/// A source that meets a human-verification wall asks for a lease, has the host solve the widget, completes the
/// check with its own request, and only then does the host publish a new generation for every waiting invocation.
/// The host decides what counts as done: the plugin's claim of success is not enough, the site's cookie must have
/// been written since the lease was granted. No token, cookie, site key or URL is ever logged or kept.
nonisolated final class AppVerificationModule: VerificationModule, @unchecked Sendable {
    private struct ActiveSolve {
        let invocation: SourceVerificationCoordinator.Invocation
        let task: Task<String, Error>
    }

    private final class LiveInvocation: @unchecked Sendable {
        private let lock = NSLock()
        private var refusal: Error?
        var firstRefusal: Error? { lock.withLock { refusal } }
        func record(_ error: Error) { lock.withLock { if refusal == nil { refusal = error } } }
    }

    private struct Observations {
        let authority: AnyCancellable
        let trust: PluginTrustObservation?
    }

    private let pluginID: String
    private let declaredSites: Set<String>
    private let contexts: PluginNetworkContexts
    private let trustIsCurrent: @Sendable () -> Bool
    private let coordinator: SourceVerificationCoordinator
    private let artifactIdentity: String
    private let trustGeneration: UUID
    private let cookieCoordinator: VerificationCookieCoordinatorProvider
    private let solver: any TurnstileSolving
    private let hasActivePins: @Sendable () throws -> Bool
    private let observeTrustChanges: (@Sendable (@escaping @Sendable () -> Void) -> PluginTrustObservation)?
    private let lock = NSLock()
    private var invocations: [SourceVerificationCoordinator.Invocation: LiveInvocation] = [:]
    private var observations: [SourceVerificationCoordinator.Invocation: Observations] = [:]
    private var solves: [UUID: ActiveSolve] = [:]

    /// - Parameters:
    ///   - websiteURL: the manifest's website; its https origin is the only site this module serves.
    ///   - coordinator: shared by every runner, so that concurrent invocations of one plugin elect one leader.
    ///   - cookieCoordinator: gives the cookie coordinator the lease's cookie watch and the page use.
    ///   - solver: solves the widget. The app passes a `WebKitTurnstileSolver`.
    ///   - hasActivePins: whether this plugin has certificate pins. WebKit cannot enforce a pin, so a pinned plugin's
    ///     verification page is refused rather than loaded unpinned.
    init(
        pluginID: String,
        artifactIdentity: String,
        websiteURL: String?,
        trustGeneration: UUID,
        contexts: PluginNetworkContexts,
        trustIsCurrent: @escaping @Sendable () -> Bool,
        coordinator: SourceVerificationCoordinator,
        cookieCoordinator: @escaping VerificationCookieCoordinatorProvider,
        solver: any TurnstileSolving,
        hasActivePins: @escaping @Sendable () throws -> Bool,
        observeTrustChanges: (@Sendable (@escaping @Sendable () -> Void) -> PluginTrustObservation)? = nil
    ) {
        self.pluginID = pluginID
        declaredSites = AppNetModule.siteOrigins(declaredBy: websiteURL)
        self.contexts = contexts
        self.trustIsCurrent = trustIsCurrent
        self.coordinator = coordinator
        self.artifactIdentity = artifactIdentity
        self.trustGeneration = trustGeneration
        self.cookieCoordinator = cookieCoordinator
        self.solver = solver
        self.hasActivePins = hasActivePins
        self.observeTrustChanges = observeTrustChanges
    }

    // MARK: Lifecycle

    func beginInvocation(context: NetworkOperationContext) {
        guard context.sourceID == pluginID,
              contexts.liveScope(pluginID: pluginID) == context.authorizationScope,
              trustIsCurrent() else { return }
        let contexts = self.contexts
        let pluginID = self.pluginID
        let trustIsCurrent = self.trustIsCurrent
        let invocation = SourceVerificationCoordinator.invocation(context)
        let live = LiveInvocation()
        lock.withLock { invocations[invocation] = live }
        coordinator.beginInvocation(context: context) {
            contexts.liveScope(pluginID: pluginID) == context.authorizationScope && trustIsCurrent()
        }
        let authority = NetworkRequestAuthority(contexts: contexts, context: context)
        let changed: @Sendable () -> Void = { [weak self, weak live] in
            guard let self, let live else { return }
            do {
                try self.checkCurrent(context)
                try authority.checkLiveSurface()
            } catch {
                live.record(error)
                self.finishInvocation(context: context)
            }
        }
        // Install before any cookie hydration and recheck after registration, closing both observation gaps.
        let authorityObservation = authority.changes.sink { _ in changed() }
        let trustObservation = observeTrustChanges?(changed)
        let retained = lock.withLock {
            guard invocations[invocation] === live else { return false }
            observations[invocation] = Observations(authority: authorityObservation, trust: trustObservation)
            return true
        }
        if !retained { authorityObservation.cancel(); trustObservation?.cancel() }
        changed()
    }

    /// Also the cancellation path: the runner calls it as soon as the call is cancelled. It revokes the invocation's
    /// leases first, so nothing the page or a pending completion produces afterwards can publish, then ends the
    /// invocation's page.
    func finishInvocation(context: NetworkOperationContext) {
        let invocation = SourceVerificationCoordinator.invocation(context)
        coordinator.finishInvocation(context: context)
        let ending = lock.withLock { () -> ([Task<String, Error>], Observations?) in
            invocations[invocation] = nil
            let observation = observations.removeValue(forKey: invocation)
            let ending = solves.filter { $0.value.invocation == invocation }
            for id in ending.keys { solves[id] = nil }
            return (ending.values.map(\.task), observation)
        }
        ending.0.forEach { $0.cancel() }
        ending.1?.authority.cancel()
        ending.1?.trust?.cancel()
    }

    // MARK: Calls

    func call(request: VerificationRequestV1, context: NetworkOperationContext) async throws -> VerificationValueV1 {
        try check(context)
        switch request {
        case let .status(site, scope):
            let key = try makeKey(site: site, scope: scope, context: context)
            return .status(generation: try coordinator.status(key, context: context))
        case let .acquire(site, scope, observed):
            return try await acquire(key: try makeKey(site: site, scope: scope, context: context), observed: observed, context: context)
        case let .solveTurnstile(lease, challengeURL, siteKey, action, cdata):
            let token = try await solve(
                leaseToken: lease, challengeURL: challengeURL, siteKey: siteKey, action: action, cdata: cdata,
                context: context
            )
            return .turnstileToken(token: token)
        case let .complete(lease, ack, requireCookie):
            return try await complete(leaseToken: lease, ack: ack, requireCookie: requireCookie, context: context)
        case let .fail(lease, _):
            // Every reason is an accepted failure: the site is cooled down so that a loop cannot hammer it.
            let held = try coordinator.lease(token: lease, context: context)
            try coordinator.fail(held, context: context)
            return .released
        }
    }

    private func acquire(
        key: SourceVerificationCoordinator.Key, observed: String?, context: NetworkOperationContext
    ) async throws -> VerificationValueV1 {
        let authority = NetworkRequestAuthority(contexts: contexts, context: context)
        let access = try await coordinator.acquire(key, observed: observed, context: context) {
            do { try authority.checkInteractive(); return nil } catch { return error }
        }
        try check(context)
        switch access {
        case .verified(let generation):
            return .verified(generation: generation, persisted: nil)
        case .lease(let lease):
            // The cookie watch begins before the plugin holds the lease, so no write it causes can precede it.
            do {
                let window = try await beginWatch(site: lease.key.site, context: context)
                try check(context)
                try coordinator.attach(window, to: lease, context: context)
            } catch {
                try? coordinator.release(lease, context: context)
                throw error
            }
            return .lease(
                id: lease.token,
                expiresInMilliseconds: UInt64(max(1, min(300_000, ((lease.expiresAt - coordinator.currentTime) * 1_000).rounded(.down))))
            )
        }
    }

    private func solve(
        leaseToken: String, challengeURL: String, siteKey: String, action: String?, cdata: String?,
        context: NetworkOperationContext
    ) async throws -> String {
        let lease = try coordinator.lease(token: leaseToken, context: context)
        // WebKit cannot enforce this source's certificate pins, so its page is not loaded at all.
        try checkPins()
        guard let url = URL(string: challengeURL), AppNetModule.siteOrigin(of: url) == lease.key.site,
              Self.isToken(siteKey, maximum: 128), siteKey.utf8.count >= 1,
              action.map({ Self.isToken($0, maximum: 32) }) ?? true,
              cdata.map({ Self.isToken($0, maximum: 255) }) ?? true else {
            throw ProtectedSourceError(code: .invalidRequest)
        }
        try NetworkRequestAuthority(contexts: contexts, context: context).checkInteractive()

        let request = TurnstileSolveRequest(site: lease.key.site, challengeURL: url, siteKey: siteKey, action: action, cdata: cdata)
        let solver = self.solver
        let invocation = SourceVerificationCoordinator.invocation(context)
        let id = UUID()
        guard let live = lock.withLock({ invocations[invocation] }) else { throw ProtectedSourceError(code: .staleContext) }
        let task = Task {
            try self.check(context)
            return try await solver.solve(request, context: context, admission: {
                try self.check(context)
                try self.checkPins()
                try NetworkRequestAuthority(contexts: self.contexts, context: context).checkInteractive()
                _ = try self.coordinator.lease(token: leaseToken, context: context)
            })
        }
        let registered = lock.withLock {
            guard invocations[invocation] === live else { return false }
            solves[id] = ActiveSolve(invocation: invocation, task: task)
            return true
        }
        guard registered else {
            task.cancel()
            throw ProtectedSourceError(code: .staleContext)
        }
        defer { lock.withLock { solves[id] = nil } }
        let token: String
        do {
            token = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch {
            if let refusal = live.firstRefusal { throw refusal }
            throw error
        }
        // A token that arrives after the lease was revoked or the invocation was cancelled is dropped, not returned.
        try check(context)
        _ = try coordinator.lease(token: leaseToken, context: context)
        return token
    }

    private func complete(
        leaseToken: String, ack: VerificationAckV1, requireCookie: CookieRequirementV1, context: NetworkOperationContext
    ) async throws -> VerificationValueV1 {
        guard ack.success, (200...299).contains(ack.status) else {
            throw ProtectedSourceError(code: .invalidRequest)
        }
        let lease = try coordinator.lease(token: leaseToken, context: context)
        guard let url = URL(string: requireCookie.url), let origin = AppNetModule.siteOrigin(of: url) else {
            throw ProtectedSourceError(code: .invalidRequest)
        }
        guard origin == lease.key.site else { throw ProtectedSourceError(code: .siteNotPermitted) }
        let window = try coordinator.window(of: lease, context: context)
        let report = try await observeWrite(
            named: requireCookie.name, url: url, site: lease.key.site, since: window, context: context
        )
        try check(context)
        // The site's cookie must have been written since the lease was granted: one that merely exists is stale.
        guard report.observation == .written else { throw ProtectedSourceError(code: .cookieRequirementUnmet) }
        let generation = try coordinator.publish(lease, context: context)
        return .verified(generation: generation, persisted: report.persisted)
    }

    // MARK: Cookie watch

    @MainActor
    private func beginWatch(site: String, context: NetworkOperationContext) async throws -> SourceCookieCoordinator.WatchWindow {
        let cookies = try cookieCoordinator(context, site)
        guard await cookies.hydrate() else { throw ProtectedSourceError(code: .cookieStoreUnavailable) }
        return await cookies.beginWatchWindow()
    }

    @MainActor
    private func observeWrite(
        named name: String, url: URL, site: String, since window: SourceCookieCoordinator.WatchWindow, context: NetworkOperationContext
    ) async throws -> SourceCookieCoordinator.WriteReport {
        let cookies = try cookieCoordinator(context, site)
        return await cookies.observeWrite(named: name, for: url, since: window)
    }

    // MARK: Validation

    private func check(_ context: NetworkOperationContext) throws {
        try Task.checkCancellation()
        try checkCurrent(context)
    }

    private func checkCurrent(_ context: NetworkOperationContext) throws {
        guard context.sourceID == pluginID else { throw ProtectedSourceError(code: .missingContext) }
        guard contexts.liveScope(pluginID: pluginID) == context.authorizationScope, trustIsCurrent() else {
            throw ProtectedSourceError(code: .staleContext)
        }
        let active = lock.withLock { invocations[SourceVerificationCoordinator.invocation(context)] != nil }
        guard active, coordinator.isActive(context) else { throw ProtectedSourceError(code: .staleContext) }
    }

    private func checkPins() throws {
        do {
            guard try !hasActivePins() else { throw ProtectedSourceError(code: .verificationUnavailablePinned) }
        } catch {
            // Unknown pin state is never permission to load an unpinned WebKit page.
            throw ProtectedSourceError(code: .verificationUnavailablePinned)
        }
    }

    private func makeKey(site: String, scope: String, context: NetworkOperationContext) throws -> SourceVerificationCoordinator.Key {
        guard let url = URL(string: site), let origin = AppNetModule.siteOrigin(of: url),
              Self.isScope(scope) else { throw ProtectedSourceError(code: .invalidRequest) }
        guard declaredSites.contains(origin) else { throw ProtectedSourceError(code: .siteNotPermitted) }
        // The authorization scope is the operation's own: an account change starts every namespace afresh.
        let namespace = SourceVerificationCoordinator.Namespace(
            pluginID: pluginID, artifactIdentity: artifactIdentity,
            authorizationScope: context.authorizationScope, trustGeneration: trustGeneration
        )
        return SourceVerificationCoordinator.Key(namespace: namespace, site: origin, scope: scope)
    }

    /// `[a-z0-9._-]{1,32}`.
    private static func isScope(_ value: String) -> Bool {
        (1...32).contains(value.utf8.count) && value.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || [46, 95, 45].contains($0)
        }
    }

    /// `[A-Za-z0-9_-]` up to `maximum` bytes.
    private static func isToken(_ value: String, maximum: Int) -> Bool {
        value.utf8.count <= maximum && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45
        }
    }
}
