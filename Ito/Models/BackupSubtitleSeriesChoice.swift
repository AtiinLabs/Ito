import Foundation
import GRDB

/// One subtitle series choice as a native backup carries it. It holds no credentials and no provider URLs.
nonisolated public struct BackupSubtitleSeriesChoice: Codable, Hashable, Sendable, FetchableRecord, TableRecord {
    public static let databaseTableName = "subtitleSeriesChoices"
    /// Upper bound on rows read from a backup, checked before any row is inserted.
    public static let maximumCount = 100_000

    public let pluginId: String
    public let canonicalMediaId: String
    public let family: String
    public let providerSeriesKey: String
    public let seasonNumber: Int?
    public let episodeOffset: Int
    public let delayMilliseconds: Int
    public let chosenAt: Date

    public var isStructurallyValid: Bool {
        !pluginId.isEmpty && !canonicalMediaId.isEmpty && !family.isEmpty && !providerSeriesKey.isEmpty
            && (seasonNumber.map { $0 >= 0 } ?? true)
    }
}
