import Foundation
import GRDB
import ito_runner

/// Database-only view of local truth shared by push construction, inbound merge and Match. No
/// tracker, completion, manager singleton or outbound enqueue is reachable from here.
nonisolated enum PluginSyncLocalState {
    static func media(_ context: PluginDeliveryContext) throws -> MediaIdentity {
        guard let kind = MediaKind(rawValue: context.entry.mediaKind.rawValue) else { throw PluginDeliveryError.invalidIntent }
        return MediaIdentity(pluginId: context.entry.pluginID, canonicalMediaId: context.canonicalMediaID, mediaKind: kind)
    }

    static func item(media: MediaIdentity, in db: Database) throws -> LibraryItem? {
        for id in ImportedMediaIdentity.localItemIDs(pluginId: media.pluginId,
            canonicalMediaId: media.canonicalMediaId, mediaKind: media.mediaKind) {
            if let item = try LibraryItem.fetchOne(db, key: id), item.mediaIdentity == media { return item }
        }
        return nil
    }

    /// The chapter references of the saved catalog, in the catalog's own order. A chapter is known only
    /// when the saved catalog lists it; nothing here is guessed from numeric ranges.
    static func chapters(item: LibraryItem?) -> [ChapterRef] {
        guard let item else { return [] }
        let decoder = JSONDecoder()
        switch item.effectiveType {
        case .manga:
            let chapters = (try? decoder.decode(Manga.self, from: item.rawPayload))?.chapters ?? []
            return chapters.map { chapter in ChapterRef(key: chapter.key, number: chapter.chapter) }
        case .novel:
            let chapters = (try? decoder.decode(Novel.self, from: item.rawPayload))?.chapters ?? []
            return chapters.map { chapter in ChapterRef(key: chapter.key, number: chapter.chapter) }
        case .anime:
            let episodes = (try? decoder.decode(Anime.self, from: item.rawPayload))?.episodes ?? []
            return episodes.map { episode in ChapterRef(key: episode.key, number: episode.episode.map { Double($0) }) }
        }
    }

    /// Source labels for the saved catalog: the upload's title, else its number. Source data, never UI wording.
    static func chapterLabels(item: LibraryItem?) -> [String: String] {
        guard let item else { return [:] }
        let decoder = JSONDecoder()
        func number(_ value: Double?) -> String? {
            guard let value, value.isFinite else { return nil }
            return value.truncatingRemainder(dividingBy: 1) == 0 ? String(Int64(value)) : String(value)
        }
        var labels: [String: String] = [:]
        switch item.effectiveType {
        case .manga:
            for chapter in (try? decoder.decode(Manga.self, from: item.rawPayload))?.chapters ?? [] {
                labels[chapter.key] = chapter.title ?? number(chapter.chapter)
            }
        case .novel:
            for chapter in (try? decoder.decode(Novel.self, from: item.rawPayload))?.chapters ?? [] {
                labels[chapter.key] = chapter.title ?? number(chapter.chapter)
            }
        case .anime:
            for episode in (try? decoder.decode(Anime.self, from: item.rawPayload))?.episodes ?? [] {
                labels[episode.key] = episode.title ?? number(episode.episode.map { Double($0) })
            }
        }
        return labels
    }

    static func progress(media: MediaIdentity, in db: Database) throws -> MediaReadProgressRecord? {
        try MediaReadProgressRecord.fetchOne(db, key: ["pluginId": media.pluginId,
            "canonicalMediaId": media.canonicalMediaId, "mediaKind": media.mediaKind.rawValue])
    }

    static func readRecord(media: MediaIdentity, key: String, in db: Database) throws -> ReadProgressKeyRecord? {
        try ReadProgressKeyRecord.fetchOne(db, key: ["pluginId": media.pluginId,
            "canonicalMediaId": media.canonicalMediaId, "mediaKind": media.mediaKind.rawValue, "chapterKey": key])
    }

    static func isRead(media: MediaIdentity, key: String, in db: Database) throws -> Bool {
        try readRecord(media: media, key: key, in: db) != nil
    }

    /// Legacy number-only progress is stored as the `Float` the reader marked, so lookups round the same way.
    private static func numberKey(media: MediaIdentity, number: Double) -> [String: any DatabaseValueConvertible] {
        ["pluginId": media.pluginId, "canonicalMediaId": media.canonicalMediaId,
         "mediaKind": media.mediaKind.rawValue, "chapterNumber": Double(Float(number))]
    }

    /// True when the chapter is read by its key, or by its number through legacy number-only progress.
    static func isEffectivelyRead(media: MediaIdentity, key: String, number: Double?, in db: Database) throws -> Bool {
        if try isRead(media: media, key: key, in: db) { return true }
        guard let number, number.isFinite else { return false }
        return try ReadProgressNumberRecord.fetchOne(db, key: numberKey(media: media, number: number)) != nil
    }

    /// The user's explicit local read/unread write. Unreading a chapter that is read only through a shared
    /// number first gives its same-number uploads their own key records, so exactly one chapter changes.
    /// Returns false when nothing changed.
    @discardableResult
    static func writeRead(_ read: Bool, media: MediaIdentity, chapterKey: String, known: [ChapterRef],
                          now: Date, in db: Database) throws -> Bool {
        let number = known.first { $0.key == chapterKey }?.number
        if read {
            guard !(try isEffectivelyRead(media: media, key: chapterKey, number: number, in: db)) else { return false }
            try ReadProgressKeyRecord(pluginId: media.pluginId, canonicalMediaId: media.canonicalMediaId,
                mediaKind: media.mediaKind, chapterKey: chapterKey, markedAt: now, provenance: .runtime).save(db)
            return true
        }
        var changed = try isRead(media: media, key: chapterKey, in: db)
        if let number, number.isFinite,
           try ReadProgressNumberRecord.fetchOne(db, key: numberKey(media: media, number: number)) != nil {
            for other in known where other.key != chapterKey && other.number == number {
                try ReadProgressKeyRecord(pluginId: media.pluginId, canonicalMediaId: media.canonicalMediaId,
                    mediaKind: media.mediaKind, chapterKey: other.key, markedAt: now, provenance: .runtime).save(db)
            }
            _ = try ReadProgressNumberRecord.deleteOne(db, key: numberKey(media: media, number: number))
            changed = true
        }
        _ = try ReadProgressKeyRecord.deleteOne(db, key: ["pluginId": media.pluginId,
            "canonicalMediaId": media.canonicalMediaId, "mediaKind": media.mediaKind.rawValue, "chapterKey": chapterKey])
        return changed
    }

    /// The page index saved for `chapterKey`, which is known only while it is the series' reading place.
    static func page(media: MediaIdentity, chapterKey: String, in db: Database) throws -> Int64? {
        guard let record = try progress(media: media, in: db), record.lastReadChapterKey == chapterKey,
              let position = record.lastReadPosition, position.isFinite, position >= 0 else { return nil }
        return Int64(position.rounded(.down))
    }

    static func wireKind(_ kind: PluginCompletionKind) -> MediaKindWire {
        switch kind {
        case .manga: return .manga
        case .anime: return .anime
        case .novel: return .novel
        }
    }

    static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
}
