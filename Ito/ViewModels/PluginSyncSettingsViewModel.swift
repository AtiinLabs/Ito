import Combine
import Foundation
import ito_runner

/// The subset of `PluginSiteAuthority` the sync screens may call. The authority revalidates every write.
nonisolated protocol PluginSyncSettingsManaging: AnyObject, Sendable {
    func captureBinding(pluginID: String, use: OriginUse) throws -> PluginOriginBinding
    func effectiveTopics(pluginID: String, supportedOutbound: PluginSyncOutboundTopics,
                         supportedInbound: PluginSyncInboundTopics) throws -> PluginSyncConfiguration
    /// The account label the plugin declares for the current server, when it has one. Display only.
    func accountLabel(pluginID: String) -> String?
    @discardableResult
    func setTopicApproval(expected: PluginOriginBinding, outbound: PluginSyncOutboundTopics,
                          inbound: PluginSyncInboundTopics, approved: Bool, now: Date) async throws -> PluginOriginBinding
}

extension PluginSiteAuthority: PluginSyncSettingsManaging {}

/// The subset of `PluginSyncStore` the sync screens read and resolve paused work through.
nonisolated protocol PluginSyncSettingsStoring: AnyObject, Sendable {
    func summaries() async throws -> [PluginSyncSummary]
    func reauthorizePaused(pluginID: String, now: Date) async throws
    func discardPaused(pluginID: String) async throws
}

extension PluginSyncStore: PluginSyncSettingsStoring {}

/// Outbound rows in display order. Each maps to one bit of the stored outbound mask.
nonisolated enum PluginSyncSendTopic: CaseIterable, Hashable, Sendable {
    case library, categories, readState, pageProgress, bookmarks

    var mask: PluginSyncOutboundTopics {
        switch self {
        case .library: return .library
        case .categories: return .categories
        case .readState: return .readState
        case .pageProgress: return .pageProgress
        case .bookmarks: return .bookmarks
        }
    }
}

/// Inbound rows in display order. Remote categories arrive with library membership, so one row governs both.
nonisolated enum PluginSyncReceiveTopic: CaseIterable, Hashable, Sendable {
    case libraryAndCategories, readState

    var mask: PluginSyncInboundTopics {
        switch self {
        case .libraryAndCategories: return .libraryAndCategories
        case .readState: return .readState
        }
    }
}

@MainActor
final class PluginSyncSettingsViewModel: ObservableObject {
    enum Failure: Equatable {
        case updateFailed
        case syncFailed
    }

    enum Phase: Equatable {
        case loading
        case ready
        /// The plugin has no sync consent or its state cannot be read. Nothing is shown as on.
        case unavailable
        case syncing
        case failed(Failure)
    }

    @Published private(set) var phase: Phase = .loading
    /// How many deliveries have an unknown outcome and wait for the person in Waiting Changes. A read that
    /// fails shows none here; the Waiting Changes screen itself reports unreadable state.
    @Published private(set) var unknownCount = 0
    /// Effective outbound topics: plugin support ∩ stored preference ∩ current approval.
    @Published private(set) var sendOn: Set<PluginSyncSendTopic> = []
    /// Effective inbound topics: plugin support ∩ stored preference ∩ current approval.
    @Published private(set) var receiveOn: Set<PluginSyncReceiveTopic> = []
    @Published private(set) var summary: PluginSyncSummary?
    /// Carries the full server base for display only. Never logged.
    @Published private(set) var binding: PluginOriginBinding?
    @Published private(set) var accountLabel: String?

    let pluginID: String
    /// The plugin's display name. Data, not translated.
    let pluginName: String
    let supportedOutbound: PluginSyncOutboundTopics
    let supportedInbound: PluginSyncInboundTopics
    private let authority: PluginSyncSettingsManaging
    private let store: PluginSyncSettingsStoring
    private let services: PluginSyncReviewServicing
    private let mappings: PluginCategoryMappingStoring
    private let localCategories: PluginLocalCategorizing
    private let runManualSync: @Sendable (String) async throws -> Void
    /// Advances on every action so a stale completion cannot publish over newer state.
    private var generation = 0

    init(pluginID: String, pluginName: String,
         supportedOutbound: PluginSyncOutboundTopics, supportedInbound: PluginSyncInboundTopics,
         authority: PluginSyncSettingsManaging, store: PluginSyncSettingsStoring,
         services: PluginSyncReviewServicing, mappings: PluginCategoryMappingStoring,
         localCategories: PluginLocalCategorizing,
         runManualSync: @escaping @Sendable (String) async throws -> Void) {
        self.pluginID = pluginID
        self.pluginName = pluginName
        self.supportedOutbound = supportedOutbound
        self.supportedInbound = supportedInbound
        self.authority = authority
        self.store = store
        self.services = services
        self.mappings = mappings
        self.localCategories = localCategories
        self.runManualSync = runManualSync
    }

