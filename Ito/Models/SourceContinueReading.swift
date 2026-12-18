import Foundation
import ito_runner

struct SourceContinueReading: Identifiable {
    let mediaIdentity: MediaIdentity
    let entry: MediaEntry
    let subtitle: String?
    /// Fraction of the current chapter only when measurable; never a series completion estimate.
    let progress: Double?
    let openIntent: MediaDetailOpenIntent

    var id: MediaIdentity { mediaIdentity }
}

@MainActor
enum SourceContinueReadingBuilder {
    static let limit = 10

    /// Decoded library payloads, reused while an item's stored payload is unchanged. Every library emission rebuilds
    /// the list, and decoding the same payloads on each one would keep the main actor busy.
    @MainActor
    final class EntryCache {
        private struct Cached {
            let payload: Data
            let kind: MediaKind
            let media: MediaEntry?
        }
        private var entries: [MediaIdentity: Cached] = [:]

        func media(for item: LibraryItem) -> MediaEntry? {
            if let cached = entries[item.mediaIdentity], cached.payload == item.rawPayload, cached.kind == item.effectiveType {
                return cached.media
            }
            let media = SourceContinueReadingBuilder.decodeMedia(for: item)
            entries[item.mediaIdentity] = Cached(payload: item.rawPayload, kind: item.effectiveType, media: media)
            return media
        }

        func retainOnly(_ identities: Set<MediaIdentity>) {
            entries = entries.filter { identities.contains($0.key) }
        }
    }

    static func make(
        pluginID: String,
        libraryItems: [LibraryItem],
        history: [HistoryEntry],
        progress: any HistoryProgressReading,
        entries: EntryCache = EntryCache(),
        snapshotBasis: @MainActor (MediaIdentity) async throws -> LibrarySnapshotBasis? = { _ in nil },
        now: Date = Date()
    ) async -> [SourceContinueReading] {
        // Only the Library snapshot authority can prove that a saved complete catalog is current.
        let savedItems = Dictionary(
            libraryItems
                .filter { $0.pluginId == pluginID }
                .map { ($0.mediaIdentity, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        entries.retainOnly(Set(savedItems.keys))
        var newestByIdentity: [MediaIdentity: ReadingHistoryRecord] = [:]

        for entry in history {
            let record = entry.record
            let identity = entry.seriesKey.mediaIdentity
            guard record.pluginId == pluginID, savedItems[identity] != nil else { continue }
            if let current = newestByIdentity[identity], current.readAt >= record.readAt { continue }
            newestByIdentity[identity] = record
        }

        var result: [SourceContinueReading] = []
        result.reserveCapacity(limit)
        let newestEntries = newestByIdentity.sorted { lhs, rhs in
            if lhs.value.readAt != rhs.value.readAt { return lhs.value.readAt > rhs.value.readAt }
            if lhs.key.canonicalMediaId != rhs.key.canonicalMediaId {
                return lhs.key.canonicalMediaId < rhs.key.canonicalMediaId
            }
            return lhs.key.mediaKind.rawValue < rhs.key.mediaKind.rawValue
        }
        for (identity, record) in newestEntries {
            guard !Task.isCancelled else { return [] }
            guard let item = savedItems[identity], let media = entries.media(for: item) else { continue }
            let series = HistorySeriesKey(
                pluginId: record.pluginId,
                mediaKind: record.mediaKind,
                mediaKey: record.mediaKey
            )
            if await isProvenFullyConsumed(
                identity: identity,
                media: media,
                series: series,
                progress: progress,
                snapshotBasis: snapshotBasis,
                now: now
            ) {
                continue
            }
            guard !Task.isCancelled else { return [] }
            let finished = progress.isFinished(
                series,
                chapterKey: record.chapterKey,
                chapterNumber: record.chapterNumber.map(Float.init)
            )
            result.append(SourceContinueReading(
                mediaIdentity: identity,
                entry: media,
                subtitle: subtitle(for: record),
                progress: chapterProgress(record: record, series: series, finished: finished, progress: progress),
                openIntent: .resume(
                    preferredScanlator: record.scanlator,
                    preferredScanlatorID: record.scanlatorID
                )
            ))
            if result.count == limit { break }
        }
        return result
    }

    private static func isProvenFullyConsumed(
        identity: MediaIdentity,
        media: MediaEntry,
        series: HistorySeriesKey,
        progress: any HistoryProgressReading,
        snapshotBasis: @MainActor (MediaIdentity) async throws -> LibrarySnapshotBasis?,
        now: Date
    ) async -> Bool {
        switch media {
        case .manga(let manga):
            guard manga.catalog?.scope == .allEligible,
                  manga.catalog?.completeness == .complete,
                  manga.chapters?.isEmpty == false else { return false }
        case .novel(let novel):
            guard novel.catalog?.scope == .allEligible,
                  novel.catalog?.completeness == .complete,
                  novel.chapters?.isEmpty == false else { return false }
        case .anime:
            return false
        }
        guard !Task.isCancelled,
              let basis = try? await snapshotBasis(identity),
              !Task.isCancelled,
              basis.snapshot.catalogScope == .complete,
              basis.snapshot.payloadSHA256 == basis.currentPayloadSHA256,
              basis.snapshot.refreshedAt >= now.addingTimeInterval(-SeriesOfflineCoverage.freshnessWindow),
              !basis.catalog.isEmpty else { return false }
        let positions = EditionPositionResolver.positions(of: basis.catalog)
        guard !positions.isEmpty else { return false }
        return positions.allSatisfy { position in
            !position.members.isEmpty && position.members.contains { index in
                let chapter = basis.catalog[index]
                return progress.isFinished(
                    series,
                    chapterKey: chapter.key,
                    chapterNumber: chapter.number
                )
            }
        }
    }

    private static func subtitle(for record: ReadingHistoryRecord) -> String? {
        if let title = record.chapterTitle, !title.isEmpty { return title }
        guard let number = record.chapterNumber, number.isFinite else { return nil }
        let formatted = number.formatted(.number.precision(.fractionLength(0...2)))
        if record.mediaKind == .anime {
            return String(localized: "Episode \(formatted)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle naming the currently watched episode")
        }
        return String(localized: "Chapter \(formatted)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle naming the currently read chapter")
    }
    private static func chapterProgress(
        record: ReadingHistoryRecord,
        series: HistorySeriesKey,
        finished: Bool,
        progress: any HistoryProgressReading
    ) -> Double? {
        if finished { return 1 }
        guard record.format == .text, let length = record.textLength, length > 0,
              let position = progress.savedPosition(series, chapterKey: record.chapterKey),
              position.isFinite, position >= 0, position <= Double(length) else { return nil }
        return position / Double(length)
    }

    private static func decodeMedia(for item: LibraryItem) -> MediaEntry? {
        let decoder = JSONDecoder()
        let canonicalKey = item.mediaIdentity.canonicalMediaId
        switch item.effectiveType {
        case .manga:
            guard let value = try? decoder.decode(Manga.self, from: item.rawPayload), value.key == canonicalKey else { return nil }
            return .manga(value)
        case .anime:
            guard let value = try? decoder.decode(Anime.self, from: item.rawPayload), value.key == canonicalKey else { return nil }
            return .anime(value)
        case .novel:
            guard let value = try? decoder.decode(Novel.self, from: item.rawPayload), value.key == canonicalKey else { return nil }
            return .novel(value)
        }
    }
}
