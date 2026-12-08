import Foundation
import ito_runner

/// What the read-state upload row of a Mark Previous preview reports for one series. It describes the
/// server's state as the sync service knows it; it never promises a delivery.
enum MediaDetailReadSyncStatus: Equatable, Sendable {
    /// Read state is not approved for sync, so a read change stays on this device.
    case off
    /// Read state is approved and nothing is waiting to be sent.
    case on
    /// Read changes are queued to send.
    case waiting(Int)
    /// Sending is paused and needs attention in sync settings.
    case paused
    /// An earlier delivery could not be confirmed, so sending waits for a check.
    case needsCheck
}

/// Server facts MediaDetail needs, plus the one hook that ties a freshly loaded series to its server. Reads never
/// write, capture or enqueue.
@MainActor
protocol MediaDetailServerStateReading: AnyObject {
    /// The series' current bound delivery context, or nil when the series is not bound to the server.
    func boundContext(media: MediaIdentity, mediaKey: String) async throws -> PluginDeliveryContext?
    /// Nil when the series has no server connection to describe.
    func readSyncStatus(media: MediaIdentity, mediaKey: String) async throws -> MediaDetailReadSyncStatus?
    /// Called once after a fresh, successful load of the series and its chapters from the live source. Never
    /// called for a saved-only or offline snapshot. The implementation ties the series, with these chapter keys,
    /// to the current server and runs the rate-limited entry pull. It reports nothing: a series with no server
    /// connection simply stays unbound.
    func detailLoaded(media: MediaIdentity, mediaKey: String, chapterKeys: [String]) async
}

struct MediaDetailServerUnavailableError: Error, Equatable {}

/// Explicit unavailable seam: no server facts are known, and every read throws instead of guessing.
@MainActor
final class UnavailableMediaDetailServerState: MediaDetailServerStateReading {
    func boundContext(media: MediaIdentity, mediaKey: String) async throws -> PluginDeliveryContext? {
        throw MediaDetailServerUnavailableError()
    }

    func readSyncStatus(media: MediaIdentity, mediaKey: String) async throws -> MediaDetailReadSyncStatus? {
        throw MediaDetailServerUnavailableError()
    }

    /// Binds nothing and pulls nothing.
    func detailLoaded(media: MediaIdentity, mediaKey: String, chapterKeys: [String]) async {}
}

struct PluginActionsUnavailableError: Error, Equatable {}

/// Explicit unavailable seam: server actions are not composed, so nothing is offered and nothing runs.
@MainActor
final class UnavailablePluginActions: PluginActionServicing {
    func offeredActions(pluginID: String, query: ActionsQuery) async throws -> [ActionDescriptor] {
        throw PluginActionsUnavailableError()
    }

    func invoke(
        pluginID: String,
        query: ActionsQuery,
        actionID: String,
        entry: PluginDeliveryContext?
    ) async throws -> ActionResult {
        throw PluginActionsUnavailableError()
    }

    func retire(pluginID: String) async {}

    func cancelAll() async {}

    func serverNeedsCheck(pluginID: String) async throws -> Bool { false }

    func acknowledgeUnknownOutcome(pluginID: String) async throws {
        throw PluginActionsUnavailableError()
    }
}