    var sendRows: [PluginSyncSendTopic] {
        PluginSyncSendTopic.allCases.filter { supportedOutbound.contains($0.mask) }
    }

    var receiveRows: [PluginSyncReceiveTopic] {
        PluginSyncReceiveTopic.allCases.filter { supportedInbound.contains($0.mask) }
    }

    var anyTopicOn: Bool { !sendOn.isEmpty || !receiveOn.isEmpty }

    var canSyncNow: Bool { anyTopicOn && phase != .syncing && phase != .unavailable }

    /// Back-filling library membership only makes sense once library delivery is approved.
    var canSendLibrary: Bool { sendOn.contains(.library) && phase != .syncing && phase != .unavailable }

    /// Mapping applies when categories travel in either direction.
    var offersCategoryMapping: Bool {
        supportedOutbound.contains(.categories) || supportedInbound.contains(.libraryAndCategories)
    }

    var pendingCount: Int { summary?.pendingCount ?? 0 }

    var pausedCount: Int { summary?.pausedCount ?? 0 }

    func makeWaitingModel() -> PluginWaitingChangesViewModel {
        PluginWaitingChangesViewModel(pluginID: pluginID, authority: authority, store: store, services: services)
    }

    func makeSendLibraryModel() -> PluginSendLibraryViewModel {
        PluginSendLibraryViewModel(pluginID: pluginID, authority: authority, services: services)
    }

    func makeMatchModel() -> PluginMatchServerStateViewModel {
        PluginMatchServerStateViewModel(pluginID: pluginID, authority: authority, services: services)
    }

    func makeCategoryMappingModel() -> PluginCategoryMappingViewModel {
        PluginCategoryMappingViewModel(pluginID: pluginID, authority: authority, services: services,
                                       mappings: mappings, localCategories: localCategories)
    }

    func load() async {
        generation += 1
        let token = generation
        phase = .loading
        let refreshed = try? await snapshot()
        guard token == generation else { return }
        if let refreshed {
            apply(refreshed)
            phase = .ready
        } else {
            binding = nil
            accountLabel = nil
            unknownCount = 0
            phase = .unavailable
        }
    }

    func setSend(_ topic: PluginSyncSendTopic, on: Bool) async {
        guard let current = binding else { return }
        await perform(failure: .updateFailed) {
            try await self.authority.setTopicApproval(expected: current, outbound: topic.mask, inbound: [],
                                                      approved: on, now: Date())
        }
    }

    func setReceive(_ topic: PluginSyncReceiveTopic, on: Bool) async {
        guard let current = binding else { return }
        await perform(failure: .updateFailed) {
            try await self.authority.setTopicApproval(expected: current, outbound: [], inbound: topic.mask,
                                                      approved: on, now: Date())
        }
    }

    func syncNow() async {
        guard canSyncNow else { return }
        let pluginID = pluginID
        await perform(failure: .syncFailed, inFlight: .syncing) {
            try await self.runManualSync(pluginID)
        }
    }

    private struct Snapshot {
        let binding: PluginOriginBinding
        let configuration: PluginSyncConfiguration
        let accountLabel: String?
        let summary: PluginSyncSummary?
        let unknownCount: Int
    }

    private func snapshot() async throws -> Snapshot {
        let binding = try authority.captureBinding(pluginID: pluginID, use: .sync)
        let configuration = try authority.effectiveTopics(pluginID: pluginID,
            supportedOutbound: supportedOutbound, supportedInbound: supportedInbound)
        let label = authority.accountLabel(pluginID: pluginID)
        let summary = try await store.summaries().first { $0.pluginID == pluginID }
        let unknownCount = (try? await services.unknownOutcomes(expected: binding))?.count ?? 0
        return Snapshot(binding: binding, configuration: configuration, accountLabel: label, summary: summary,
                        unknownCount: unknownCount)
    }

    private func apply(_ snapshot: Snapshot) {
        binding = snapshot.binding
        accountLabel = snapshot.accountLabel
        sendOn = Set(sendRows.filter { snapshot.configuration.outbound.contains($0.mask) })
        receiveOn = Set(receiveRows.filter { snapshot.configuration.inbound.contains($0.mask) })
        summary = snapshot.summary
        unknownCount = snapshot.unknownCount
    }

    /// Runs one action, then re-reads authoritative state even on failure so a stale binding is never kept.
    private func perform(failure: Failure, inFlight: Phase? = nil, _ work: () async throws -> Void) async {
        generation += 1
        let token = generation
        if let inFlight { phase = inFlight }
        var outcome: Failure?
        do {
            try await work()
        } catch {
            outcome = failure
        }
        let refreshed = try? await snapshot()
        guard token == generation else { return }
        guard let refreshed else {
            binding = nil
            accountLabel = nil
            unknownCount = 0
            phase = .unavailable
            return
        }
        apply(refreshed)
        phase = outcome.map { Phase.failed($0) } ?? .ready
    }
}
