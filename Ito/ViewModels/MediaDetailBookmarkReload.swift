import Combine
import Foundation

/// Reloads one series' chapter bookmarks one at a time. A newer reload cancels the previous one and waits for it
/// to finish, so a late reload for a series the screen has left can neither overwrite a newer one nor be shown
/// for the new series: keys count only for the series they were loaded for.
@MainActor
final class MediaDetailBookmarkReload: ObservableObject {
    /// The series the service's bookmark keys were last loaded for by a reload that was still current.
    @Published private(set) var loadedIdentity: MediaIdentity?
    private var task: Task<Void, Never>?
    private var generation = 0

    deinit {
        task?.cancel()
    }

    /// Returns when the latest reload has finished, including one that superseded this call's own.
    /// `onFailure` runs only for the latest reload; the previous display then stays.
    func reload(
        identity: MediaIdentity,
        service: any MediaDetailBookmarkServing,
        onFailure: @escaping @MainActor () -> Void
    ) async {
        generation &+= 1
        let current = generation
        let previous = task
        previous?.cancel()
        let started = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled, current == self.generation else { return }
            do {
                try await service.refresh(for: identity)
                guard current == self.generation else { return }
                self.loadedIdentity = identity
            } catch {
                guard current == self.generation else { return }
                onFailure()
            }
        }
        task = started
        var awaited = started
        while true {
            await awaited.value
            guard let latest = task, latest != awaited else { break }
            awaited = latest
        }
    }
}
