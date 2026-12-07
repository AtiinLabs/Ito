import Foundation
import GRDB
import ito_runner

extension LibraryManager {
    /// Adds the library item a server reports, from its stub alone. This is the origin-aware remote write:
    /// it never touches `PluginSyncIntentBuilder`, completion or trackers, so a server-originated addition
    /// can never echo back. The library observation publishes the change like any other write.
    /// Returns nil when the item's identity is already occupied by another series.
    nonisolated static func insertRemoteStub(
        media: MediaIdentity, remoteKey: String, title: String, cover: String?, status: RemoteStatus,
        in db: Database
    ) throws -> LibraryItem? {
        var occupants: [String: LibraryItem] = [:]
        for id in ImportedMediaIdentity.localItemIDs(pluginId: media.pluginId, canonicalMediaId: media.canonicalMediaId,
                                                     mediaKind: media.mediaKind) {
            occupants[id] = try LibraryItem.fetchOne(db, key: id)
        }
        guard let id = ImportedMediaIdentity.newItemID(
            preferred: nil, pluginId: media.pluginId, canonicalMediaId: media.canonicalMediaId,
            mediaKind: media.mediaKind, occupant: { occupants[$0].map { ($0.pluginId, $0.effectiveType) } }
        ) else { return nil }
        let rawStatus: Int32
        switch status {
        case .ongoing: rawStatus = 1
        case .completed: rawStatus = 2
        case .cancelled: rawStatus = 3
        case .hiatus: rawStatus = 4
        case .unknown: rawStatus = 0
        }
        let payload: Data
        switch media.mediaKind {
        case .manga:
            payload = try JSONEncoder().encode(Manga(key: remoteKey, title: title, cover: cover,
                                                     status: Manga.Status(rawValue: rawStatus) ?? .Unknown))
        case .novel:
            payload = try JSONEncoder().encode(Novel(key: remoteKey, title: title, cover: cover,
                                                     status: Novel.Status(rawValue: rawStatus) ?? .Unknown))
        case .anime:
            payload = try JSONEncoder().encode(Anime(key: remoteKey, title: title, cover: cover,
                                                     status: Anime.Status(rawValue: rawStatus) ?? .Unknown))
        }
        let item = LibraryItem(
            id: id, title: title, coverUrl: cover, pluginId: media.pluginId,
            isAnime: media.mediaKind == .anime, pluginType: media.mediaKind, rawPayload: payload,
            anilistId: nil, knownChapterCount: 0, knownChapterCountBasis: nil
        )
        try item.insert(db)
        if let uncategorized = try LibraryCategory.filter(Column("isSystemCategory") == true).fetchOne(db) {
            try ItemCategoryLink(itemId: item.id, categoryId: uncategorized.id).insert(db)
        }
        return item
    }
}

nonisolated struct PluginSyncMergeReport: Equatable, Sendable {
    var libraryAdded = 0
    var chaptersMarkedRead = 0
    var pagesApplied = 0
    var bookmarksAdded = 0
    var categoriesLinked = 0
    /// Entries left alone because local work is pending, in flight or blocked: local intent wins.
    var deferredEntries = 0
    /// Remote entries that match a saved title only by key. They are never relinked automatically.
    var unboundEntries = 0
    /// Remote chapter states for chapters the saved catalog does not list.
    var skippedUnknownChapters = 0
    /// Entries of an unsupported kind, or whose identity cannot be applied.
    var ignoredEntries = 0

    mutating func formUnion(_ other: Self) {
        libraryAdded += other.libraryAdded
        chaptersMarkedRead += other.chaptersMarkedRead
        pagesApplied += other.pagesApplied
        bookmarksAdded += other.bookmarksAdded
        categoriesLinked += other.categoriesLinked
        deferredEntries += other.deferredEntries
        unboundEntries += other.unboundEntries
        skippedUnknownChapters += other.skippedUnknownChapters
        ignoredEntries += other.ignoredEntries
    }

    var changedAnything: Bool {
        libraryAdded + chaptersMarkedRead + pagesApplied + bookmarksAdded + categoriesLinked > 0
    }
}

