import Foundation
import GRDB
import ito_runner

nonisolated enum PluginCompletionKind: String, Codable, Sendable, CaseIterable {
    case manga, novel, anime
}

nonisolated struct PluginCompletionContext: Hashable, Sendable {
    let media: MediaIdentity
    /// The original source key, not a canonical local library row ID.
    let mediaKey: String
    var kind: PluginCompletionKind {
        switch media.mediaKind {
        case .manga: return .manga
        case .anime: return .anime
        case .novel: return .novel
        }
    }
    /// Nil is an unverified origin and must never mean "use current configuration".
    let originatingEpoch: String?
    let serverScopeId: String?

    init(media: MediaIdentity, mediaKey: String, originatingEpoch: String?, serverScopeId: String? = nil) {
        self.media = media
        self.mediaKey = mediaKey
        self.originatingEpoch = originatingEpoch
        self.serverScopeId = serverScopeId
    }
}

nonisolated enum PluginCompletionStatus: String, Codable, Sendable {
    case pending, paused
}

nonisolated enum PluginCompletionPauseReason: String, Codable, Sendable, CaseIterable, Hashable {
    case configurationChanged, unknownOrigin, credentials, missingRemote
    case sourceUnavailable, incompatible, sourceError, retryLimit
}

nonisolated enum PluginCompletionFailureCategory: String, Codable, Sendable {
    case network, server, credentials, missingRemote, sourceUnavailable
    case incompatible, sourceError, configurationChanged, unknownOrigin
}

nonisolated struct PluginCompletionIntent: Decodable, FetchableRecord, TableRecord, Sendable {
    static let databaseTableName = "pluginCompletionOutbox"

    let id: Int64
    let pluginId: String
    let canonicalMediaId: String
    let mediaKey: String
    let unitKey: String
    let kind: PluginCompletionKind
    let originatingEpoch: String?
    let serverScopeId: String?
    let intentSequence: Int64?
    let revision: Int64
    let status: PluginCompletionStatus
    let pauseReason: PluginCompletionPauseReason?
    let attemptCount: Int
    let createdAt: Date
    let nextAttemptAt: Date
    let lastAttemptAt: Date?
    let lastErrorCategory: PluginCompletionFailureCategory?
}

/// Immutable optimistic identity; stale responses cannot acknowledge a replacement row or account.
nonisolated struct PluginCompletionAttempt: Hashable, Sendable {
    let id: Int64
    let revision: Int64
    let pluginID: String
    let originatingEpoch: String
    let serverScopeId: String?

    init?(_ intent: PluginCompletionIntent) {
        guard intent.status == .pending, let epoch = intent.originatingEpoch else { return nil }
        id = intent.id
        revision = intent.revision
        pluginID = intent.pluginId
        originatingEpoch = epoch
        serverScopeId = intent.serverScopeId
    }
}

nonisolated struct PluginCompletionSnapshot: Sendable {
    let intent: PluginCompletionIntent
    /// Volatile execution settings. Never persisted, logged, or handed to a shared browsing runner.
    let settings: [String: String]
}

nonisolated enum PluginCompletionOutcome: Sendable {
    case acknowledged
    case unsupported
    case cancelled
    case retryable(PluginCompletionFailureCategory)
    case paused(PluginCompletionPauseReason, PluginCompletionFailureCategory?)
}

nonisolated struct PluginCompletionSummary: Equatable, Sendable, Identifiable {
    let pluginID: String
    let pendingCount: Int
    let pausedCount: Int
    let pauseReasons: Set<PluginCompletionPauseReason>
    var id: String { pluginID }
}

@MainActor
protocol PluginCompletionScopeCapturing {
    func captureCompletionContext(
        media: MediaIdentity,
        mediaKey: String
    ) -> PluginCompletionContext

    /// The current epoch, read-only; see the default implementation.
    func currentCompletionEpoch(media: MediaIdentity, mediaKey: String) -> String?

    /// The source's epoch, established off the main actor when it was never captured. Resume asks
    /// once before reading scoped History, never per confirmation.
    func verifiedCompletionEpoch(media: MediaIdentity, mediaKey: String) async -> String?
}

extension PluginCompletionScopeCapturing {
    /// A conformer without a read-only lookup cannot prove a current epoch.
    func currentCompletionEpoch(media: MediaIdentity, mediaKey: String) -> String? {
        nil
    }

    func verifiedCompletionEpoch(media: MediaIdentity, mediaKey: String) async -> String? {
        currentCompletionEpoch(media: media, mediaKey: mediaKey)
    }
}
