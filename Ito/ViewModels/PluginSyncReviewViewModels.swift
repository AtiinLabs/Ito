import Combine
import Foundation
import ito_runner

// MARK: - Waiting Changes

/// Waiting and paused changes of one server, with the two resolutions the backend offers for paused work, and the
/// deliveries whose outcome Ito cannot know. A load that cannot read the queue shows an error, never an empty list.
/// An unknown outcome is released only by the person, after checking the server; Ito never retries it on its own and
/// never says the earlier request was undone.
@MainActor
final class PluginWaitingChangesViewModel: ObservableObject {
    enum Failure: Equatable {
        case loadFailed
        case retryFailed
        case discardFailed
        /// Resolving a "needs a check" item did not finish. The list shows what still needs a check.
        case resolveFailed
        /// The server, account or item changed after the screen loaded; nothing was acted on.
        case outcomeChanged
    }

    enum Phase: Equatable {
        case loading
        case ready
        case unavailable
        case working
        case failed(Failure)
    }

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var paused: [PluginSyncQueuedChange] = []
    @Published private(set) var waiting: [PluginSyncQueuedChange] = []
    /// Deliveries whose outcome is unknown, series first in title order, then the server-wide one.
    @Published private(set) var unknown: [PluginSyncUnknownOutcome] = []
    /// The server the queue belongs to, for display only. Never logged.
    @Published private(set) var serverAddress = ""

    private let pluginID: String
    private let authority: PluginSyncSettingsManaging
    private let store: PluginSyncSettingsStoring
    private let services: PluginSyncReviewServicing
    private var generation = 0
    /// The binding the shown outcomes were read under. A resolution names this one, never a fresh capture, so a
    /// server or account change after loading is rejected instead of releasing the wrong thing.
    private var loadedBinding: PluginOriginBinding?

    init(pluginID: String, authority: PluginSyncSettingsManaging, store: PluginSyncSettingsStoring,
         services: PluginSyncReviewServicing) {
        self.pluginID = pluginID
        self.authority = authority
        self.store = store
        self.services = services
    }

    var canResolvePaused: Bool { phase != .working && phase != .loading && phase != .unavailable && !paused.isEmpty }

    func canResolveUnknown(_ outcome: PluginSyncUnknownOutcome) -> Bool {
        phase != .working && phase != .loading && phase != .unavailable && loadedBinding != nil
            && unknown.contains(outcome)
    }

    func load() async {
        generation += 1
        phase = .loading
        await refresh(token: generation, outcome: nil)
    }

    func retryPaused() async {
        guard canResolvePaused else { return }
        let pluginID = pluginID
        await perform(failure: .retryFailed) { try await self.store.reauthorizePaused(pluginID: pluginID, now: Date()) }
    }

    func discardPaused() async {
        guard canResolvePaused else { return }
        let pluginID = pluginID
        await perform(failure: .discardFailed) { try await self.store.discardPaused(pluginID: pluginID) }
    }

    /// Releases one "needs a check" item after the person checked the server. A server-wide item ignores the
    /// resolution and only releases the server.
    func resolveUnknown(_ outcome: PluginSyncUnknownOutcome, _ resolution: PluginSyncUnknownResolution) async {
        guard canResolveUnknown(outcome), let binding = loadedBinding else { return }
        await perform(failure: .resolveFailed) {
            try await self.services.resolveUnknown(expected: binding, outcomeID: outcome.id, resolution: resolution)
        }
    }

    private func perform(failure: Failure, _ work: () async throws -> Void) async {
        generation += 1
        let token = generation
        phase = .working
        var outcome: Failure?
        do {
            try await work()
        } catch PluginOriginError.staleBinding {
            outcome = .outcomeChanged
        } catch {
            outcome = failure
        }
        await refresh(token: token, outcome: outcome)
    }

    /// Re-reads the queue even after a failed action, so the screen never shows work that is already gone.
    private func refresh(token: Int, outcome: Failure?) async {
        let binding: PluginOriginBinding
        do {
            binding = try authority.captureBinding(pluginID: pluginID, use: .sync)
        } catch {
            guard token == generation else { return }
            clear()
            phase = .unavailable
            return
        }
        let changes = try? await services.queuedChanges(expected: binding)
        let outcomes = try? await services.unknownOutcomes(expected: binding)
        guard token == generation else { return }
        serverAddress = binding.base.url.absoluteString
        guard let changes, let outcomes else {
            clear()
            phase = .failed(.loadFailed)
            return
        }
        loadedBinding = binding
        paused = changes.filter { $0.pauseReason != nil }
        waiting = changes.filter { $0.pauseReason == nil }
        unknown = outcomes
        phase = outcome.map { Phase.failed($0) } ?? .ready
    }

    private func clear() {
        loadedBinding = nil
        paused = []
        waiting = []
        unknown = []
    }
}

// MARK: - Send My Library

/// One-time, explicit back-fill of library membership. Previewing is read-only; Send queues exactly what was previewed.
@MainActor
final class PluginSendLibraryViewModel: ObservableObject {
    enum Failure: Equatable {
        case previewFailed
        case sendFailed
        case serverChanged
    }

    enum Phase: Equatable {
        case loading
        case ready
        case sending
        case unavailable
        case failed(Failure)
    }

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var preview: PluginSendLibraryPreview?
    @Published private(set) var serverAddress = ""
    @Published private(set) var accountLabel: String?

