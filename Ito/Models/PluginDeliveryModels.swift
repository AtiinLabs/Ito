import Foundation
import GRDB

/// Opaque installation-local authorization. Credentials never contribute to either identifier.
nonisolated struct PluginServerScope: Hashable, Sendable {
    let serverScopeId: String
    let serverIdentity: String?
    let accountGeneration: String
    let epoch: String
}

nonisolated struct PluginDeliveryEntryKey: Hashable, Sendable {
    let pluginID: String
    let mediaKind: PluginCompletionKind
    let mediaKey: String

    // Typed prefix + length-prefixed component; cannot collide with the barrier resource.
    var resourceKey: String { "entry:\(mediaKind.rawValue):\(mediaKey.utf8.count):\(mediaKey)" }
}

nonisolated struct PluginDeliveryContext: Hashable, Sendable {
    let entry: PluginDeliveryEntryKey
    let canonicalMediaID: String
    let scope: PluginServerScope
}

/// Binary support is captured by the caller; consent revision/scope and effective masks are
/// revalidated from durable state inside every claim/merge transaction.
nonisolated struct PluginSyncAuthorization: Hashable, Sendable {
    let binding: PluginOriginBinding
    let supportedOutbound: PluginSyncOutboundTopics
    let supportedInbound: PluginSyncInboundTopics
}

extension PluginSyncTopic {
    nonisolated var approvalBit: Int {
        switch self {
        case .library: return 1
        case .categories: return 2
        case .read: return 4
        case .page: return 8
        case .bookmark: return 16
        }
    }
}

nonisolated enum PluginDeliveryError: Error, Equatable, Sendable {
    case scopeMismatch, unboundEntry, invalidIntent, invalidState, invalidEvidence
}

nonisolated enum PluginSyncTopic: String, Codable, CaseIterable, Hashable, Sendable {
    case library, categories, read, page, bookmark
}

nonisolated enum PluginSyncReadOrigin: String, Codable, Sendable {
    case manual, markPrevious
}

nonisolated enum PluginDeliveryQueue: String, Codable, Sendable { case completion, sync }
nonisolated enum PluginDeliveryOwner: String, Codable, Sendable { case completion, sync, action, match, barrier }

nonisolated struct PluginDeliveryRowReference: Hashable, Sendable {
    let queue: PluginDeliveryQueue
    let id: Int64
    let revision: Int64
    let intentSequence: Int64
}

nonisolated struct PluginSyncIntent: Decodable, FetchableRecord, TableRecord, Sendable {
    static let databaseTableName = "pluginSyncOutbox"
    let id: Int64
    let pluginId: String
    let serverScopeId: String
    let canonicalMediaId: String
    let mediaKey: String
    let mediaKind: PluginCompletionKind
    let topic: PluginSyncTopic
    let unitKey: String
    let originatingEpoch: String
    let intentSequence: Int64
    let revision: Int64
    let requestedRead: Bool?
    let readOrigin: PluginSyncReadOrigin?
    let status: PluginCompletionStatus
    let pauseReason: PluginCompletionPauseReason?
    let attemptCount: Int
    let createdAt: Date
    let nextAttemptAt: Date
    let lastAttemptAt: Date?
    let lastErrorCategory: PluginCompletionFailureCategory?

    var deliveryReference: PluginDeliveryRowReference {
        .init(queue: .sync, id: id, revision: revision, intentSequence: intentSequence)
    }
}

extension PluginCompletionIntent {
    var deliveryReference: PluginDeliveryRowReference? {
        guard let intentSequence else { return nil }
        return .init(queue: .completion, id: id, revision: revision, intentSequence: intentSequence)
    }
}

nonisolated struct PluginDeliveryLease: Hashable, Sendable {
    let token: String
    let pluginID: String
    let scope: PluginServerScope
    let resourceKey: String
    let owner: PluginDeliveryOwner
    let entry: PluginDeliveryEntryKey?
    let entryGeneration: Int64
    let authorization: PluginSyncAuthorization?

    init(token: String, pluginID: String, scope: PluginServerScope, resourceKey: String,
         owner: PluginDeliveryOwner, entry: PluginDeliveryEntryKey?, entryGeneration: Int64,
         authorization: PluginSyncAuthorization? = nil) {
        self.token = token
        self.pluginID = pluginID
        self.scope = scope
        self.resourceKey = resourceKey
        self.owner = owner
        self.entry = entry
        self.entryGeneration = entryGeneration
        self.authorization = authorization
    }
}

