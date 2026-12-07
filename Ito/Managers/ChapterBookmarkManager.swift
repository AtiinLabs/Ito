import Combine
import Foundation
import ito_runner

/// Local edits share their transaction with delivery; inbound additions never echo or call trackers.
@MainActor
final class ChapterBookmarkManager: ObservableObject {
    @Published private(set) var bookmarkedChapterKeys: Set<String> = []
    private let store: ChapterBookmarkStore
    private let intents: PluginSyncIntentBuilder
    private var observedMedia: MediaIdentity?

    init(store: ChapterBookmarkStore, intents: PluginSyncIntentBuilder) {
        self.store = store
        self.intents = intents
    }

    func refresh(for media: MediaIdentity) async throws {
        let latest = try await store.bookmarkedChapterKeys(for: media)
        observedMedia = media
        bookmarkedChapterKeys = latest
    }

    @discardableResult
    func setBookmarked(_ bookmarked: Bool, media: MediaIdentity, mediaKey: String,
                       chapterKey: String, now: Date = Date()) async throws -> ChapterBookmarkLocalChange {
        let intents = intents
        let id = ChapterBookmarkID(media: media, chapterKey: chapterKey)
        let change = try await store.setLocal(id, bookmarked: bookmarked, now: now) { db, change in
            guard change != .unchanged else { return }
            try intents.record(media: media, mediaKey: mediaKey, topic: .bookmark,
                               unitKey: chapterKey, now: now, in: db)
        }
        if change != .unchanged {
            if observedMedia == media {
                if bookmarked {
                    bookmarkedChapterKeys.insert(chapterKey)
                } else {
                    bookmarkedChapterKeys.remove(chapterKey)
                }
            }
            intents.didCommit()
        }
        return change
    }

    /// Publication only; the pull engine applies fenced remote writes in its own transaction.
    func refreshAfterRemoteMerge(for media: MediaIdentity) async throws {
        guard observedMedia == media else { return }
        bookmarkedChapterKeys = try await store.bookmarkedChapterKeys(for: media)
    }
}
