import Foundation
import GRDB
import ito_runner

/// The single transactional hook every local mutation path uses. It records a local revision for
/// every bound entry (even with sync off, so inbound fences see the edit) and enqueues the outbound
/// marker only when the topic is approved for the current server/account. While the plugin's support
/// has not been read yet (a cold cache) the marker is still recorded from the durable approval alone;
/// delivery re-checks support before anything is sent, so nothing is lost and nothing is sent
/// unsupported. The caller invokes `didCommit()` after its transaction to wake delivery; nothing here
/// backfills history.
nonisolated final class PluginSyncIntentBuilder: Sendable {
    /// Live, synchronous snapshot of the captured binding plus the plugin's advertised support, or nil
    /// when the plugin has no current consent or its support has not been read yet.
    typealias Authorization = @Sendable (String) -> PluginSyncAuthorization?
    private let authorization: Authorization
    private let wake: @Sendable () -> Void

    init(authorization: @escaping Authorization, wake: @escaping @Sendable () -> Void) {
        self.authorization = authorization
        self.wake = wake
    }

    func didCommit() { wake() }

    /// Returns true when an outbound marker was recorded.
    @discardableResult
    func record(media: MediaIdentity, mediaKey: String? = nil, topic: PluginSyncTopic,
                unitKey: String = "", requestedRead: Bool? = nil,
                readOrigin: PluginSyncReadOrigin? = nil, now: Date, in db: Database) throws -> Bool {
        // Only recorded current-scope associations resolve remote IDs. Raw ID equality is not a binding.
        guard let scope = try PluginCompletionScope.serverScope(pluginID: media.pluginId, in: db) else { return false }
        let key: String?
        if let mediaKey {
            key = mediaKey
        } else {
            key = try String.fetchOne(db, sql: """
                SELECT mediaKey FROM pluginSyncEntryBinding WHERE pluginId = ? AND serverScopeId = ?
                    AND mediaKind = ? AND canonicalMediaId = ? AND unitKey = ''
                """, arguments: [media.pluginId, scope.serverScopeId, media.mediaKind.rawValue, media.canonicalMediaId])
        }
        guard let key, let context = try PluginSyncStore.captureContext(media: media, mediaKey: key, in: db) else {
            return false
        }
        _ = try PluginSyncStore.noteLocalMutation(context: context, in: db)
        if topic == .library {
            let inLibrary = try PluginSyncLocalState.item(media: media, in: db) != nil
            if inLibrary {
                try PluginSyncStore.clearTombstone(context: context, in: db)
            } else {
                try PluginSyncStore.recordRemoval(context: context, now: now, in: db)
            }
        }
        return try PluginSyncStore.enqueue(
            context: context, topic: topic, unitKey: unitKey, requestedRead: requestedRead,
            readOrigin: readOrigin, now: now, authorization: authorization(media.pluginId), supportUnverified: true, in: db
        )
    }
}