/// Additive inbound merge. Everything here runs inside the caller's transaction and is origin-aware:
/// no function enqueues outbound work, notes a local mutation, or reaches completion/trackers. `None`
/// from the server always means unknown, never false, and nothing is ever lowered, removed or unmarked.
nonisolated enum PluginSyncMerge {
    static func wireKind(_ kind: MediaKindWire) -> PluginCompletionKind? {
        switch kind {
        case .manga: return .manga
        case .anime: return .anime
        case .novel: return .novel
        case .unknown: return nil
        }
    }

    static func mediaKind(_ kind: PluginCompletionKind) -> MediaKind {
        switch kind {
        case .manga: return .manga
        case .anime: return .anime
        case .novel: return .novel
        }
    }

    /// Adds a series the server holds and Ito lacks, and binds its identity to this server scope. Skipped when
    /// the user removed it locally after the last sync (tombstone), when the topic is not approved, or when the
    /// stub is missing.
    static func addMissingEntry(
        remote: RemoteEntryState, kind: PluginCompletionKind, pluginID: String, scope: PluginServerScope,
        authorization: PluginSyncAuthorization, now: Date, in db: Database
    ) throws -> (PluginDeliveryContext, LibraryItem)? {
        guard remote.inLibrary == true, let stub = remote.stub else { return nil }
        let media = MediaIdentity(pluginId: pluginID, itemId: remote.entry.key, mediaKind: mediaKind(kind))
        let context = PluginDeliveryContext(
            entry: .init(pluginID: pluginID, mediaKind: kind, mediaKey: remote.entry.key),
            canonicalMediaID: media.canonicalMediaId, scope: scope)
        guard try PluginSyncStore.effectiveTopics(authorization, context: context, inbound: true, in: db).contains(.library),
              try PluginSyncStore.tombstone(context: context, in: db) == nil,
              try PluginSyncLocalState.item(media: media, in: db) == nil,
              let item = try LibraryManager.insertRemoteStub(
                  media: media, remoteKey: remote.entry.key, title: stub.title, cover: stub.cover,
                  status: stub.status, in: db) else { return nil }
        try PluginSyncStore.bindEntry(context: context, now: now, in: db)
        try PluginSyncStore.writeBaseline(context: context, values: [.init(unitKey: "", field: .library, value: 1)],
                                          sequence: 0, now: now, in: db)
        return (context, item)
    }

    /// Applies one remote entry's additive states to a bound, present local series.
    static func merge(
        remote: RemoteEntryState, context: PluginDeliveryContext, item: LibraryItem,
        topics: Set<PluginSyncTopic>, now: Date, in db: Database
    ) throws -> PluginSyncMergeReport {
        var report = PluginSyncMergeReport()
        let media = try PluginSyncLocalState.media(context)
        var baselines: [PluginSyncBaselineValue] = []
        if topics.contains(.library), remote.inLibrary == true {
            baselines.append(.init(unitKey: "", field: .library, value: 1))
        }
        if topics.contains(.categories), let ids = remote.categoryIds {
            let local = try PluginCategoryMappingStore.localCategoryIds(
                pluginId: media.pluginId, serverScopeId: context.scope.serverScopeId, remoteCategoryIds: ids, in: db)
            report.categoriesLinked += try linkCategories(itemID: item.id, categoryIDs: local, in: db)
        }
        let catalog = Set(PluginSyncLocalState.chapters(item: item).map(\.key))
        var verified: [String] = []
        var bookmarked: [String] = []
        for chapter in remote.chapters {
            guard catalog.contains(chapter.key) else { report.skippedUnknownChapters += 1; continue }
            verified.append(chapter.key)
            let locallyRead = try PluginSyncLocalState.isRead(media: media, key: chapter.key, in: db)
            if chapter.read == true {
                if topics.contains(.read) {
                    if !locallyRead {
                        let marked = chapter.readAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? now
                        try ReadProgressKeyRecord(pluginId: media.pluginId, canonicalMediaId: media.canonicalMediaId,
                            mediaKind: media.mediaKind, chapterKey: chapter.key, markedAt: marked,
                            provenance: .runtime).save(db)
                        report.chaptersMarkedRead += 1
                    }
                    baselines.append(.init(unitKey: chapter.key, field: .read, value: 1))
                }
            } else if topics.contains(.page), media.mediaKind == .manga, let page = chapter.lastPage, !locallyRead {
                // `Some(0)` is a known first page, not an absent value. The reading place never moves to
                // another chapter, and a saved position is only ever raised.
                if try applyPage(media: media, chapterKey: chapter.key, page: Int64(page), now: now, in: db) {
                    report.pagesApplied += 1
                }
                baselines.append(.init(unitKey: chapter.key, field: .page, value: Int64(page)))
            }
            if topics.contains(.bookmark), chapter.bookmarked == true {
                bookmarked.append(chapter.key)
                baselines.append(.init(unitKey: chapter.key, field: .bookmark, value: 1))
            }
        }
        if !bookmarked.isEmpty {
            report.bookmarksAdded += try ChapterBookmarkStore.applyRemoteAdditions(
                media: media, chapterKeys: bookmarked, now: now, in: db).count
        }
        // Chapter identities the server just confirmed become the only chapters this entry may later send.
        if !verified.isEmpty { try PluginSyncStore.bindEntry(context: context, unitKeys: verified, now: now, in: db) }
        try PluginSyncStore.writeBaseline(context: context, values: baselines, sequence: 0, now: now, in: db)
        return report
    }

    private static func applyPage(media: MediaIdentity, chapterKey: String, page: Int64, now: Date,
                                  in db: Database) throws -> Bool {
        guard var existing = try PluginSyncLocalState.progress(media: media, in: db) else {
            try MediaReadProgressRecord(pluginId: media.pluginId, canonicalMediaId: media.canonicalMediaId,
                mediaKind: media.mediaKind, lastReadChapterKey: chapterKey, updatedAt: now, provenance: .runtime,
                lastReadPosition: Double(page), readerViewer: nil).insert(db)
            return true
        }
        guard existing.lastReadChapterKey == chapterKey, (existing.lastReadPosition ?? -1) < Double(page) else { return false }
        existing.lastReadPosition = Double(page)
        existing.updatedAt = now
        try existing.update(db)
        return true
    }

    /// Union only: never removes a category. The Uncategorized placeholder goes once a real one is added.
    static func linkCategories(itemID: String, categoryIDs: Set<String>, in db: Database) throws -> Int {
        guard !categoryIDs.isEmpty else { return 0 }
        let existing = Set(try ItemCategoryLink.filter(Column("itemId") == itemID).fetchAll(db).map(\.categoryId))
        let fresh = categoryIDs.subtracting(existing)
        guard !fresh.isEmpty else { return 0 }
        for id in fresh { try ItemCategoryLink(itemId: itemID, categoryId: id).insert(db) }
        if let system = try LibraryCategory.filter(Column("isSystemCategory") == true).fetchOne(db),
           existing.contains(system.id), fresh.contains(where: { $0 != system.id }) {
            _ = try ItemCategoryLink.deleteOne(db, key: ["itemId": itemID, "categoryId": system.id])
        }
        return fresh.count
    }
}
