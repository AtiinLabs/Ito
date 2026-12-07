import Foundation
import GRDB
import ito_runner

/// SQL authority for chapter bookmarks, keyed by a series' durable identity and the plugin's chapter key.
///
/// Two write paths stay separate so a server's bookmarks can never echo back to it:
/// - `setLocal` is the user's explicit edit. It reports a `ChapterBookmarkLocalChange`, and the instance method
///   runs the caller's `inTransaction` work (outbound delivery) in the same transaction.
/// - `applyRemoteAdditions` only adds bookmarks a server reported. It never removes one, takes no transaction
///   work and reports only the chapter keys it inserted.
nonisolated final class ChapterBookmarkStore: Sendable {
    typealias LocalTransactionWork = @Sendable (Database, ChapterBookmarkLocalChange) throws -> Void

    private let dbPool: DatabasePool

    init(dbPool: DatabasePool) {
        self.dbPool = dbPool
    }

    func bookmarkedChapterKeys(for media: MediaIdentity) async throws -> Set<String> {
        try await dbPool.read { db in try Self.bookmarkedChapterKeys(for: media, in: db) }
    }

    func isBookmarked(_ id: ChapterBookmarkID) async throws -> Bool {
        try await dbPool.read { db in try Self.isBookmarked(id, in: db) }
    }

    func setLocal(
        _ id: ChapterBookmarkID,
        bookmarked: Bool,
        now: Date,
        inTransaction work: LocalTransactionWork? = nil
    ) async throws -> ChapterBookmarkLocalChange {
        try await dbPool.write { db in
            let change = try Self.setLocal(id, bookmarked: bookmarked, now: now, in: db)
            try work?(db, change)
            return change
        }
    }

    func applyRemoteAdditions(
        media: MediaIdentity,
        chapterKeys: [String],
        now: Date
    ) async throws -> Set<String> {
        try await dbPool.write { db in
            try Self.applyRemoteAdditions(media: media, chapterKeys: chapterKeys, now: now, in: db)
        }
    }

    // MARK: - In-transaction API

    static func bookmarkedChapterKeys(for media: MediaIdentity, in db: Database) throws -> Set<String> {
        try String.fetchSet(
            db,
            sql: """
                SELECT chapterKey FROM chapterBookmark
                WHERE pluginId = ? AND canonicalMediaId = ? AND mediaKind = ?
                """,
            arguments: [media.pluginId, media.canonicalMediaId, media.mediaKind.rawValue]
        )
    }

    static func isBookmarked(_ id: ChapterBookmarkID, in db: Database) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: """
                SELECT EXISTS(SELECT 1 FROM chapterBookmark
                WHERE pluginId = ? AND canonicalMediaId = ? AND mediaKind = ? AND chapterKey = ?)
                """,
            arguments: arguments(for: id)
        ) ?? false
    }

    /// Every bookmark in a stable order, as a backup export reads them.
    static func allBookmarks(in db: Database) throws -> [ChapterBookmarkRecord] {
        try ChapterBookmarkRecord.fetchAll(
            db,
            sql: """
                SELECT pluginId, canonicalMediaId, mediaKind, chapterKey, createdAt FROM chapterBookmark
                ORDER BY pluginId, canonicalMediaId, mediaKind, chapterKey
                """
        )
    }

    /// The user's explicit bookmark or removal. Repeating an edit changes nothing and keeps the original
    /// `createdAt`.
    static func setLocal(
        _ id: ChapterBookmarkID,
        bookmarked: Bool,
        now: Date,
        in db: Database
    ) throws -> ChapterBookmarkLocalChange {
        if bookmarked {
            return try insert(id, createdAt: now, in: db) ? .bookmarked : .unchanged
        }
        try db.execute(
            sql: """
                DELETE FROM chapterBookmark
                WHERE pluginId = ? AND canonicalMediaId = ? AND mediaKind = ? AND chapterKey = ?
                """,
            arguments: arguments(for: id)
        )
        return db.changesCount > 0 ? .cleared : .unchanged
    }

    /// Adds the bookmarks a server reported for one series and returns the chapter keys that were new.
    /// Existing bookmarks keep their `createdAt`; nothing is removed.
    static func applyRemoteAdditions(
        media: MediaIdentity,
        chapterKeys: some Sequence<String>,
        now: Date,
        in db: Database
    ) throws -> Set<String> {
        var inserted: Set<String> = []
        for chapterKey in chapterKeys {
            let id = ChapterBookmarkID(media: media, chapterKey: chapterKey)
            if try insert(id, createdAt: now, in: db) {
                inserted.insert(chapterKey)
            }
        }
        return inserted
    }

    private static func insert(_ id: ChapterBookmarkID, createdAt: Date, in db: Database) throws -> Bool {
        try db.execute(
            sql: """
                INSERT INTO chapterBookmark (pluginId, canonicalMediaId, mediaKind, chapterKey, createdAt)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(pluginId, canonicalMediaId, mediaKind, chapterKey) DO NOTHING
                """,
            arguments: [id.media.pluginId, id.media.canonicalMediaId, id.media.mediaKind.rawValue, id.chapterKey, createdAt]
        )
        return db.changesCount > 0
    }

    private static func arguments(for id: ChapterBookmarkID) -> StatementArguments {
        [id.media.pluginId, id.media.canonicalMediaId, id.media.mediaKind.rawValue, id.chapterKey]
    }
}