nonisolated struct PluginDeliveryClaim: Sendable {
    let lease: PluginDeliveryLease
    let completions: [PluginCompletionIntent]
    let sync: [PluginSyncIntent]
}

nonisolated enum PluginSyncBaselineField: String, Codable, Hashable, Sendable {
    case library, read, page, bookmark
}

nonisolated struct PluginSyncBaselineValue: Hashable, Sendable {
    let unitKey: String
    let field: PluginSyncBaselineField
    let value: Int64
}

nonisolated struct PluginDeliveryReceipt: Sendable {
    let row: PluginDeliveryRowReference
    let outcome: PluginCompletionOutcome
    let baselines: [PluginSyncBaselineValue]

    init(row: PluginDeliveryRowReference, outcome: PluginCompletionOutcome, baselines: [PluginSyncBaselineValue] = []) {
        self.row = row
        self.outcome = outcome
        self.baselines = baselines
    }
}

/// Definitive requires proof the request was never transmitted OR terminal server settlement.
/// Task/URLSession/WASM cancellation, accepted async jobs, elapsed time and rereads are not proof.
nonisolated enum PluginTransportSettlement: Sendable { case definitive, unknown }
nonisolated enum PluginDeliverySettlement: Equatable, Sendable {
    case settled(acknowledged: Int, stale: Int)
    case stale
    case blockedUnknown
}
nonisolated enum PluginScopeQuiescence: Equatable, Sendable { case drained, unknownOutcome(Int) }
nonisolated enum PluginMatchDrain: Equatable, Sendable { case drained, blockedUnknown }

/// One uncertain lease: a request whose outcome Ito cannot know. `entry == nil` is the server-wide barrier.
/// `token` is stable for as long as the lease stays unresolved.
nonisolated struct PluginUnknownLease: Hashable, Sendable {
    let token: String
    let entry: PluginDeliveryEntryKey?
    let canonicalMediaID: String?
    /// Sync and completion rows still queued for the entry behind this lease.
    let waitingCount: Int
}

nonisolated struct PluginMatchHandle: Hashable, Sendable {
    let context: PluginDeliveryContext
    let generation: Int64
    let localRevision: Int64
    let authorization: PluginSyncAuthorization
}

/// Issued only AFTER definitive drain; begin this read before fetching the fresh snapshot.
nonisolated struct PluginMatchReadFence: Sendable {
    let handle: PluginMatchHandle
    let token: String
}

/// Construct only from the new, fully paginated post-drain read. Unknown values stay unknown.
nonisolated struct PluginMatchSnapshot: Sendable {
    let baselines: [PluginSyncBaselineValue]
    let fence: PluginMatchReadFence

    init?(fence: PluginMatchReadFence, completePagination: Bool, chaptersComplete: Bool, identitiesUnambiguous: Bool,
          allSelectedValuesKnown: Bool, baselines: [PluginSyncBaselineValue]) {
        guard completePagination, chaptersComplete, identitiesUnambiguous, allSelectedValuesKnown else { return nil }
        var keys = Set<String>()
        for value in baselines {
            let key = "\(value.field.rawValue):\(value.unitKey.utf8.count):\(value.unitKey)"
            guard keys.insert(key).inserted else { return nil }
        }
        self.baselines = baselines
        self.fence = fence
    }
}

nonisolated struct PluginInboundFence: Sendable {
    let context: PluginDeliveryContext
    let generation: Int64
    let localRevision: Int64
    let authorization: PluginSyncAuthorization
}

nonisolated struct PluginSyncSummary: Sendable {
    let pluginID: String
    let pendingCount: Int
    let pausedCount: Int
    let blockedUnknownCount: Int
    let pauseReasons: Set<PluginCompletionPauseReason>
}