    private let pluginID: String
    private let authority: PluginSyncSettingsManaging
    private let services: PluginSyncReviewServicing
    private var binding: PluginOriginBinding?
    private var generation = 0

    init(pluginID: String, authority: PluginSyncSettingsManaging, services: PluginSyncReviewServicing) {
        self.pluginID = pluginID
        self.authority = authority
        self.services = services
    }

    var canSend: Bool { phase == .ready && (preview?.addCount ?? 0) > 0 }

    func load() async {
        generation += 1
        phase = .loading
        await refresh(token: generation, outcome: nil)
    }

    /// Returns true once the backend accepted the previewed membership. A failure leaves the screen open with
    /// a freshly read preview, so the counts always describe the library as it is now.
    func send() async -> Bool {
        guard canSend, let binding, let preview else { return false }
        generation += 1
        let token = generation
        phase = .sending
        do {
            try await services.sendLibrary(expected: binding, preview: preview)
            guard token == generation else { return false }
            return true
        } catch {
            let failure: Failure = (error as? PluginOriginError) == .staleBinding ? .serverChanged : .sendFailed
            await refresh(token: token, outcome: failure)
            return false
        }
    }

    private func refresh(token: Int, outcome: Failure?) async {
        let captured: PluginOriginBinding
        do {
            captured = try authority.captureBinding(pluginID: pluginID, use: .sync)
        } catch {
            guard token == generation else { return }
            binding = nil
            preview = nil
            phase = .unavailable
            return
        }
        let fresh = try? await services.sendLibraryPreview(expected: captured)
        guard token == generation else { return }
        binding = captured
        serverAddress = captured.base.url.absoluteString
        accountLabel = authority.accountLabel(pluginID: pluginID)
        guard let fresh else {
            preview = nil
            phase = .failed(.previewFailed)
            return
        }
        preview = fresh
        phase = outcome.map { Phase.failed($0) } ?? .ready
    }
}

// MARK: - Match Server State

/// Explicit, confirmed, destructive copy of the server's state into Ito. The preview lists every lowering change;
/// Apply is available only from a complete preview, and an unknown earlier delivery blocks it rather than guessing.
@MainActor
final class PluginMatchServerStateViewModel: ObservableObject {
    enum Failure: Equatable {
        case previewFailed
        /// The request failed after it may have started; whether anything was applied is not known.
        case applyUnconfirmed
        case superseded
        case serverChanged
    }

    enum Phase: Equatable {
        case loading
        case ready
        case applying
        /// An earlier change may or may not have reached the server, so no authoritative state exists.
        case blockedUnknown
        case unavailable
        case failed(Failure)
    }

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var preview: PluginMatchPreview?
    @Published private(set) var serverAddress = ""
    @Published private(set) var accountLabel: String?

    private let pluginID: String
    private let authority: PluginSyncSettingsManaging
    private let services: PluginSyncReviewServicing
    private var binding: PluginOriginBinding?
    private var generation = 0

    init(pluginID: String, authority: PluginSyncSettingsManaging, services: PluginSyncReviewServicing) {
        self.pluginID = pluginID
        self.authority = authority
        self.services = services
    }

    var canApply: Bool { phase == .ready && preview?.isEmpty == false }

    /// Lowering kinds first, in the order the board lists them, then additions.
    var groups: [PluginMatchChangeGroup] {
        guard let preview else { return [] }
        return PluginMatchChangeKind.allCases.compactMap { kind in preview.groups.first { $0.kind == kind && !$0.changes.isEmpty } }
    }

    func count(of kind: PluginMatchChangeKind) -> Int { preview?.count(of: kind) ?? 0 }

    func load() async {
        generation += 1
        phase = .loading
        await refresh(token: generation)
    }

    /// Returns true only when the backend reports the confirmed changes were applied.
    func apply() async -> Bool {
        guard canApply, let binding, let preview else { return false }
        generation += 1
        let token = generation
        phase = .applying
        let result: PluginMatchApplyResult
        do {
            result = try await services.applyMatch(expected: binding, preview: preview)
        } catch {
            guard token == generation else { return false }
            phase = .failed((error as? PluginOriginError) == .staleBinding ? .serverChanged : .applyUnconfirmed)
            return false
        }
        guard token == generation else { return false }
        switch result {
        case .applied:
            return true
        case .blockedUnknown:
            phase = .blockedUnknown
        case .superseded:
            phase = .failed(.superseded)
        }
        return false
    }

    private func refresh(token: Int) async {
        let captured: PluginOriginBinding
        do {
            captured = try authority.captureBinding(pluginID: pluginID, use: .sync)
        } catch {
            guard token == generation else { return }
            binding = nil
            preview = nil
            phase = .unavailable
            return
        }
        let result = try? await services.matchPreview(expected: captured)
        guard token == generation else { return }
        binding = captured
        serverAddress = captured.base.url.absoluteString
        accountLabel = authority.accountLabel(pluginID: pluginID)
        switch result {
        case .ready(let fresh):
            preview = fresh
            phase = .ready
        case .blockedUnknown:
            preview = nil
            phase = .blockedUnknown
        case nil:
            preview = nil
            phase = .failed(.previewFailed)
        }
    }
}
