import Foundation
import GRDB

/// A remembered provider-series identity and subtitle delay for one plugin media.
///
/// `family` names the identity source; `anilistFamily` is the only family the subtitle finder writes today.
nonisolated struct SubtitleSeriesChoice: Equatable, Sendable {
    static let anilistFamily = "anilist"

    let family: String
    let providerSeriesKey: String
    let seasonNumber: Int?
    let episodeOffset: Int
    let delayMilliseconds: Int
    let chosenAt: Date
}

/// SQL authority for per-series subtitle choices and delays, stored in `subtitleSeriesChoices`.
///
/// A row is keyed by (plugin, media, family). The delay lives on that row, so a delay can only be set for a
/// media that already has a choice in the same family: the table requires a non-empty provider series key.
/// Rows hold no credentials and no provider URLs.
nonisolated final class SubtitleSeriesChoiceStore: Sendable {
    private let dbPool: DatabasePool

    init(dbPool: DatabasePool) {
        self.dbPool = dbPool
    }

    func choice(for media: MediaIdentity, family: String) async throws -> SubtitleSeriesChoice? {
        try await dbPool.read { db in
            try Self.choice(for: media, family: family, in: db)
        }
    }

    /// Inserts or replaces the identity for a media and family. A delay already stored for the row is kept.
    func saveChoice(
        providerSeriesKey: String,
        seasonNumber: Int?,
        episodeOffset: Int,
        family: String,
        for media: MediaIdentity,
        chosenAt: Date
    ) async throws {
        try await dbPool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO subtitleSeriesChoices (
                        pluginId, canonicalMediaId, family, providerSeriesKey,
                        seasonNumber, episodeOffset, delayMilliseconds, chosenAt
                    ) VALUES (?, ?, ?, ?, ?, ?, 0, ?)
                    ON CONFLICT (pluginId, canonicalMediaId, family) DO UPDATE SET
                        providerSeriesKey = excluded.providerSeriesKey,
                        seasonNumber = excluded.seasonNumber,
                        episodeOffset = excluded.episodeOffset,
                        chosenAt = excluded.chosenAt
                    """,
                arguments: [
                    media.pluginId, media.canonicalMediaId, family, providerSeriesKey,
                    seasonNumber, episodeOffset, chosenAt
                ]
            )
        }
    }

    /// Sets the delay on an existing choice. Returns false when the media has no choice in that family,
    /// in which case nothing is stored.
    @discardableResult
    func setDelay(_ delayMilliseconds: Int, family: String, for media: MediaIdentity) async throws -> Bool {
        try await dbPool.write { db in
            try db.execute(
                sql: """
                    UPDATE subtitleSeriesChoices SET delayMilliseconds = ?
                    WHERE pluginId = ? AND canonicalMediaId = ? AND family = ?
                    """,
                arguments: [delayMilliseconds, media.pluginId, media.canonicalMediaId, family]
            )
            return db.changesCount > 0
        }
    }

    func removeChoice(family: String, for media: MediaIdentity) async throws {
        try await dbPool.write { db in
            try db.execute(
                sql: """
                    DELETE FROM subtitleSeriesChoices
                    WHERE pluginId = ? AND canonicalMediaId = ? AND family = ?
                    """,
                arguments: [media.pluginId, media.canonicalMediaId, family]
            )
        }
    }

    // MARK: - In-transaction API

    static func choice(for media: MediaIdentity, family: String, in db: Database) throws -> SubtitleSeriesChoice? {
        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT family, providerSeriesKey, seasonNumber, episodeOffset, delayMilliseconds, chosenAt
                FROM subtitleSeriesChoices
                WHERE pluginId = ? AND canonicalMediaId = ? AND family = ?
                """,
            arguments: [media.pluginId, media.canonicalMediaId, family]
        ) else {
            return nil
        }
        return SubtitleSeriesChoice(
            family: row["family"],
            providerSeriesKey: row["providerSeriesKey"],
            seasonNumber: row["seasonNumber"],
            episodeOffset: row["episodeOffset"],
            delayMilliseconds: row["delayMilliseconds"],
            chosenAt: row["chosenAt"]
        )
    }
}
