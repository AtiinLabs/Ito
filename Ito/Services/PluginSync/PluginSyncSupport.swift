import Foundation
import ito_runner

/// The authority operations the sync backend needs: capture a binding before IO and check it before
/// dispatch and publication. `PluginSiteAuthority` is the production conformer.
nonisolated protocol PluginSyncBindingAuthority: Sendable {
    func captureBinding(pluginID: String, use: OriginUse) throws -> PluginOriginBinding
    func checkBinding(_ binding: PluginOriginBinding) throws
}

extension PluginSiteAuthority: PluginSyncBindingAuthority {}

/// What a plugin supports for sync: its binary feature bits intersected with its declared `SyncInfo`.
/// Support alone is never permission; durable per-topic approval is checked in every transaction.
nonisolated struct PluginSyncSupport: Sendable, Equatable {
    let outbound: PluginSyncOutboundTopics
    let inbound: PluginSyncInboundTopics
    let pullScopes: Set<PullScope>
    /// Scoped remote categories: outbound category pushes and `sync_categories_v1` are available.
    let remoteCategories: Bool
    let maxEventsPerPush: Int

    static let hardMaximumEvents = 64

    init(features: PluginFeatures, info: SyncInfo) {
        var out: PluginSyncOutboundTopics = []
        var inbound: PluginSyncInboundTopics = []
        if features.contains(.syncPush) {
            for topic in info.pushTopics {
                switch topic {
                case .library: out.insert(.library)
                case .categories:
                    if info.categories == .remote, features.contains(.syncCategoriesScoped) { out.insert(.categories) }
                case .readState: out.insert(.readState)
                case .pageProgress: out.insert(.pageProgress)
                case .bookmarks: out.insert(.bookmarks)
                case .unknown: break
                }
            }
        }
        if features.contains(.syncPull) {
            for topic in info.pullTopics {
                switch topic {
                case .library, .categories: inbound.insert(.libraryAndCategories)
                case .readState: inbound.insert(.readState)
                case .pageProgress: inbound.insert(.pageProgress)
                case .bookmarks: inbound.insert(.bookmarks)
                case .unknown: break
                }
            }
        }
        outbound = out
        self.inbound = inbound
        pullScopes = Set(info.pullScopes)
        remoteCategories = info.categories == .remote && features.contains(.syncCategoriesScoped)
        maxEventsPerPush = min(Self.hardMaximumEvents, max(1, Int(info.maxEventsPerPush ?? UInt32(Self.hardMaximumEvents))))
    }
}

/// Resolves the live authorization of a plugin: its captured binding plus advertised support.
nonisolated protocol PluginSyncAuthorizing: Sendable {
    /// Captures a binding and, once per server scope, reads the plugin's pure `SyncInfo`. Nil when the
    /// plugin has no current consent or no sync support.
    func authorization(pluginID: String) async throws -> PluginSyncAuthorization?
    /// Synchronous snapshot for local-write hooks; nil until support has been read for this scope.
    func cachedAuthorization(pluginID: String) -> PluginSyncAuthorization?
    func cachedSupport(pluginID: String) -> PluginSyncSupport?
}

nonisolated final class PluginSyncAuthorizations: PluginSyncAuthorizing, @unchecked Sendable {
    private struct Key: Hashable {
        let scope: PluginServerScope
        let declaration: UUID
    }

    private let authority: any PluginSyncBindingAuthority
    private let transport: any PluginSyncTransport
    private let features: @Sendable (String) async -> PluginFeatures
    private let lock = NSLock()
    private var cache: [String: (key: Key, support: PluginSyncSupport)] = [:]

    init(authority: any PluginSyncBindingAuthority, transport: any PluginSyncTransport,
         features: @escaping @Sendable (String) async -> PluginFeatures) {
        self.authority = authority
        self.transport = transport
        self.features = features
    }

    func authorization(pluginID: String) async throws -> PluginSyncAuthorization? {
        let binding: PluginOriginBinding
        do { binding = try authority.captureBinding(pluginID: pluginID, use: .sync) } catch { return nil }
        let key = Key(scope: binding.scope, declaration: binding.declarationGeneration)
        if let support = lock.withLock({ cache[pluginID].flatMap { $0.key == key ? $0.support : nil } }) {
            return Self.make(binding, support)
        }
        let bits = await features(pluginID)
        guard !bits.isDisjoint(with: [.syncPush, .syncPull]),
              let info = try await transport.info(binding: binding) else { return nil }
        let support = PluginSyncSupport(features: bits, info: info)
        lock.withLock { cache[pluginID] = (key, support) }
        return Self.make(binding, support)
    }

    /// Reads and caches the sync support of each plugin that currently has sync consent, so local-write
    /// hooks see a warm cache. Call at runtime start and whenever consent changes. A plugin without
    /// consent or support, or whose read fails, stays cold; local edits are still recorded from the
    /// durable approval and delivery re-checks support.
    func warm(pluginIDs: [String]) async {
        for pluginID in pluginIDs {
            _ = try? await authorization(pluginID: pluginID)
        }
    }

    func cachedAuthorization(pluginID: String) -> PluginSyncAuthorization? {
        guard let binding = try? authority.captureBinding(pluginID: pluginID, use: .sync),
              let support = cachedSupport(pluginID: pluginID, binding: binding) else { return nil }
        return Self.make(binding, support)
    }

    func cachedSupport(pluginID: String) -> PluginSyncSupport? {
        guard let binding = try? authority.captureBinding(pluginID: pluginID, use: .sync) else { return nil }
        return cachedSupport(pluginID: pluginID, binding: binding)
    }

    private func cachedSupport(pluginID: String, binding: PluginOriginBinding) -> PluginSyncSupport? {
        let key = Key(scope: binding.scope, declaration: binding.declarationGeneration)
        return lock.withLock { cache[pluginID].flatMap { $0.key == key ? $0.support : nil } }
    }

    private static func make(_ binding: PluginOriginBinding, _ support: PluginSyncSupport) -> PluginSyncAuthorization {
        PluginSyncAuthorization(binding: binding, supportedOutbound: support.outbound, supportedInbound: support.inbound)
    }
}

nonisolated enum PluginSyncServiceError: Error, Equatable, Sendable {
    /// The plugin has no usable binding, support or topic approval for the requested work.
    case notAuthorized
    /// Pagination did not terminate cleanly: a repeated cursor or the page cap. Nothing partial is trusted.
    case paginationFailed
    /// The server's answer is not a complete, unambiguous snapshot.
    case incompleteSnapshot
    /// The previewed state no longer matches local state; nothing was applied.
    case previewSuperseded
    case unsupported
    case unboundEntry
}
