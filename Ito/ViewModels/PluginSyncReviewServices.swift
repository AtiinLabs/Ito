import Foundation

// The read-only previews and explicit one-time transfers the sync settings screens need. The UI owns these
// shapes; the sync backend conforms `PluginSyncReviewServicing`. Every call names the binding the screen
// loaded, and the backend must reject it with `PluginOriginError.staleBinding` once that binding is no longer
// current. Titles and chapter labels are library and source data; the UI words everything else.

/// One queued change shown in Waiting Changes.
nonisolated struct PluginSyncQueuedChange: Identifiable, Hashable, Sendable {
    /// Opaque and stable for as long as the change stays queued.
    let id: String
    /// The series title.
    let title: String
    let topic: PluginSyncSendTopic
    /// The source's label for the chapter, when the change concerns one.
    let chapterLabel: String?
    /// The page, for page-progress changes.
    let page: Int?
    /// nil while the change is only waiting its turn.
    let pauseReason: PluginCompletionPauseReason?
    /// How many times the server rejected or failed it.
    let failureCount: Int
    /// When the next delivery attempt is due; nil when paused or not scheduled.
    let nextAttempt: Date?
}

/// What "Send My Library" would queue: library membership only, never ratings, notes, dates or read history.
nonisolated struct PluginSendLibraryPreview: Hashable, Sendable {
    let addCount: Int
    let alreadyOnServerCount: Int
    /// Ties the confirmation to what was previewed; the backend rejects a changed library.
    let revision: String
}

nonisolated enum PluginMatchChangeKind: CaseIterable, Hashable, Sendable {
    case removeFromLibrary, markUnread, removeBookmarks, lowerPagePosition, addToLibrary

    /// Every kind except adding lowers or removes local state and is shown as destructive.
    var isLowering: Bool { self != .addToLibrary }
}

nonisolated struct PluginMatchChange: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let chapterLabel: String?
}

nonisolated struct PluginMatchChangeGroup: Identifiable, Hashable, Sendable {
    let kind: PluginMatchChangeKind
    let changes: [PluginMatchChange]
    var id: PluginMatchChangeKind { kind }
}

/// The complete set of local changes Match Server State would make, from a fresh complete server read.
nonisolated struct PluginMatchPreview: Hashable, Sendable {
    /// Only kinds with at least one change.
    let groups: [PluginMatchChangeGroup]
    /// Ties the confirmation to the local state that was previewed.
    let revision: String

    func count(of kind: PluginMatchChangeKind) -> Int {
        groups.first { $0.kind == kind }?.changes.count ?? 0
    }

    var isEmpty: Bool { groups.allSatisfy { $0.changes.isEmpty } }
}

nonisolated enum PluginMatchPreviewResult: Sendable {
    case ready(PluginMatchPreview)
    /// An earlier change may or may not have reached the server, so no authoritative state exists yet.
    case blockedUnknown
}

nonisolated enum PluginMatchApplyResult: Sendable {
    case applied
    case blockedUnknown
    /// Local state changed after the preview. Nothing was applied.
    case superseded
}

/// A category the server reports. The id is opaque: it may be any non-empty string, including "0".
nonisolated struct PluginRemoteCategory: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
}

/// Delivery whose outcome Ito cannot know: a request may or may not have reached the server. Sync for the
/// affected series (or, for a server action, the whole source) waits until the person resolves it.
nonisolated struct PluginSyncUnknownOutcome: Identifiable, Hashable, Sendable {
    /// Opaque and stable while the outcome stays unresolved.
    let id: String
    /// The series title; nil for a server-wide action whose result is unknown.
    let title: String?
    /// How many waiting changes for that series would be sent again or discarded.
    let waitingCount: Int
}

/// What the person chose after checking the server. Neither choice claims the earlier request was undone.
nonisolated enum PluginSyncUnknownResolution: Hashable, Sendable {
    /// Keep the waiting changes and send them again.
    case sendAgain
    /// Drop the waiting changes; the server keeps whatever it has.
    case discard
}

nonisolated protocol PluginSyncReviewServicing: Sendable {
    /// Every queued and paused change of the bound server, paused ones carrying their reason.
    func queuedChanges(expected: PluginOriginBinding) async throws -> [PluginSyncQueuedChange]
    func sendLibraryPreview(expected: PluginOriginBinding) async throws -> PluginSendLibraryPreview
    /// Queues library membership for the previewed titles. Does not back-fill any other topic.
    func sendLibrary(expected: PluginOriginBinding, preview: PluginSendLibraryPreview) async throws
    /// Read-only. Never changes local or remote state.
    func matchPreview(expected: PluginOriginBinding) async throws -> PluginMatchPreviewResult
    func applyMatch(expected: PluginOriginBinding, preview: PluginMatchPreview) async throws -> PluginMatchApplyResult
    /// A fresh read of the server's categories, in server order. Virtual and default categories are omitted.
    func remoteCategories(expected: PluginOriginBinding) async throws -> [PluginRemoteCategory]
    /// Every unresolved unknown outcome of the bound server, series first in title order, then the server-wide one.
    func unknownOutcomes(expected: PluginOriginBinding) async throws -> [PluginSyncUnknownOutcome]
    /// Releases one unknown outcome the person checked. A server-wide outcome ignores the resolution: it only
    /// releases the source. Throws `staleBinding` when the binding or the outcome is no longer current.
    func resolveUnknown(expected: PluginOriginBinding, outcomeID: String, resolution: PluginSyncUnknownResolution) async throws
}
